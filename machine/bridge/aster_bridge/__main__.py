"""aster-bridge's command line (design §4.9 and §6.7): run | pair | status | selftest [--quick|--job|--sites] | unpair.

How machine/setup calls it (those calls are the contract; test_cli.py checks that each one parses):
- aster-bridge.service: ExecStart=/opt/aster-bridge/venv/bin/python -m aster_bridge run, RestartPreventExitStatus=3;
- connect-bridge.sh, as the aster-bridge user through the /usr/local/bin/aster-bridge wrapper: `status` (exit 0 only
  when paired, and then it skips pairing), `pair` and `selftest`;
- openclaw-update.sh: `selftest --quick` after every nightly OpenClaw update (critique B18), through one sudoers rule.

Commands:
- run: the daemon. The lane (lane.py), the runtime (openclaw_runtime.py) and the gateway link (gateway.py) until
  SIGTERM (exit 0) or until aster-api revokes the token (exit 3). It holds a lock beside state.json for its life.
- pair [--name aster-machine]: makes the bridge token, prints the code and the four words, and waits up to 10 minutes
  for the phone's Approve. It refuses while `run` holds the lock: two processes must never write state.json at once.
- status: what state.json says: paired or not, the open jobs (labels only), the outbox, the last inbox poll.
- selftest: the gateway (hello-ok, scopes, methods, events, one question.list), loopback-only, aster-api's lane and
  the pairing, one line each. --quick: the gateway, scopes, methods, question.list and the pairing only, and there
  the pairing line is a warning at most: aster-api's side (the lane off, aster-api out of reach, the machine unpaired
  or revoked) never fails it, so the nightly updater never rolls a good OpenClaw update back for it. The pairing check
  counts as hearing from the bridge on aster-api (its stalled jobs run again). --job adds a tiny echo job run on
  OpenClaw (a few cents of model use; its events stay on the machine). --sites adds check B: one Google Flights and
  one Skyscanner search in a fresh headless Chrome (no model, no accounts).
- unpair: forgets the pairing here, after stopping the runs of its open jobs. aster-api has no route by which a
  machine revokes its own token, so it says how to finish on the phone (Forget this machine).
- run, pair and unpair refuse to run as root (`sudo aster-bridge pair` without `-u aster-bridge`): a state.json and
  lock that only root can read would keep the service from starting. status and selftest write nothing and answer.

Exit statuses: 0 done (selftest: no check failed; a warn line does not fail it); 1 something failed, and the reason
is printed; 2 a wrong option; 3 not paired (run: never paired, or the phone removed or replaced this machine). No
output ever holds a token.
"""

from __future__ import annotations

import argparse
import asyncio
import dataclasses
import fcntl
import html
import ipaddress
import logging
import os
import re
import secrets
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from datetime import date, datetime, timedelta, timezone
from urllib.parse import quote, urlsplit

from . import VERSION
from . import lane as ln
from . import protocol_keys as pk
from .config import ConfigError, load_config, read_gateway_token
from .gateway import GatewayError, GatewayLink
from .jobtext import cut, one_line
from .openclaw_runtime import OpenClawRuntime, session_label
from .state import BridgeState, StateError

log = logging.getLogger("aster_bridge")

PAIR_POLL_SEC = 2.0  # pair poll, while the phone has the code
GATEWAY_WAIT_SEC = 20.0  # selftest and unpair: the gateway's hello-ok (its challenge alone may take 15 s)
JOB_WAIT_SEC = 90.0  # selftest --job: past the echo job's 60 s hard stop
PROC_ROOT = "/proc"
CHROME_NAMES = ("google-chrome", "google-chrome-stable")
SITES_DAYS_AHEAD = 14  # check B's search date
SITE_TIMEOUT_SEC = 90.0
SITE_BUDGET_MS = 20000  # Chrome's virtual time for the page's scripts before it dumps the DOM
NAME_MAX = 40  # WIRE.md limits.bridge.name
STATUS_WIDTH = 12
ECHO_LABEL = "Self-test"
ECHO_REQUEST = ("Self-test from aster-bridge: run the shell command `echo aster-selftest` once, then finish at once with "
                "the ASTER_RESULT line, with hero \"ok\", label \"Self-test\", summary \"The echo ran.\", no rows, no "
                "sources and confidence \"checked\". Do nothing else.")
SAY_PHONE = ("On the phone: Settings › Personal › Aster's machine › Pair a machine. Type the code, check that the four "
             "words match, then Approve.")
SAY_STOPPED = ("The bridge service is running: stop it first (sudo systemctl stop aster-bridge), then pair or unpair, "
               "then start it again (sudo systemctl start aster-bridge).")
SAY_UNPAIRED = "Not paired: run sudo -u aster-bridge aster-bridge pair"
ROOT_REFUSED = ("run", "pair", "unpair")  # they write state.json and its lock, which must stay the aster-bridge user's

# check B's reading of a page, copied from machine/setup/check_b_probe.py (only aster_bridge is installed on the VM);
# test_cli.py keeps the two in step.
SITES = (("google-flights", "Google Flights"), ("skyscanner", "Skyscanner"))
MIN_FARES = 3
PRICE_RE = re.compile(r"£\s?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{2})?")
CHALLENGE_TEXT = (
    "unusual traffic from your computer network",
    "not a robot",
    "are you a person or a robot", "press & hold", "press and hold",
    "human or a bot", "made us think you were a bot",
    "verify you are human", "verify you are a human", "confirm you are a human",
    "checking your browser", "checking if the site connection is secure",
    "you don't have permission to access",
    "request unsuccessful", "pardon our interruption",
)
CHALLENGE_TITLE = ("just a moment", "attention required", "access denied", "are you a robot", "captcha")
CONSENT_TEXT = ("before you continue to google", "before you continue")
_TITLE = re.compile(r"<title[^>]*>(.*?)</title>", re.I | re.S)
_HIDDEN = re.compile(r"<(script|style|noscript|template)\b.*?</\1\s*>", re.I | re.S)
_TAG = re.compile(r"<[^>]+>")


def site_urls(day):
    """check B's fixed search on both sites: London (all airports) to Barcelona, one way, 1 adult, economy, pounds."""
    query = quote("Flights to BCN from LON on %s oneway" % day.isoformat())
    return {
        "google-flights": "https://www.google.com/travel/flights?q=%s&curr=GBP&hl=en-GB&gl=GB" % query,
        "skyscanner": ("https://www.skyscanner.net/transport/flights/lond/bcn/%s/"
                       "?adultsv2=1&cabinclass=economy&rtn=0&preferdirects=false" % day.strftime("%y%m%d")),
    }


def read_page(dom):
    """What a page shows, from its DOM: "challenge page" (a bot wall), "fares read" (3 or more pound prices),
    "cookie page" (a consent question in front of the site) or "no fares"."""
    match = _TITLE.search(dom)
    title = html.unescape(match.group(1)).strip() if match else ""
    text = html.unescape(_TAG.sub(" ", _HIDDEN.sub(" ", dom)))
    low_title, low_text = title.lower(), text.lower().replace("’", "'")
    if any(phrase in low_text or phrase in low_title for phrase in CHALLENGE_TEXT) \
            or any(word in low_title for word in CHALLENGE_TITLE):
        return "challenge page"
    if len(PRICE_RE.findall(text)) >= MIN_FARES:
        return "fares read"
    if any(phrase in (title + "\n" + text[:2000]).lower() for phrase in CONSENT_TEXT):
        return "cookie page"
    return "no fares"


def gateway_listeners(port, proc_root=None):
    """The addresses listening on the gateway's TCP port, from /proc/net/tcp and tcp6; None without them (not Linux)."""
    root = PROC_ROOT if proc_root is None else proc_root
    found, readable = [], False
    for name in ("tcp", "tcp6"):
        try:
            with open(os.path.join(root, "net", name), encoding="ascii", errors="replace") as handle:
                lines = handle.read().splitlines()[1:]
        except OSError:
            continue
        readable = True
        for line in lines:
            fields = line.split()
            if len(fields) < 4 or fields[3] != "0A":  # 0A: LISTEN
                continue
            address, _, port_hex = fields[1].partition(":")
            try:
                if int(port_hex, 16) != port:
                    continue
            except ValueError:
                continue
            ip = _proc_address(address)
            if ip is not None:
                found.append(ip)
    return found if readable else None


def _proc_address(text):
    try:
        raw = bytes.fromhex(text)
    except ValueError:
        return None
    if len(raw) == 4:
        return str(ipaddress.IPv4Address(raw[::-1]))
    if len(raw) == 16:
        return str(ipaddress.IPv6Address(b"".join(raw[index:index + 4][::-1] for index in range(0, 16, 4))))
    return None


def _say(stream, text=""):
    stream.write(text + "\n")
    stream.flush()


def _machine_name(value):
    name = " ".join(value.split())
    if not name or len(name) > NAME_MAX or any(ord(char) < 32 or 0x7F <= ord(char) <= 0x9F for char in name):
        raise argparse.ArgumentTypeError(f"a name of 1 to {NAME_MAX} characters")
    return name


def _as_root():
    """True when this process runs as root (effective uid 0)."""
    return hasattr(os, "geteuid") and os.geteuid() == 0


def _take_lock(state_path):
    """The exclusive lock beside state.json (state.json.lock): an open descriptor that holds it, or None while another
    process holds it. `run` keeps it for its life; pair and unpair take it, so they never write state.json under a
    running bridge. Closing the descriptor (or the process ending) lets it go."""
    folder = os.path.dirname(os.path.abspath(state_path))
    os.makedirs(folder, mode=0o700, exist_ok=True)
    handle = os.open(state_path + ".lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(handle)
        return None
    return handle


# -- run ---------------------------------------------------------------------------------------------------------------

async def _run(config, state, err):
    if not state.token:
        _say(err, SAY_UNPAIRED)
        return ln.EXIT_UNPAIRED
    link = GatewayLink.from_config(config)
    lane = ln.Lane(config, state, ln.LaneHTTP.from_config(config), gateway=link)
    runtime = OpenClawRuntime(link, state, emit=lane.emit, config=config)
    lane.runtime = runtime
    log.info("aster-bridge %s: %s (%s) · aster-api %s · gateway %s · runtime %s", VERSION, state.name,
             state.bridge_id, config.api_base, config.gateway_url, config.runtime)
    for line in config.warnings:
        log.warning("setting: %s", line)
    loop = asyncio.get_running_loop()
    handled = []
    for signum in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(signum, lane.stop)
            handled.append(signum)
        except (NotImplementedError, RuntimeError, ValueError):  # not the main thread
            pass
    link.start()
    runtime.start()
    try:
        status = await lane.run()
    finally:
        await runtime.close()
        await link.close()
        for signum in handled:
            loop.remove_signal_handler(signum)
    log.info("aster-bridge stopped (exit status %d)", status)
    return status


# -- pair, status, unpair ----------------------------------------------------------------------------------------------

async def _pair(config, state, name, out, err):
    if state.token:
        _say(out, f"This machine is paired as {state.name} ({state.bridge_id}); pairing again replaces that once you "
                  "approve on the phone.")
    _say(out, f"Pairing {name} with Aster (aster-api {config.api_base}).")

    def show(code, words, expires_in):
        _say(out, f"Code {ln.format_code(code)} · words: {words}")
        _say(out, SAY_PHONE)
        _say(out, f"Waiting up to {max(1, round(expires_in / 60))} minutes...")

    try:
        bridge_id = await ln.pair_machine(ln.LaneHTTP.from_config(config), state, name=name, runtime=config.runtime,
                                          on_code=show, poll_interval=PAIR_POLL_SEC)
    except ln.PairingFailed as exc:
        _say(err, {"declined": "Declined on the phone. Nothing was paired.",
                   "expired": "The code expired before it was approved. Run aster-bridge pair again.",
                   "refused": "aster-api did not accept this machine's token. Run aster-bridge pair again."}
             [exc.reason])
        return 1
    except ln.LaneError as exc:
        _say(err, _lane_problem(exc))
        return 1
    _say(out, f"Paired: {name} ({bridge_id}).")
    return 0


def _lane_problem(exc):
    if exc.lane_missing:
        return ln.LANE_MISSING + "."
    if not exc.reached:
        return f"aster-api is not reachable ({exc.reason})."
    if exc.status == 429:
        return "Too many pairing attempts for now: try again in an hour."
    return f"aster-api refused the pairing ({exc.status} {exc.code or 'error'})."


def _status(config, state, out, wall=time.time):
    if not state.token:
        _say(out, f"{'paired':<{STATUS_WIDTH}} no · {SAY_UNPAIRED.lower()}")
        return 1
    jobs = [(record.get("label") or "a job", isinstance(record.get("key"), str) and bool(record.get("key")))
            for record in state.jobs.values() if isinstance(record, dict)]
    listed = ", ".join(f"{label} ({'running' if started else 'queued'})" for label, started in jobs)
    lane_state = state.extra.get(ln.LANE_STATE) if isinstance(state.extra.get(ln.LANE_STATE), dict) else {}
    rows = [("paired", f"yes · {state.name} ({state.bridge_id})"), ("aster-api", config.api_base),
            ("halted", "yes: resume on the phone or by voice" if state.halted else "no"),
            ("jobs", f"{len(jobs)} open: {listed}" if jobs else "none open"),
            ("outbox", f"{len(state.outbox)} events waiting for aster-api" if state.outbox else "empty"),
            ("last poll", _last_poll(lane_state, wall()))]
    for name, text in rows:
        _say(out, f"{name:<{STATUS_WIDTH}} {text}")
    return 0


def _last_poll(lane_state, now):
    when = lane_state.get("inboxAt")
    try:
        then = datetime.strptime(when, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=timezone.utc).timestamp()
    except (TypeError, ValueError):
        return "none recorded yet (is it running? systemctl status aster-bridge)"
    age = max(0, int(now - then))
    text = f"{age} s ago" if age < 120 else f"{age // 60} min ago"
    gateway = lane_state.get("gateway")
    return text + (f" · gateway {gateway}" if gateway else "")


async def _unpair(config, state, out, err):
    if not state.token:
        _say(out, "This machine is not paired.")
        return 0
    name, bridge_id = state.name, state.bridge_id
    if any(isinstance(record, dict) and (isinstance(record.get("key"), str) or record.get("createSent") is True)
           for record in state.jobs.values()):  # a job on OpenClaw, or one whose create went out (its key unknown)
        await _stop_runs(config, state, err)
    state.forget_pairing()
    for key in (ln.LANE_STATE, ln.START_AT_HEAD):
        state.extra.pop(key, None)
    state.save()
    _say(out, f"Forgotten on this machine: {name} ({bridge_id}).")
    _say(out, "aster-api still lists it until you remove it on the phone: Settings › Personal › Aster's machine › "
              "Forget this machine.")
    return 0


async def _stop_runs(config, state, err):
    """Before forgetting the pairing: every open confirm answered no and every Aster run aborted, as a revoke does (a
    job whose sessions.create's answer never came is found by its session label first). A run the gateway cannot
    abort now, or a label it cannot look up, is kept in state.json and stopped when a paired bridge next runs."""
    link = GatewayLink.from_config(config)
    runtime = OpenClawRuntime(link, state, emit=lambda event: None, config=config)
    link.start()
    try:
        if not await link.wait_connected(GATEWAY_WAIT_SEC):
            _say(err, "The gateway did not answer: open runs are aborted when a paired bridge next runs.")
        await runtime.revoke()
    finally:
        await link.close()


# -- selftest ----------------------------------------------------------------------------------------------------------

class _Checks:
    def __init__(self, out):
        self.out, self.failed = out, False

    def add(self, name, status, detail):
        self.failed = self.failed or status == "FAIL"
        _say(self.out, f"{name:<{STATUS_WIDTH}} {status:<4} {detail}")


async def _selftest(config, state, args, out, environ):
    checks = _Checks(out)
    http = ln.LaneHTTP.from_config(config)
    link = hello = None
    try:
        try:
            read_gateway_token(config.gateway_token_file)
            token_problem = None
        except ConfigError as exc:
            token_problem = str(exc)
        if token_problem:
            checks.add("gateway", "FAIL", f"gateway token: {token_problem}")
        else:
            link = GatewayLink.from_config(config)
            link.start()
            if await link.wait_connected(GATEWAY_WAIT_SEC):
                hello = link.hello
                checks.add("gateway", "ok", f"{config.gateway_url} · protocol {hello.protocol} · OpenClaw "
                                            f"{hello.server_version or '(version not given)'}")
            else:
                checks.add("gateway", "FAIL", f"{config.gateway_url}: {link.last_error or 'no answer'}")
        _gateway_checks(checks, hello, quick=args.quick)
        if hello is not None:
            try:
                await link.request("question.list", pk.question_list_params(), timeout=10)
                checks.add("questions", "ok", "question.list answered")
            except GatewayError as exc:
                checks.add("questions", "FAIL", str(exc))
        else:
            checks.add("questions", "skip", "no gateway")
        if not args.quick:
            _loopback_check(checks, config)
            await _lane_check(checks, config, http)
        await _paired_check(checks, state, http, quick=args.quick)
        if args.job:
            checks.add("echo job", *await _echo_job(config, link, hello))
        if args.sites:
            checks.add("sites", *await asyncio.to_thread(_sites, environ))
    finally:
        if link is not None:
            await link.close()
    return 1 if checks.failed else 0


def _gateway_checks(checks, hello, *, quick):
    if hello is None:
        checks.add("scopes", "skip", "no gateway")
        checks.add("methods", "skip", "no gateway")
        if not quick:
            checks.add("events", "skip", "no gateway")
        return
    granted = ", ".join(scope.split(".", 1)[1] for scope in pk.CONNECT_SCOPES if scope in hello.scopes) or "none"
    if hello.missing_scopes:
        checks.add("scopes", "FAIL", "not granted: " + ", ".join(hello.missing_scopes))
    elif not hello.admin:
        checks.add("scopes", "warn", f"{granted} (no admin: no cron pause on a stop, no incognito sessions)")
    else:
        checks.add("scopes", "ok", granted)
    if hello.protocol != pk.PROTOCOL_VERSION:
        checks.add("methods", "FAIL", f"protocol {hello.protocol}, not {pk.PROTOCOL_VERSION}")
    elif hello.missing_methods:  # features.methods is conservative discovery: tried anyway (the questions line calls)
        checks.add("methods", "warn", "not listed (tried anyway): " + ", ".join(hello.missing_methods))
    else:
        checks.add("methods", "ok", f"all {len(pk.REQUIRED_METHODS)} the bridge needs")
    if not quick:
        names = cut(f"{len(hello.events)} names: " + ", ".join(one_line(name)[:60] for name in hello.events), 100)
        if "chat" in hello.events:
            checks.add("events", "ok", names)
        else:
            checks.add("events", "warn", f"no chat events listed · {names}")


def _loopback_check(checks, config):
    port = urlsplit(config.gateway_url).port
    found = gateway_listeners(port)
    if found is None:
        checks.add("loopback", "skip", "no /proc/net/tcp here (not Linux)")
    elif not found:
        checks.add("loopback", "FAIL", f"nothing listens on {port}")
    elif all(ipaddress.ip_address(address).is_loopback for address in found):
        checks.add("loopback", "ok", f"{port} bound to {', '.join(sorted(set(found)))} only")
    else:
        outside = sorted({address for address in found if not ipaddress.ip_address(address).is_loopback})
        checks.add("loopback", "FAIL", f"{port} is bound beyond loopback: {', '.join(outside)}")


async def _lane_check(checks, config, http):
    try:
        await http.probe()
    except ln.LaneError as exc:
        checks.add("aster-api", "FAIL", f"{config.api_base}: {ln.LANE_MISSING if exc.lane_missing else exc}")
    else:
        checks.add("aster-api", "ok", f"{config.api_base} · hands lane on")


async def _paired_check(checks, state, http, *, quick=False):
    """An empty events batch with the token: aster-api checks the token and answers. It leaves the running bridge's
    heartbeat and inbox cursor alone (no heartbeat that could hide its own, no inbox poll that would move its cursor),
    but it does count as hearing from the bridge: aster-api notes the bridge as heard now and moves its stalled jobs
    back to running or needs_you, so a self-test while the daemon is down makes those jobs look alive on the phone for
    up to another 90 s (clocks.stalledAfterSec).

    In --quick (the nightly updater, B18) a problem here is a warning, never a failure: the lane switched off or not
    deployed, aster-api out of reach or failing, the machine unpaired or revoked are aster-api's side, which an
    OpenClaw update cannot break, and failing on them would roll a good update back every night they last."""
    problem = "warn" if quick else "FAIL"
    if not state.token:
        checks.add("paired", problem, SAY_UNPAIRED.lower())
        return
    started = time.monotonic()
    try:
        await http.post_events(state.token, [])
    except ln.LaneError as exc:
        if exc.revoked:
            detail = "the phone removed or replaced this machine: run aster-bridge pair"
        elif exc.unknown:
            detail = "aster-api does not know this machine: run aster-bridge pair"
        elif exc.lane_missing:
            detail = ln.LANE_MISSING
        else:
            detail = str(exc)
        checks.add("paired", problem, detail)
        return
    checks.add("paired", "ok", f"{state.name} ({state.bridge_id}) · answered in {time.monotonic() - started:.1f} s")


async def _echo_job(config, link, hello):
    """One tiny job through the real runtime on the real gateway, with a throwaway state: started, the first STEP,
    the ASTER_RESULT, and whether tool events arrived. Its events stay here; nothing goes to aster-api."""
    if hello is None or not link.accepting_jobs:
        return "FAIL", "no gateway that takes jobs"
    job_id = "j_" + secrets.token_hex(8)
    posted, tool_keys = [], []

    def on_event(event):
        payload = event.payload if isinstance(event.payload, dict) else {}
        if event.name == "session.tool" or (event.name == "agent" and payload.get("stream") == "tool"):
            tool_keys.append(payload.get("sessionKey"))

    link.on_event(on_event)
    with tempfile.TemporaryDirectory(prefix="aster-selftest-") as folder:
        echo = dataclasses.replace(config, state_path=os.path.join(folder, "state.json"))
        runtime = OpenClawRuntime(link, BridgeState(echo.state_path), emit=posted.append, config=echo)
        runtime.reconcile_halted(False)  # a throwaway state of its own, with no lane to wait for
        local = datetime.now().astimezone()
        body = {"no": 0, "request": ECHO_REQUEST, "label": ECHO_LABEL, "understood": "Echo test", "kind": "lookup",
                "heard": [], "context": {"timezone": "Europe/London", "local": local.isoformat(timespec="seconds"),
                                         "city": None},
                "limits": {"softSec": 20, "wrapSec": 45, "hardSec": 60, "extended": False}, "offRecord": False}
        started_at, times, key, terminal = time.monotonic(), {}, None, None
        await runtime.apply_page([{"seq": 1, "jobId": job_id, "type": "job", "at": None, "body": body}])
        runtime.start()
        try:
            while terminal is None and time.monotonic() - started_at < JOB_WAIT_SEC:
                job = runtime.jobs.get(job_id)
                key = job.key if job is not None and job.key else key
                for event in posted:
                    times.setdefault(event["type"], time.monotonic() - started_at)
                    if event["type"] in ("result", "failed", "cancelled"):
                        terminal = event
                await asyncio.sleep(0.1)
        finally:
            await runtime.close()
    if terminal is None:
        return "FAIL", f"no result within {JOB_WAIT_SEC:.0f} s ({session_label(job_id, ECHO_LABEL)})"
    if terminal["type"] != "result":
        reason = terminal["body"].get("code") or terminal["body"].get("by") or terminal["type"]
        return "FAIL", f"the job ended {terminal['type']} ({reason})"
    steps = ("started", "progress", "result")
    parts = [f"{label} {times[kind]:.1f} s" if isinstance(times.get(kind), float) else f"{label} -"
             for label, kind in zip(("started", "first STEP", "ASTER_RESULT"), steps)]
    seen = key is not None and key in tool_keys
    parts.append("tool events seen" if seen else "no tool events (check the tool-events cap)")
    return ("ok" if seen and all(isinstance(times.get(kind), float) for kind in steps) else "warn"), " · ".join(parts)


def _sites(environ):
    """check B on this machine: each search in a fresh headless Chrome (its own temporary profile, no accounts, no
    model), read from the DOM Chrome dumps. A challenge page is an answer, not a failure."""
    chrome = next((path for path in (shutil.which(name, path=environ.get("PATH") or os.defpath)
                                     for name in CHROME_NAMES) if path), None)
    if chrome is None:
        return "FAIL", "google-chrome is not installed (machine-setup.sh installs it)"
    urls = site_urls(date.today() + timedelta(days=SITES_DAYS_AHEAD))
    verdicts = [(name, _load_site(chrome, urls[site], environ)) for site, name in SITES]
    status = "FAIL" if all(verdict == "error" for _, verdict in verdicts) else "ok"
    return status, " · ".join(f"{name}: {verdict}" for name, verdict in verdicts)


def _load_site(chrome, url, environ):
    with tempfile.TemporaryDirectory(prefix="aster-sites-") as profile:
        argv = [chrome, "--headless=new", "--disable-gpu", "--no-first-run", "--no-default-browser-check",
                f"--user-data-dir={profile}", "--lang=en-GB", "--window-size=1366,1600",
                f"--virtual-time-budget={SITE_BUDGET_MS}", "--dump-dom", url]
        env = {"PATH": environ.get("PATH") or os.defpath, "HOME": profile, "LANG": "en_GB.UTF-8"}
        try:
            done = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, timeout=SITE_TIMEOUT_SEC,
                                  env=env, check=False)
        except (OSError, subprocess.SubprocessError):
            return "error"
    if not done.stdout:
        return "error"
    return read_page(done.stdout.decode("utf-8", "replace"))


# -- main --------------------------------------------------------------------------------------------------------------

def build_parser():
    parser = argparse.ArgumentParser(prog="aster-bridge", description=(
        "The bridge between aster-api's hands lane and OpenClaw on Aster's machine. Run it as the aster-bridge user: "
        "sudo -u aster-bridge aster-bridge <command>."))
    commands = parser.add_subparsers(dest="command", required=True, metavar="command")
    commands.add_parser("run", help="the bridge itself (systemd runs it)")
    pair = commands.add_parser("pair", help="pair this machine with Aster: prints a code and four words for the phone")
    pair.add_argument("--name", type=_machine_name, default=ln.DEFAULT_NAME,
                      help=f"the name the phone shows (default {ln.DEFAULT_NAME})")
    commands.add_parser("status", help="paired? open jobs, the outbox, the last inbox poll (exit 0 only when paired)")
    selftest = commands.add_parser("selftest", help="check the gateway, aster-api and the pairing, one line each")
    selftest.add_argument("--quick", action="store_true",
                          help="gateway, scopes, methods, one question.list and the pairing only (the nightly update); "
                               "aster-api's side only warns")
    selftest.add_argument("--job", action="store_true", help="also run a tiny echo job (a few cents of model use)")
    selftest.add_argument("--sites", action="store_true",
                          help="also load Google Flights and Skyscanner in a fresh headless Chrome (check B)")
    commands.add_parser("unpair", help="forget the pairing on this machine (then remove it on the phone)")
    return parser


def main(argv=None, *, environ=None, out=None, err=None):
    """The command line. environ, out and err default to the process's own (tests pass theirs)."""
    out = sys.stdout if out is None else out
    err = sys.stderr if err is None else err
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command == "selftest" and args.quick and (args.job or args.sites):
        parser.error("--quick runs the quick checks only: use --job or --sites without it")
    if args.command in ROOT_REFUSED and _as_root():
        given = shlex.join(sys.argv[1:] if argv is None else argv)
        _say(err, f"aster-bridge {args.command}: not as root. It would leave a state.json (and its lock) that only root "
                  f"can read, and the bridge service could not start. Run it as the bridge's user: "
                  f"sudo -u aster-bridge aster-bridge {given}")
        return 1
    try:
        config = load_config(environ)
    except ConfigError as exc:
        _say(err, f"aster-bridge: {exc}")
        return 1
    logger = logging.getLogger("aster_bridge")
    handler = logging.StreamHandler(err)
    handler.setFormatter(logging.Formatter("%(levelname)s %(message)s"))
    saved = (logger.level, logger.propagate)
    level = (logging.DEBUG if config.log_level == "debug" else logging.INFO) if args.command == "run" \
        else logging.WARNING
    logger.addHandler(handler)
    logger.setLevel(level)
    logger.propagate = False
    try:
        return _command(args, config, out, err, dict(os.environ if environ is None else environ))
    finally:
        logger.removeHandler(handler)
        logger.setLevel(saved[0])
        logger.propagate = saved[1]


def _command(args, config, out, err, environ):
    try:
        state = BridgeState.load(config.state_path)
    except StateError as exc:
        _say(err, f"aster-bridge: {exc}")
        return 1
    if args.command == "status":
        return _status(config, state, out)
    if args.command == "selftest":
        return asyncio.run(_selftest(config, state, args, out, environ))
    try:
        lock = _take_lock(config.state_path)
    except OSError as exc:
        _say(err, f"aster-bridge: the lock beside {config.state_path} could not be taken ({type(exc).__name__})")
        return 1
    if lock is None:
        _say(err, f"Another aster-bridge run is using {config.state_path}." if args.command == "run"
             else SAY_STOPPED)
        return 1
    try:
        if args.command == "run":
            return asyncio.run(_run(config, state, err))
        if args.command == "pair":
            return asyncio.run(_pair(config, state, args.name, out, err))
        return asyncio.run(_unpair(config, state, out, err))
    finally:
        os.close(lock)


if __name__ == "__main__":
    sys.exit(main())
