"""The bridge's client for the OpenClaw gateway on loopback (design §4.2): challenge, connect, hello-ok, requests,
events, the tick watchdog and reconnects.

One WebSocket to ws://127.0.0.1:18789, as a trusted local backend client: `gateway-client` in `backend` mode with the
shared gateway token and no device identity.

- Connect: wait up to 15 s for the `connect.challenge` event, send `connect` (protocol_keys.connect_params: exactly
  protocol 4, the operator scopes including the optional operator.admin, caps tool-events, the token), and expect a
  `res` whose payload is hello-ok. The token is read from its file at every connect, so a new token needs no
  restart. It never reaches a log, an error or a warning.
- hello-ok decides what the bridge may do. On another protocol, or without one of protocol_keys.REQUIRED_SCOPES in
  auth.scopes, the gateway is "incompatible": the link stays connected, so stop everything can still list and abort
  runs, but it refuses sessions.create, so jobs stay queued, and the heartbeat says gateway: "incompatible".
  features.methods is conservative discovery, not a complete list (the package README): a REQUIRED_METHODS name it
  leaves out is a heartbeat warning, the bridge tries the call anyway, and a method that is really gone fails on its
  own call. Without operator.admin it reports admin: false and refuses cron.update and incognito sessions (no cron
  pause on a stop, no off-the-record sessions).
- Connect errors: UNAVAILABLE with details.reason "startup-sidecars" and retryable true waits retryAfterMs (500 ms
  without one, clamped to 100-2000 ms, as the package's own helper) and tries again; anything else backs off 1, 2, 4 …
  30 s (the reference client's reconnect defaults). A refusal's structured details.code is kept in the reason
  ("connect refused: INVALID_REQUEST (AUTH_TOKEN_MISMATCH)"); details.pauseReconnect, and PAIRING_REQUIRED,
  DEVICE_IDENTITY_REQUIRED, PROTOCOL_MISMATCH or AUTH_RATE_LIMITED, wait the longest backoff at once. A hello-ok
  resets the backoff.
- Liveness: any received frame counts as activity. No frame for 2 x policy.tickIntervalMs (30 s, so 60 s) closes the
  socket and reconnects (the reference client's tick watch). WebSocket keepalive pings run every 20 s besides.
- Requests: id "<n>:<uuid8>", params checked by protocol_keys.request_frame before they leave, 30 s timeout. The
  first `res` for an id answers the request, even with payload.status "accepted": the bridge never asks for a final
  answer (the reference client waits past "accepted" only for its expectFinal calls). A `res` for an id nobody waits
  for is ignored. A frame larger than the gateway's policy.maxPayload is refused here instead of being sent.
- Events go to on_event listeners. `tick` and `connect.challenge` stay inside the link.

Every interval is a GatewayTiming field, so tests scale them down. websockets is imported when the first socket
opens, so this module imports without it. Only APIs that websockets 16.x (the VM's pin) and 17.x (the Mac's venv)
both have are used: websockets.asyncio.client.connect (its keywords all date from 15.0 or earlier) and the
connection's send, recv and close.

The frames and the handshake follow the published schema of 2026.8.1, 2026.9.34 (extended-stable, which the VM's
updater follows) and 2026.10.7 (the same in all three: protocol 4; protocol_keys.CHECKED_RELEASES). How the gateway
behaves is not verified: the VM self-test and the first jobs settle that (design §15).
"""

from __future__ import annotations

import asyncio
import json
import logging
import math
from dataclasses import dataclass, fields, replace
from typing import NamedTuple, Optional

from . import VERSION
from . import protocol_keys as pk
from .config import ConfigError, read_gateway_token
from .jobtext import cut, one_line

log = logging.getLogger(__name__)

DEFAULT_MAX_SIZE = 26_214_400  # 25 MiB: the reference client's max_size (design §4.2 step 1)
WATCHDOG_TICKS = 2  # no frame for this many tickIntervalMs closes the socket
WATCHDOG_CLOSE_CODE = 4000
BACKOFF_FACTOR = 2
STARTUP_CODE = "UNAVAILABLE"
STARTUP_REASON = "startup-sidecars"
# connect-error-details' details.code values that need a person or time before a retry can work: the longest backoff
# at once, as for details.pauseReconnect, instead of trying again every second (AUTH_RATE_LIMITED would only grow).
PAUSE_DETAIL_CODES = frozenset({"PAIRING_REQUIRED", "DEVICE_IDENTITY_REQUIRED", "PROTOCOL_MISMATCH",
                                "AUTH_RATE_LIMITED"})
ADMIN_SCOPE = "operator.admin"
CRON_METHODS = ("cron.list", "cron.update")
LINK_EVENTS = frozenset({"connect.challenge", "tick"})  # the link's own; never passed to listeners
WARNING_MAX = 80  # WIRE.md limits.bridge.warning
RUNTIME_VERSION_MAX = 40  # WIRE.md limits.bridge.runtimeVersion
CODE_MAX = 40

UP, DOWN, INCOMPATIBLE = "up", "down", "incompatible"


@dataclass(frozen=True)
class GatewayTiming:
    """Every interval of the link, in seconds (design §4.2). Tests scale them down with scaled()."""

    challenge_timeout: float = 15.0  # the wait for connect.challenge (the reference client's challenge timeout)
    request_timeout: float = 30.0  # a request's res, the connect's hello-ok included
    open_timeout: float = 10.0  # the WebSocket opening handshake
    close_timeout: float = 2.0  # the closing handshake, before the socket is dropped
    backoff_initial: float = 1.0  # reconnects: 1, 2, 4 … 30 s (initialMs 1000, multiplier 2, maxMs 30000)
    backoff_max: float = 30.0
    # UNAVAILABLE startup-sidecars: retryAfterMs, else 500 ms, clamped to 100-2000 ms (the package's
    # resolveGatewayStartupRetryAfterMs, startup-unavailable.mjs, the same in 2026.8.1, 2026.9.34 and 2026.10.7)
    startup_retry_default: float = 0.5
    startup_retry_min: float = 0.1
    startup_retry_max: float = 2.0
    default_tick: float = 30.0  # the tick when hello-ok has no policy.tickIntervalMs
    ping_interval: float = 20.0  # WebSocket keepalive (design §4.2 step 6)
    ping_timeout: float = 20.0

    def scaled(self, factor):
        """Every interval times `factor`, except the keepalive pings, which no test depends on."""
        kept = ("ping_interval", "ping_timeout")
        return replace(self, **{item.name: getattr(self, item.name) * factor
                                for item in fields(self) if item.name not in kept})


class Backoff:
    """The reconnect delays: initial, doubling, at most maximum. reset() after a hello-ok."""

    def __init__(self, initial=1.0, maximum=30.0, factor=BACKOFF_FACTOR):
        self.initial, self.maximum, self.factor = initial, maximum, factor
        self._next = initial

    def next(self):
        delay = min(self._next, self.maximum)
        self._next = min(self._next * self.factor, self.maximum)
        return delay

    def reset(self):
        self._next = self.initial


class GatewayEvent(NamedTuple):
    """One event frame for a listener: its name, its payload and the connection's event seq (or None)."""

    name: str
    payload: object
    seq: Optional[int]


class GatewayError(Exception):
    """A request that did not succeed. Messages name the method, codes and reasons, never params or the token."""


class GatewayDown(GatewayError):
    """The link is not connected, or the connection dropped before the answer came."""


class GatewayNotReady(GatewayError):
    """Connected, but this gateway may not be asked this: an incompatible hello-ok, or no operator.admin."""


class GatewayTimeout(GatewayError):
    """No res within the request's timeout."""


class GatewayProtocolError(GatewayError):
    """The gateway answered in a shape this client does not understand."""


class GatewayRefused(GatewayError):
    """The gateway answered res ok:false. str() is the method and the error code only."""

    def __init__(self, method, error):
        error = error if isinstance(error, dict) else {}
        self.method = method
        self.code = _code(error)
        message = error.get("message")
        self.message = one_line(message) if isinstance(message, str) else ""
        self.details = error.get("details") if isinstance(error.get("details"), dict) else None
        self.retryable = error.get("retryable") is True
        retry_after = error.get("retryAfterMs")
        self.retry_after_ms = retry_after if _finite_number(retry_after) and retry_after >= 0 else None
        super().__init__(f"{method} refused: {self.code}")


@dataclass(frozen=True)
class Hello:
    """What hello-ok said (design §4.2 step 4) and what the bridge may do with this gateway."""

    protocol: Optional[int]
    server_version: Optional[str]
    methods: frozenset
    events: tuple
    role: Optional[str]
    scopes: frozenset
    tick_interval_ms: int
    max_payload: int

    @property
    def missing_methods(self):
        """The methods the bridge needs that features.methods leaves out. That list is conservative discovery (the
        package README, 2026.8.1 to 2026.10.7): a method it does not list may still answer, so this is a warning
        (notes), never a gate, and a method that is really gone fails on its own call."""
        return tuple(name for name in pk.REQUIRED_METHODS if name not in self.methods)

    @property
    def missing_scopes(self):
        return tuple(name for name in pk.REQUIRED_SCOPES if name not in self.scopes)

    @property
    def compatible(self):
        """True when the bridge may take jobs: protocol 4 and every required scope (auth.scopes is what the gateway
        granted this connection; features.methods is only discovery, see missing_methods)."""
        return self.protocol == pk.PROTOCOL_VERSION and not self.missing_scopes

    @property
    def admin(self):
        return ADMIN_SCOPE in self.scopes

    @property
    def cron_pause(self):
        """Stop everything may pause OpenClaw's cron jobs: operator.admin. cron.list and cron.update are tried even
        when features.methods does not list them; a refusal is an answer (nothing paused)."""
        return self.admin

    @property
    def incognito(self):
        """An off-the-record job may run as an incognito session (it needs operator.admin)."""
        return self.admin

    def problems(self):
        """Why the bridge takes no jobs here, as heartbeat warnings (80 characters or fewer each)."""
        lines = []
        if self.protocol is None:
            lines.append("hello-ok names no protocol")
        elif self.protocol != pk.PROTOCOL_VERSION:
            lines.append(f"gateway speaks protocol {self.protocol}, not {pk.PROTOCOL_VERSION}")
        if self.missing_scopes:
            lines.append("gateway grants no " + ", ".join(self.missing_scopes))
        return [cut(line, WARNING_MAX) for line in lines]

    def unlisted(self):
        """The methods the bridge calls here that features.methods does not list: the required ones, and with
        operator.admin the cron pair."""
        extra = tuple(name for name in CRON_METHODS if self.admin and name not in self.methods)
        return self.missing_methods + extra

    def notes(self):
        """What the bridge tries although hello-ok did not list it, as heartbeat warnings (80 characters or fewer)."""
        unlisted = self.unlisted()
        return [cut(f"gateway does not list {', '.join(unlisted)} (tried anyway)", WARNING_MAX)] if unlisted else []


def read_hello(payload, *, default_tick_ms=30_000):
    """The Hello in a hello-ok payload. Missing or malformed parts read as absent; nothing here raises but a payload
    that is not hello-ok at all (GatewayProtocolError)."""
    if not isinstance(payload, dict) or payload.get("type") != "hello-ok":
        raise GatewayProtocolError("connect was answered without hello-ok")
    server, features, auth, policy = (_object(payload.get(key)) for key in ("server", "features", "auth", "policy"))
    protocol = payload.get("protocol")
    role = auth.get("role")
    return Hello(
        protocol=protocol if _whole(protocol) else None,
        server_version=_version(server.get("version")),
        methods=frozenset(_names(features.get("methods"))),
        events=tuple(_names(features.get("events"))),
        role=role if isinstance(role, str) else None,
        scopes=frozenset(_names(auth.get("scopes"))),
        tick_interval_ms=_positive_whole(policy.get("tickIntervalMs"), default_tick_ms),
        max_payload=_positive_whole(policy.get("maxPayload"), DEFAULT_MAX_SIZE),
    )


def startup_retry_delay(error, timing=None):
    """Seconds to wait before connecting again when the gateway says it is still starting, or None for every other
    error (the backoff). As the package's resolveGatewayStartupRetryAfterMs: only UNAVAILABLE with details.reason
    "startup-sidecars" and retryable true; retryAfterMs (whole milliseconds), else 500 ms, clamped to 100-2000 ms
    (timing's startup_retry_* fields, which tests scale down)."""
    timing = timing or GatewayTiming()
    if not isinstance(error, dict) or error.get("code") != STARTUP_CODE or error.get("retryable") is not True:
        return None
    details = error.get("details")
    if not isinstance(details, dict) or details.get("reason") != STARTUP_REASON:
        return None
    retry_after = error.get("retryAfterMs")
    seconds = math.floor(retry_after) / 1000 if _finite_number(retry_after) else timing.startup_retry_default
    return min(max(seconds, timing.startup_retry_min), timing.startup_retry_max)


def parse_frame(raw):
    """A gateway frame as a dict, or None for anything else: binary data, bad JSON, an unknown frame type. Unknown keys
    inside a frame are kept and ignored."""
    if not isinstance(raw, str):
        return None
    try:
        frame = json.loads(raw)
    except (ValueError, RecursionError):
        return None
    if not isinstance(frame, dict):
        return None
    kind = frame.get("type")
    if kind == "res":
        valid = isinstance(frame.get("id"), str) and isinstance(frame.get("ok"), bool)
    elif kind == "event":
        valid = isinstance(frame.get("event"), str)
    elif kind == "req":
        valid = isinstance(frame.get("id"), str) and isinstance(frame.get("method"), str)
    else:
        valid = False
    return frame if valid else None


class GatewayLink:
    """The bridge's one connection to the OpenClaw gateway.

    start() runs it as a task (close() stops it); run() is the same loop for a caller that manages the task. Until
    hello-ok the status is "down"; then "up", or "incompatible" when the bridge must take no jobs there.
    """

    def __init__(self, url, token, *, timing=None, sleep=None, version=VERSION, platform="linux", locale="en-GB"):
        if not callable(token) and not (isinstance(token, str) and token):
            raise ValueError("the gateway link needs the gateway token, or a function that reads it")
        self.url = url
        self._token = token if callable(token) else (lambda: token)
        self.timing = timing or GatewayTiming()
        self._sleep = sleep or asyncio.sleep
        self._version, self._platform, self._locale = version, platform, locale
        self._backoff = Backoff(self.timing.backoff_initial, self.timing.backoff_max)
        self.status = DOWN
        self.hello = None
        self.last_error = None
        self.attempts = 0  # sockets tried
        self.connects = 0  # hello-oks received
        self.ignored_responses = 0
        self.ignored_frames = 0
        self._socket = None
        self._number = 0
        self._pending = {}
        self._event_listeners = []
        self._status_listeners = []
        self._ready = asyncio.Event()
        self._connected = asyncio.Event()
        self._task = None
        self._closing = False
        self._events_logged = False

    @classmethod
    def from_config(cls, config, **kwargs):
        """The link for a Config: its gateway URL, and its token file read at every connect."""
        path = config.gateway_token_file
        return cls(config.gateway_url, lambda: read_gateway_token(path), **kwargs)

    @property
    def connected(self):
        return self.status in (UP, INCOMPATIBLE)

    @property
    def accepting_jobs(self):
        return self.status == UP

    def on_event(self, listener):
        """listener(GatewayEvent) for every event but the link's own. It runs in the reader: it must not block."""
        self._event_listeners.append(listener)

    def on_status(self, listener):
        """listener(status) whenever the status changes ("up", "down" or "incompatible")."""
        self._status_listeners.append(listener)

    def heartbeat_fields(self):
        """The gateway's part of the bridge heartbeat (WIRE.md §5): gateway, runtimeVersion and admin, as last seen."""
        hello = self.hello
        return {"gateway": self.status, "runtimeVersion": hello.server_version if hello else None,
                "admin": bool(hello is not None and hello.admin)}

    def warnings(self):
        """Short lines for the heartbeat's warnings (80 characters or fewer, at most 3)."""
        if self.status == DOWN:
            lines = [f"gateway down: {self.last_error}"] if self.last_error else []
        elif self.status == INCOMPATIBLE:
            lines = self.hello.problems() + self.hello.notes()
        else:
            lines = [] if self.hello.admin else ["no operator.admin: no cron pause on a stop, no incognito sessions"]
            lines += self.hello.notes()
        return [text for text in (cut(line, WARNING_MAX) for line in lines) if text][:3]

    async def wait_ready(self, timeout=None):
        """True once the link is up and the bridge may take jobs; False when `timeout` passes first."""
        return await _wait(self._ready, timeout)

    async def wait_connected(self, timeout=None):
        """True once a hello-ok came, compatible or not; False when `timeout` passes first."""
        return await _wait(self._connected, timeout)

    def connect_options(self):
        """The keyword arguments for websockets.asyncio.client.connect."""
        timing = self.timing
        return {"max_size": DEFAULT_MAX_SIZE, "open_timeout": timing.open_timeout,
                "close_timeout": timing.close_timeout, "ping_interval": timing.ping_interval,
                "ping_timeout": timing.ping_timeout, "proxy": None,
                "user_agent_header": f"aster-bridge/{self._version}"}

    async def request(self, method, params, *, timeout=None):
        """Send one request and return the payload of the first res for it.

        Raises GatewayDown (not connected, or the connection dropped), GatewayNotReady (refused here),
        GatewayTimeout, GatewayRefused (res ok:false) or GatewayError (larger than maxPayload). Params outside the
        schema raise ValueError before anything is sent.
        """
        socket = self._socket
        if socket is None or self.status == DOWN:
            raise GatewayDown(f"{method}: the gateway is not connected")
        refusal = self._refusal(method, params)
        if refusal:
            raise GatewayNotReady(f"{method}: {refusal}")
        self._number += 1
        frame = pk.request_frame(self._number, method, params)
        text = _encode(frame)
        if len(text.encode("utf-8")) > self.hello.max_payload:
            raise GatewayError(f"{method}: the request is larger than the gateway's maxPayload "
                               f"({self.hello.max_payload} bytes)")
        limit = self.timing.request_timeout if timeout is None else timeout
        closed = _websockets()[1]
        future = asyncio.get_running_loop().create_future()
        self._pending[frame["id"]] = future
        try:
            await socket.send(text)
            answer = await asyncio.wait_for(future, limit)
        except closed:
            raise GatewayDown(f"{method}: the gateway connection dropped") from None
        except GatewayDown:
            raise GatewayDown(f"{method}: the gateway connection dropped") from None
        except asyncio.TimeoutError:
            raise GatewayTimeout(f"{method}: no answer within {limit:g} s") from None
        finally:
            if self._pending.get(frame["id"]) is future:
                del self._pending[frame["id"]]
        if answer["ok"]:
            payload = answer.get("payload")
            return {} if payload is None else payload
        raise GatewayRefused(method, answer.get("error"))

    def start(self):
        """Run the link as a task on the running loop (once; again after close())."""
        if self._task is None or self._task.done():
            self._closing = False
            self._task = asyncio.get_running_loop().create_task(self.run())
        return self._task

    async def close(self):
        """Stop the link: the socket closes and waiting requests fail with GatewayDown."""
        self._closing = True
        task, self._task = self._task, None
        if task is None:
            return
        if not task.done():
            task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass
        except Exception as exc:  # run() ended on its own error; it was logged as it happened
            log.warning("the gateway link had stopped: %s", type(exc).__name__)

    async def run(self):
        """Connect, keep the link up, and connect again after every failure, until cancelled or closed."""
        connect, closed, websocket_errors = _websockets()
        while not self._closing:
            self.attempts += 1
            reason, delay = None, None
            try:
                token = self._token()
                async with connect(self.url, **self.connect_options()) as socket:
                    hello = await self._handshake(socket, token)
                    self._socket = socket
                    self._went_up(hello)
                    reason = await self._read(socket, hello)
            except _Retry as exc:
                reason, delay = exc.reason, exc.delay
            except _Failed as exc:
                reason = exc.reason
            except ConfigError as exc:
                reason = f"gateway token: {exc}"
            except closed as exc:
                reason = _closed_reason(exc)
            except (OSError, asyncio.TimeoutError, websocket_errors) as exc:
                reason = _describe(exc)
            except Exception as exc:  # a daemon keeps trying; the type names the problem, never the content
                reason = f"unexpected {type(exc).__name__}"
                log.warning("gateway link: %s", reason)
            finally:
                self._socket = None
                self._went_down(reason)
            if self._closing:
                break
            if delay is None:
                delay = self._backoff.next()
            log.info("gateway down: %s; trying again in %g s", reason, delay)
            await self._sleep(delay)

    async def _handshake(self, socket, token):
        limit = self.timing.challenge_timeout
        await self._receive(socket, limit, f"no connect.challenge within {limit:g} s",
                            lambda frame: frame["type"] == "event" and frame["event"] == "connect.challenge")
        self._number += 1
        frame = pk.request_frame(self._number, "connect", pk.connect_params(
            token, version=self._version, platform=self._platform, locale=self._locale))
        await socket.send(_encode(frame))
        limit = self.timing.request_timeout
        answer = await self._receive(socket, limit, f"no answer to connect within {limit:g} s",
                                     lambda reply: reply["type"] == "res" and reply["id"] == frame["id"])
        if not answer["ok"]:
            error = answer.get("error") if isinstance(answer.get("error"), dict) else {}
            delay = startup_retry_delay(error, self.timing)
            if delay is not None:
                raise _Retry(f"gateway still starting ({STARTUP_CODE} {STARTUP_REASON})", delay)
            details = error.get("details") if isinstance(error.get("details"), dict) else {}
            detail = details.get("code")
            detail = one_line(detail)[:CODE_MAX] if isinstance(detail, str) else ""
            reason = f"connect refused: {_code(error)}" + (f" ({detail})" if detail else "")
            if details.get("pauseReconnect") is True or detail in PAUSE_DETAIL_CODES:
                raise _Retry(reason, self.timing.backoff_max)  # a person (pairing) or time must act first
            raise _Failed(reason)
        try:
            return read_hello(answer.get("payload"), default_tick_ms=round(self.timing.default_tick * 1000))
        except GatewayProtocolError as exc:
            raise _Failed(str(exc)) from None

    @staticmethod
    async def _receive(socket, limit, timeout_reason, wanted):
        """The first frame within `limit` seconds for which wanted(frame) is true; everything else is skipped."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + limit
        while True:
            remaining = deadline - loop.time()
            if remaining <= 0:
                raise _Failed(timeout_reason)
            try:
                raw = await asyncio.wait_for(socket.recv(), remaining)
            except asyncio.TimeoutError:
                raise _Failed(timeout_reason) from None
            frame = parse_frame(raw)
            if frame is not None and wanted(frame):
                return frame

    async def _read(self, socket, hello):
        """Dispatch frames until the socket closes (ConnectionClosed) or the watchdog closes it (returns why)."""
        quiet = WATCHDOG_TICKS * hello.tick_interval_ms / 1000
        while True:
            try:
                raw = await asyncio.wait_for(socket.recv(), quiet)
            except asyncio.TimeoutError:
                await socket.close(WATCHDOG_CLOSE_CODE, "tick timeout")
                return f"no frame for {quiet:g} s ({WATCHDOG_TICKS} ticks)"
            self._dispatch(raw)

    def _dispatch(self, raw):
        frame = parse_frame(raw)
        if frame is None:
            self.ignored_frames += 1
            log.debug("gateway frame ignored: not a frame this client reads")
            return
        if frame["type"] == "res":
            future = self._pending.pop(frame["id"], None)
            if future is None or future.done():
                self.ignored_responses += 1
                log.debug("gateway res for an id nobody waits for: ignored")
                return
            future.set_result(frame)
        elif frame["type"] == "event":
            name = frame["event"]
            if name in LINK_EVENTS:
                return
            seq = frame.get("seq")
            event = GatewayEvent(name, frame.get("payload"), seq if _whole(seq) else None)
            for listener in list(self._event_listeners):
                try:
                    listener(event)
                except Exception as exc:
                    log.warning("a gateway event listener failed on %s: %s", one_line(name)[:60], type(exc).__name__)
        else:
            self.ignored_frames += 1  # a req from the gateway: the bridge serves no methods
            log.debug("gateway request ignored: the bridge serves no methods")

    def _refusal(self, method, params):
        hello = self.hello
        if method == "sessions.create":
            if self.status != UP:
                return "the gateway is incompatible (" + "; ".join(hello.problems()) + "), so the bridge takes no jobs"
            if isinstance(params, dict) and params.get("incognito") and not hello.incognito:
                return "incognito sessions need operator.admin"
        if method == "cron.update" and not hello.admin:
            return "pausing cron jobs needs operator.admin"
        return None

    def _went_up(self, hello):
        self.hello = hello
        self.connects += 1
        self._backoff.reset()
        if not self._events_logged:
            self._events_logged = True
            names = [one_line(name)[:60] for name in hello.events[:80]]
            log.info("gateway events: %s", ", ".join(names) or "none listed")
        if hello.compatible:
            log.info("gateway up: protocol %s, OpenClaw %s, admin %s", hello.protocol, hello.server_version or "?",
                     "yes" if hello.admin else "no")
        else:
            log.warning("gateway incompatible, taking no jobs: %s", "; ".join(hello.problems()))
        if hello.unlisted():  # discovery is conservative: tried anyway, and a method really gone fails on its call
            log.warning("gateway does not list %s; trying them anyway", ", ".join(hello.unlisted()))
        self._set_status(UP if hello.compatible else INCOMPATIBLE)

    def _went_down(self, reason):
        pending, self._pending = self._pending, {}
        for future in pending.values():
            if not future.done():
                future.set_exception(GatewayDown("the gateway connection dropped"))
        if reason:
            self.last_error = reason
        self._set_status(DOWN)

    def _set_status(self, status):
        if status == self.status:
            return
        self.status = status
        if status == UP:
            self._ready.set()
        else:
            self._ready.clear()
        if status == DOWN:
            self._connected.clear()
        else:
            self._connected.set()
        for listener in list(self._status_listeners):
            try:
                listener(status)
            except Exception as exc:
                log.warning("a gateway status listener failed: %s", type(exc).__name__)


class _Failed(Exception):
    """This attempt failed: back off and connect again."""

    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


class _Retry(_Failed):
    """The gateway asked for a retry after `delay` seconds (startup-sidecars)."""

    def __init__(self, reason, delay):
        super().__init__(reason)
        self.delay = delay


def _websockets():
    """websockets' client and errors, imported when the first socket opens, so this module imports without it."""
    try:
        from websockets.asyncio.client import connect
        from websockets.exceptions import ConnectionClosed, WebSocketException
    except ImportError:
        raise RuntimeError("aster-bridge needs websockets: pip install -r machine/bridge/requirements.txt") from None
    return connect, ConnectionClosed, WebSocketException


async def _wait(event, timeout):
    if event.is_set():
        return True
    try:
        await asyncio.wait_for(event.wait(), timeout)
    except asyncio.TimeoutError:
        return False
    return True


def _encode(frame):
    return json.dumps(frame, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def _code(error):
    code = error.get("code") if isinstance(error, dict) else None
    text = one_line(code) if isinstance(code, str) else ""
    return text[:CODE_MAX] or "UNKNOWN"


def _closed_reason(exc):
    code = getattr(getattr(exc, "rcvd", None), "code", None)
    return f"the gateway closed the socket ({code})" if code is not None else "the gateway connection dropped"


def _describe(exc):
    if isinstance(exc, ConnectionRefusedError):
        return "connection refused (is OpenClaw's gateway running?)"
    if isinstance(exc, (TimeoutError, asyncio.TimeoutError)):
        return "timed out opening the socket"
    status = getattr(getattr(exc, "response", None), "status_code", None)
    if isinstance(status, int):
        return f"the gateway answered HTTP {status}"
    return type(exc).__name__


def _object(value):
    return value if isinstance(value, dict) else {}


def _names(value):
    return [item for item in value if isinstance(item, str)] if isinstance(value, list) else []


def _version(value):
    text = one_line(value) if isinstance(value, str) else ""
    return text if 0 < len(text) <= RUNTIME_VERSION_MAX else None


def _whole(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _positive_whole(value, default):
    return value if _whole(value) and value > 0 else default


def _finite_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
