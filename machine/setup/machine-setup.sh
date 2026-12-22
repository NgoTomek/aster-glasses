#!/bin/bash
# machine-setup.sh: sets up Aster's machine, the VM (cloud-bridge design §6.3). Run it on the VM with sudo, from the
# copy gcp-copy-files.sh put in /tmp/aster-setup/setup:
#   sudo ./machine-setup.sh                  packages, Chrome, users, OpenClaw; stops at the founder's onboarding
#   sudo ./machine-setup.sh --continue       after onboarding: checks, the freedom settings, standing orders, the
#                                            bridge and the nightly update, then connect-bridge.sh (token, pairing)
#   sudo ./machine-setup.sh --bridge-only    after ./gcp-copy-files.sh: brings the standing orders in OpenClaw's
#                                            AGENTS.md up to date (if they are there), installs the new bridge and
#                                            restarts it
#   ./machine-setup.sh --preflight-only      checks only (Debian, its own project, no external IP, the gateway on
#                                            loopback, outbound internet); changes nothing, needs no sudo
#   ./machine-setup.sh --dry-run [mode]      prints every command the mode would run; runs none, changes nothing
#   --no-sudo-for-agent                      OpenClaw's user (claw) gets no passwordless sudo (default: it does,
#                                            the owner's choice)
# It logs to /var/log/aster-setup.log. It refuses a VM inside the Aster project (your-aster-project). It never
# reads, prints or stores a model key: the founder types his into OpenClaw's onboarding himself. Re-running any mode
# is safe: each step checks first.
# Tests only: ASTER_SETUP_TEST_ROOT points the preflight at a fake os-release, metadata, ss output and outbound result.
# It is accepted only with --preflight-only or --dry-run.
set -euo pipefail

ASTER_PROJECT="your-aster-project"
CLAW="claw"
BRIDGE_USER="aster-bridge"
GATEWAY_PORT=18789
LOG="/var/log/aster-setup.log"
SETUP_DIR=$(cd "$(dirname "$0")" && pwd)
KIT_DIR=$(dirname "$SETUP_DIR")
BRIDGE_SRC="$KIT_DIR/bridge"
TEST_ROOT="${ASTER_SETUP_TEST_ROOT:-}"
# In claw's shells: the installer's usual places on PATH, and the user systemd bus that `openclaw gateway` needs.
CLAW_PREP='export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.openclaw/bin:$PATH"; export XDG_RUNTIME_DIR="/run/user/$(id -u)"; exec "$0" "$@"'
# apt on a fresh VM: its own first-boot apt jobs hold apt's locks for a while. apt waits for the dpkg lock itself (up
# to APT_LOCK_WAIT seconds); for the lists and archives locks, which it does not wait for, apt_get tries again.
APT_LOCK_WAIT=300
APT_TRIES=20             # at most 20 tries, 15 s apart (under 5 minutes of waiting between them)
APT_RETRY_SEC=15

usage() {
  cat <<'EOF'
machine-setup.sh: sets up Aster's machine (run on the VM).

  sudo ./machine-setup.sh                 packages, Chrome, users, OpenClaw; stops at your onboarding step
  sudo ./machine-setup.sh --continue      after onboarding: checks, settings, the bridge, then pairing
  sudo ./machine-setup.sh --bridge-only   after ./gcp-copy-files.sh: update the standing orders, install the
                                          new bridge and restart it
  ./machine-setup.sh --preflight-only     checks only; changes nothing
  ./machine-setup.sh --dry-run [mode]     print every command it would run; run none, change nothing
  --no-sudo-for-agent                     claw gets no passwordless sudo

It never reads, prints or stores a model key.
EOF
}

MODE=first
DRY_RUN=0
SUDO_FOR_AGENT=1
set_mode() {
  [ "$MODE" = first ] || { printf 'Pick one of --continue, --bridge-only, --preflight-only.\n' >&2; exit 2; }
  MODE="$1"
}
while [ $# -gt 0 ]; do
  case "$1" in
    --continue) set_mode continue ;;
    --bridge-only) set_mode bridge-only ;;
    --preflight-only) set_mode preflight-only ;;
    --no-sudo-for-agent) SUDO_FOR_AGENT=0 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }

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

run() {   # runs a command, or prints it in a dry run
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] %s\n' "$(quote_args "$@")"
    return 0
  fi
  "$@"
}

as_claw() {   # runs a command as claw in a login shell (OpenClaw is on claw's PATH there)
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] (as claw) %s\n' "$(quote_args "$@")"
    return 0
  fi
  sudo -u "$CLAW" -H bash -lc "$CLAW_PREP" "$@"
}

write_file() {   # write_file <path> <mode> <owner:group>, the content on stdin
  local dest="$1" mode="$2" owner="$3" tmp
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] write %s (%s %s):\n' "$dest" "$mode" "$owner"
    sed 's/^/[dry-run]   | /'
    return 0
  fi
  tmp="$dest.aster-new.$$"
  cat > "$tmp"
  chmod "$mode" "$tmp"
  chown "$owner" "$tmp"
  mv -f "$tmp" "$dest"
}

write_sudoers() {   # write_sudoers <path>, the rule on stdin; checked with visudo before it is put in place
  local dest="$1" tmp
  if [ "$DRY_RUN" = 1 ]; then
    write_file "$dest" 0440 root:root
    return 0
  fi
  tmp="$dest.aster-new.$$"   # sudo skips files whose names hold a dot, so a half-written rule is never read
  cat > "$tmp"
  visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "visudo rejected the rule for $dest"; }
  chmod 0440 "$tmp"
  chown root:root "$tmp"
  mv -f "$tmp" "$dest"
}

# apt-get that never asks: no debconf or apt-listchanges question (noninteractive; listchanges off), and a changed
# config file keeps the old one without a prompt (confdef, confold). A run that finds an apt lock held by another apt
# job (a fresh VM runs its own) is tried again, up to APT_TRIES times, APT_RETRY_SEC apart; an update is also tried
# again after any other error (the network can fail for a moment). Anything else stops at once, with apt's message.
apt_get() {
  local try=1 rc out
  set -- "$@" -o "DPkg::Lock::Timeout=$APT_LOCK_WAIT" -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold
  if [ "$DRY_RUN" = 1 ]; then
    run env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none apt-get "$@"
    return 0
  fi
  out=$(mktemp)
  while :; do
    rc=0
    env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none apt-get "$@" 2>&1 | tee "$out" || rc=$?
    if [ "$rc" = 0 ]; then
      rm -f "$out"
      return 0
    fi
    if [ "$try" -ge "$APT_TRIES" ] || { [ "$1" != update ] \
         && ! grep -Eq 'Could not get lock|Unable to lock|Unable to acquire the dpkg frontend lock' "$out"; }; then
      rm -f "$out"
      return "$rc"
    fi
    say "  apt-get $1 did not finish (another apt job may hold apt's lock: a fresh VM runs its own); trying again in $APT_RETRY_SEC s ($try/$APT_TRIES)"
    sleep "$APT_RETRY_SEC"
    try=$((try + 1))
  done
}

# --- probes (a test root swaps in fake answers for --preflight-only) --------------------------------------------------
os_field() {   # os_field ID|VERSION_ID
  local file=/etc/os-release
  [ -z "$TEST_ROOT" ] || file="$TEST_ROOT/os-release"
  [ -r "$file" ] || return 0
  sed -n "s/^$1=//p" "$file" | head -n 1 | tr -d '"'"'"
}

md_get() {   # md_get <path>: prints a metadata value. 0 found, 1 not there (404), 2 no metadata server
  local path="$1" body code
  if [ -n "$TEST_ROOT" ]; then
    if [ -d "$TEST_ROOT/metadata/${path%/}" ]; then   # a directory answers with its listing, as the real server does
      (cd "$TEST_ROOT/metadata/${path%/}" && for e in *; do [ -e "$e" ] || continue
        if [ -d "$e" ]; then printf '%s/\n' "$e"; else printf '%s\n' "$e"; fi; done)
      return 0
    fi
    [ -f "$TEST_ROOT/metadata/${path%/}" ] || return 1
    cat "$TEST_ROOT/metadata/${path%/}"
    return 0
  fi
  body=$(mktemp)
  code=$(curl -sS --max-time 5 -H 'Metadata-Flavor: Google' -o "$body" -w '%{http_code}' \
    "http://metadata.google.internal/computeMetadata/v1/$path" 2>/dev/null) || code=000
  case "$code" in
    200) cat "$body"; rm -f "$body"; return 0 ;;
    404) rm -f "$body"; return 1 ;;
  esac
  rm -f "$body"
  return 2
}

gateway_listeners() {   # the local addresses listening on the gateway port, one per line
  local out
  if [ -n "$TEST_ROOT" ]; then
    [ -f "$TEST_ROOT/ss.txt" ] || return 0
    out=$(cat "$TEST_ROOT/ss.txt")
  else
    out=$(ss -ltnH 2>/dev/null) || return 1
  fi
  printf '%s\n' "$out" | awk -v p=":$GATEWAY_PORT" \
    '$1 != "State" && length($4) > length(p) && substr($4, length($4) - length(p) + 1) == p { print $4 }'
}

outbound_ok() {
  if [ -n "$TEST_ROOT" ]; then
    [ -f "$TEST_ROOT/outbound-ok" ]
    return
  fi
  curl -fsS --max-time 15 -o /dev/null https://openclaw.ai
}

# --- preflight -------------------------------------------------------------------------------------------------------
PREFLIGHT_FAILED=0
pass() { say "  ok    $*"; }
fail() { say "  FAIL  $*"; PREFLIGHT_FAILED=1; }

check_gateway() {   # check_gateway optional|required: the gateway port is bound to loopback only
  local listeners addr host bad=""
  if ! listeners=$(gateway_listeners); then
    fail "could not list the listening ports (ss)"
    return
  fi
  if [ -z "$listeners" ]; then
    if [ "$1" = required ]; then
      fail "nothing listens on port $GATEWAY_PORT: the OpenClaw gateway is not running (finish onboarding first)"
    else
      pass "the OpenClaw gateway is not running yet (port $GATEWAY_PORT is free)"
    fi
    return
  fi
  set -f   # "*:18789" and "[::]:18789" are addresses here, not file patterns
  for addr in $listeners; do
    host="${addr%:*}"
    host="${host%%\%*}"
    case "$host" in
      127.*|"[::1]"|"[::ffff:127."*) ;;
      *) bad="$bad $addr" ;;
    esac
  done
  set +f
  if [ -n "$bad" ]; then
    fail "the gateway port $GATEWAY_PORT is open beyond loopback ($bad ). Set gateway.bind to loopback and restart it"
  else
    pass "the gateway port $GATEWAY_PORT is bound to loopback only"
  fi
}

preflight() {   # preflight optional|required (the gateway)
  local id version project rc configs
  step "Preflight"
  if [ "$DRY_RUN" = 1 ]; then
    say "  (a real run checks: Debian 12 or 13; its own project, not $ASTER_PROJECT; no external IP; port"
    say "   $GATEWAY_PORT on loopback only; outbound internet. It stops on any failure, before changing anything.)"
    return 0
  fi
  if [ -z "$TEST_ROOT" ] && ! command -v curl >/dev/null 2>&1; then
    fail "curl is missing (sudo apt install -y curl), so the metadata and internet checks below can't run"
  fi
  id=$(os_field ID)
  version=$(os_field VERSION_ID)
  if [ "$id" != debian ]; then
    fail "this is not Debian (ID=${id:-unknown}): the setup is for the Debian VM gcp-create-machine.sh makes"
  else
    case "$version" in
      12|13) pass "Debian $version" ;;
      *) fail "Debian ${version:-unknown}: the setup supports Debian 12 and 13" ;;
    esac
  fi
  rc=0
  project=$(md_get project/project-id) || rc=$?
  if [ "$rc" != 0 ]; then
    fail "no Google Cloud metadata server: this script runs only on Aster's machine"
  elif [ "$project" = "$ASTER_PROJECT" ]; then
    fail "this VM is inside the Aster project ($ASTER_PROJECT). Aster's machine must live in its own project: make it with gcp-create-machine.sh"
  else
    pass "its own project: $project"
  fi
  # The address itself, not the access-config listing: Google's metadata server lists access config 0 (type
  # ONE_TO_ONE_NAT) even on a VM made with no external IP, with an empty external-ip (seen on the real machine, 25 Oct).
  rc=0
  configs=$(md_get instance/network-interfaces/0/access-configs/0/external-ip) || rc=$?
  configs=$(printf '%s' "$configs" | tr -d '[:space:]')
  if [ "$rc" = 2 ]; then
    fail "could not read the network settings from the metadata server"
  elif [ "$rc" = 0 ] && [ -n "$configs" ]; then
    fail "this VM has an external IP ($configs). Aster's machine must have none (outbound goes through Cloud NAT)"
  else
    pass "no external IP"
  fi
  check_gateway "$1"
  if outbound_ok; then
    pass "outbound internet works (https://openclaw.ai)"
  else
    fail "no outbound internet (https://openclaw.ai): check the Cloud NAT"
  fi
  if [ "$PREFLIGHT_FAILED" = 1 ]; then
    die "the preflight failed (above). Nothing was changed."
  fi
  say "  Preflight passed."
}

# --- steps -----------------------------------------------------------------------------------------------------------
cost_note() {
  say "Cost: this script adds nothing to the Google Cloud bill (the VM, disk, snapshots and NAT are about"
  say "\$140-145 a month already). OpenClaw's model use goes on your own provider key (about \$0.30-1.50 per web job);"
  say "a monthly spending cap at your provider is a good idea (PLAN suggests \$400)."
}

timezone_step() {
  step "Time zone"
  run timedatectl set-timezone Europe/London
}

packages_step() {
  step "Packages, and automatic security updates (a reboot at 04:30 when one is needed)"
  apt_get update || die "the package lists did not update (apt's reason is above). Run the setup again once it is fixed."
  apt_get upgrade -y || die "the package upgrade failed (apt's reason is above). Run the setup again once it is fixed."
  apt_get install -y unattended-upgrades apt-listchanges ca-certificates curl gnupg jq git python3 python3-venv \
    fonts-liberation || die "the packages did not install (apt's reason is above). Run the setup again once it is fixed."
  write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 root:root <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  write_file /etc/apt/apt.conf.d/52aster-unattended-upgrades 0644 root:root <<'EOF'
// Aster's machine (machine-setup.sh): reboot at 04:30 when an update needs it, and keep Chrome updated too.
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:30";
Unattended-Upgrade::Origins-Pattern {
        "origin=Google LLC";
};
EOF
}

chrome_step() {
  local keydir="<a new root-only temp folder>"
  step "Google Chrome (stable, from Google's apt repository) and its managed policy"
  if [ "$DRY_RUN" = 1 ] || ! command -v google-chrome >/dev/null 2>&1; then
    run install -d -m 0755 /etc/apt/keyrings
    # Google's key goes through a new folder only root can enter: a fixed name in the shared temp folder could be a
    # symlink another user (claw) planted, and root would write through it.
    [ "$DRY_RUN" = 1 ] || keydir=$(mktemp -d)
    run curl -fsSL -o "$keydir/linux_signing_key.pub" https://dl.google.com/linux/linux_signing_key.pub
    run gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg "$keydir/linux_signing_key.pub"
    run chmod 0644 /etc/apt/keyrings/google-chrome.gpg
    run rm -rf "$keydir"
    write_file /etc/apt/sources.list.d/google-chrome.list 0644 root:root <<'EOF'
deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main
EOF
    apt_get update || die "the package lists did not update after adding Google's repository (apt's reason is above)."
    apt_get install -y google-chrome-stable || die "google-chrome-stable did not install (apt's reason is above)."
  else
    say "  Chrome is already installed"
  fi
  # No card filling; the browser can't reach the gateway or the metadata server (crit S22).
  run install -d -m 0755 /etc/opt/chrome/policies/managed
  run install -m 0644 "$SETUP_DIR/chrome-policy.json" /etc/opt/chrome/policies/managed/aster.json
}

users_step() {
  step "Users: claw (OpenClaw) and aster-bridge (the bridge)"
  if [ "$DRY_RUN" = 1 ] || ! id -u "$CLAW" >/dev/null 2>&1; then
    run useradd --create-home --shell /bin/bash "$CLAW"
  else
    say "  claw is there"
  fi
  if [ "$DRY_RUN" = 1 ] || ! id -u "$BRIDGE_USER" >/dev/null 2>&1; then
    run useradd --system --home-dir /var/lib/aster-bridge --no-create-home --shell /usr/sbin/nologin "$BRIDGE_USER"
  else
    say "  aster-bridge is there"
  fi
  if [ "$SUDO_FOR_AGENT" = 1 ]; then
    say "  claw gets passwordless sudo (the founder's freedom choice; --no-sudo-for-agent removes it)"
    write_sudoers /etc/sudoers.d/90-aster-claw <<'EOF'
# machine-setup.sh: OpenClaw's user may use sudo without a password (the owner's choice).
# Run machine-setup.sh --no-sudo-for-agent to remove this.
claw ALL=(ALL:ALL) NOPASSWD: ALL
EOF
  else
    say "  claw gets no passwordless sudo (--no-sudo-for-agent)"
    run rm -f /etc/sudoers.d/90-aster-claw
  fi
  # The nightly update runs as claw and needs exactly one command as aster-bridge, even without the rule above.
  write_sudoers /etc/sudoers.d/91-aster-selftest <<'EOF'
# machine-setup.sh: the nightly OpenClaw update (run as claw) may run the bridge's quick self-test, nothing else.
claw ALL=(aster-bridge) NOPASSWD: /usr/local/bin/aster-bridge selftest --quick
EOF
  run loginctl enable-linger "$CLAW"
}

openclaw_installed() {
  [ "$DRY_RUN" = 0 ] && sudo -u "$CLAW" -H bash -lc "$CLAW_PREP" bash -c 'command -v openclaw' >/dev/null 2>&1
}

openclaw_step() {
  step "OpenClaw (the official installer, as claw)"
  if openclaw_installed; then
    say "  OpenClaw is already installed"
    return 0
  fi
  say "  Its input is closed, so the installer's onboarding does not start here: you run it next."
  run sudo -u "$CLAW" -H bash -lc 'curl -fsSL https://openclaw.ai/install.sh | bash' </dev/null
}

onboarding_stop() {
  local uid="CLAW_UID"
  [ "$DRY_RUN" = 1 ] || uid=$(id -u "$CLAW")
  step "Your turn: OpenClaw onboarding (the script stops here)"
  if [ "$DRY_RUN" = 0 ] && [ -n "$(gateway_listeners 2>/dev/null || true)" ]; then
    say "  OpenClaw's gateway is already running, so onboarding looks done. Next:"
    say "    sudo $SETUP_DIR/machine-setup.sh --continue"
    return 0
  fi
  say "  1. Become claw and run the onboarding. Choose your model provider and paste your own key when it asks;"
  say "     keep the gateway on loopback with token auth (its default):"
  say "       sudo -iu claw"
  say "       export XDG_RUNTIME_DIR=/run/user/$uid"
  say "       openclaw onboard --install-daemon"
  say "       exit"
  say "     Tip: set a monthly spending cap on that key at your provider (PLAN suggests \$400)."
  say "  2. Then: sudo $SETUP_DIR/machine-setup.sh --continue"
}

gateway_step() {
  step "OpenClaw's gateway"
  if [ "$DRY_RUN" = 0 ]; then
    as_claw openclaw gateway status --deep --json >/dev/null 2>&1 \
      || die "OpenClaw's gateway is not running. Finish the onboarding (step 1 above), then run --continue again."
    as_claw openclaw health >/dev/null 2>&1 || die "openclaw health failed. Check: sudo -iu claw openclaw doctor"
    say "  running and healthy"
  else
    as_claw openclaw gateway status --deep --json
    as_claw openclaw health
  fi
}

FAILED_SETTINGS=""
claw_setting() {   # one OpenClaw setting; a failure is listed at the end instead of stopping the setup
  if ! as_claw "$@"; then
    FAILED_SETTINGS="$FAILED_SETTINGS
      sudo -iu claw $(quote_args "$@")"
  fi
}

freedom_step() {
  step "OpenClaw settings (the founder's freedom choice: commands run without asking inside the VM)"
  claw_setting openclaw config set tools.exec.host gateway
  claw_setting openclaw config set tools.exec.mode full
  claw_setting openclaw config set tools.exec.strictInlineEval false
  claw_setting openclaw exec-policy preset yolo
  claw_setting openclaw config set agents.defaults.userTimezone Europe/London
  claw_setting openclaw config set browser.executablePath /usr/bin/google-chrome
  claw_setting openclaw config set update.channel extended-stable
  claw_setting openclaw config set update.auto.enabled false
  claw_setting openclaw gateway restart
  if [ -n "$FAILED_SETTINGS" ]; then
    say "  These did not take (the setup carries on; run them by hand once the reason is fixed):$FAILED_SETTINGS"
  fi
  say "  Check once by hand: OpenClaw's general heartbeat should be off (it costs \$1-5 a day; its key is a VM check)."
}

# Puts the standing orders (on stdin) into <workspace>/AGENTS.md. They are one block, from their first line (the
# marker, "<!-- aster-standing-orders vN ...") to their end line ("<!-- end of aster-standing-orders -->"); v1 had no
# end line, and its block is the 21 lines every v1 kit appended, the last one "asks for that himself.". A file with no
# block gets the orders appended. An older version's block is replaced by them, and every byte of the file outside the
# block stays as it was. A block of this version or a newer one is left as it is. A first line without its end, or two
# blocks, are refused, and nothing changes.
# standing_orders_step runs it as claw (sudo -u claw), never as root: the workspace comes from claw's own OpenClaw
# setting and lies in claw's home, so with --no-sudo-for-agent a symlink there must not turn a write or a chown by root
# into claw's way to root. It refuses a workspace outside claw's home, a path with an empty, . or .. part, a symlink
# anywhere below the home, a file where a folder belongs, and an AGENTS.md that is not claw's own plain file. Missing
# folders are made 0700. Arguments: claw's home, the workspace, the orders' first line, and "refresh" (--bridge-only)
# to only bring a block that is there up to date: it then makes no folder and adds no block. It prints what it did, and
# exits 3 when it refuses the path and 4 when it refuses the file's block.
append_orders_as_claw() {
  local home="$1" workspace="$2" marker="$3" refresh="${4:-}" rest="" part path file
  local start_re='^<!-- aster-standing-orders v[0-9]+( |-->)' end_line='<!-- end of aster-standing-orders -->'
  local v1_last='asks for that himself.' v1_lines=21 n start line version current last end tmp
  set -f
  case "$home" in /?*) ;; *) printf 'refused: claw has no home folder (%s)\n' "$home"; exit 3 ;; esac
  if [ -L "$home" ] || [ ! -d "$home" ]; then printf 'refused: claw'"'"'s home %s is not a plain folder\n' "$home"; exit 3; fi
  case "$workspace" in
    "$home") ;;
    "$home"/*) rest="${workspace#"$home"/}" ;;
    *) printf 'refused: the workspace %s is outside claw'"'"'s home %s\n' "$workspace" "$home"; exit 3 ;;
  esac
  IFS=/
  for part in $rest; do
    case "$part" in
      ""|.|..) printf 'refused: the workspace %s has an empty, . or .. part\n' "$workspace"; exit 3 ;;
    esac
  done
  path="$home"
  for part in $rest; do
    path="$path/$part"
    if [ -L "$path" ]; then printf 'refused: %s is a symlink\n' "$path"; exit 3; fi
    if [ ! -e "$path" ]; then
      if [ -n "$refresh" ]; then printf 'no standing orders to bring up to date (%s is not there)\n' "$path"; exit 0; fi
      mkdir -m 0700 "$path" || { printf 'refused: could not make %s\n' "$path"; exit 3; }
    elif [ ! -d "$path" ]; then
      printf 'refused: %s is not a folder\n' "$path"; exit 3
    fi
  done
  unset IFS
  file="$path/AGENTS.md"
  if [ -L "$file" ]; then printf 'refused: %s is a symlink\n' "$file"; exit 3; fi
  n=0
  if [ -e "$file" ]; then
    if [ ! -f "$file" ] || [ ! -O "$file" ]; then printf 'refused: %s is not claw'"'"'s own plain file\n' "$file"; exit 3; fi
    n=$(grep -a -c -E -- "$start_re" "$file")
    case "$n" in ''|*[!0-9]*) printf 'could not read %s\n' "$file"; exit 1 ;; esac
  fi
  if [ "$n" = 0 ]; then
    if [ -n "$refresh" ]; then printf 'no standing orders to bring up to date in %s\n' "$file"; exit 0; fi
    if [ -s "$file" ]; then printf '\n' >> "$file" || exit 1; fi
    cat >> "$file" || { printf 'could not write %s\n' "$file"; exit 1; }
    printf 'appended to %s\n' "$file"
    exit 0
  fi
  if [ "$n" != 1 ]; then
    printf 'refused: %s has %s standing-orders blocks (first lines %s)\n' "$file" "$n" \
      "$(grep -a -n -E -- "$start_re" "$file" | cut -d: -f1 | paste -s -d, -)"
    exit 4
  fi
  start=$(grep -a -n -E -- "$start_re" "$file" | cut -d: -f1)
  line=$(sed -n "${start}p" "$file")
  version=${line#"<!-- aster-standing-orders v"}
  version=${version%%[!0-9]*}
  current=${marker#"<!-- aster-standing-orders v"}
  current=${current%%[!0-9]*}
  case "$current" in ''|*[!0-9]*) printf 'could not read the version of the standing orders (%s)\n' "$marker"; exit 1 ;; esac
  if [ "$version" -gt "$current" ]; then
    printf 'kept: %s has newer standing orders (v%s) than this kit (v%s)\n' "$file" "$version" "$current"
    exit 0
  fi
  if [ "$version" -ge 2 ]; then
    end=$(tail -n +"$((start + 1))" "$file" | grep -a -n -x -F -- "$end_line" | head -n 1 | cut -d: -f1)
    if [ -z "$end" ]; then
      printf 'refused: %s has the first line of a v%s standing-orders block (line %s) but no end line (%s) after it\n' \
        "$file" "$version" "$start" "$end_line"
      exit 4
    fi
    end=$((start + end))
  else
    end=$((start + v1_lines - 1))
    last=$(sed -n "${end}p" "$file")
    if [ "$last" != "$v1_last" ]; then
      printf 'refused: %s has the first line of a v%s standing-orders block (line %s), but line %s is not its last line (%s): it was changed\n' \
        "$file" "$version" "$start" "$end" "$v1_last"
      exit 4
    fi
  fi
  if [ "$version" -eq "$current" ]; then printf 'already in %s (v%s)\n' "$file" "$current"; exit 0; fi
  # The new file is made next to AGENTS.md as a copy (so it keeps its mode), filled, then renamed over it.
  tmp=$(mktemp "$path/.AGENTS.md.aster-new.XXXXXX") || { printf 'could not write next to %s\n' "$file"; exit 1; }
  if cp -p "$file" "$tmp" \
     && { { [ "$start" = 1 ] || head -n "$((start - 1))" "$file"; } && cat && tail -n +"$((end + 1))" "$file"; } > "$tmp" \
     && mv -f "$tmp" "$file"; then
    printf 'replaced the v%s standing orders in %s with v%s (lines %s-%s; the rest is as it was)\n' \
      "$version" "$file" "$current" "$start" "$end"
  else
    rm -f "$tmp"
    printf 'could not write %s (it is as it was)\n' "$file"
    exit 1
  fi
}

# Root reads claw's workspace setting; claw checks the path and puts the orders in (append_orders_as_claw, above).
# standing_orders_step [refresh]: --continue adds the orders or replaces an older version; --bridge-only (refresh) only
# brings orders that are there up to date.
standing_orders_step() {
  local orders="$SETUP_DIR/aster-standing-orders.md" refresh="${1:-}" marker workspace home out rc=0
  step "Standing orders in OpenClaw's workspace AGENTS.md (an older version is replaced; by claw itself)"
  marker=$(head -n 1 "$orders")
  if [ "$DRY_RUN" = 1 ]; then
    as_claw openclaw config get agents.defaults.workspace
    if [ -n "$refresh" ]; then
      say "[dry-run] (as claw) replace an older version of $orders in <workspace>/AGENTS.md, if one is there; add none."
    else
      say "[dry-run] (as claw) append $orders to <workspace>/AGENTS.md if it has none, or replace an older version."
    fi
    say "  The orders are one block, from their first line to their end line; the rest of the file stays as it is."
    say "  Claw does it itself, only in plain folders of its own home (a symlink, . or .. there stops the setup)."
    return 0
  fi
  home=$(getent passwd "$CLAW" | cut -d: -f6)
  workspace=$(as_claw openclaw config get agents.defaults.workspace 2>/dev/null | tail -n 1 | tr -d '"') || workspace=""
  case "$workspace" in
    \~) workspace="$home" ;;
    \~/*) workspace="$home/${workspace#\~/}" ;;
    /*) ;;
    *) workspace="$home/.openclaw/workspace" ;;
  esac
  out=$(cd / && sudo -u "$CLAW" -H bash -c "$(declare -f append_orders_as_claw)
append_orders_as_claw \"\$@\"" append-orders "$home" "$workspace" "$marker" "$refresh" < "$orders" 2>&1) || rc=$?
  case "$rc" in
    0) say "  $out" ;;
    3) die "the standing orders were not added: ${out#refused: }. The workspace is claw's own OpenClaw setting (sudo -iu claw openclaw config get agents.defaults.workspace): fix it, then run the setup again." ;;
    4) die "the standing orders were not updated: ${out#refused: }. Nothing was changed. Fix that file by hand (the orders are one block, from their first line to their end line; delete the whole block and --continue adds the current one), then run the setup again." ;;
    *) die "claw could not add the standing orders: $out" ;;
  esac
}

bridge_step() {
  step "The bridge (aster-bridge)"
  if [ "$DRY_RUN" = 0 ]; then
    [ -f "$BRIDGE_SRC/requirements.txt" ] && [ -d "$BRIDGE_SRC/aster_bridge" ] \
      || die "the bridge is not in $BRIDGE_SRC. Run ./gcp-copy-files.sh on your Mac first."
    id -u "$BRIDGE_USER" >/dev/null 2>&1 || die "the aster-bridge user is missing: run sudo $SETUP_DIR/machine-setup.sh first."
  elif [ ! -d "$BRIDGE_SRC/aster_bridge" ]; then
    say "  (note: $BRIDGE_SRC has no aster_bridge yet; a real run stops here until gcp-copy-files.sh copied it)"
  fi
  run install -d -m 0755 -o root -g root /opt/aster-bridge
  if [ "$DRY_RUN" = 1 ] || [ ! -x /opt/aster-bridge/venv/bin/python ]; then
    run python3 -m venv /opt/aster-bridge/venv
  fi
  run /opt/aster-bridge/venv/bin/pip install --disable-pip-version-check --quiet -r "$BRIDGE_SRC/requirements.txt"
  run rm -rf /opt/aster-bridge/aster_bridge.new
  run cp -R "$BRIDGE_SRC/aster_bridge" /opt/aster-bridge/aster_bridge.new
  run find /opt/aster-bridge/aster_bridge.new -name __pycache__ -prune -exec rm -rf {} +
  run chown -R root:root /opt/aster-bridge/aster_bridge.new
  run chmod -R u=rwX,go=rX /opt/aster-bridge/aster_bridge.new
  run rm -rf /opt/aster-bridge/aster_bridge
  run mv /opt/aster-bridge/aster_bridge.new /opt/aster-bridge/aster_bridge
  write_file /usr/local/bin/aster-bridge 0755 root:root <<'EOF'
#!/bin/sh
# aster-bridge: the bridge's command line (installed by machine-setup.sh). Run it as its own user, for example
#   sudo -u aster-bridge aster-bridge status
# Not as root: root passes the check below, but run, pair and unpair refuse root themselves (a state.json and lock
# that only root can read would keep the bridge service from starting).
if [ ! -r /etc/aster-bridge/bridge.env ]; then
  echo "aster-bridge: run it as the aster-bridge user: sudo -u aster-bridge aster-bridge $*" >&2
  exit 1
fi
set -a
. /etc/aster-bridge/bridge.env
set +a
export PYTHONUNBUFFERED=1
cd /opt/aster-bridge || exit 1
exec /opt/aster-bridge/venv/bin/python -m aster_bridge "$@"
EOF
  run install -d -m 0750 -o root -g "$BRIDGE_USER" /etc/aster-bridge
  if [ "$DRY_RUN" = 1 ] || [ ! -f /etc/aster-bridge/bridge.env ]; then
    run install -m 0640 -o root -g "$BRIDGE_USER" "$SETUP_DIR/bridge-env.template" /etc/aster-bridge/bridge.env
  else
    say "  kept /etc/aster-bridge/bridge.env (already there)"
  fi
  run install -d -m 0700 -o "$BRIDGE_USER" -g "$BRIDGE_USER" /var/lib/aster-bridge
  run install -m 0644 "$SETUP_DIR/aster-bridge.service" /etc/systemd/system/aster-bridge.service
  run systemctl daemon-reload
}

updater_step() {
  step "The nightly OpenClaw update (04:00, with a backup, checks and rollback)"
  run install -d -m 0755 /usr/local/lib/aster
  run install -m 0755 "$SETUP_DIR/openclaw-update.sh" /usr/local/lib/aster/openclaw-update.sh
  run install -d -m 0755 -o "$CLAW" -g "$CLAW" /var/lib/aster-update
  run install -m 0644 "$SETUP_DIR/aster-openclaw-update.service" /etc/systemd/system/aster-openclaw-update.service
  run install -m 0644 "$SETUP_DIR/aster-openclaw-update.timer" /etc/systemd/system/aster-openclaw-update.timer
  run systemctl daemon-reload
}

connect_step() {
  step "Gateway token, pairing, then the bridge and the nightly update start (connect-bridge.sh)"
  if [ "$DRY_RUN" = 1 ]; then
    say "[dry-run] bash $SETUP_DIR/connect-bridge.sh   (its own dry run follows)"
    bash "$SETUP_DIR/connect-bridge.sh" --dry-run | sed 's/^/    /'
  else
    bash "$SETUP_DIR/connect-bridge.sh"
  fi
}

start_log() {   # everything a real run prints also goes to the log (nothing secret is ever printed)
  touch "$LOG"
  chmod 0640 "$LOG"
  exec > >(tee -a "$LOG") 2>&1
  say "---- $(date '+%Y-%m-%d %H:%M:%S %Z') machine-setup.sh $MODE"
}

# --- main ------------------------------------------------------------------------------------------------------------
if [ -n "$TEST_ROOT" ] && [ "$MODE" != preflight-only ] && [ "$DRY_RUN" = 0 ]; then
  die "ASTER_SETUP_TEST_ROOT is for tests, with --preflight-only or --dry-run only."
fi

if [ "$MODE" = preflight-only ]; then
  say "Aster's machine: preflight only (changes nothing)"
  preflight optional
  exit 0
fi

if [ "$DRY_RUN" = 0 ]; then
  [ "$(id -u)" = 0 ] || die "run it with sudo: sudo $0 $([ "$MODE" = first ] || printf -- '--%s' "$MODE")"
  start_log
fi

say "Aster's machine setup: $MODE$([ "$DRY_RUN" = 1 ] && printf ' (dry run)')"
cost_note

case "$MODE" in
  first)
    preflight optional
    timezone_step
    packages_step
    chrome_step
    users_step
    openclaw_step
    updater_step
    onboarding_stop
    ;;
  continue)
    preflight required
    gateway_step
    freedom_step
    standing_orders_step
    bridge_step
    updater_step
    connect_step
    ;;
  bridge-only)
    standing_orders_step refresh
    bridge_step
    updater_step
    step "Restart the bridge if it runs"
    run systemctl try-restart aster-bridge
    say "  Check it with: sudo -u aster-bridge aster-bridge status"
    ;;
esac

if [ "$DRY_RUN" = 1 ]; then
  say ""
  say "Dry run: nothing was run and nothing was changed."
fi
