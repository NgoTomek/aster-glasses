"""The bridge's client for aster-api's hands lane (design §4.8; WIRE.md §1, §5, §8, §9): pairing, the inbox
long-poll, the events outbox, the heartbeat and the busy flag.

- HTTP: the standard library (urllib.request in asyncio.to_thread) with JSON bodies, the companion's Origin
  (ASTER_ORIGIN) on every call and the bridge token in X-Aster-Bridge on every call but pair start. No proxy is used
  and no redirect followed, so the token goes to aster-api only. It never reaches a log, an error or a warning:
  errors name the route, the HTTP status and the lane's error code. A stop (SIGTERM) shuts the open sockets down
  (LaneHTTP.close), so the process ends in about a second even while the inbox long-poll waits on aster-api.
- Lane missing (WIRE.md §1): 404 not_found, 401 auth_required and 403 invalid_token mean aster-api has no hands lane
  yet. The bridge keeps its token and tries again with backoff (1, 2, 4 ... 30 s). Only 401 bridge_revoked unpairs
  it: every open confirm is answered no, every Aster run aborted (one that cannot be now stays in stopKeys, aborted
  when a paired bridge next runs; a job whose sessions.create's answer never came is found by its session label, kept
  in stopLabels while it cannot be), the token forgotten, and the lane ends with exit status 3 (the unit's
  RestartPreventExitStatus=3 keeps the bridge stopped until it is paired again). Pairing again over a pairing with
  open jobs keeps their runs (stopKeys, stopLabels) the same way, so they never go on unsupervised. 401
  bridge_unknown (aster-api does not know this token) is retried and logged, never acted on: forgetting the token for
  it could unpair the machine over a passing fault.
- Inbox: GET /api/bridge/inbox?after=<cursor>&wait=25, with a 35 s HTTP timeout. A page goes to the runtime in seq
  order, each seq once (a page may repeat what an earlier poll applied), then the reply's halted flag (the truth the
  bridge reconciles to), and only then is the cursor saved, so a crash while applying asks for the same page again.
  The next poll's `after` is what aster-api counts as applied: stop everything voids only approvals above it. Until
  the first poll after a start is answered, the polls ask with wait 0: the runtime starts no job, applies no decision
  and allows nothing on its own until it has that reply's halted flag (a stop_all may be waiting).
- A newly paired machine starts its inbox at fromSeq, the lane's down cursor when the phone approved it, which the
  approved pair poll reply carries (WIRE.md §5): pairing saves it as the cursor with the token, and the daemon's first
  poll is an ordinary one from there. aster-api serves nothing at or below it, so nothing from before the pairing
  replays (an old job would start again on the new machine, an old stop_all would abort his running sessions), and a
  job the phone creates between the approve and that first poll is on its first page. Only a reply without fromSeq
  (a server without it) falls back to the head poll: one poll with `after` above any seq and wait 0, answered with
  downSeq, which skips whatever came between the approve and it.
- Outbox: the runtime's up events wait in state.json (state.py keeps at most 500, the oldest progress dropped first),
  go out at most once a second in batches of up to 20, and are retried until aster-api has handled them (it dedupes
  by id), so results survive an aster-api outage and a bridge restart. A batch refused 400 or 413 goes out one event at
  a time and each refused event is dropped with a log line: one bad event never blocks the outbox. The reply's
  `closed` lists jobs aster-api already closed; each one the runtime still runs gets a cancel, as if from the phone.
- Heartbeat: every 20 s, and soon after the gateway's status changes (the phone shows the machine online only after
  a heartbeat that says the gateway is up): the gateway's state, versions, running and queued counts, admin, the
  nightly updater's status file and up to 5 warnings of 80 characters or fewer.
- Lane loss (critique B5): once no inbox poll has been answered for 60 s, the runtime's lane_lost() runs on every tick
  until one is: open confirms fail closed, and jobs keep running.
- Busy flag: /run/aster-bridge/busy exists while the runtime has an open job; the nightly updater waits for it.

Every interval is a LaneTiming field, and the clock and the sleep are injected, so tests run without waiting.
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import http.client
import json
import logging
import os
import re
import secrets
import socket
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone

from . import VERSION
from .gateway import Backoff
from .jobtext import cut, one_line, utc_ms
from .state import OUTBOX_BATCH

log = logging.getLogger(__name__)

EXIT_UNPAIRED = 3  # aster-bridge.service: RestartPreventExitStatus=3
DEFAULT_NAME = "aster-machine"
LANE_MISSING = "aster-api has no hands lane yet (needs the next server deploy)"
STOPPING = "the bridge is stopping"  # LaneError's reason for a call that close() ended or refused
HEAD_AFTER = 9_007_199_254_740_991  # above any seq (the largest number aster-api takes in a query): the head poll
START_AT_HEAD = "startAtHead"  # state.json: the head poll after a pairing without fromSeq is still to do
LANE_STATE = "lane"  # state.json: the last answered inbox poll and the gateway's status then (aster-bridge status)
STOP_KEYS = "stopKeys"  # state.json: Aster sessions still to abort (openclaw_runtime.stop_keys reads them)
STOP_LABELS = "stopLabels"  # state.json: labels of sessions to look up and stop (openclaw_runtime.stop_labels)
RUN_IDS_KEPT = 20
REPLY_MAX = 4 * 1024 * 1024
ERROR_BODY_MAX = 64 * 1024
WARNINGS_MAX, WARNING_MAX = 5, 80  # WIRE.md limits.bridge
UPDATE_CODES = ("ok", "rolled_back", "rolled_back_bridge", "failed")  # WIRE.md §5 heartbeat update
GATEWAY_STATES = ("up", "down", "incompatible")
_CODE = re.compile(r"[a-z0-9_]{1,60}")
_MISSING = frozenset({(404, "not_found"), (404, None), (401, "auth_required"), (403, "invalid_token")})


class LaneError(Exception):
    """A lane call that did not succeed. status is None when aster-api was not reached (reason says why); code is the
    lane's error code from the reply, or None. str() never holds a token or a body."""

    def __init__(self, route, status=None, code=None, *, reason=None, retry_after=None):
        self.route, self.status, self.code = route, status, code
        self.reason, self.retry_after = reason, retry_after
        if status is None:
            text = f"{route}: aster-api not reachable ({reason or 'no answer'})"
        else:
            text = f"{route}: {status} {code or 'error'}"
        super().__init__(text)

    @property
    def reached(self):
        return self.status is not None

    @property
    def revoked(self):
        """401 bridge_revoked: the phone removed or replaced this machine."""
        return self.status == 401 and self.code == "bridge_revoked"

    @property
    def unknown(self):
        """401 bridge_unknown: aster-api does not know this token."""
        return self.status == 401 and self.code == "bridge_unknown"

    @property
    def lane_missing(self):
        """What a server without the hands lane (or with it switched off) answers (WIRE.md §1)."""
        return (self.status, self.code) in _MISSING

    @property
    def refused(self):
        """aster-api refused the request itself (400, 413): it is never sent again as it is."""
        return self.status in (400, 413)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None  # urllib then raises the 3xx as an HTTPError: the token never follows a redirect


class _Sockets:
    """The sockets of the lane's calls in flight, one per worker thread. close() shuts each one down, and any socket a
    call opens after it, so a call blocked on aster-api (the inbox long-poll holds up to 25 s) ends at once. SIGTERM
    then ends the bridge in about a second: asyncio.run() otherwise waits for the thread that holds the poll."""

    def __init__(self):
        self._lock = threading.Lock()
        self._open = {}
        self.closed = False

    def opened(self, sock):
        with self._lock:
            if not self.closed:
                self._open[threading.get_ident()] = sock
                return
        _shut(sock)  # close() came first: this call ends now

    def done(self):
        with self._lock:
            self._open.pop(threading.get_ident(), None)

    def close(self):
        with self._lock:
            self.closed = True
            open_now = list(self._open.values())
            self._open.clear()
        for sock in open_now:
            _shut(sock)


def _shut(sock):
    try:
        socket.socket.shutdown(sock, socket.SHUT_RDWR)  # the plain socket's shutdown, also under TLS: a blocked read ends
    except (OSError, TypeError, ValueError):
        pass


def _tracked(base, sockets):
    """An http.client connection class whose socket `sockets` knows from the moment it is connected."""

    class Tracked(base):
        def connect(self):
            super().connect()
            sockets.opened(self.sock)

    Tracked.__name__ = Tracked.__qualname__ = "Tracked" + base.__name__
    return Tracked


class _HTTPHandler(urllib.request.HTTPHandler):
    def __init__(self, sockets):
        super().__init__()
        self._connection = _tracked(http.client.HTTPConnection, sockets)

    def do_open(self, http_class, req, **kwargs):
        return super().do_open(self._connection, req, **kwargs)


class _HTTPSHandler(urllib.request.HTTPSHandler):
    def __init__(self, sockets):
        super().__init__()
        self._connection = _tracked(http.client.HTTPSConnection, sockets)

    def do_open(self, http_class, req, **kwargs):
        return super().do_open(self._connection, req, **kwargs)


class LaneHTTP:
    """The bridge routes of aster-api (WIRE.md §5). Each call returns the reply's JSON object or raises LaneError.
    close() ends the calls in flight at once and refuses new ones (the daemon's stop)."""

    def __init__(self, api_base, origin, *, timeout=15.0, inbox_margin=10.0):
        self.api_base, self.origin = api_base.rstrip("/"), origin
        self.timeout, self.inbox_margin = timeout, inbox_margin
        self._sockets = _Sockets()
        handlers = [urllib.request.ProxyHandler({}), _NoRedirect(), _HTTPHandler(self._sockets)]
        if hasattr(http.client, "HTTPSConnection"):
            handlers.append(_HTTPSHandler(self._sockets))
        self._opener = urllib.request.build_opener(*handlers)

    def close(self):
        """Shut down the sockets of the calls in flight (each raises LaneError, not reached) and refuse new calls."""
        self._sockets.close()

    @classmethod
    def from_config(cls, config, **kwargs):
        return cls(config.api_base, config.origin, **kwargs)

    async def pair_start(self, name, runtime, version, token_hash):
        body = {"name": name, "runtime": runtime, "version": version, "tokenHash": token_hash}
        return await self._call("pair_start", "POST", "/api/bridge/pair/start", body=body)

    async def pair_poll(self, token, code):
        return await self._call("pair_poll", "POST", "/api/bridge/pair/poll", token=token, body={"code": code})

    async def inbox(self, token, after, wait):
        query = urllib.parse.urlencode({"after": after, "wait": wait})
        return await self._call("inbox", "GET", "/api/bridge/inbox?" + query, token=token,
                                timeout=wait + self.inbox_margin)

    async def post_events(self, token, events):
        return await self._call("events", "POST", "/api/bridge/events", token=token, body={"events": events})

    async def heartbeat(self, token, body):
        return await self._call("heartbeat", "POST", "/api/bridge/heartbeat", token=token, body=body)

    async def probe(self):
        """Whether aster-api has the hands lane: an inbox poll without a token, which the lane answers 401
        bridge_unknown. Returns when it does; raises LaneError otherwise (lane_missing when there is no lane)."""
        try:
            await self._call("probe", "GET", "/api/bridge/inbox?after=0&wait=0")
        except LaneError as exc:
            if exc.unknown:
                return
            raise
        raise LaneError("probe", 200, "unexpected")

    async def _call(self, route, method, path, *, token=None, body=None, timeout=None):
        return await asyncio.to_thread(self._send, route, method, path, token, body,
                                       self.timeout if timeout is None else timeout)

    def _send(self, route, method, path, token, body, timeout):
        if self._sockets.closed:
            raise LaneError(route, reason=STOPPING)
        headers = {"Origin": self.origin, "Accept": "application/json", "User-Agent": f"aster-bridge/{VERSION}"}
        data = None
        if body is not None:
            data = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            headers["Content-Type"] = "application/json"
        if token is not None:
            headers["X-Aster-Bridge"] = token
        request = urllib.request.Request(self.api_base + path, data=data, headers=headers, method=method)
        try:
            with self._opener.open(request, timeout=timeout) as response:
                status, raw = response.status, response.read(REPLY_MAX + 1)
        except urllib.error.HTTPError as exc:
            raise _refusal(route, exc) from None
        except (urllib.error.URLError, OSError, http.client.HTTPException, ValueError) as exc:
            raise LaneError(route, reason=STOPPING if self._sockets.closed else _reason(exc)) from None
        finally:
            self._sockets.done()
        if len(raw) > REPLY_MAX:
            raise LaneError(route, status, "reply_too_large")
        try:
            reply = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError, RecursionError):
            raise LaneError(route, status, "bad_reply") from None
        if not isinstance(reply, dict):
            raise LaneError(route, status, "bad_reply")
        return reply


def _refusal(route, exc):
    code = None
    try:
        error = json.loads(exc.read(ERROR_BODY_MAX).decode("utf-8")).get("error")
        if isinstance(error, dict) and isinstance(error.get("code"), str) and _CODE.fullmatch(error["code"]):
            code = error["code"]
    except Exception:  # not the lane's JSON envelope (a proxy's page): no code
        pass
    retry_after = None
    value = exc.headers.get("Retry-After") if exc.headers is not None else None
    if isinstance(value, str) and value.strip().isdigit():
        retry_after = int(value.strip())
    try:
        exc.close()
    except Exception:
        pass
    return LaneError(route, exc.code, code, retry_after=retry_after)


def _reason(exc):
    reason = getattr(exc, "reason", exc)
    if isinstance(reason, (socket.timeout, TimeoutError)):
        return "timed out"
    if isinstance(reason, ConnectionRefusedError):
        return "connection refused"
    if isinstance(reason, socket.gaierror):
        return "name not resolved"
    if isinstance(reason, OSError) and reason.strerror:
        return cut(one_line(reason.strerror).lower(), 60) or type(reason).__name__
    if isinstance(reason, str) and reason:
        return cut(one_line(reason), 60) or "error"
    return type(reason).__name__


# -- tokens and pairing ------------------------------------------------------------------------------------------------

def new_token():
    """The bridge's own token: 32 random bytes in base64url without padding, 43 characters (WIRE.md §2)."""
    return base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=").decode("ascii")


def token_hash(token):
    """What aster-api keeps instead of the token: the lowercase hex SHA-256 of its ASCII text."""
    return hashlib.sha256(token.encode("ascii")).hexdigest()


def format_code(code):
    """ "482913" -> "482 913", as the terminal shows it for typing on the phone."""
    return f"{code[:3]} {code[3:]}" if isinstance(code, str) and len(code) == 6 else str(code)


class PairingFailed(Exception):
    """The pairing ended without an Approve. reason: declined (on the phone), expired (the code ran out) or refused
    (aster-api did not take this machine's token)."""

    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


def keep_runs_to_stop(state):
    """Before a pairing is forgotten: the OpenClaw session of every started job goes to state.json's stopKeys, its open
    questions and approvals still to answer no ("items": true), and the session label of every job whose
    sessions.create went out but whose answer never came (createSent and no key: its run may be going) to stopLabels.
    The next runtime that reaches the gateway looks each label up, answers the open items no, then aborts the run, as
    it does for what a stop or a revoke could not finish (openclaw_runtime's stop keys and labels). Forgetting the job
    records alone would leave those runs going on unsupervised, an open confirm left to OpenClaw's own expiry. A job
    whose create never went out never reached OpenClaw: nothing to stop. Returns how many jobs it kept."""
    kept = state.extra.get(STOP_KEYS)
    kept = dict(kept) if isinstance(kept, dict) else {}
    labels = state.extra.get(STOP_LABELS)
    labels = [label for label in labels if isinstance(label, str) and label] if isinstance(labels, list) else []
    added = 0
    for record in state.jobs.values():
        if not isinstance(record, dict):
            continue
        key, label = record.get("key"), record.get("sessionLabel")
        if isinstance(key, str) and key:
            runs = record.get("runIds") if isinstance(record.get("runIds"), list) else []
            before = kept.get(key) if isinstance(kept.get(key), dict) else {}
            known = before.get("runIds") if isinstance(before.get("runIds"), list) else []
            merged = list(dict.fromkeys(run for run in known + runs if isinstance(run, str)))
            kept[key] = {"runIds": merged[-RUN_IDS_KEPT:], "items": True}
            added += 1
        elif record.get("createSent") is True and isinstance(label, str) and label:
            if label not in labels:
                labels.append(label)
            added += 1
    if kept:
        state.extra[STOP_KEYS] = kept
    if labels:
        state.extra[STOP_LABELS] = labels
    return added


async def pair_machine(http, state, *, name, runtime, on_code, version=VERSION, poll_interval=2.0,
                       clock=time.monotonic, sleep=asyncio.sleep):
    """Pair this machine (WIRE.md §5). A new token, whose hash alone goes to pair start; the code and the four words
    through on_code(code, words, expires_in); then pair poll with the token itself until the phone approves, declines
    or the code expires. On Approve the token, bridge id and name go into state.json, the old pairing's jobs, outbox
    and cursor are forgotten (a stop's halt and paused cron stay, and the old jobs' runs go to stopKeys or stopLabels:
    the next run stops them, keep_runs_to_stop), and the approved reply's fromSeq is saved as the inbox cursor with the
    token, before any inbox poll: the daemon's first poll asks from it. A reply without a fromSeq (None, missing, or
    not a whole number of 0 or more) falls back to the head poll, made here and, if it fails, by the daemon first.
    Returns the bridge id; raises PairingFailed, or LaneError when pair start fails (lane missing, aster-api out of
    reach)."""
    token = new_token()
    started = await http.pair_start(name, runtime, version, token_hash(token))
    code, words, expires = started.get("code"), started.get("words"), started.get("expiresIn")
    if not (isinstance(code, str) and isinstance(words, str)):
        raise LaneError("pair_start", 200, "bad_reply")
    if not isinstance(expires, int) or isinstance(expires, bool) or not 0 < expires <= 3600:
        expires = 600
    on_code(code, words, expires)
    deadline = clock() + expires + 5
    while True:
        if clock() > deadline:
            raise PairingFailed("expired")
        await sleep(poll_interval)
        try:
            reply = await http.pair_poll(token, code)
        except LaneError as exc:
            if exc.status == 404 and exc.code == "pairing_not_found":
                raise PairingFailed("expired") from None
            if exc.status == 401:
                raise PairingFailed("refused") from None
            log.info("pairing: %s; asking again", exc)
            if exc.retry_after:
                await sleep(min(float(exc.retry_after), 60.0))
            continue
        status = reply.get("status")
        if status == "approved" and isinstance(reply.get("bridgeId"), str):
            bridge_id, from_seq = reply["bridgeId"], reply.get("fromSeq")
            break
        if status in ("declined", "expired"):
            raise PairingFailed(status)
    left = keep_runs_to_stop(state)
    if left:
        log.warning("the previous pairing had %d job(s) on OpenClaw: when the bridge next runs, it answers their open "
                    "confirms no and stops their runs", left)
    state.forget_pairing()
    state.token, state.bridge_id, state.name = token, bridge_id, name
    state.extra.pop(LANE_STATE, None)
    at_head = not _seq(from_seq)
    if at_head:  # a server without fromSeq: the head poll sets the cursor
        state.extra[START_AT_HEAD] = True
    else:  # where aster-api starts this bridge's inbox: nothing at or below it is served (WIRE.md §5)
        state.inbox_cursor = from_seq
        state.extra.pop(START_AT_HEAD, None)
    state.save()
    log.info("paired as %s (%s)", one_line(name), bridge_id)
    if at_head:
        log.info("aster-api's approval names no fromSeq: the inbox starts at the lane's head")
        try:
            await start_at_head(http, state)
        except LaneError as exc:
            log.info("the head poll after pairing: %s; the bridge makes it when it runs", exc)
    return bridge_id


async def start_at_head(http, state):
    """The head poll, for a pairing whose approved reply had no fromSeq: `after` above any seq with wait 0, so aster-api
    answers at once with no events and next = downSeq. The cursor starts there and the flag goes. Returns the reply (its
    halted flag still counts)."""
    reply = await http.inbox(state.token, HEAD_AFTER, 0)
    head = reply.get("next")
    if not _seq(head):
        raise LaneError("inbox", 200, "bad_reply")
    state.inbox_cursor = head
    state.extra.pop(START_AT_HEAD, None)
    state.save()
    return reply


# -- pure helpers ------------------------------------------------------------------------------------------------------

def page_events(reply, after):
    """The events of an inbox reply to apply: down events with a whole seq above `after`, in seq order, each seq once."""
    events = reply.get("events") if isinstance(reply, dict) else None
    if not isinstance(events, list):
        return []
    usable = sorted((event for event in events if isinstance(event, dict) and _seq(event.get("seq"))
                     and isinstance(event.get("type"), str)), key=lambda event: event["seq"])
    page, seen = [], set()
    for event in usable:
        if event["seq"] > after and event["seq"] not in seen:
            seen.add(event["seq"])
            page.append(event)
    return page


def next_cursor(reply, after, applied):
    """The cursor after a reply: its next (also below `after`: aster-api's downSeq is lower), never below a seq just
    applied; without a usable next, the last applied seq, or `after`."""
    head = reply.get("next") if isinstance(reply, dict) else None
    last = applied[-1]["seq"] if applied else None
    if _seq(head):
        return max(head, last) if last is not None else head
    return last if last is not None else after


def read_update_status(path):
    """(update, updateAt) for the heartbeat from the nightly updater's status file (openclaw-update.sh writes
    "ok <version>", "rolled_back <version>", "rolled_back_bridge <version>", "failed <code>" or "skipped_busy"), with
    the file's time. (None, None) for a missing or unreadable file, skipped_busy, or anything else."""
    try:
        with open(path, "rb") as handle:
            first = handle.read(256).decode("utf-8", "replace").split("\n", 1)[0].strip()
            written = os.fstat(handle.fileno()).st_mtime
    except OSError:
        return None, None
    code = first.split(" ", 1)[0] if first else ""
    if code not in UPDATE_CODES:
        return None, None
    return code, utc_ms(datetime.fromtimestamp(written, timezone.utc))


def _seq(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def _number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


# -- the lane ----------------------------------------------------------------------------------------------------------

@dataclass(frozen=True)
class LaneTiming:
    """The lane's intervals, in seconds (WIRE.md limits.poll, limits.bridge, limits.clocks)."""

    inbox_wait: int = 25  # poll.bridgeWaitMaxSec; the HTTP timeout is this plus LaneHTTP.inbox_margin
    flush_interval: float = 1.0  # bridge.flushMinIntervalSec: at most one events POST a second
    heartbeat_interval: float = 20.0  # clocks.heartbeatSec
    heartbeat_min: float = 3.0  # the soonest heartbeat after the last one, when the gateway's status changed
    lane_loss: float = 60.0  # clocks.laneLossSec: open confirms fail closed after this without an inbox answer
    backoff_initial: float = 1.0
    backoff_max: float = 30.0
    tick: float = 1.0  # the busy flag, lane loss and the outbox are looked at this often


class Lane:
    """The bridge's side of the hands lane, driving a runtime (runtime.py's Runtime surface). run() runs the inbox
    long-poll, the outbox and the heartbeat until stop() or a revoke. poll_inbox(), inbox_round(), flush(), tick() and
    heartbeat() are single steps of those loops, for tests and the self-test."""

    def __init__(self, config, state, http, runtime=None, *, gateway=None, timing=None, clock=time.monotonic,
                 wall=time.time, sleep=asyncio.sleep):
        self.config, self.state, self.http, self.runtime, self.gateway = config, state, http, runtime, gateway
        self.timing = timing or LaneTiming()
        self.clock, self.wall, self._sleep = clock, wall, sleep
        self.exit_status = None
        self._first_poll = True  # until an inbox poll is answered: the runtime waits for that reply's halted flag
        self._inbox_ok_at = clock()
        self._inbox_backoff = Backoff(self.timing.backoff_initial, self.timing.backoff_max)
        self._flush_backoff = Backoff(self.timing.backoff_initial, self.timing.backoff_max)
        self._next_flush = 0.0
        self._last_heartbeat = None
        self._heartbeat_soon = False
        self._busy_written = None
        self._busy_noted = False
        self._lane_lost_noted = False
        self._failures = {}
        self._stopping = False
        self._revoking = False
        self._wake = asyncio.Event()
        self._done = asyncio.Event()
        if gateway is not None and callable(getattr(gateway, "on_status", None)):
            gateway.on_status(self._on_gateway_status)

    # -- what the runtime and the daemon call ---------------------------------------------------------------------------

    def emit(self, event):
        """The runtime's emit: one up event into the outbox (state.json is saved with the runtime's tick)."""
        dropped = self.state.enqueue(event)
        if dropped:
            kinds = ", ".join(sorted({item["type"] for item in dropped}))
            log.warning("outbox full: dropped %d older event(s): %s", len(dropped), kinds)
        self._wake.set()

    def stop(self):
        """End run() (SIGTERM): it returns 0. The lane's calls in flight end at once (LaneHTTP.close), so the process
        need not wait for the inbox long-poll (up to 25 s, with a 35 s timeout)."""
        self._stopping = True
        self._done.set()
        self._close_http()

    def _close_http(self):
        close = getattr(self.http, "close", None)
        if callable(close):
            close()

    def mark_inbox_ok(self):
        """aster-api answered an inbox poll now (lane loss counts from the last such answer)."""
        self._inbox_ok_at = self.clock()
        self._lane_lost_noted = False

    @property
    def lane_down_for(self):
        """Seconds since aster-api last answered an inbox poll."""
        return self.clock() - self._inbox_ok_at

    async def run(self):
        """The lane until stop() or a revoke. Returns the exit status: 0 after stop(), 3 (EXIT_UNPAIRED) when the
        machine is not paired or aster-api revoked its token."""
        if not self.state.token:
            log.warning("not paired: run aster-bridge pair")
            self.exit_status = EXIT_UNPAIRED
            return self.exit_status
        if not self._stopping:
            self.mark_inbox_ok()
            loops = [asyncio.ensure_future(self._forever("inbox", self.inbox_round)),
                     asyncio.ensure_future(self._forever("outbox", self._housekeeping_round)),
                     asyncio.ensure_future(self._forever("heartbeat", self._heartbeat_round))]
            try:
                await self._done.wait()
            finally:
                for task in loops:
                    task.cancel()
                await asyncio.gather(*loops, return_exceptions=True)
        self._close_http()  # after a revoke too: a heartbeat may still be in flight
        self._clear_busy()
        if self.exit_status is None:
            self.exit_status = 0
        return self.exit_status

    # -- the inbox ------------------------------------------------------------------------------------------------------

    async def poll_inbox(self, wait=None):
        """One inbox poll: the page applied in seq order, the halted flag reconciled, then the cursor saved. Raises
        LaneError, or the runtime's own error with the cursor unchanged. Returns the reply."""
        state = self.state
        if state.extra.get(START_AT_HEAD):
            reply = await start_at_head(self.http, state)
            self._answered(reply)
            return reply
        after = state.inbox_cursor
        if wait is None:  # a fresh start asks without waiting: the runtime acts on nothing new until it has the flag
            wait = 0 if self._first_poll else self.timing.inbox_wait
        reply = await self.http.inbox(state.token, after, wait)
        self.mark_inbox_ok()
        page = page_events(reply, after)
        if page:
            await self.runtime.apply_page(page)
        state.inbox_cursor = next_cursor(reply, after, page)
        self._answered(reply)
        return reply

    def _answered(self, reply):
        self.mark_inbox_ok()
        self._first_poll = False
        halted = reply.get("halted")
        if isinstance(halted, bool) and self.runtime is not None:
            self.runtime.reconcile_halted(halted)
        status = getattr(self.gateway, "status", None)
        self.state.extra[LANE_STATE] = {"inboxAt": utc_ms(datetime.fromtimestamp(self.wall(), timezone.utc)),
                                        "gateway": status if status in GATEWAY_STATES else None}
        self._save()

    async def inbox_round(self):
        """One turn of the inbox loop: a poll, then the wait it calls for (a backoff after a failure, retryAfterMs
        when aster-api had no wait slot free). A revoke ends the lane."""
        try:
            reply = await self.poll_inbox()
        except LaneError as exc:
            if exc.revoked:
                await self._revoked()
                return
            await self._sleep(self._failure_delay("inbox", exc, self._inbox_backoff))
            return
        except Exception as exc:  # the runtime failed on a page: the cursor stayed, so the page comes again
            log.warning("an inbox page was not applied (%s); asking for it again", type(exc).__name__)
            await self._sleep(self._inbox_backoff.next())
            return
        self._inbox_backoff.reset()
        self._recovered("inbox")
        retry = reply.get("retryAfterMs")
        if _number(retry) and retry > 0:
            await self._sleep(min(retry / 1000, self.timing.backoff_max))

    # -- the outbox, lane loss and the busy flag ------------------------------------------------------------------------

    async def tick(self):
        """The lane's housekeeping: the busy flag, lane loss (B5), and the outbox when a flush is due."""
        self._update_busy()
        if self.lane_down_for >= self.timing.lane_loss and self.runtime is not None:
            if not self._lane_lost_noted:
                self._lane_lost_noted = True
                log.warning("aster-api has not answered for %d s: open confirms fail closed; jobs keep running",
                            int(self.lane_down_for))
            await self.runtime.lane_lost()
        now = self.clock()
        if self.state.outbox and now >= self._next_flush:
            self._next_flush = now + self.timing.flush_interval
            try:
                await self.flush()
            except LaneError as exc:
                if exc.revoked:
                    await self._revoked()
                    return
                self._next_flush = self.clock() + self._failure_delay("events", exc, self._flush_backoff)
            else:
                self._flush_backoff.reset()
                self._recovered("events")

    async def flush(self):
        """Post the oldest outbox events once (at most 20). True when there was something to post. A batch refused
        400 or 413 goes one event at a time and each refused event is dropped; any other failure raises LaneError
        and keeps the events."""
        batch = self.state.outbox_batch(OUTBOX_BATCH)
        if not batch:
            return False
        try:
            reply = await self.http.post_events(self.state.token, batch)
        except LaneError as exc:
            if not exc.refused:
                raise
            await self._post_one_by_one(batch)
            return True
        await self._handled([event["id"] for event in batch], reply)
        return True

    async def _post_one_by_one(self, batch):
        for event in batch:
            try:
                reply = await self.http.post_events(self.state.token, [event])
            except LaneError as exc:
                if not exc.refused:
                    raise
                log.warning("dropped a %s event aster-api refused (%s)", event["type"], exc.code or exc.status)
                self.state.acknowledge([event["id"]])
                self._save()
                continue
            await self._handled([event["id"]], reply)

    async def _handled(self, ids, reply):
        self.state.acknowledge(ids)
        self._save()
        closed = reply.get("closed") if isinstance(reply, dict) else None
        if isinstance(closed, list) and self.runtime is not None:
            running = getattr(self.runtime, "jobs", None)
            cancels = [{"seq": None, "jobId": job_id, "type": "cancel", "at": None, "body": {}}
                       for job_id in dict.fromkeys(job for job in closed if isinstance(job, str))
                       if not isinstance(running, dict) or job_id in running]
            if cancels:
                log.info("aster-api already closed %d job(s) the machine still runs: stopping them", len(cancels))
                await self.runtime.apply_page(cancels)

    def _update_busy(self):
        busy = bool(getattr(self.runtime, "busy", False))
        if busy == self._busy_written:
            return
        path = self.config.busy_file
        try:
            if busy:
                handle = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
                try:
                    os.write(handle, b"busy\n")
                finally:
                    os.close(handle)
                os.chmod(path, 0o644)
            else:
                _unlink(path)
        except OSError as exc:
            if not self._busy_noted:
                self._busy_noted = True
                log.info("busy flag %s not written (%s): the nightly updater will not see running jobs", path,
                         type(exc).__name__)
            return
        self._busy_written = busy

    def _clear_busy(self):
        try:
            _unlink(self.config.busy_file)
        except OSError:
            pass
        self._busy_written = False

    async def _housekeeping_round(self):
        await self.tick()
        delay = self.timing.tick
        if self.state.outbox:
            delay = min(delay, max(0.0, self._next_flush - self.clock()))
        try:
            await asyncio.wait_for(self._wake.wait(), delay)
        except asyncio.TimeoutError:
            pass
        self._wake.clear()

    # -- the heartbeat --------------------------------------------------------------------------------------------------

    def heartbeat_body(self):
        """The heartbeat (WIRE.md §5): exactly its keys, each always present."""
        gateway = self.gateway
        fields = gateway.heartbeat_fields() if gateway is not None else {}
        lines = list(gateway.warnings()) if gateway is not None else []
        counts = self.runtime.heartbeat_fields() if self.runtime is not None else {}
        update, update_at = read_update_status(self.config.update_status_file)
        warnings = [cut(one_line(line), WARNING_MAX) for line in list(self.config.warnings) + lines]
        version = fields.get("runtimeVersion")
        state = fields.get("gateway")
        return {"version": VERSION, "runtime": self.config.runtime,
                "runtimeVersion": version if isinstance(version, str) else "",
                "gateway": state if state in GATEWAY_STATES else "down",
                "running": _count(counts.get("running")), "queued": _count(counts.get("queued")),
                "admin": fields.get("admin") is True, "update": update, "updateAt": update_at,
                "warnings": [line for line in warnings if line][:WARNINGS_MAX]}

    async def heartbeat(self):
        """Send one heartbeat now. Returns the reply; raises LaneError."""
        self._last_heartbeat = self.clock()
        self._heartbeat_soon = False
        return await self.http.heartbeat(self.state.token, self.heartbeat_body())

    def heartbeat_due(self):
        if self._last_heartbeat is None:
            return True
        since = self.clock() - self._last_heartbeat
        return since >= self.timing.heartbeat_interval or (self._heartbeat_soon and since >= self.timing.heartbeat_min)

    def _on_gateway_status(self, status):
        self._heartbeat_soon = True

    async def _heartbeat_round(self):
        if self.heartbeat_due():
            try:
                await self.heartbeat()
            except LaneError as exc:
                if exc.revoked:
                    await self._revoked()
                    return
                self._note_failure("heartbeat", exc)
            else:
                self._recovered("heartbeat")
        await self._sleep(self.timing.tick)

    # -- revoke and bookkeeping -----------------------------------------------------------------------------------------

    async def _revoked(self):
        """401 bridge_revoked: every open confirm answered no and every Aster run aborted (the runtime), the token
        forgotten, then the lane ends with EXIT_UNPAIRED."""
        if self._revoking:
            return
        self._revoking = True
        log.warning("aster-api says the phone removed or replaced this machine: unpairing it "
                    "(run aster-bridge pair to pair it again)")
        if self.runtime is not None:
            for step in (self.runtime.close, self.runtime.revoke):
                try:
                    await step()
                except Exception as exc:  # the token is forgotten all the same
                    log.warning("while unpairing: %s", type(exc).__name__)
        keep_runs_to_stop(self.state)  # what a failed revoke left: stopped when a paired bridge next runs
        self.state.forget_pairing()
        for key in (LANE_STATE, START_AT_HEAD):
            self.state.extra.pop(key, None)
        self._save()
        self.exit_status = EXIT_UNPAIRED
        self._done.set()

    async def _forever(self, name, step):
        while not self._done.is_set():
            try:
                await step()
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # a daemon goes on; the type names the problem, never job text
                log.warning("%s: %s; going on", name, type(exc).__name__)
                await self._sleep(self.timing.backoff_initial)

    def _failure_delay(self, route, exc, backoff):
        delay = backoff.next()
        if exc.retry_after:
            delay = max(delay, float(exc.retry_after))
        self._note_failure(route, exc)
        return delay

    def _note_failure(self, route, exc):
        if self._done.is_set():
            return  # the lane is ending (stop() ended its calls): nothing to try again
        kind = ("missing" if exc.lane_missing else "unknown" if exc.unknown
                else "unreachable" if not exc.reached else str(exc.status))
        if self._failures.get(route) == kind:
            return  # said already
        self._failures[route] = kind
        if exc.lane_missing:
            log.warning("%s: %s; trying again", route, LANE_MISSING)
        elif exc.unknown:
            log.warning("%s: aster-api does not know this machine's token (pair it again with aster-bridge pair); "
                        "trying again", route)
        else:
            log.warning("%s; trying again", exc)

    def _recovered(self, route):
        if self._failures.pop(route, None) is not None:
            log.info("%s: aster-api answers again", route)

    def _save(self):
        try:
            self.state.save()
        except OSError as exc:
            log.warning("state.json could not be saved: %s", type(exc).__name__)


def _count(value):
    return value if isinstance(value, int) and not isinstance(value, bool) and value >= 0 else 0


def _unlink(path):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
