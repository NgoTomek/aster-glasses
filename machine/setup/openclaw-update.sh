#!/bin/bash
# openclaw-update.sh: the nightly OpenClaw update on Aster's machine (cloud-bridge design §6.6, critique B18).
# systemd runs it as claw at 04:00 machine time (aster-openclaw-update.timer); machine-setup.sh installs it as
# /usr/local/lib/aster/openclaw-update.sh. By hand: sudo -u claw -H bash -l /usr/local/lib/aster/openclaw-update.sh
#   1. While a machine job runs (/run/aster-bridge/busy) it waits 30 minutes, up to 3 times, then skips the night.
#   2. A verified OpenClaw backup in ~/Backups/openclaw (0700: it can hold credentials); the newest 7 are kept.
#      No backup, no update.
#   3. openclaw update --channel extended-stable --yes.
#   4. Health: openclaw --version, health, gateway status --deep --json, doctor --lint --json.
#   5. The bridge's quick self-test (B18): the gateway, its scopes and methods and one question.list still work with
#      the new OpenClaw. Its exit status alone decides. Its pairing line only ever warns: aster-api's side (the hands
#      lane switched off, aster-api out of reach, the machine unpaired or revoked) has nothing to do with OpenClaw, so
#      it never rolls a good update back. It runs as aster-bridge through sudo -n, which machine-setup.sh's sudoers
#      rule (91-aster-selftest) allows for exactly this command; a test keeps the rule and this command the same.
#   If 3 fails with the version changed, or 4 or 5 fail after the version changed, it goes back to the previous version
#   (openclaw update --tag <previous>). If 3 fails and the version did not change, the status is failed update.
# Each check gets 3 tries, 20 s apart, because the gateway restarts after an update.
# The status goes to /var/lib/aster-update/status (0644, codes only); the bridge sends it in its heartbeat:
#   ok <version> | rolled_back <version> | rolled_back_bridge <version> | failed <code> | skipped_busy
# --dry-run prints every command it would run and runs none. It never talks to Google Cloud, and it never reads,
# prints or stores a key.
set -uo pipefail   # not -e: every failure is handled, and ends in a status line

BUSY_FILE="${ASTER_UPDATE_BUSY_FILE:-/run/aster-bridge/busy}"
STATUS_FILE="${ASTER_UPDATE_STATUS_FILE:-/var/lib/aster-update/status}"
BACKUP_DIR="$HOME/Backups/openclaw"
CHANNEL="extended-stable"
BUSY_WAIT_SEC=1800
BUSY_TRIES=3
KEEP_BACKUPS=7
BRIDGE_CLI="/usr/local/bin/aster-bridge"

usage() {
  cat <<'EOF'
openclaw-update.sh: the nightly OpenClaw update (backup, update, checks, bridge self-test, rollback).

  openclaw-update.sh             run it (systemd runs it as claw at 04:00)
  openclaw-update.sh --dry-run   print every command it would run; run none, change nothing

Status codes in /var/lib/aster-update/status: ok <version>, rolled_back <version>,
rolled_back_bridge <version>, failed <code>, skipped_busy.
EOF
}

DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

exec 3>&1
# claw's usual places for the openclaw command, and the user systemd bus that `openclaw gateway` needs.
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.openclaw/bin:$PATH"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

log() { printf 'aster-update: %s\n' "$*"; }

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

show() { printf '[dry-run] %s\n' "$(quote_args "$@")" >&3; }

oc() {   # openclaw, or the printed command in a dry run
  if [ "$DRY_RUN" = 1 ]; then show openclaw "$@"; return 0; fi
  openclaw "$@"
}

current_version() {
  if [ "$DRY_RUN" = 1 ]; then printf '%s' "$1"; return 0; fi
  openclaw --version 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z]+)*' | head -n 1
}

write_status() {   # write_status <code> [detail]
  local line="$1${2:+ $2}" tmp
  if [ "$DRY_RUN" = 1 ]; then
    show write "$STATUS_FILE" "$line"
    return 0
  fi
  tmp="$STATUS_FILE.new.$$"
  if printf '%s\n' "$line" > "$tmp" 2>/dev/null && chmod 0644 "$tmp" && mv -f "$tmp" "$STATUS_FILE"; then
    log "status: $line"
  else
    rm -f "$tmp"
    log "status: $line (could not write $STATUS_FILE)"
  fi
}

finish() {   # finish <exit code> <status code> [detail]
  local rc="$1"
  shift
  write_status "$@"
  if [ "$DRY_RUN" = 1 ]; then
    log "dry run: nothing was run and nothing was changed."
    exit 0
  fi
  exit "$rc"
}

try3() {   # try3 <command...>: 3 tries, 20 s apart
  local n=1
  while :; do
    if "$@"; then return 0; fi
    [ "$n" -lt 3 ] || return 1
    log "not ready yet; trying again in 20 s ($n/3)"
    sleep 20
    n=$((n + 1))
  done
}

wait_until_idle() {
  local waited=0
  if [ "$DRY_RUN" = 1 ]; then
    log "(while $BUSY_FILE exists: sleep $BUSY_WAIT_SEC, at most $BUSY_TRIES times, then status skipped_busy)"
    return 0
  fi
  while [ -e "$BUSY_FILE" ]; do
    if [ "$waited" -ge "$BUSY_TRIES" ]; then
      log "a machine job is still running after $BUSY_TRIES waits: skipping tonight"
      return 1
    fi
    waited=$((waited + 1))
    log "a machine job is running: waiting 30 minutes ($waited/$BUSY_TRIES)"
    sleep "$BUSY_WAIT_SEC"
  done
}

backup() {
  if [ "$DRY_RUN" = 1 ]; then
    show mkdir -p "$BACKUP_DIR"
    show chmod 0700 "$(dirname "$BACKUP_DIR")" "$BACKUP_DIR"
  else
    mkdir -p "$BACKUP_DIR" && chmod 0700 "$(dirname "$BACKUP_DIR")" "$BACKUP_DIR" || return 1
  fi
  oc backup create --output "$BACKUP_DIR" --verify || return 1
  if [ "$DRY_RUN" = 1 ]; then
    log "(then keeps the newest $KEEP_BACKUPS backups in $BACKUP_DIR)"
    return 0
  fi
  ls -1t "$BACKUP_DIR" | tail -n "+$((KEEP_BACKUPS + 1))" | while IFS= read -r old; do
    [ -n "$old" ] && rm -rf -- "${BACKUP_DIR:?}/$old"
  done
  return 0
}

health_ok() {
  oc --version >/dev/null 2>&1 \
    && oc health >/dev/null 2>&1 \
    && oc gateway status --deep --json >/dev/null 2>&1 \
    && oc doctor --lint --json >/dev/null 2>&1
}

bridge_selftest() {   # the bridge's quick check (B18): gateway, scopes, methods, question.list; a warn line passes
  if [ "$DRY_RUN" = 1 ]; then show sudo -n -u aster-bridge "$BRIDGE_CLI" selftest --quick; return 0; fi
  sudo -n -u aster-bridge "$BRIDGE_CLI" selftest --quick 2>&1 | sed 's/^/aster-update: selftest: /'
}

rollback() {   # rollback <status code on success>
  log "going back to OpenClaw $PREV"
  if oc update --tag "$PREV" --yes && [ "$(current_version "$PREV")" = "$PREV" ] && try3 health_ok; then
    finish 1 "$1" "$PREV"
  fi
  finish 1 failed rollback
}

# --- main ------------------------------------------------------------------------------------------------------------
log "nightly OpenClaw update (channel $CHANNEL)$([ "$DRY_RUN" = 1 ] && printf ' (dry run)')"
log "cost: none (it updates software that is already on the machine)"

wait_until_idle || finish 0 skipped_busy

[ "$DRY_RUN" = 0 ] || oc --version
PREV=$(current_version PREVIOUS)
[ -n "$PREV" ] || finish 1 failed version
log "OpenClaw $PREV now"

backup || finish 1 failed backup

oc update --channel "$CHANNEL" --yes
rc=$?
NEW=$(current_version NEW)
if [ "$rc" != 0 ]; then
  log "openclaw update exited $rc"
  [ "$DRY_RUN" = 1 ] || oc update status 2>&1 | head -n 20 | sed 's/^/aster-update: /'
  if [ "$NEW" = "$PREV" ]; then
    # The version did not change: nothing new is installed and nothing was rolled back that we could tell (a failed
    # download and OpenClaw's own "rolled-back" look the same from here). OpenClaw's account is in the lines above.
    finish 1 failed update
  fi
  rollback rolled_back
fi
if [ "$NEW" = "$PREV" ]; then
  log "already the newest $CHANNEL version: $NEW"
else
  log "updated: $PREV -> ${NEW:-unknown}"
fi

if ! try3 health_ok; then
  [ "$NEW" = "$PREV" ] && finish 1 failed health
  rollback rolled_back
fi
if ! try3 bridge_selftest; then
  [ "$NEW" = "$PREV" ] && finish 1 failed bridge_selftest
  rollback rolled_back_bridge
fi
if [ "$DRY_RUN" = 1 ]; then
  log "(if a check fails after the version changed:)"
  show openclaw update --tag "$PREV" --yes
fi
finish 0 ok "$NEW"
