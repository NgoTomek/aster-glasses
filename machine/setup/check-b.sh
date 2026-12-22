#!/bin/bash
# check-b.sh: check B (docs/cloud-jarvis/PLAN.md decision D1). Do Google Flights and Skyscanner show live fares to a
# Google Cloud machine in London, or a challenge page (a bot wall)?
#
# Run it on the Mac with gcloud signed in (macOS /bin/bash 3.2 is enough), after gcp-create-machine.sh made the
# machine project:
#   ./check-b.sh --project <machine project> --dry-run   prints every command it would run; runs none, makes nothing
#   ./check-b.sh --project <machine project>             the check: about 10 minutes, about $0.10
#   ./check-b.sh --project <machine project> --cleanup   deletes any check-b VM an earlier run left behind
# Options: --date YYYY-MM-DD (default: 14 days from today), --mode headless|headed|both (default headless, the way
# OpenClaw runs Chrome; headed is a real Chrome window on a virtual display), --standard (no spot VM), --zone
# europe-west2-a|b|c (default b), --allow-new-ssh-key (see below).
#
# gcloud's SSH key: the first IAP SSH makes ~/.ssh/google_compute_engine when it is missing, and with gcloud's questions
# off (as here) it has no passphrase. That is the operator's call, so a run without the key stops before it makes
# anything, unless --allow-new-ssh-key is passed. Half of the key (only the private file or only the .pub) always stops
# it: gcloud calls that broken and refuses every SSH (or, told to overwrite, deletes the half that is there).
#
# What it does, inside the machine project (it reuses that project's aster-subnet, Cloud NAT and IAP SSH rule):
#   1. makes a throwaway VM, aster-check-b-<UTC stamp>: e2-standard-2 in London, spot (standard when no spot VM is
#      free), Debian 12, no external IP (its traffic leaves through Cloud NAT), no service account, labelled app=aster,
#      role=check-b, and set to delete itself 45 minutes after it starts (--max-run-duration), whatever this Mac does;
#   2. copies check-b-vm.sh and check_b_probe.py to it over IAP and runs them: they install Google Chrome and load one
#      Google Flights and one Skyscanner search (London to Barcelona, one way) with a fresh profile and no accounts,
#      keeping a screenshot, the title, the visible text and the prices of each page;
#   3. copies the results to ~/Library/Caches/aster-work/check-b/<stamp>/ over IAP;
#   4. deletes the VM, and checks that it is gone: at the end, after any error and on Ctrl-C (a trap on exit). Only a
#      list that shows the VM gone lets it say nothing is left running; otherwise its last lines say how to delete it.
#      Ctrl-C, SIGTERM or SIGHUP during the SSH wait, a copy or the VM half stop that step at once (it runs as a child
#      the script waits for) and go straight to the delete. A signal to the script alone during the VM's create is
#      handled once the create has returned, so the delete finds the VM.
#
# Safety: it refuses the Aster project (your-aster-project). Every gcloud call goes through one wrapper that
# refuses any call naming it, and every call names the machine project with --project=..., never gcloud's default.
# The VM holds no account, key or token, and this script reads none.
set -euo pipefail

ASTER_PROJECT="your-aster-project"
REGION="europe-west2"
MACHINE_TYPE="e2-standard-2"
IMAGE_FAMILY="debian-12"
MAX_RUN="45m"            # the VM deletes itself this long after it starts, even if this Mac goes away
LABELS="app=aster,role=check-b"
NAME_PREFIX="aster-check-b-"
NET_TAG="aster-machine"  # gcp-create-machine.sh's IAP SSH rule (aster-allow-iap-ssh) applies to this tag
REMOTE_DIR="/tmp/aster-check-b"
RESULTS_ROOT="$HOME/Library/Caches/aster-work/check-b"
SSH_TRIES=18
VM_RUN_TIMEOUT=1200      # seconds for the VM half: Chrome's install and the searches
LATEST_DAYS=330          # Google Flights shows about 11 months ahead
SSH_KEY="$HOME/.ssh/google_compute_engine"   # gcloud's own key for compute ssh and scp (and its .pub)

usage() {
  cat <<'EOF'
check-b.sh: check B (PLAN D1). A throwaway London VM loads Google Flights and Skyscanner in Chrome, saves what they
showed, copies it to this Mac and is deleted. About 10 minutes, about $0.10.

  ./check-b.sh --project <machine project> --dry-run   print every command it would run; run none, make nothing
  ./check-b.sh --project <machine project>             the check
  ./check-b.sh --project <machine project> --cleanup   delete any check-b VM an earlier run left behind

Options:
  --project <id>    the machine project gcp-create-machine.sh made (check B uses its network); required
  --date <day>      the flight date, YYYY-MM-DD (default: 14 days from today)
  --mode <mode>     headless (default, as OpenClaw runs Chrome), headed (a real window on a virtual display) or both
  --standard        a standard VM instead of spot (spot falls back to standard by itself when none is free)
  --zone <zone>     europe-west2-a, europe-west2-b (default) or europe-west2-c
  --allow-new-ssh-key   let gcloud make ~/.ssh/google_compute_engine (no passphrase) if it is missing; without
                    this flag a run without that key stops before it makes anything
  --dry-run, --cleanup, -h/--help

Results: ~/Library/Caches/aster-work/check-b/<stamp>/. It refuses the Aster project (your-aster-project).
EOF
}

DRY_RUN=0
CLEANUP=0
PROJECT=""
DATE=""
MODE="headless"
PROVISIONING="SPOT"
ZONE="europe-west2-b"
ALLOW_NEW_KEY=0

usage_error() { printf '%s\n\n' "$*" >&2; usage >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --cleanup) CLEANUP=1 ;;
    --standard) PROVISIONING="STANDARD" ;;
    --allow-new-ssh-key) ALLOW_NEW_KEY=1 ;;
    --project) [ $# -ge 2 ] || usage_error "--project needs a project id."; PROJECT="$2"; shift ;;
    --project=*) PROJECT="${1#--project=}" ;;
    --date) [ $# -ge 2 ] || usage_error "--date needs a day (YYYY-MM-DD)."; DATE="$2"; shift ;;
    --date=*) DATE="${1#--date=}" ;;
    --mode) [ $# -ge 2 ] || usage_error "--mode needs headless, headed or both."; MODE="$2"; shift ;;
    --mode=*) MODE="${1#--mode=}" ;;
    --zone) [ $# -ge 2 ] || usage_error "--zone needs a London zone."; ZONE="$2"; shift ;;
    --zone=*) ZONE="${1#--zone=}" ;;
    -h|--help) usage; exit 0 ;;
    *) usage_error "Unknown option: $1" ;;
  esac
  shift
done

exec 3>&1   # dry-run lines go to fd 3, so they show even from inside $(...)
# gcloud never asks anything (a hidden question would hang the run); --quiet on the deletes says the same.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

say() { printf '%s\n' "$*"; }
die() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }
dry_note() { if [ "$DRY_RUN" = 1 ]; then printf ' (dry run)'; fi; }

refuse_aster() {
  printf 'Refusing: %s is the Aster project. Check B runs only in the machine project that\n' "$ASTER_PROJECT" >&2
  printf 'gcp-create-machine.sh made, and never creates, changes or deletes anything in the Aster project.\n' >&2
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

# Every gcloud call goes through here: it refuses any call that names the Aster project, and in a dry run it prints the
# command instead of running it.
gcloud() {
  case " $* " in *"$ASTER_PROJECT"*) refuse_aster ;; esac
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] gcloud %s\n' "$(quote_args "$@")" >&3
    return 0
  fi
  if [ "${IN_LONG_STEP:-0}" = 1 ]; then exec gcloud "$@"; fi   # a long step's child becomes gcloud itself (long_step)
  command gcloud "$@"
}

# --- the arguments, checked before any call ---------------------------------------------------------------------------
[ -n "$PROJECT" ] || usage_error "Which project? Pass --project <id> (gcp-create-machine.sh prints it)."
[ "$PROJECT" != "$ASTER_PROJECT" ] || refuse_aster
printf '%s' "$PROJECT" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' \
  || usage_error "\"$PROJECT\" is not a valid project id (6-30 lowercase letters, digits and hyphens)."
case "$MODE" in headless|headed|both) ;; *) usage_error "--mode is headless, headed or both (not \"$MODE\")." ;; esac
case "$ZONE" in
  europe-west2-a|europe-west2-b|europe-west2-c) ;;
  *) usage_error "--zone must be a London zone: europe-west2-a, -b or -c (not \"$ZONE\")." ;;
esac

day_after() {   # day_after <n>: the day n days from today as YYYY-MM-DD (BSD date on macOS, GNU date elsewhere)
  date -v+"$1"d +%Y-%m-%d 2>/dev/null || date -d "+$1 days" +%Y-%m-%d
}
real_day() {   # real_day <text>: true for a calendar day written YYYY-MM-DD
  local back
  printf '%s' "$1" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' || return 1
  back=$(date -j -f %Y-%m-%d "$1" +%Y-%m-%d 2>/dev/null || date -d "$1" +%Y-%m-%d 2>/dev/null) || return 1
  [ "$back" = "$1" ]
}
if [ "$CLEANUP" = 0 ]; then
  TODAY=$(date +%Y-%m-%d)
  if [ -z "$DATE" ]; then
    DATE=$(day_after 14)
  else
    real_day "$DATE" || usage_error "--date must be a real day written YYYY-MM-DD (not \"$DATE\")."
    LATEST=$(day_after "$LATEST_DAYS")
    if ! [[ "$DATE" > "$TODAY" ]] || [[ "$DATE" > "$LATEST" ]]; then
      usage_error "--date must be after today and at most $LATEST_DAYS days ahead (not $DATE)."
    fi
  fi
fi

SETUP_DIR=$(cd "$(dirname "$0")" && pwd -P)
for part in check-b-vm.sh check_b_probe.py; do
  [ -f "$SETUP_DIR/$part" ] || die "$part is missing next to check-b.sh (in $SETUP_DIR)."
done

# --- the pieces ------------------------------------------------------------------------------------------------------
print_cost() {
  cat <<'EOF'
Cost: about $0.10 at most (an estimate from London list prices): an e2-standard-2 spot VM for about 10-15 minutes
(about $0.01; a standard one is about $0.02-0.03), its 20 GB disk for that time (under $0.01) and Cloud NAT for
Chrome's download and the two pages (a few cents). The VM is deleted at the end and deletes itself after 45 minutes.
EOF
}

search_urls() {   # the same two fixed searches check_b_probe.py loads (a test keeps the two in step)
  GF_URL="https://www.google.com/travel/flights?q=Flights%20to%20BCN%20from%20LON%20on%20${DATE}%20oneway&curr=GBP&hl=en-GB&gl=GB"
  SKY_URL="https://www.skyscanner.net/transport/flights/lond/bcn/${DATE:2:2}${DATE:5:2}${DATE:8:2}/?adultsv2=1&cabinclass=economy&rtn=0&preferdirects=false"
}

check_gcloud() {   # a real run needs gcloud installed and signed in
  [ "$DRY_RUN" = 0 ] || return 0
  type -P gcloud >/dev/null 2>&1 || die "gcloud is not installed (brew install --cask gcloud-cli)."
  local account
  account=$(gcloud config get-value account 2>/dev/null || true)
  [ -n "$account" ] || die "gcloud is not signed in. Run: gcloud auth login"
  say "Signed in as $account"
}

check_ssh_key() {   # before anything is made: the first IAP SSH would otherwise make a key without a passphrase
  local present="" absent=""
  if [ -f "$SSH_KEY" ] && [ -f "$SSH_KEY.pub" ]; then
    say "SSH key: ~/.ssh/google_compute_engine (gcloud's own, already on this Mac)"
    return 0
  fi
  if [ -f "$SSH_KEY" ]; then present=google_compute_engine; absent=google_compute_engine.pub
  elif [ -f "$SSH_KEY.pub" ]; then present=google_compute_engine.pub; absent=google_compute_engine
  fi
  if [ -n "$present" ]; then   # half a key: gcloud refuses every SSH with it, so the VM could never be reached
    if [ "$DRY_RUN" = 1 ]; then
      say "SSH key: only half of it is here (~/.ssh/$present without ~/.ssh/$absent), so a real run stops before it"
      say "  makes anything, even with --allow-new-ssh-key."
      return 0
    fi
    local rebuild=""
    if [ "$absent" = google_compute_engine.pub ]; then
      rebuild=" (ssh-keygen -y -f ~/.ssh/google_compute_engine > ~/.ssh/google_compute_engine.pub rebuilds it from the private key)"
    fi
    die "only half of gcloud's SSH key is here: ~/.ssh/$present without ~/.ssh/$absent. gcloud calls that broken: with its questions off it refuses every SSH (and, told to overwrite, it deletes the half that is there), so the VM could never be reached. Nothing was made. To go on, restore the missing half$rebuild, or remove the other one and run again with --allow-new-ssh-key, so that gcloud makes a new pair (without a passphrase)."
  fi
  if [ "$DRY_RUN" = 1 ]; then
    say "SSH key: ~/.ssh/google_compute_engine is missing here, so a real run stops before it makes anything (gcloud"
    say "  would make one without a passphrase at the first SSH), unless it is passed --allow-new-ssh-key."
    return 0
  fi
  if [ "$ALLOW_NEW_KEY" = 1 ]; then
    say "SSH key: ~/.ssh/google_compute_engine is missing; gcloud makes it at the first SSH, without a passphrase"
    say "  (--allow-new-ssh-key). It stays on this Mac for later gcloud SSH."
    return 0
  fi
  die "gcloud's SSH key ~/.ssh/google_compute_engine is missing. The first SSH over IAP would make a new one, without a passphrase, because this script turns gcloud's questions off. Nothing was made. To let gcloud make that key, run the same command again with --allow-new-ssh-key."
}

NET_PROBLEMS=""
net_part() {   # net_part "<what>" <gcloud describe args...>: nothing when it is there, else what gcloud said about it
  local what="$1" reason
  shift
  if reason=$(gcloud "$@" 2>&1 >/dev/null); then return 0; fi
  NET_PROBLEMS="$NET_PROBLEMS
   - $what. gcloud said: $(printf '%s' "$reason" | tr '\n' ' ' | sed -e 's/   */ /g' -e 's/ *$//')"
}

check_network() {   # check B uses the machine project's network: no external IP, Cloud NAT out, SSH only through IAP
  NET_PROBLEMS=""
  net_part "the subnet aster-subnet" compute networks subnets describe aster-subnet "--region=$REGION" \
    "--project=$PROJECT" '--format=value(name)'
  net_part "Cloud NAT aster-nat" compute routers nats describe aster-nat --router=aster-nat-router "--region=$REGION" \
    "--project=$PROJECT" '--format=value(name)'
  net_part "the IAP SSH rule aster-allow-iap-ssh" compute firewall-rules describe aster-allow-iap-ssh \
    "--project=$PROJECT" '--format=value(name)'
  [ -n "$NET_PROBLEMS" ] || return 0
  die "the machine project's network is not usable in $PROJECT:$NET_PROBLEMS
If a piece is missing, run ./gcp-create-machine.sh --project $PROJECT first: check B uses the machine project's network (no external IP, Cloud NAT for traffic out, SSH only through IAP). Otherwise fix what gcloud said (for example, sign in as a project owner)."
}

list_check_b_vms() {   # name<TAB>zone of every VM labelled role=check-b
  gcloud compute instances list "--project=$PROJECT" '--filter=labels.role=check-b' \
    '--format=value(name,zone.basename())'
}

note_leftovers() {
  local found
  if ! found=$(list_check_b_vms); then
    say "   Could not list them (gcloud's reason is above); carrying on: this run's own VM is still deleted at the end."
    return 0
  fi
  if [ -z "$found" ]; then
    if [ "$DRY_RUN" = 0 ]; then say "   none"; fi
    return 0
  fi
  say "   Check-b VMs from an earlier run are still there (they cost money until deleted):"
  printf '%s\n' "$found" | sed 's/^/     /'
  say "   This run leaves them alone. Delete them with: $0 --project $PROJECT --cleanup"
}

vm_state() {   # prints there, gone, or unknown when the list itself failed (never gone without a list that worked)
  local out    # (gcloud's reason for a failed list shows on the terminal, as every gcloud error does)
  if out=$(gcloud compute instances list "--project=$PROJECT" "--filter=name=$VM_NAME" '--format=value(name)'); then
    if printf '%s\n' "$out" | grep -Fqx "$VM_NAME"; then printf 'there'; else printf 'gone'; fi
  else
    printf 'unknown'
  fi
}

vm_delete() {   # vm_delete <name> <zone>: the one delete this script runs, every time (boot disk included)
  gcloud compute instances delete "$1" "--zone=$2" "--project=$PROJECT" --delete-disks=all --quiet </dev/null
}

delete_command() {   # delete_command <name> <zone>: that same delete, as a line a person can paste
  printf 'gcloud compute instances delete %s --zone=%s --project=%s --delete-disks=all --quiet' "$1" "$2" "$PROJECT"
}

print_delete_commands() {   # print_delete_commands "<name> <zone> lines": the exact delete for each, on stderr
  local name zone
  printf '%s' "$1" | while read -r name zone; do
    if [ -n "$name" ]; then printf '!!!   %s\n' "$(delete_command "$name" "$zone")" >&2; fi
  done
}

warn_vm_left() {   # warn_vm_left there|unknown: this run's VM may still exist; say so, and how to delete it
  {
    printf '\n!!! This check'"'"'s VM may still exist: %s\n' "$VM_NAME"
    if [ "$1" = unknown ]; then
      printf '!!! The delete ran, but listing the VMs failed, so the script could not check that it is gone.\n'
    else
      printf '!!! It is still listed after two deletes.\n'
    fi
    printf '!!! It costs money until it is gone (it deletes itself %s after it started). Delete it now with:\n' "$MAX_RUN"
    printf '!!!   %s --project %s --cleanup\n' "$0" "$PROJECT"
    printf '!!! or:  %s\n' "$(delete_command "$VM_NAME" "$ZONE")"
  } >&2
}

vm_create() {   # vm_create SPOT|STANDARD
  gcloud compute instances create "$VM_NAME" "--zone=$ZONE" "--machine-type=$MACHINE_TYPE" --subnet=aster-subnet \
    --no-address "--image-family=$IMAGE_FAMILY" --image-project=debian-cloud --boot-disk-size=20GB \
    --boot-disk-type=pd-balanced "--tags=$NET_TAG" --no-service-account --no-scopes --shielded-secure-boot \
    --shielded-vtpm --shielded-integrity-monitoring --metadata=enable-oslogin=TRUE,block-project-ssh-keys=TRUE \
    "--labels=$LABELS" "--provisioning-model=$1" --instance-termination-action=DELETE "--max-run-duration=$MAX_RUN" \
    --maintenance-policy=TERMINATE "--project=$PROJECT" </dev/null
}

create_vm() {   # spot first (unless --standard), then standard; sets MODEL_USED
  VM_STARTED=1   # from here on the exit trap deletes the VM, even when the create is cut off half-way
  if vm_create "$PROVISIONING"; then MODEL_USED="$PROVISIONING"; return 0; fi
  if [ "$(vm_state)" = there ]; then
    MODEL_USED="$PROVISIONING"
    say "   The create reported an error, but the VM is there: carrying on with it."
    return 0
  fi
  [ "$PROVISIONING" = SPOT ] || return 1
  say "   No spot VM could be made; trying a standard one (about \$0.02 more for this check)."
  if vm_create STANDARD; then MODEL_USED="STANDARD"; return 0; fi
  if [ "$(vm_state)" = there ]; then MODEL_USED="STANDARD"; return 0; fi
  return 1
}

# A long step (the SSH wait, the two copies, the VM half) runs as a child the script waits for. bash runs a trap only
# once a foreground command has ended, but `wait` gives way to a signal at once: so Ctrl-C, SIGTERM or SIGHUP reach
# on_exit straight away, which stops the step (SIGTERM, then a wait for it) before it deletes the VM. The create stays
# in the foreground on purpose: a signal sent to the script alone during it is handled once the create has returned, so
# the delete then finds the VM. (gcloud killed half-way through a create could leave a VM that appears only after the
# delete has looked; --max-run-duration would still delete it 45 minutes later.)
CHILD=""     # the long step's PID while it runs (the wrapper execs gcloud in it, so this is gcloud itself)
TEE_PID=""   # while the VM half runs: the tee that copies its output to vm-run.log
PIPE=""      # and the named pipe between the two
long_step() {   # long_step gcloud <args...> | long_step sleep <seconds>: returns the step's exit status
  if [ "$DRY_RUN" = 1 ]; then "$@"; return; fi
  IN_LONG_STEP=1 "$@" </dev/null &
  CHILD=$!
  local rc=0
  wait "$CHILD" || rc=$?
  CHILD=""
  return "$rc"
}

run_vm_half() {   # the VM half over IAP SSH, as a long step: its output shows here and goes to vm-run.log
  local rc=0
  PIPE="$OUT_DIR/.vm-run.pipe"
  rm -f "$PIPE"
  mkfifo -m 600 "$PIPE"
  tee "$OUT_DIR/vm-run.log" <"$PIPE" &
  TEE_PID=$!
  IN_LONG_STEP=1 gcloud compute ssh "$VM_NAME" "--zone=$ZONE" "--project=$PROJECT" --tunnel-through-iap \
    "--command=$REMOTE_CMD" </dev/null >"$PIPE" 2>&1 &
  CHILD=$!
  wait "$CHILD" || rc=$?
  CHILD=""
  wait "$TEE_PID" || true   # tee ends once all the output is copied, so the log is whole before the next step
  TEE_PID=""
  rm -f "$PIPE"
  PIPE=""
  return "$rc"
}

reap() {   # reap <pid> <looks>: up to <looks> looks 0.5 s apart for it to end, then SIGKILL; collects its status
  local n=0
  while kill -0 "$1" 2>/dev/null && [ "$n" -lt "$2" ]; do sleep 0.5; n=$((n + 1)); done
  if kill -0 "$1" 2>/dev/null; then kill -KILL "$1" 2>/dev/null; fi
  wait "$1" 2>/dev/null
}

stop_long_step() {   # on_exit: a long step still running gets SIGTERM and is waited for (SIGKILL after 10 s; gcloud
                     # ends its own ssh on SIGTERM); the VM half's tee then ends by itself once nothing writes to it
  if [ -n "$CHILD" ]; then
    say "   Ending the step that was still running (process $CHILD) before the delete."
    kill -TERM "$CHILD" 2>/dev/null
    reap "$CHILD" 20
    CHILD=""
  fi
  if [ -n "$TEE_PID" ]; then
    reap "$TEE_PID" 4
    TEE_PID=""
  fi
  if [ -n "$PIPE" ]; then
    rm -f "$PIPE"
    PIPE=""
  fi
}

wait_for_ssh() {   # the first SSH over IAP; a new VM takes a minute or so to boot
  local try=1
  while :; do
    if long_step gcloud compute ssh "$VM_NAME" "--zone=$ZONE" "--project=$PROJECT" --tunnel-through-iap \
         "--command=mkdir -p $REMOTE_DIR && echo ready"; then
      return 0
    fi
    [ "$try" -lt "$SSH_TRIES" ] || return 1
    try=$((try + 1))
    say "   Not reachable yet (it is still booting); trying again in 10 s ($try/$SSH_TRIES)."
    long_step sleep 10
  done
}

delete_vm() {   # deletes the check-b VM and checks that it is gone; returns 1 when it may still exist (VM_LEFT says why)
  local state
  vm_delete "$VM_NAME" "$ZONE" || true
  if [ "$DRY_RUN" = 1 ]; then
    vm_state >/dev/null
    VM_STARTED=0
    return 0
  fi
  state=$(vm_state)
  if [ "$state" != gone ]; then
    if [ "$state" = there ]; then
      say "   It is still listed; deleting it again in 15 s."
    else
      say "   The delete ran, but the script could not check that the VM is gone (listing the VMs failed); trying again in 15 s."
    fi
    sleep 15
    vm_delete "$VM_NAME" "$ZONE" || true
    state=$(vm_state)
  fi
  VM_STARTED=0
  VM_LEFT="$state"
  if [ "$state" = gone ]; then
    say "   Gone: a list shows no $VM_NAME, so nothing from this check is left running."
    return 0
  fi
  warn_vm_left "$state"
  return 1
}

on_exit() {   # the trap on exit: whatever ended the run, a VM it made is deleted first
  local rc=$?
  set +e
  trap '' INT TERM HUP   # the delete itself is not cut short
  if [ "${VM_STARTED:-0}" = 1 ]; then
    say ""
    say "Stopping (exit status $rc). Deleting $VM_NAME first:"
  fi
  stop_long_step         # a step still running (the signal came during it) ends before the delete starts
  if [ "${VM_STARTED:-0}" = 1 ]; then
    delete_vm || rc=4
  fi
  exit "$rc"
}

write_run_info() {
  {
    printf 'check B (PLAN D1), started %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    printf 'project: %s\nzone: %s\nvm: %s (%s)\n' "$PROJECT" "$ZONE" "$VM_NAME" "$MACHINE_TYPE"
    printf 'date: %s\nmode: %s\n' "$DATE" "$MODE"
    printf 'google flights: %s\nskyscanner: %s\n' "$GF_URL" "$SKY_URL"
  } > "$OUT_DIR/run-info.txt"
}

cleanup_mode() {
  say "Check B cleanup: deletes every check-b VM (label role=check-b) in $PROJECT's London zones$(dry_note)"
  say "Cost: none (it only deletes)."
  say ""
  check_gcloud
  local found left line name zone saved_ifs="$IFS" tried="" skipped="" still=""
  found=$(list_check_b_vms) || die "could not list the VMs in $PROJECT (the error is above)."
  if [ "$DRY_RUN" = 1 ]; then
    say "[dry-run] then, for each check-b VM listed: gcloud compute instances delete <name> --zone=<its zone> --project=$PROJECT --delete-disks=all --quiet"
    say ""
    say "Dry run: nothing was run and nothing was deleted."
    exit 0
  fi
  if [ -z "$found" ]; then
    say "No check-b VM is left in $PROJECT."
    exit 0
  fi
  set -f
  IFS='
'
  for line in $found; do
    IFS="$saved_ifs"
    name=$(printf '%s' "$line" | cut -f1)
    zone=$(printf '%s' "$line" | cut -f2)
    case "$name" in
      "$NAME_PREFIX"*) ;;
      *) say "   skipping $name: not a check-b VM"; continue ;;
    esac
    case "$zone" in
      europe-west2-a|europe-west2-b|europe-west2-c) ;;
      *) say "   skipping $name: not in a London zone ($zone); check-b.sh never makes VMs there"
         skipped="$skipped$name $zone
"
         continue ;;
    esac
    say "   deleting $name ($zone)"
    vm_delete "$name" "$zone" || true
    tried="$tried$name $zone
"
  done
  IFS="$saved_ifs"
  set +f
  if left=$(list_check_b_vms); then
    left=$(printf '%s\n' "$left" | cut -f1)
    still=$(printf '%s' "$tried" | while read -r name zone; do
      if [ -n "$name" ] && printf '%s\n' "$left" | grep -Fqx "$name"; then printf '%s %s\n' "$name" "$zone"; fi
    done)
    if [ -n "$still" ]; then
      printf '\n!!! These check-b VMs may still exist (still listed after the delete); they cost money until gone:\n' >&2
      print_delete_commands "$still
"
      printf '!!! Run %s --project %s --cleanup again, or the commands above.\n' "$0" "$PROJECT" >&2
    fi
  elif [ -n "$tried" ]; then
    still="$tried"
    {
      printf '\n!!! The deletes ran, but listing the VMs again failed, so the script could not check that they are gone.\n'
      printf '!!! They cost money until they are gone. Look in the console (Compute Engine), or delete each one with:\n'
    } >&2
    print_delete_commands "$tried"
  fi
  if [ -n "$skipped" ]; then
    printf '\n!!! Left alone, outside London but labelled role=check-b (they cost money while they run). To delete:\n' >&2
    print_delete_commands "$skipped"
  fi
  if [ -n "$still" ] || [ -n "$skipped" ]; then exit 4; fi
  say "Done: no check-b VM is left in $PROJECT."
  exit 0
}

# --- main ------------------------------------------------------------------------------------------------------------
if [ "$CLEANUP" = 1 ]; then
  cleanup_mode
fi

search_urls
# A UTC stamp plus a random suffix, so two runs never share a name (and one never adopts or deletes the other's VM).
STAMP="$(date -u +%Y%m%d-%H%M%S)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
VM_NAME="$NAME_PREFIX$STAMP"
OUT_DIR="$RESULTS_ROOT/$STAMP"
VM_STARTED=0
MODEL_USED=""
RUN_RC=0
if [ "$PROVISIONING" = SPOT ]; then MODEL_TEXT="spot (standard if no spot VM is free)"; else MODEL_TEXT="standard"; fi

say "Check B (PLAN D1): do Google Flights and Skyscanner show fares to a cloud machine in London?$(dry_note)"
say ""
print_cost
say ""
say "Project: $PROJECT ($REGION, zone $ZONE)"
say "VM:      $VM_NAME, $MACHINE_TYPE $MODEL_TEXT, Debian 12, no external IP; deleted at the end"
say "Search:  London (LON) to Barcelona (BCN), one way, $DATE; Chrome $MODE, a fresh profile, no accounts"
say "  Google Flights: $GF_URL"
say "  Skyscanner:     $SKY_URL"
say "Results: $OUT_DIR"
say ""

check_gcloud
check_ssh_key
say "1. The machine project's network (read only):"
check_network
if [ "$DRY_RUN" = 0 ]; then say "   aster-subnet, Cloud NAT and the IAP SSH rule are there."; fi
say "2. Check-b VMs left by an earlier run (read only):"
note_leftovers

if [ "$DRY_RUN" = 0 ]; then
  mkdir -p "$OUT_DIR"
  write_run_info
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
else
  say "[dry-run] (local) mkdir -p $OUT_DIR, with run-info.txt in it"
fi

say "3. The throwaway VM:"
create_vm || die "could not make the VM (the error is above)."
if [ "$DRY_RUN" = 1 ] && [ "$PROVISIONING" = SPOT ]; then
  say "   (if no spot VM can be made: the same command with --provisioning-model=STANDARD)"
fi
if [ "$DRY_RUN" = 0 ]; then printf 'provisioning: %s\n' "$MODEL_USED" >> "$OUT_DIR/run-info.txt"; fi

say "4. SSH over IAP, once it has booted:"
wait_for_ssh || die "could not reach $VM_NAME over IAP SSH after $SSH_TRIES tries. Your account needs IAP and OS Login (admin) in $PROJECT; a project owner has both."

say "5. The VM half: Chrome and the two searches (a few minutes):"
long_step gcloud compute scp --tunnel-through-iap "$SETUP_DIR/check-b-vm.sh" "$SETUP_DIR/check_b_probe.py" \
  "$VM_NAME:$REMOTE_DIR/" "--zone=$ZONE" "--project=$PROJECT" \
  || die "could not copy the VM half to $VM_NAME (the error is above)."
REMOTE_CMD="timeout $VM_RUN_TIMEOUT bash $REMOTE_DIR/check-b-vm.sh --date $DATE --mode $MODE --out $REMOTE_DIR/results"
if [ "$DRY_RUN" = 1 ]; then
  gcloud compute ssh "$VM_NAME" "--zone=$ZONE" "--project=$PROJECT" --tunnel-through-iap "--command=$REMOTE_CMD"
  say "   On the VM, check-b-vm.sh runs these (its own dry run, made here; on the VM the files are in $REMOTE_DIR):"
  bash "$SETUP_DIR/check-b-vm.sh" --dry-run --date "$DATE" --mode "$MODE" --out "$REMOTE_DIR/results" \
    | sed 's/^/   /'
else
  run_vm_half || RUN_RC=$?
fi

say "6. The results, back to this Mac (over IAP):"
long_step gcloud compute scp --tunnel-through-iap --recurse "$VM_NAME:$REMOTE_DIR/results" "$OUT_DIR/" "--zone=$ZONE" \
  "--project=$PROJECT" || say "   The copy failed (the error is above)."

say "7. Delete the VM:"
DELETE_OK=1
VM_LEFT=""
delete_vm || DELETE_OK=0

say ""
if [ "$DRY_RUN" = 1 ]; then
  say "Dry run: nothing was run and nothing was created."
  say "Leftovers from a broken run: $0 --project $PROJECT --cleanup"
  exit 0
fi
if [ "$RUN_RC" = 124 ]; then
  say "Note: the VM side ended with status 124: it ran out of time ($VM_RUN_TIMEOUT s). See $OUT_DIR/vm-run.log."
elif [ "$RUN_RC" != 0 ]; then
  say "Note: the VM side ended with status $RUN_RC (see $OUT_DIR/vm-run.log)."
fi
RESULT_RC=1
if [ -f "$OUT_DIR/results/summary.txt" ]; then
  say "What the sites showed:"
  sed 's/^/  /' "$OUT_DIR/results/summary.txt"
  say ""
  say "Screenshots, page text and details: $OUT_DIR/results"
  RESULT_RC=0
elif [ -d "$OUT_DIR/results" ] && [ -n "$(ls -A "$OUT_DIR/results")" ]; then
  say "Only part of the results came back (no summary.txt). These are in $OUT_DIR/results:"
  ls -1 "$OUT_DIR/results" | sed 's/^/  /'
  say "Where the VM half stopped is in $OUT_DIR/vm-run.log."
else
  say "No results came back (see $OUT_DIR/vm-run.log)."
fi
say ""
# The last word is about the VM: "nothing left running" only after a list showed it gone.
if [ "$DELETE_OK" = 1 ]; then
  say "The VM is deleted, and a list shows it is gone: nothing from this check is left running."
  exit "$RESULT_RC"
fi
warn_vm_left "$VM_LEFT"
exit 4
