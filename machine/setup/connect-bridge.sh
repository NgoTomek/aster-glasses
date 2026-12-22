#!/bin/bash
# connect-bridge.sh: connects the bridge to OpenClaw and to Aster after the founder's OpenClaw onboarding
# (cloud-bridge design §6.3 step 6, §6.4 steps 2-3). machine-setup.sh --continue runs it; it also runs on its own:
#   sudo ./connect-bridge.sh                   gateway token, pairing, then the bridge and the nightly update start
#   sudo ./connect-bridge.sh --token-only      only places the gateway token, then restarts a running bridge
#   sudo ./connect-bridge.sh --replace-token   also replaces a token that is already in place
#   ./connect-bridge.sh --dry-run              prints every command it would run; runs none, changes nothing
# The gateway token goes straight into /etc/aster-bridge/gateway.token (0600 aster-bridge, written under umask 077).
# It is read from OpenClaw's config with one jq filter, run as claw (the config sits in claw's home, so root never opens
# a path claw controls), or, when that holds no plain token, pasted by the founder (read -rs: hidden). It is never
# echoed, printed or logged. This script never reads, prints or stores a model key.
# It refuses a VM inside the Aster project (your-aster-project).
# Pairing relies on `aster-bridge status` exiting 0 only when the bridge is paired.
# Tests only: ASTER_SETUP_TEST_ROOT puts every path under a fake root and swaps in fake metadata.
set -euo pipefail
umask 077

ASTER_PROJECT="your-aster-project"
BRIDGE_USER="aster-bridge"
BRIDGE_CLI="/usr/local/bin/aster-bridge"
ROOT="${ASTER_SETUP_TEST_ROOT:-}"
ETC_DIR="$ROOT/etc/aster-bridge"
TOKEN_FILE="$ETC_DIR/gateway.token"
TOKEN_TMP=""   # a half-written token file, removed on any exit

usage() {
  cat <<'EOF'
connect-bridge.sh: gateway token, pairing, then the bridge and the nightly update start (run on the VM).

  sudo ./connect-bridge.sh                  the whole step (machine-setup.sh --continue runs it)
  sudo ./connect-bridge.sh --token-only     only (re)place the gateway token; restart a running bridge
  sudo ./connect-bridge.sh --replace-token  replace a token that is already in place
  ./connect-bridge.sh --dry-run             print every command it would run; run none, change nothing

The gateway token is never shown. It never reads, prints or stores a model key.
EOF
}

DRY_RUN=0
TOKEN_ONLY=0
REPLACE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --token-only) TOKEN_ONLY=1 ;;
    --replace-token) REPLACE=1 ;;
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

run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] %s\n' "$(quote_args "$@")"
    return 0
  fi
  "$@"
}

bridge_cli() { run sudo -u "$BRIDGE_USER" "$BRIDGE_CLI" "$@"; }

claw_home() {
  local home=""
  if [ -n "$ROOT" ]; then
    printf '%s' "$ROOT/home/claw"
    return 0
  fi
  [ "$DRY_RUN" = 1 ] || home=$(getent passwd claw 2>/dev/null | cut -d: -f6 || true)
  printf '%s' "${home:-/home/claw}"
}

md_project() {   # the VM's project id from the metadata server (or the test root)
  if [ -n "$ROOT" ]; then
    cat "$ROOT/metadata/project/project-id" 2>/dev/null
    return
  fi
  curl -fsS --max-time 5 -H 'Metadata-Flavor: Google' \
    http://metadata.google.internal/computeMetadata/v1/project/project-id 2>/dev/null
}

token_file_ok() {   # one plain token: no spaces, no ${...} reference, a sane length. Never prints it.
  local file="$1" length
  [ -s "$file" ] || return 1
  [ "$(wc -l < "$file" | tr -d ' ')" -le 1 ] || return 1
  if grep -q '[[:space:]]' "$file" || grep -qF '${' "$file"; then return 1; fi
  length=$(tr -d '\n' < "$file" | wc -c | tr -d ' ')
  [ "$length" -ge 16 ] && [ "$length" -le 4096 ]
}

place_token() {
  local openclaw_json token=""
  openclaw_json="$(claw_home)/.openclaw/openclaw.json"
  step "Gateway token (never shown)"
  if [ "$DRY_RUN" = 1 ]; then
    say "[dry-run] sudo -u claw -H jq -er '.gateway.auth.token | strings' $openclaw_json   (into $TOKEN_FILE, written under umask 077)"
    say "[dry-run] chmod 0600 and chown $BRIDGE_USER:$BRIDGE_USER the new token file, then move it into place"
    say "  (when OpenClaw's config holds no plain token, or only a \${...} reference, it asks you to paste the token"
    say "   from OpenClaw's Control UI: read -rs, so nothing you paste is shown)"
    return 0
  fi
  if [ -s "$TOKEN_FILE" ] && [ "$REPLACE" = 0 ]; then
    say "  already in place: kept (--replace-token replaces it)"
    return 0
  fi
  [ -d "$ETC_DIR" ] || die "$ETC_DIR is missing: run machine-setup.sh --continue first."
  TOKEN_TMP="$TOKEN_FILE.new.$$"
  trap '[ -z "$TOKEN_TMP" ] || rm -f "$TOKEN_TMP"' EXIT
  # Only the read runs as claw; root writes what it prints into its own temp file (SC2024 is the point here).
  # shellcheck disable=SC2024
  if sudo -u claw -H jq -er '.gateway.auth.token | strings' "$openclaw_json" > "$TOKEN_TMP" 2>/dev/null \
     && token_file_ok "$TOKEN_TMP"; then
    say "  read from OpenClaw's config"
  else
    rm -f "$TOKEN_TMP"
    say "  OpenClaw's config holds no plain gateway token (or only a reference to one)."
    say "  Paste the token from OpenClaw's Control UI, then press Enter (it stays hidden):"
    read -rs token || true
    printf '\n'
    [ -n "$token" ] || die "no token was pasted. Nothing was changed."
    printf '%s\n' "$token" > "$TOKEN_TMP"
    token=""
    unset token
    token_file_ok "$TOKEN_TMP" || die "that does not look like a gateway token (spaces, a \${...} reference, or too short). Nothing was changed."
  fi
  chmod 0600 "$TOKEN_TMP"
  chown "$BRIDGE_USER:$BRIDGE_USER" "$TOKEN_TMP"
  mv -f "$TOKEN_TMP" "$TOKEN_FILE"
  TOKEN_TMP=""
  say "  placed in $TOKEN_FILE (0600 $BRIDGE_USER)"
}

pair_step() {
  step "Pairing with Aster (on your phone)"
  if [ "$DRY_RUN" = 0 ] && sudo -u "$BRIDGE_USER" "$BRIDGE_CLI" status >/dev/null 2>&1; then
    say "  already paired"
    return 0
  fi
  say "  A code and four words show below. On your phone: Settings > Personal > Aster's machine > Pair a machine,"
  say "  type the code, check the four words match, then Approve. It waits up to 10 minutes."
  if ! bridge_cli pair; then
    die "pairing did not finish (the reason is above). If aster-api has no hands lane yet, the server update comes first. Then run: sudo $0"
  fi
}

# --- main ------------------------------------------------------------------------------------------------------------
say "Connect the bridge$([ "$DRY_RUN" = 1 ] && printf ' (dry run)')"
say "Cost: the bridge keeps one request open to aster-api, so its always-on instance is billed as active (about"
say "+\$50-70 a month, your CB8 default). Nothing else is added."

if [ "$DRY_RUN" = 0 ]; then
  if [ -z "$ROOT" ] && [ "$(id -u)" != 0 ]; then
    die "run it with sudo: sudo $0"
  fi
  project=$(md_project || true)
  [ -n "$project" ] || die "no Google Cloud metadata server: this script runs only on Aster's machine."
  [ "$project" != "$ASTER_PROJECT" ] \
    || die "this VM is inside the Aster project ($ASTER_PROJECT). Aster's machine must live in its own project."
  if [ "$TOKEN_ONLY" = 0 ]; then
    [ -x "$ROOT$BRIDGE_CLI" ] && [ -f "$ETC_DIR/bridge.env" ] \
      || die "the bridge is not installed yet: run sudo machine-setup.sh --continue (it runs this script for you)."
  fi
fi

place_token

if [ "$TOKEN_ONLY" = 1 ]; then
  step "Restart the bridge if it runs"
  run systemctl try-restart aster-bridge
  [ "$DRY_RUN" = 0 ] || say ""
  [ "$DRY_RUN" = 0 ] || say "Dry run: nothing was run and nothing was changed."
  exit 0
fi

pair_step

step "Start the bridge and the nightly OpenClaw update"
run systemctl enable --now aster-bridge
run systemctl enable --now aster-openclaw-update.timer

step "Self-test"
if ! bridge_cli selftest; then
  say "  The self-test reported a problem (above). The bridge keeps retrying by itself; check again with:"
  say "    sudo -u $BRIDGE_USER aster-bridge selftest"
fi

say ""
if [ "$DRY_RUN" = 1 ]; then
  say "Dry run: nothing was run and nothing was changed."
else
  say "Done. Turn on Settings > Personal > Aster's machine on the phone, then try:"
  say "  \"find me the cheapest direct flight to Warsaw on the 2nd\""
fi
