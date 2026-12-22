#!/bin/bash
# gcp-create-machine.sh: makes Aster's machine on Google Cloud (cloud-bridge design §6.1-6.2).
#
# The founder runs it on his Mac, with gcloud signed in (macOS /bin/bash 3.2 is enough):
#   ./gcp-create-machine.sh --dry-run    prints every gcloud command it would run; runs none, creates nothing
#   ./gcp-create-machine.sh              shows the cost, checks what exists, asks, then creates only what is missing
#   ./gcp-create-machine.sh --yes        the same without the question (for a run that has no terminal)
# Options: --project <id> (default: the project it made before, found by its labels, or a new
# aster-machine-<yyyymmdd>-<4 hex>; also ASTER_MACHINE_PROJECT), --billing-account <id> (default: the Aster
# project's billing account; also ASTER_MACHINE_BILLING_ACCOUNT).
#
# What it makes, in its own project in London (europe-west2-b): the APIs it needs (Compute Engine, IAM, IAP, OS Login,
# Logging, Monitoring, Resource Manager), enabled once billing is linked and waited for until they answer; a service
# account with only the logging and monitoring writer roles, in that project; a custom VPC with no default firewall
# rules; Cloud NAT for outbound traffic only; one firewall rule for SSH through IAP; a daily snapshot schedule that keeps
# 7 days; and the VM: e2-standard-4, Debian 13 (12 as a fallback), 100 GB balanced disk, no external IP, Shielded VM,
# OS Login, project SSH keys blocked, live migration.
#
# Safety:
# - It refuses to touch the Aster project (your-aster-project). The only gcloud call that names it reads its billing
#   account, and --billing-account skips even that. It grants no role there.
# - Every other call names the machine project with --project=..., so gcloud's default project is never used. API quota
#   is billed to no project: in SDK 590 the projects, billing, services, compute and iam command groups already send no
#   quota project, but only as a fallback that a billing/quota_project set later (gcloud config, the environment) would
#   override. As a guard against that, the script exports CLOUDSDK_BILLING_QUOTA_PROJECT=LEGACY, which outranks it.
# - It is idempotent: each resource is described first and created only when missing, and a re-run finds the
#   project again by its labels (app=aster, role=machine). Google's project list can lag behind a new project, so every
#   stop, and the end, print the exact command that carries on with this project (--project <id> --yes).
# - It never reads, prints or stores a key or token. The model key goes into OpenClaw's onboarding on the VM, typed by
#   the founder himself.
set -euo pipefail

ASTER_PROJECT="your-aster-project"
REGION="europe-west2"
ZONE="europe-west2-b"
VM="aster-machine"
SA_NAME="aster-machine"
# The Compute API takes snapshot start times on the hour (its reference lists 00:00, 04:00, ... 20:00 UTC), so the
# design's 02:30 cannot be used. 00:00 UTC (01:00 in British Summer Time) still runs before the 04:00 update.
SNAPSHOT_START_UTC="00:00"
# The APIs the machine project needs, enabled in one call after the billing link (Compute Engine cannot be enabled
# without billing) and before their first use. In a new project they are off (Logging and Monitoring usually on):
#   compute (the network, NAT, firewall, snapshots, the VM), iam (the VM's service account), iap (SSH through IAP),
#   oslogin (logging in to the VM), logging and monitoring (the service account's two roles write to them; listed so the
#   project does not rely on that default), cloudresourcemanager (the project's IAM policy, the two role grants).
# Not needed: serviceusage and cloudbilling. gcloud's `services` and `billing` groups send no quota project, so neither
# API has to be on in the machine project (serviceusage is on in every new project anyway, and the billing link comes
# before any API is enabled).
REQUIRED_APIS="compute.googleapis.com iam.googleapis.com iap.googleapis.com oslogin.googleapis.com logging.googleapis.com monitoring.googleapis.com cloudresourcemanager.googleapis.com"
API_WAIT_TRIES=18        # after the enable, up to 18 looks 10 s apart (3 minutes) until the APIs answer
RETRY_TRIES=3            # a create that fails is tried again: 3 tries, 20 s apart (a new project, a just-enabled API)
RETRY_WAIT=20
ROLE_TRIES=10            # a role grant to the new service account: 10 tries, 15 s apart (over 2 minutes). A new service
ROLE_WAIT=15             # account takes a minute or more to be usable; until then the grant says it "does not exist"

usage() {
  cat <<'EOF'
gcp-create-machine.sh: makes Aster's machine on Google Cloud (its own project, one VM in London).

  ./gcp-create-machine.sh --dry-run    print every gcloud command it would run; run none, create nothing
  ./gcp-create-machine.sh              show the cost, check what exists, ask, then create what is missing
  ./gcp-create-machine.sh --yes        the same without the question

Options:
  --project <id>            the machine project (default: the one made before, found by its labels, or a new
                            aster-machine-<yyyymmdd>-<4 hex>); also ASTER_MACHINE_PROJECT
  --billing-account <id>    XXXXXX-XXXXXX-XXXXXX (default: the Aster project's billing account, read once);
                            also ASTER_MACHINE_BILLING_ACCOUNT
  --dry-run, --yes, -h/--help

A stop prints the exact command that carries on with the project (--project <id> --yes): use it, not a bare re-run,
because Google's project list can lag behind a new project and a bare re-run could make a second one.
It refuses the Aster project (your-aster-project) and never reads or prints a key.
EOF
}

DRY_RUN=0
ASSUME_YES=0
PROJECT="${ASTER_MACHINE_PROJECT:-}"
BILLING="${ASTER_MACHINE_BILLING_ACCOUNT:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --yes|-y) ASSUME_YES=1 ;;
    --project) [ $# -ge 2 ] || { usage >&2; exit 2; }; PROJECT="$2"; shift ;;
    --project=*) PROJECT="${1#--project=}" ;;
    --billing-account) [ $# -ge 2 ] || { usage >&2; exit 2; }; BILLING="$2"; shift ;;
    --billing-account=*) BILLING="${1#--billing-account=}" ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
BILLING_GIVEN=0              # a billing account given by the operator is part of the command that carries on
if [ -n "$BILLING" ]; then BILLING_GIVEN=1; fi
PROJECT_KNOWN=0              # 1 once PROJECT is the machine project (given, found or new), not a dry run's example

exec 3>&1   # dry-run lines go to fd 3, so they show even from inside $(...)
# gcloud never asks anything (a hidden "enable the API and retry?" would hang a check); this script asks once itself.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
# A guard: no call bills API quota to a project, whatever gcloud is set to later. Today this changes nothing: in SDK 590
# the projects, billing, services, compute and iam command groups send no quota project already (each group falls back
# to LEGACY). But that fallback gives way to a billing/quota_project someone sets explicitly (gcloud config set): set to
# the Aster project, the calls without --project (projects list/describe/create, the billing link, the IAM policy) would
# bill it; set to CURRENT_PROJECT, the image lookup (--project=debian-cloud) would bill Google's debian-cloud project
# and fail, so Debian 12 would always be picked. This variable outranks gcloud config.
export CLOUDSDK_BILLING_QUOTA_PROJECT=LEGACY

say() { printf '%s\n' "$*"; }
die() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }

refuse_aster() {
  printf 'Refusing: %s is the Aster project. Aster'"'"'s machine lives in its own project, and this script never\n' \
    "$ASTER_PROJECT" >&2
  printf 'creates, changes or grants anything there.\n' >&2
  exit 3
}

# Prints its arguments as one line a shell would read back the same way.
quote_args() {
  local out="" a
  for a in "$@"; do
    case "$a" in
      "") a="''" ;;
      *[!A-Za-z0-9_@%+=:,./-]*) a="'$(printf '%s' "$a" | sed "s/'/'\\\\''/g")'" ;;
    esac
    out="$out${out:+ }$a"
  done
  printf '%s' "$out"
}

carry_on_command() {   # carry_on_command [<project>]: the exact command that carries on with that machine project
  local project="${1:-$PROJECT}"
  if [ "$BILLING_GIVEN" = 1 ]; then
    quote_args "$0" --project "$project" --billing-account "$BILLING" --yes
  else
    quote_args "$0" --project "$project" --yes
  fi
}

# The trap on exit: once the project is known, any stop (an error, "no", Ctrl-C, SIGTERM, a closed terminal) ends with
# the exact command that carries on with it. A bare re-run would look the project up by its labels, and Google's project
# list is eventually consistent: seconds after the project is made, it may not be listed yet, and the re-run would make
# a second one.
on_stop() {
  local rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 3 ] && [ "$DRY_RUN" = 0 ] && [ "$PROJECT_KNOWN" = 1 ]; then
    {
      printf 'To carry on, run exactly this (it names the project, so it never makes a second one):\n'
      printf '  %s\n' "$(carry_on_command)"
    } >&2
  fi
}
trap on_stop EXIT
trap 'exit 130' INT    # with these, a signal also reaches on_stop with its own status
trap 'exit 143' TERM
trap 'exit 129' HUP

# Every gcloud call goes through here. It refuses any call that names the Aster project, except the one read of its
# billing account, and in a dry run it prints the command instead of running it.
gcloud() {
  case " $* " in
    *"$ASTER_PROJECT"*)
      if [ $# -ne 5 ] || [ "$1 $2 $3" != "billing projects describe" ] || [ "$4" != "$ASTER_PROJECT" ] \
         || [ "$5" != "--format=value(billingAccountName)" ]; then
        refuse_aster
      fi ;;
  esac
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] gcloud %s\n' "$(quote_args "$@")" >&3
    return 0
  fi
  command gcloud "$@"
}

valid_project_id() {
  printf '%s' "$1" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
}

check_project_id() {
  [ "$PROJECT" != "$ASTER_PROJECT" ] || refuse_aster
  valid_project_id "$PROJECT" || die "\"$PROJECT\" is not a valid project id (6-30 lowercase letters, digits, hyphens)."
}

new_project_id() {
  printf 'aster-machine-%s-%s' "$(date +%Y%m%d)" "$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
}

print_cost() {
  cat <<'EOF'
Monthly cost (estimate from list prices for London, design §6.10):
  VM e2-standard-4 (4 vCPU, 16 GB), always on ...... about $126 (about $79 with a 1-year commitment)
  100 GB balanced boot disk ......................... about $10-12
  daily snapshots, 7 kept ........................... a few dollars
  Cloud NAT ......................................... about $1-3, plus traffic
  SSH through IAP ................................... free
  Total ............................................. about $140-145 a month
Not in this total: model use through OpenClaw (on your own provider key, about $0.30-1.50 per web job), and
aster-api's always-on instance while the bridge is connected (about +$50-70 a month, a server cost).
EOF
}

sa_email() { printf '%s@%s.iam.gserviceaccount.com' "$SA_NAME" "$PROJECT"; }

# --- the resources of design §6.1: a check (0 = already there) and a create for each ---------------------------------
check_project()  { gcloud projects describe "$PROJECT" '--format=value(projectId)'; }
create_project() { gcloud projects create "$PROJECT" '--name=Aster machine' '--labels=app=aster,role=machine'; }

check_billing()  { [ "$(gcloud billing projects describe "$PROJECT" '--format=value(billingEnabled)')" = "True" ]; }
create_billing() { gcloud billing projects link "$PROJECT" "--billing-account=$BILLING"; }

check_apis() {   # every API in REQUIRED_APIS is enabled
  local enabled api
  enabled=$(gcloud services list --enabled "--project=$PROJECT" '--format=value(config.name)') || return 1
  for api in $REQUIRED_APIS; do
    printf '%s\n' "$enabled" | grep -qx "$api" || return 1
  done
}
apis_answer() {   # they are enabled, and the two the next steps use first (IAM, Compute Engine) answer a read
  check_apis >/dev/null 2>&1 \
    && gcloud iam service-accounts list "--project=$PROJECT" '--format=value(email)' >/dev/null 2>&1 \
    && gcloud compute regions describe "$REGION" "--project=$PROJECT" '--format=value(name)' >/dev/null 2>&1
}
wait_for_apis() {   # an API answers a little while after its enable finishes (Google: "a few minutes" at most)
  local try=1
  if [ "$DRY_RUN" = 1 ]; then
    say "  (then it waits until they answer: these reads, up to $API_WAIT_TRIES times 10 s apart)"
    check_apis || true
    gcloud iam service-accounts list "--project=$PROJECT" '--format=value(email)'
    gcloud compute regions describe "$REGION" "--project=$PROJECT" '--format=value(name)'
    return 0
  fi
  until apis_answer; do
    if [ "$try" -ge "$API_WAIT_TRIES" ]; then
      say "    the APIs are enabled but still do not answer after $API_WAIT_TRIES looks"
      return 1
    fi
    say "    the APIs are not answering yet; looking again in 10 s ($try/$API_WAIT_TRIES)"
    sleep 10
    try=$((try + 1))
  done
  say "    the APIs answer"
}
create_apis() {   # a failed enable is tried again (create_with_retry); APIs that never answer stop the run
  # shellcheck disable=SC2086   # one argument per API
  gcloud services enable $REQUIRED_APIS "--project=$PROJECT" || return 1
  wait_for_apis || die "the APIs are enabled but did not answer within 3 minutes. Carry on in a few minutes with the command below: everything made so far is kept."
}

check_sa()  { gcloud iam service-accounts describe "$(sa_email)" "--project=$PROJECT" '--format=value(email)'; }
create_sa() {
  gcloud iam service-accounts create "$SA_NAME" '--display-name=Aster machine (OpenClaw VM)' "--project=$PROJECT"
}

has_role() {
  local policy
  policy=$(gcloud projects get-iam-policy "$PROJECT" '--flatten=bindings[].members' \
    '--format=value(bindings.role,bindings.members)') || return 1
  printf '%s\n' "$policy" | awk -F '\t' -v r="$1" -v m="serviceAccount:$(sa_email)" \
    '$1 == r && $2 == m { found = 1 } END { exit found ? 0 : 1 }'
}
grant_role() {
  gcloud projects add-iam-policy-binding "$PROJECT" "--member=serviceAccount:$(sa_email)" "--role=$1" \
    '--condition=None' '--format=none'
}
check_role_logs()     { has_role roles/logging.logWriter; }
create_role_logs()    { grant_role roles/logging.logWriter; }
check_role_metrics()  { has_role roles/monitoring.metricWriter; }
create_role_metrics() { grant_role roles/monitoring.metricWriter; }

check_vpc()  { gcloud compute networks describe aster-vpc "--project=$PROJECT" '--format=value(name)'; }
create_vpc() { gcloud compute networks create aster-vpc --subnet-mode=custom "--project=$PROJECT"; }

check_subnet() {
  gcloud compute networks subnets describe aster-subnet "--region=$REGION" "--project=$PROJECT" '--format=value(name)'
}
create_subnet() {
  gcloud compute networks subnets create aster-subnet --network=aster-vpc "--region=$REGION" --range=10.20.0.0/24 \
    --enable-private-ip-google-access "--project=$PROJECT"
}

check_router() {
  gcloud compute routers describe aster-nat-router "--region=$REGION" "--project=$PROJECT" '--format=value(name)'
}
create_router() {
  gcloud compute routers create aster-nat-router --network=aster-vpc "--region=$REGION" "--project=$PROJECT"
}

check_nat() {
  gcloud compute routers nats describe aster-nat --router=aster-nat-router "--region=$REGION" "--project=$PROJECT" \
    '--format=value(name)'
}
create_nat() {
  gcloud compute routers nats create aster-nat --router=aster-nat-router "--region=$REGION" \
    --auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges "--project=$PROJECT"
}

check_firewall() {
  gcloud compute firewall-rules describe aster-allow-iap-ssh "--project=$PROJECT" '--format=value(name)'
}
create_firewall() {
  gcloud compute firewall-rules create aster-allow-iap-ssh --network=aster-vpc --direction=INGRESS --action=ALLOW \
    --rules=tcp:22 --source-ranges=35.235.240.0/20 --target-tags=aster-machine "--project=$PROJECT"
}

check_snapshots() {
  gcloud compute resource-policies describe aster-machine-daily "--region=$REGION" "--project=$PROJECT" \
    '--format=value(name)'
}
create_snapshots() {
  gcloud compute resource-policies create snapshot-schedule aster-machine-daily "--region=$REGION" \
    --max-retention-days=7 --on-source-disk-delete=keep-auto-snapshots --daily-schedule \
    "--start-time=$SNAPSHOT_START_UTC" "--storage-location=$REGION" "--project=$PROJECT"
}

pick_image_family() {   # Debian 13 when Google publishes it, else 12
  if gcloud compute images describe-from-family debian-13 --project=debian-cloud '--format=value(name)' >/dev/null 2>&1
  then FAMILY=debian-13
  else FAMILY=debian-12
  fi
}
check_vm() { gcloud compute instances describe "$VM" "--zone=$ZONE" "--project=$PROJECT" '--format=value(name)'; }
create_vm() {
  pick_image_family
  gcloud compute instances create "$VM" "--zone=$ZONE" --machine-type=e2-standard-4 --subnet=aster-subnet \
    --no-address "--image-family=$FAMILY" --image-project=debian-cloud --boot-disk-size=100GB \
    --boot-disk-type=pd-balanced --tags=aster-machine "--service-account=$(sa_email)" \
    --scopes=logging-write,monitoring-write --shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring \
    --maintenance-policy=MIGRATE --metadata=enable-oslogin=TRUE,block-project-ssh-keys=TRUE \
    --labels=app=aster,role=machine "--project=$PROJECT"
}

check_disk_policy() {
  local policies
  policies=$(gcloud compute disks describe "$VM" "--zone=$ZONE" "--project=$PROJECT" \
    '--format=value(resourcePolicies)') || return 1
  case "$policies" in *"/aster-machine-daily"*) return 0 ;; esac
  return 1
}
create_disk_policy() {
  gcloud compute disks add-resource-policies "$VM" "--zone=$ZONE" --resource-policies=aster-machine-daily \
    "--project=$PROJECT"
}

# --- the three passes: dry (print), plan (check only), apply (create what is missing) --------------------------------
PHASE=dry
MISSING=0
PROJECT_EXISTS=0

create_with_retry() {   # create_with_retry <check> <create> <tries> <seconds apart>: a new project, a just-enabled API
  local check="$1" create="$2" tries="$3" wait="$4" try=1   # or a new service account can take a while to answer
  while :; do
    if "$create"; then return 0; fi
    if "$check" >/dev/null 2>&1; then return 0; fi   # it was made after all
    [ "$try" -lt "$tries" ] || die "could not create it after $tries tries (the error is above). Fix that and carry on with the command below: everything made so far is kept."
    try=$((try + 1))
    say "    waiting $wait s, then trying again ($try/$tries)"
    sleep "$wait"
  done
}

ensure() {   # ensure "<what>" <check> <create>
  local what="$1" check="$2" create="$3"
  case "$PHASE" in
    dry)
      say "- $what (created only if missing):"
      "$check" || true
      "$create" || true
      ;;
    plan)
      if [ "$check" != check_project ] && [ "$PROJECT_EXISTS" = 0 ]; then
        say "  to create  $what"; MISSING=$((MISSING + 1))
      elif "$check" >/dev/null 2>&1; then
        say "  there      $what"
        [ "$check" != check_project ] || PROJECT_EXISTS=1
      else
        say "  to create  $what"; MISSING=$((MISSING + 1))
      fi
      ;;
    apply)
      if "$check" >/dev/null 2>&1; then
        say "  there      $what"
      else
        say "  creating   $what"
        case "$create" in
          create_role_*) create_with_retry "$check" "$create" "$ROLE_TRIES" "$ROLE_WAIT" ;;   # the new service account
          *) create_with_retry "$check" "$create" "$RETRY_TRIES" "$RETRY_WAIT" ;;
        esac
      fi
      ;;
  esac
}

all_resources() {
  ensure "project $PROJECT (labels app=aster, role=machine)" check_project create_project
  ensure "billing link (billing account $BILLING_SHOWN)" check_billing create_billing
  ensure "APIs: Compute Engine, IAM, IAP, OS Login, Logging, Monitoring, Resource Manager" check_apis create_apis
  ensure "service account $(sa_email)" check_sa create_sa
  ensure "role roles/logging.logWriter for that account (this project only)" check_role_logs create_role_logs
  ensure "role roles/monitoring.metricWriter for that account (this project only)" check_role_metrics create_role_metrics
  ensure "VPC aster-vpc (custom subnets, no default firewall rules)" check_vpc create_vpc
  ensure "subnet aster-subnet 10.20.0.0/24 with Private Google Access" check_subnet create_subnet
  ensure "Cloud Router aster-nat-router" check_router create_router
  ensure "Cloud NAT aster-nat (outbound only)" check_nat create_nat
  ensure "firewall rule aster-allow-iap-ssh (tcp:22 from IAP 35.235.240.0/20 only)" check_firewall create_firewall
  ensure "snapshot schedule aster-machine-daily ($SNAPSHOT_START_UTC UTC daily, 7 days kept, in $REGION)" \
    check_snapshots create_snapshots
  ensure "VM $VM (e2-standard-4, Debian, 100 GB, no external IP, Shielded VM, OS Login)" check_vm create_vm
  ensure "daily snapshots on the VM's disk" check_disk_policy create_disk_policy
}

resolve_project() {
  if [ -n "$PROJECT" ]; then PROJECT_NOTE="(given)"; return 0; fi
  local filter='labels.app=aster AND labels.role=machine AND lifecycleState=ACTIVE' found count
  if [ "$DRY_RUN" = 1 ]; then
    gcloud projects list "--filter=$filter" '--format=value(projectId)'
    PROJECT=$(new_project_id)
    PROJECT_NOTE="(an example name: a real run first re-uses a project labelled app=aster, role=machine)"
    return 0
  fi
  found=$(gcloud projects list "--filter=$filter" '--format=value(projectId)') \
    || die "could not list your projects. Is gcloud signed in? (gcloud auth login)"
  count=$(printf '%s\n' "$found" | grep -c . || true)
  if [ "$count" = 0 ]; then
    PROJECT=$(new_project_id); PROJECT_NOTE="(new)"
  elif [ "$count" = 1 ]; then
    PROJECT="$found"; PROJECT_NOTE="(found by its labels: carrying on with it)"
  else
    local p commands=""
    for p in $found; do commands="$commands
  $(carry_on_command "$p")"; done
    die "several Aster machine projects exist. Carry on with the one that is the machine, by its exact command:$commands"
  fi
}

resolve_billing() {
  if [ -n "$BILLING" ]; then
    BILLING="${BILLING#billingAccounts/}"
  elif [ "$DRY_RUN" = 1 ]; then
    gcloud billing projects describe "$ASTER_PROJECT" '--format=value(billingAccountName)'
    BILLING="BILLING_ACCOUNT_ID"
    BILLING_SHOWN="read from $ASTER_PROJECT"
    return 0
  else
    local name
    name=$(gcloud billing projects describe "$ASTER_PROJECT" '--format=value(billingAccountName)') \
      || die "could not read the Aster project's billing account. Pass it with --billing-account XXXXXX-XXXXXX-XXXXXX."
    BILLING="${name#billingAccounts/}"
    [ -n "$BILLING" ] || die "the Aster project has no billing account linked. Pass one with --billing-account."
  fi
  printf '%s' "$BILLING" | grep -Eq '^[0-9A-Za-z]{6}-[0-9A-Za-z]{6}-[0-9A-Za-z]{6}$' \
    || die "the billing account should look like XXXXXX-XXXXXX-XXXXXX."
  BILLING_SHOWN="ending ${BILLING##*-}"
}

confirm() {
  [ "$ASSUME_YES" = 1 ] && return 0
  if [ -t 0 ]; then
    printf 'Create the %s missing item(s) in %s (about $140-145 a month)? Type yes to go on: ' "$MISSING" "$PROJECT"
    local answer=""
    read -r answer || true
    [ "$answer" = "yes" ] && return 0
    say "Nothing was created."
    exit 1
  fi
  die "nothing was created. Run it in a terminal to answer the question, or with --yes (the command below)."
}

next_steps() {
  say ""
  say "Project: $PROJECT"
  say "Next:"
  say "  1. ./gcp-copy-files.sh --project $PROJECT"
  say "  2. gcloud compute ssh $VM --zone=$ZONE --tunnel-through-iap --project=$PROJECT"
  say "  3. On the VM: sudo /tmp/aster-setup/setup/machine-setup.sh"
  if [ "$PROJECT_KNOWN" = 1 ]; then
    say "To check it or finish it later (it makes only what is missing), run exactly:"
    say "  $(carry_on_command)"
  else
    say "To check or finish it later: a real run prints the exact command (--project <its project> --yes)."
  fi
}

# --- main ------------------------------------------------------------------------------------------------------------
if [ -n "$PROJECT" ]; then check_project_id; PROJECT_KNOWN=1; fi   # refuse the Aster project before anything else

say "Aster's machine on Google Cloud (design §6.1)$([ "$DRY_RUN" = 1 ] && printf ' (dry run)')"
say ""
print_cost
say ""

if [ "$DRY_RUN" = 0 ]; then
  type -P gcloud >/dev/null 2>&1 || die "gcloud is not installed (brew install --cask gcloud-cli)."
  account=$(gcloud config get-value account 2>/dev/null || true)
  [ -n "$account" ] || die "gcloud is not signed in. Run: gcloud auth login"
  say "Signed in as $account"
fi

resolve_project
check_project_id
if [ "$DRY_RUN" = 0 ]; then PROJECT_KNOWN=1; fi   # a dry run without --project names only an example
resolve_billing
say "Project: $PROJECT $PROJECT_NOTE"
say "Region $REGION, zone $ZONE"
say ""

if [ "$DRY_RUN" = 1 ]; then
  PHASE=dry
  all_resources
  say ""
  say "Dry run: nothing was run and nothing was created."
  next_steps
  exit 0
fi

say "Checking what already exists (read only):"
PHASE=plan
all_resources
say ""
if [ "$MISSING" = 0 ]; then
  say "Everything is already there."
  next_steps
  exit 0
fi
confirm
say "Creating the missing items:"
PHASE=apply
all_resources
say ""
say "Done."
next_steps
