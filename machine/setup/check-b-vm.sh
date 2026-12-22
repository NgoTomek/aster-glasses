#!/bin/bash
# check-b-vm.sh: the VM half of check B (docs/cloud-jarvis/PLAN.md decision D1). check-b.sh copies it, with
# check_b_probe.py, to the throwaway check-b VM and runs it there over IAP SSH, as the signed-in user:
#   bash check-b-vm.sh --date YYYY-MM-DD [--mode headless|headed|both] [--out DIR] [-- <probe options>]
#   bash check-b-vm.sh --dry-run --date YYYY-MM-DD ...   prints every command; runs none, installs nothing
# It installs Google Chrome (stable, from Google's apt repository, as machine-setup.sh does), then loads one Google
# Flights and one Skyscanner search (London to Barcelona, one way, on --date) with check_b_probe.py: a fresh Chrome
# profile per page and no accounts. For each page it keeps a screenshot, the title, the visible text and the prices,
# then writes summary.txt in --out (default /tmp/aster-check-b/results). --mode headed runs a real Chrome window on a
# virtual display (Xvfb) instead of headless Chrome; both does one and then the other.
# It runs as a normal user (Chrome keeps its sandbox) and uses sudo -n only for packages. It never touches Google
# Cloud. Everything after -- goes to `check_b_probe.py run` (the tests pass shorter waits that way).
set -uo pipefail   # not -e: a failed step still leaves a summary of what did happen

DATE=""
MODE="headless"
OUT="/tmp/aster-check-b/results"
DRY_RUN=0
HERE=$(cd "$(dirname "$0")" && pwd)
PROBE="$HERE/check_b_probe.py"
PROBE_TIMEOUT=420   # seconds for both sites in one mode (the probe gives up on a site after 150 s)
SCREEN="-screen 0 1366x1600x24"
CHROME_LIST="deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main"

usage() {
  cat <<'EOF'
check-b-vm.sh: the VM half of check B (check-b.sh runs it on the throwaway VM).

  bash check-b-vm.sh --date YYYY-MM-DD [--mode headless|headed|both] [--out DIR] [-- <probe options>]
  bash check-b-vm.sh --dry-run --date YYYY-MM-DD ...   print every command; run none, install nothing

It installs Google Chrome, loads the Google Flights and Skyscanner searches with check_b_probe.py and writes
summary.txt in --out (default /tmp/aster-check-b/results). Run it as your own user: it uses sudo -n for packages.
EOF
}

bad_usage() { printf '%s\n\n' "$*" >&2; usage >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --date) [ $# -ge 2 ] || bad_usage "--date needs a day."; DATE="$2"; shift ;;
    --date=*) DATE="${1#--date=}" ;;
    --mode) [ $# -ge 2 ] || bad_usage "--mode needs headless, headed or both."; MODE="$2"; shift ;;
    --mode=*) MODE="${1#--mode=}" ;;
    --out) [ $# -ge 2 ] || bad_usage "--out needs a folder."; OUT="$2"; shift ;;
    --out=*) OUT="${1#--out=}" ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) bad_usage "Unknown option: $1" ;;
  esac
  shift
done
# What is left in "$@" goes to check_b_probe.py run.

printf '%s' "$DATE" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' || bad_usage "Pass --date YYYY-MM-DD (check-b.sh picks it)."
case "$MODE" in
  headless) MODES="headless" ;;
  headed) MODES="headed" ;;
  both) MODES="headless headed" ;;
  *) bad_usage "Pick --mode headless, headed or both (not \"$MODE\")." ;;
esac
case "$OUT" in /*) ;; *) bad_usage "--out needs an absolute path (not \"$OUT\")." ;; esac
MODES_CSV=$(printf '%s' "$MODES" | tr ' ' ',')
WORK="$(dirname "$OUT")/work"

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

quote_args() {   # its arguments as one line a shell would read back the same way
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

# apt-get through sudo -n, quietly (its whole output goes to apt.log). A fresh VM often runs its own first-boot apt
# jobs, so it waits up to 5 minutes for the lock and tries 3 times, 15 s apart.
apt_get() {
  local try
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] %s\n' "$(quote_args sudo -n env DEBIAN_FRONTEND=noninteractive apt-get "$@" \
      -o DPkg::Lock::Timeout=300)"
    return 0
  fi
  for try in 1 2 3; do
    # apt.log is the user's own file in the results: only apt-get runs as root, the redirect is the user's (SC2024).
    # shellcheck disable=SC2024
    sudo -n env DEBIAN_FRONTEND=noninteractive apt-get "$@" -o DPkg::Lock::Timeout=300 >>"$OUT/apt.log" 2>&1 \
      && return 0
    if [ "$try" != 3 ]; then
      say "  apt-get $1 failed (try $try of 3); trying again in 15 s"
      sleep 15
    fi
  done
  return 1
}

write_root_file() {   # write_root_file <path>, the content on stdin
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] write %s (as root):\n' "$1"
    sed 's/^/[dry-run]   | /'
    return 0
  fi
  sudo -n tee "$1" >/dev/null
}

apt_log_tail() {
  [ "$DRY_RUN" = 0 ] || return 0
  say "  The end of apt.log:"
  tail -n 15 "$OUT/apt.log" 2>/dev/null | sed 's/^/  | /'
}

install_chrome() {   # Google's signing key and apt repository, then google-chrome-stable (as machine-setup.sh does)
  run sudo -n install -d -m 0755 /etc/apt/keyrings || return 1
  run curl -fsSL -o "$WORK/google-signing-key.pub" https://dl.google.com/linux/linux_signing_key.pub || return 1
  run sudo -n gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg "$WORK/google-signing-key.pub" || return 1
  run sudo -n chmod 0644 /etc/apt/keyrings/google-chrome.gpg || return 1
  printf '%s\n' "$CHROME_LIST" | write_root_file /etc/apt/sources.list.d/google-chrome.list || return 1
  apt_get update -q && apt_get install -y -q google-chrome-stable
}

# --- main ------------------------------------------------------------------------------------------------------------
if [ "$DRY_RUN" = 0 ] && [ "$(id -u)" = 0 ]; then
  printf 'Stopped: run it as your own user, not root: Chrome keeps its sandbox that way (it uses sudo -n itself).\n' >&2
  exit 1
fi

say "Check B, the VM half$([ "$DRY_RUN" = 1 ] && printf ' (dry run)'): London to Barcelona on $DATE, Chrome $MODE"
run mkdir -p "$OUT" "$WORK" || { printf 'Stopped: cannot write to %s\n' "$OUT" >&2; exit 1; }
if [ "$DRY_RUN" = 0 ]; then
  say "On $(hostname) as $(id -un); the results go to $OUT"
fi
FAILED=""

step "Packages"
PACKAGES="ca-certificates curl gnupg python3 fonts-liberation"
case " $MODES " in *" headed "*) PACKAGES="$PACKAGES xvfb xauth" ;; esac
# shellcheck disable=SC2086   # the package list is meant to split into words
if apt_get update -q && apt_get install -y -q $PACKAGES; then
  [ "$DRY_RUN" = 1 ] || say "  ok: $PACKAGES"
else
  FAILED="the packages step failed (see apt.log)"
  say "  apt-get failed."
  apt_log_tail
fi

step "Google Chrome"
if [ -n "$FAILED" ]; then
  say "  skipped: $FAILED"
elif [ "$DRY_RUN" = 0 ] && command -v google-chrome >/dev/null 2>&1; then
  say "  already installed"
elif install_chrome; then
  [ "$DRY_RUN" = 1 ] || say "  installed"
else
  FAILED="apt-get could not install google-chrome-stable (see apt.log)"
  say "  $FAILED"
  apt_log_tail
fi
if [ -n "$FAILED" ]; then
  [ "$DRY_RUN" = 1 ] || printf '%s\n' "$FAILED" > "$OUT/install-error.txt"
elif [ "$DRY_RUN" = 1 ]; then
  say "[dry-run] google-chrome --version > $OUT/chrome-version.txt"
else
  google-chrome --version 2>&1 | tee "$OUT/chrome-version.txt" | sed 's/^/  /'
fi

step "The searches: London (LON) to Barcelona (BCN), one way, $DATE"
if [ -n "$FAILED" ]; then
  say "  skipped: Chrome is not installed"
else
  for m in $MODES; do
    say "  Chrome $m:"
    if [ "$m" = headed ]; then
      run timeout "$PROBE_TIMEOUT" xvfb-run -a -s "$SCREEN" python3 "$PROBE" run --date "$DATE" --mode "$m" \
        --out "$OUT" "$@"
    else
      run timeout "$PROBE_TIMEOUT" python3 "$PROBE" run --date "$DATE" --mode "$m" --out "$OUT" "$@"
    fi
    rc=$?
    [ "$rc" = 0 ] || say "  The probe ended with status $rc (124: it ran out of time). What it saved is kept."
  done
fi

step "Summary"
run python3 "$PROBE" summarize --date "$DATE" --out "$OUT" --modes "$MODES_CSV" \
  || FAILED="${FAILED:-the summary could not be written}"

if [ "$DRY_RUN" = 1 ]; then
  say ""
  say "Dry run: nothing was run and nothing was installed."
  exit 0
fi
[ -z "$FAILED" ] || exit 1
exit 0
