#!/bin/bash
# gcp-copy-files.sh: copies the bridge and this setup folder to Aster's machine over IAP (cloud-bridge design §6.2,
# §6.8). The founder runs it on his Mac after gcp-create-machine.sh, and again after any bridge change
# (macOS /bin/bash 3.2 is enough):
#   ./gcp-copy-files.sh --project <id>             (or: ./gcp-copy-files.sh <id>)
#   ./gcp-copy-files.sh --project <id> --dry-run   prints every gcloud command it would run; runs none
#   ./gcp-copy-files.sh --project <id> --setup-only   copies machine/setup alone, before the bridge exists:
#                                                  machine-setup.sh's first run needs no bridge, --continue does
# It replaces /tmp/aster-setup on the VM with a clean copy of machine/bridge and machine/setup: caches, tests, state
# files, tokens and env files stay behind. Then, on the VM:
#   sudo /tmp/aster-setup/setup/machine-setup.sh                 (the first time)
#   sudo /tmp/aster-setup/setup/machine-setup.sh --bridge-only   (a bridge update)
# Safety: it refuses the Aster project (your-aster-project), creates nothing in Google Cloud and never reads or
# prints a key or token. gcloud's questions are off (CLOUDSDK_CORE_DISABLE_PROMPTS=1), so nothing waits for an answer.
# gcloud's SSH key: with its questions off, the first IAP SSH would make ~/.ssh/google_compute_engine without a
# passphrase when it is missing. That is the operator's call, so a run without the key stops before it copies anything,
# unless --allow-new-ssh-key is passed. Half of the key (only the private file or only the .pub) always stops it: gcloud
# would refuse every SSH (or, told to overwrite, delete the half that is there).
set -euo pipefail

ASTER_PROJECT="your-aster-project"
ZONE="europe-west2-b"
VM="aster-machine"
REMOTE_DIR="/tmp/aster-setup"
SSH_KEY="$HOME/.ssh/google_compute_engine"   # gcloud's own key for compute ssh and scp (and its .pub)

usage() {
  cat <<'EOF'
gcp-copy-files.sh: copies machine/bridge and machine/setup to Aster's machine over IAP.

  ./gcp-copy-files.sh --project <id>            (or: ./gcp-copy-files.sh <id>)
  ./gcp-copy-files.sh --project <id> --dry-run  print every gcloud command it would run; run none
  --setup-only                                 copy machine/setup alone (the bridge is not needed until --continue)
  --allow-new-ssh-key                          let gcloud make ~/.ssh/google_compute_engine (no passphrase) if it is
                                               missing; without this flag a run without that key copies nothing

Then on the VM: sudo /tmp/aster-setup/setup/machine-setup.sh (first time) or ... --bridge-only (bridge update).
It refuses the Aster project (your-aster-project) and never reads or prints a key.
EOF
}

DRY_RUN=0
SETUP_ONLY=0
ALLOW_NEW_KEY=0
PROJECT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --setup-only) SETUP_ONLY=1 ;;
    --allow-new-ssh-key) ALLOW_NEW_KEY=1 ;;
    --project) [ $# -ge 2 ] || { usage >&2; exit 2; }; PROJECT="$2"; shift ;;
    --project=*) PROJECT="${1#--project=}" ;;
    -h|--help) usage; exit 0 ;;
    -*) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    *) [ -z "$PROJECT" ] || { usage >&2; exit 2; }; PROJECT="$1" ;;
  esac
  shift
done

exec 3>&1
# gcloud never asks anything (a hidden question would hang the copy); the SSH key check below covers the one question
# that matters, the new key's passphrase.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

say() { printf '%s\n' "$*"; }
die() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }

refuse_aster() {
  printf 'Refusing: %s is the Aster project. Aster'"'"'s machine lives in its own project.\n' "$ASTER_PROJECT" >&2
  exit 3
}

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

gcloud() {   # refuses the Aster project; prints instead of running in a dry run
  case " $* " in *"$ASTER_PROJECT"*) refuse_aster ;; esac
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] gcloud %s\n' "$(quote_args "$@")" >&3
    return 0
  fi
  command gcloud "$@"
}

[ -n "$PROJECT" ] || { printf 'Which project? Pass --project <id> (gcp-create-machine.sh prints it).\n\n' >&2; usage >&2; exit 2; }
[ "$PROJECT" != "$ASTER_PROJECT" ] || refuse_aster
printf '%s' "$PROJECT" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' || die "\"$PROJECT\" is not a valid project id."

SETUP_DIR=$(cd "$(dirname "$0")" && pwd)
MACHINE_DIR=$(dirname "$SETUP_DIR")
BRIDGE_DIR="$MACHINE_DIR/bridge"

say "Copy the setup kit to $VM in $PROJECT$([ "$DRY_RUN" = 1 ] && printf ' (dry run)')"
say "Cost: none (it copies files; nothing new is made in Google Cloud)."
say ""

if [ ! -f "$SETUP_DIR/machine-setup.sh" ]; then
  die "this folder has no machine-setup.sh: run the copy of gcp-copy-files.sh that sits in machine/setup."
fi
PARTS="bridge setup"
if [ "$SETUP_ONLY" = 1 ]; then
  PARTS="setup"
  say "Only machine/setup goes over (--setup-only): enough for machine-setup.sh's first run, not for --continue."
elif [ ! -f "$BRIDGE_DIR/requirements.txt" ] || [ ! -d "$BRIDGE_DIR/aster_bridge" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    say "Note: $BRIDGE_DIR has no bridge yet (aster_bridge/ and requirements.txt); a real run stops until it does."
  else
    die "$BRIDGE_DIR has no bridge yet (aster_bridge/ and requirements.txt). Nothing was copied. To prepare the VM before the bridge exists, copy the setup folder alone with --setup-only (machine-setup.sh's first run needs no bridge; --continue does)."
  fi
fi

check_ssh_key() {   # before any gcloud call (check-b.sh has the same check)
  local present="" absent=""
  if [ -f "$SSH_KEY" ] && [ -f "$SSH_KEY.pub" ]; then
    say "SSH key: ~/.ssh/google_compute_engine (gcloud's own, already on this Mac)"
    return 0
  fi
  if [ -f "$SSH_KEY" ]; then present=google_compute_engine; absent=google_compute_engine.pub
  elif [ -f "$SSH_KEY.pub" ]; then present=google_compute_engine.pub; absent=google_compute_engine
  fi
  if [ -n "$present" ]; then   # half a key: gcloud refuses every SSH with it, and an overwrite would delete the half
    if [ "$DRY_RUN" = 1 ]; then
      say "SSH key: only half of it is here (~/.ssh/$present without ~/.ssh/$absent), so a real run stops before it"
      say "  copies anything, even with --allow-new-ssh-key."
      return 0
    fi
    local rebuild=""
    if [ "$absent" = google_compute_engine.pub ]; then
      rebuild=" (ssh-keygen -y -f ~/.ssh/google_compute_engine > ~/.ssh/google_compute_engine.pub rebuilds it from the private key)"
    fi
    die "only half of gcloud's SSH key is here: ~/.ssh/$present without ~/.ssh/$absent. gcloud calls that broken: with its questions off it refuses every SSH (and, told to overwrite, it deletes the half that is there). Nothing was copied. To go on, restore the missing half$rebuild, or remove the other one and run again with --allow-new-ssh-key, so that gcloud makes a new pair (without a passphrase)."
  fi
  if [ "$DRY_RUN" = 1 ]; then
    say "SSH key: ~/.ssh/google_compute_engine is missing here, so a real run stops before it copies anything (gcloud"
    say "  would make one without a passphrase at the first SSH), unless it is passed --allow-new-ssh-key."
    return 0
  fi
  if [ "$ALLOW_NEW_KEY" = 1 ]; then
    say "SSH key: ~/.ssh/google_compute_engine is missing; gcloud makes it at the first SSH, without a passphrase"
    say "  (--allow-new-ssh-key). It stays on this Mac for later gcloud SSH."
    return 0
  fi
  die "gcloud's SSH key ~/.ssh/google_compute_engine is missing. The first SSH over IAP would make a new one, without a passphrase, because this script turns gcloud's questions off. Nothing was copied. To let gcloud make that key, run the same command again with --allow-new-ssh-key."
}
check_ssh_key

# The kit is staged in a temp folder first, so only what the VM needs goes over.
EXCLUDES="__pycache__ *.pyc tests state.json *.token *.env .env* .DS_Store"
stage_kit() {
  STAGE=$(mktemp -d "${TMPDIR:-/tmp}/aster-setup.XXXXXX")
  trap 'rm -rf "$STAGE"' EXIT
  local args="" pattern
  set -f   # the patterns are for tar, not for this shell
  for pattern in $EXCLUDES; do args="$args --exclude=$pattern"; done
  # shellcheck disable=SC2086
  (cd "$MACHINE_DIR" && COPYFILE_DISABLE=1 tar $args -cf - $PARTS) | (cd "$STAGE" && tar -xf -)
  set +f
  chmod 0755 "$STAGE"/setup/*.sh
}

if [ "$DRY_RUN" = 1 ]; then
  say "[dry-run] (local) stage these folders of machine/ in a temp folder: $PARTS (leaving out: $EXCLUDES)"
  STAGE="STAGED"
else
  stage_kit
fi

say "1. The VM is there:"
if [ "$DRY_RUN" = 1 ]; then
  gcloud compute instances describe "$VM" "--zone=$ZONE" "--project=$PROJECT" '--format=value(name)'
else
  gcloud compute instances describe "$VM" "--zone=$ZONE" "--project=$PROJECT" '--format=value(name)' >/dev/null \
    || die "no VM named $VM in $PROJECT (zone $ZONE). Run ./gcp-create-machine.sh --project $PROJECT first."
  say "   $VM in $ZONE"
fi
say "2. A fresh $REMOTE_DIR on the VM (over IAP):"
gcloud compute ssh "$VM" "--zone=$ZONE" "--project=$PROJECT" --tunnel-through-iap \
  "--command=rm -rf $REMOTE_DIR && mkdir -p $REMOTE_DIR"
say "3. The copy (over IAP):"
if [ "$SETUP_ONLY" = 1 ]; then
  gcloud compute scp --tunnel-through-iap --recurse "$STAGE/setup" "$VM:$REMOTE_DIR/" "--zone=$ZONE" "--project=$PROJECT"
else
  gcloud compute scp --tunnel-through-iap --recurse "$STAGE/bridge" "$STAGE/setup" "$VM:$REMOTE_DIR/" \
    "--zone=$ZONE" "--project=$PROJECT"
fi

say ""
if [ "$DRY_RUN" = 1 ]; then
  say "Dry run: nothing was run and nothing was copied."
else
  say "Copied."
fi
say "Next, on the VM (gcloud compute ssh $VM --zone=$ZONE --tunnel-through-iap --project=$PROJECT):"
say "  sudo $REMOTE_DIR/setup/machine-setup.sh                 (the first time)"
say "  sudo $REMOTE_DIR/setup/machine-setup.sh --bridge-only   (after a bridge change)"
if [ "$SETUP_ONLY" = 1 ]; then
  say "The bridge is not on the VM yet: copy again without --setup-only once it exists, before machine-setup.sh --continue."
fi
