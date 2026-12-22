"""Tests for aster_bridge.gateway and the stand-in gateway (cloud-bridge P16).

The link talks only to machine/standin/standin_gateway.py, on loopback and a free port. Every interval is scaled down:
the link's own through GatewayTiming, and the stand-in's through time_scale, which also scales the tickIntervalMs and
retryAfterMs it sends. No test waits a real 15, 30 or 60 s. Tokens are synthetic.

The stand-in encodes the design's reading of OpenClaw, in the shapes of the 2026.9.34 schema (test_schema_fidelity), so
these tests prove the bridge's plumbing only, not how the real gateway behaves (design §15 settles that on the VM).
"""

from __future__ import annotations

import ast
import asyncio
import contextlib
import inspect
import io
import json
import logging
import os
import tempfile
import time
import unittest
from dataclasses import replace
from pathlib import Path

import standin_gateway as standin
from aster_bridge import gateway as gw
from aster_bridge import protocol_keys as pk
from aster_bridge.config import Config
from aster_bridge.gateway import (Backoff, GatewayDown, GatewayError, GatewayLink, GatewayNotReady, GatewayRefused,
                                  GatewayTimeout, GatewayTiming, parse_frame, read_hello, startup_retry_delay)

from . import ASTER_IOS, require_websockets

TOKEN = "synthetic-gateway-token-0001"
WRONG_TOKEN = "synthetic-wrong-token-0002"
JOB_ID = "j_3f9a2c7b1d4e5f60"
LABEL = "Aster · Flights WAW · j_3f9a2c7b1d4e5f60"
KEY = "agent:main:aster-j_3f9a2c7b1d4e5f60"
SLACK = 0.03  # a timer may fire this much early; the lower bounds allow it
MACHINE = ASTER_IOS / "machine"


class _Capture(logging.Handler):
    """Every log line of the bridge and the stand-in, so a test can check that no token ever reaches a log."""

    def __init__(self):
        super().__init__(logging.DEBUG)
        self.lines = []

    def emit(self, record):
        self.lines.append(self.format(record))

    def text(self):
        return "\n".join(self.lines)


CAPTURE = _Capture()
_LOGGERS = ("aster_bridge", "standin_gateway")
_SAVED = {}


def setUpModule():
    for name in _LOGGERS:
        logger = logging.getLogger(name)
        _SAVED[name] = (logger.level, logger.propagate)
        logger.addHandler(CAPTURE)
        logger.setLevel(logging.DEBUG)
        logger.propagate = False


def tearDownModule():
    for name in _LOGGERS:
        logger = logging.getLogger(name)
        logger.removeHandler(CAPTURE)
        logger.setLevel(_SAVED[name][0])
        logger.propagate = _SAVED[name][1]


def fast_timing(**changes):
    """The link's timing for tests that are not about these intervals: quick retries, generous waits."""
    base = GatewayTiming(challenge_timeout=5.0, request_timeout=5.0, open_timeout=5.0, close_timeout=1.0,
                         backoff_initial=0.01, backoff_max=0.08)
    return replace(base, **changes)


def hello_ok(**changes):
    payload = {"type": "hello-ok", "protocol": 4, "server": {"version": "2026.10.6"},
               "features": {"methods": sorted(set(pk.PARAM_KEYS) - {"connect"}),
                            "events": ["tick", "chat", "session.tool"]},
               "auth": {"role": "operator", "scopes": list(pk.CONNECT_SCOPES)},
               "policy": {"tickIntervalMs": 30000, "maxPayload": 26214400}}
    payload.update(changes)
    return payload


def methods_of(gateway, connection=None):
    return [item.frame.get("method") for item in gateway.received
            if isinstance(item.frame, dict) and connection in (None, item.connection)]


class SleepLog:
    """The link's sleep: records each reconnect delay, and what the heartbeat would say then, before sleeping it."""

    def __init__(self):
        self.delays = []
        self.warnings = []
        self.link = None

    async def __call__(self, delay):
        self.delays.append(delay)
        if self.link is not None:
            self.warnings.append(self.link.warnings())
        await asyncio.sleep(delay)


async def eventually(predicate, *, what, timeout=5.0):
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() > deadline:
            raise AssertionError(f"timed out waiting for {what}")
        await asyncio.sleep(0.005)


class GatewayLogicTests(unittest.TestCase):
    """The parts that need no socket."""

    maxDiff = None

    def test_reconnect_backoff_1_to_30s(self):
        backoff = Backoff()
        self.assertEqual([backoff.next() for _ in range(7)], [1, 2, 4, 8, 16, 30, 30])
        backoff.reset()
        self.assertEqual(backoff.next(), 1)

        timing = GatewayTiming()
        self.assertEqual((timing.challenge_timeout, timing.request_timeout, timing.backoff_initial,
                          timing.backoff_max, timing.default_tick), (15, 30, 1, 30, 30))
        # the package's own startup retry (startup-unavailable.mjs, 2026.8.1 to 2026.10.7): 500 ms by default,
        # clamped to 100-2000 ms
        self.assertEqual((timing.startup_retry_default, timing.startup_retry_min, timing.startup_retry_max),
                         (0.5, 0.1, 2.0))
        self.assertEqual((timing.ping_interval, timing.ping_timeout), (20, 20))
        fast = timing.scaled(0.01)
        self.assertAlmostEqual(fast.challenge_timeout, 0.15)
        self.assertAlmostEqual(fast.request_timeout, 0.3)
        self.assertAlmostEqual(fast.backoff_initial, 0.01)
        self.assertAlmostEqual(fast.backoff_max, 0.3)
        self.assertAlmostEqual(fast.default_tick, 0.3)
        self.assertEqual((fast.ping_interval, fast.ping_timeout), (20, 20), "keepalive pings are not scaled")
        self.assertEqual((gw.DEFAULT_MAX_SIZE, gw.WATCHDOG_TICKS), (26_214_400, 2))

    def test_startup_retry_delay(self):
        # resolveGatewayStartupRetryAfterMs (startup-unavailable.mjs, 2026.8.1 to 2026.10.7): only UNAVAILABLE with
        # details.reason "startup-sidecars" and retryable true; retryAfterMs, else 500 ms, clamped to 100-2000 ms
        sidecars = {"code": "UNAVAILABLE", "message": "gateway sidecars are starting",
                    "details": {"reason": "startup-sidecars"}, "retryable": True, "retryAfterMs": 1500}
        self.assertEqual(startup_retry_delay(sidecars), 1.5)
        self.assertEqual(startup_retry_delay(dict(sidecars, retryAfterMs=0)), 0.1, "never a hot loop")
        self.assertEqual(startup_retry_delay(dict(sidecars, retryAfterMs=-1)), 0.1)
        self.assertEqual(startup_retry_delay(dict(sidecars, retryAfterMs=30_000)), 2.0, "at most 2 s")
        self.assertEqual(startup_retry_delay(dict(sidecars, retryAfterMs=750.9)), 0.75)
        without = {key: value for key, value in sidecars.items() if key != "retryAfterMs"}
        for error in (without, dict(sidecars, retryAfterMs=None), dict(sidecars, retryAfterMs=True),
                      dict(sidecars, retryAfterMs="2500"), dict(sidecars, retryAfterMs=float("nan")),
                      dict(sidecars, retryAfterMs=float("inf"))):
            with self.subTest(error=error):
                self.assertEqual(startup_retry_delay(error), 0.5, "no usable retryAfterMs: the 500 ms default")
        scaled = GatewayTiming().scaled(0.01)
        self.assertAlmostEqual(startup_retry_delay(dict(sidecars, retryAfterMs=15), scaled), 0.015)
        self.assertAlmostEqual(startup_retry_delay(dict(sidecars, retryAfterMs=300), scaled), 0.02)
        not_retryable = {key: value for key, value in sidecars.items() if key != "retryable"}
        for error in (not_retryable, dict(sidecars, retryable=False), dict(sidecars, retryable="true"),
                      dict(sidecars, code="INVALID_REQUEST"), dict(sidecars, details={"reason": "other"}),
                      dict(sidecars, details={"reason": "gateway-restarting"}), dict(sidecars, details=None), None,
                      "UNAVAILABLE"):
            with self.subTest(error=error):
                self.assertIsNone(startup_retry_delay(error), "anything else takes the backoff")

    def test_read_hello_compatibility_admin_and_defaults(self):
        hello = read_hello(hello_ok())
        self.assertEqual((hello.protocol, hello.server_version, hello.role), (4, "2026.10.6", "operator"))
        self.assertEqual(hello.events, ("tick", "chat", "session.tool"))
        self.assertEqual((hello.tick_interval_ms, hello.max_payload), (30000, 26214400))
        self.assertEqual((hello.missing_methods, hello.missing_scopes, hello.problems(), hello.notes()),
                         ((), (), [], []))
        self.assertEqual((hello.compatible, hello.admin, hello.cron_pause, hello.incognito), (True, True, True, True))

        # features.methods is conservative discovery (the package README, 2026.8.1 to 2026.10.7): a method it leaves
        # out may still answer, so the bridge takes jobs and says what it tries anyway; one really gone fails per call
        methods = [name for name in hello_ok()["features"]["methods"]
                   if name not in ("question.resolve", "approval.resolve")]
        unlisted = read_hello(hello_ok(features={"methods": methods, "events": []}))
        self.assertEqual(unlisted.missing_methods, ("question.resolve", "approval.resolve"))
        self.assertEqual((unlisted.compatible, unlisted.problems()), (True, []))
        self.assertEqual(unlisted.notes(), ["gateway does not list question.resolve, approval.resolve (tried anyway)"])

        scopes = [name for name in pk.CONNECT_SCOPES if name != "operator.questions"]
        ungranted = read_hello(hello_ok(auth={"role": "operator", "scopes": scopes}))
        self.assertEqual((ungranted.missing_scopes, ungranted.compatible), (("operator.questions",), False))
        self.assertEqual(ungranted.problems(), ["gateway grants no operator.questions"])
        # sessions.list, sessions.messages.subscribe, chat.history and cron.list need operator.read (the schema's
        # methods table): without it every list, subscribe and history call is refused, so it is required too
        no_read = read_hello(hello_ok(auth={"role": "operator", "scopes": [name for name in pk.CONNECT_SCOPES
                                                                           if name != "operator.read"]}))
        self.assertEqual((no_read.missing_scopes, no_read.compatible), (("operator.read",), False))

        old = read_hello(hello_ok(protocol=3))
        self.assertEqual((old.compatible, old.problems()), (False, ["gateway speaks protocol 3, not 4"]))
        self.assertEqual(read_hello(hello_ok(protocol="4")).problems(), ["hello-ok names no protocol"])

        no_admin = read_hello(hello_ok(auth={"role": "operator", "scopes": list(pk.REQUIRED_SCOPES)}))
        self.assertEqual((no_admin.compatible, no_admin.admin, no_admin.cron_pause, no_admin.incognito),
                         (True, False, False, False))
        # with operator.admin the cron pause is tried even when cron.update is not listed (a refusal is an answer)
        no_cron = read_hello(hello_ok(features={"methods": sorted(set(pk.PARAM_KEYS) - {"connect", "cron.update"}),
                                                "events": []}))
        self.assertEqual((no_cron.compatible, no_cron.admin, no_cron.cron_pause, no_cron.incognito),
                         (True, True, True, True))
        self.assertEqual(no_cron.notes(), ["gateway does not list cron.update (tried anyway)"])

        self.assertEqual(read_hello(hello_ok(server={"version": "2026.10.6\u0007"})).server_version, "2026.10.6")
        for server in ({"version": "9" * 41}, {"version": 2026}, {}, None):
            with self.subTest(server=server):
                self.assertIsNone(read_hello(hello_ok(server=server)).server_version)

        # a gateway that says little: the defaults, and every required method and scope missing
        bare = read_hello({"type": "hello-ok", "protocol": 4}, default_tick_ms=12345)
        self.assertEqual((bare.tick_interval_ms, bare.max_payload), (12345, gw.DEFAULT_MAX_SIZE))
        self.assertEqual((bare.missing_methods, bare.missing_scopes), (pk.REQUIRED_METHODS, pk.REQUIRED_SCOPES))
        self.assertFalse(bare.compatible)
        self.assertTrue(bare.problems()[0].startswith("gateway grants no operator.read, "))
        self.assertTrue(bare.notes()[0].startswith("gateway does not list sessions.create, "))
        self.assertTrue(all(0 < len(line) <= 80 for line in bare.problems() + bare.notes()),
                        "a heartbeat warning is 80 or fewer")
        for policy in ({"tickIntervalMs": 0}, {"tickIntervalMs": -5}, {"tickIntervalMs": "30000"},
                       {"tickIntervalMs": True}, {"tickIntervalMs": 1.5}, None):
            with self.subTest(policy=policy):
                self.assertEqual(read_hello(hello_ok(policy=policy), default_tick_ms=777).tick_interval_ms, 777)
        for payload in (None, [], {"type": "hello"}, {"protocol": 4}):
            with self.subTest(payload=payload), self.assertRaises(gw.GatewayProtocolError):
                read_hello(payload)

    def test_parse_frame_keeps_only_frames(self):
        res = {"type": "res", "id": "3:abcd1234", "ok": True, "payload": {"status": "accepted"}}
        event = {"type": "event", "event": "chat", "payload": {"state": "delta"}, "seq": 4}
        request = {"type": "req", "id": "9:0000aaaa", "method": "node.invoke", "params": {}}
        for frame in (res, event, request):
            self.assertEqual(parse_frame(json.dumps(frame)), frame)
        extra = {"type": "res", "id": "1:a", "ok": False, "error": {"code": "X"}, "later": 1}
        self.assertEqual(parse_frame(json.dumps(extra)), extra, "unknown keys are ignored, not refused")
        for raw in (b'{"type":"event","event":"tick"}', "not json", "[1, 2]", "null", '"text"',
                    '{"type":"res","id":3,"ok":true}', '{"type":"res","id":"3:a","ok":"yes"}',
                    '{"type":"event","payload":{}}', '{"type":"req","id":"1:a"}', '{"type":"hello"}',
                    "[" * 100_000):
            with self.subTest(raw=raw[:40]):
                self.assertIsNone(parse_frame(raw))

    def test_websockets_apis_are_in_16_and_17(self):
        # The VM pins websockets 16.0 and the Mac's venv has 17.x: the code names only what both have.
        allowed = {("websockets.asyncio.client", "connect"), ("websockets.asyncio.server", "serve"),
                   ("websockets.exceptions", "ConnectionClosed"), ("websockets.exceptions", "WebSocketException")}
        used = set()
        for path in (MACHINE / "bridge" / "aster_bridge" / "gateway.py", MACHINE / "standin" / "standin_gateway.py"):
            for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
                if isinstance(node, ast.ImportFrom) and (node.module or "").split(".")[0] == "websockets":
                    used |= {(node.module, alias.name) for alias in node.names}
                elif isinstance(node, ast.Import):
                    self.assertFalse([alias.name for alias in node.names if alias.name.split(".")[0] == "websockets"],
                                     f"{path.name}: import the names, not the package")
        self.assertTrue(used <= allowed, sorted(used - allowed))
        self.assertIn(("websockets.asyncio.client", "connect"), used)
        self.assertIn(("websockets.asyncio.server", "serve"), used)


class LinkTestCase(unittest.IsolatedAsyncioTestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        require_websockets()

    async def standin(self, scenario=None, *, time_scale=1.0, token=TOKEN):
        gateway = standin.StandinGateway(token, scenario, time_scale=time_scale)
        await gateway.start()
        self.addAsyncCleanup(gateway.stop)
        return gateway

    def link(self, url, token=TOKEN, **kwargs):
        link = GatewayLink(url, token, **kwargs)
        self.addAsyncCleanup(link.close)
        return link

    def write_token(self, token, path=None):
        if path is None:
            folder = tempfile.TemporaryDirectory()
            self.addCleanup(folder.cleanup)
            path = Path(folder.name) / "gateway.token"
        fresh = path.with_name(path.name + ".new")
        fresh.write_text(token + "\n", encoding="utf-8")
        os.chmod(fresh, 0o600)
        os.replace(fresh, path)
        return path

    @staticmethod
    def config(url, token_file):
        return Config(api_base="http://127.0.0.1:9", gateway_url=url, gateway_token_file=str(token_file))

    def assertNoStandinErrors(self, gateway):
        self.assertEqual(gateway.errors, [])


class GatewayLinkTests(LinkTestCase):

    async def test_connect_frame_backend_mode(self):
        gateway = await self.standin({"connections": [{"challenge_after_ms": 50}]})
        link = GatewayLink.from_config(self.config(gateway.url, self.write_token(TOKEN)), timing=fast_timing())
        self.addAsyncCleanup(link.close)
        link.start()
        self.assertTrue(await link.wait_ready(5))

        self.assertEqual(gateway.problems, [], "nothing before the challenge, nothing refused")
        first = gateway.received[0]
        self.assertEqual(first.connection, 1)
        self.assertGreaterEqual(first.at, gateway.connections[0].challenge_at, "connect only after the challenge")
        frame = first.frame
        self.assertEqual(set(frame), pk.FRAME_KEYS["req"])
        self.assertRegex(frame["id"], r"^1:[0-9a-f]{8}$")
        self.assertEqual(frame["method"], "connect")
        self.assertEqual(frame["params"], {
            "minProtocol": 4,
            "maxProtocol": 4,
            "client": {"id": "gateway-client", "displayName": "Aster bridge", "version": "1.0.0", "platform": "linux",
                       "mode": "backend"},
            "role": "operator",
            "scopes": ["operator.read", "operator.write", "operator.approvals", "operator.questions", "operator.admin"],
            "caps": ["tool-events"],
            "auth": {"token": TOKEN},
            "locale": "en-GB",
            "userAgent": "aster-bridge/1.0.0",
        })
        self.assertEqual(pk.check_params("connect", frame["params"]), [], "schema keys only")
        self.assertEqual(pk.policy_problems("connect", frame["params"]), [])

        hello = link.hello
        self.assertEqual((hello.protocol, hello.server_version, hello.role), (4, standin.SERVER_VERSION, "operator"))
        self.assertEqual(hello.scopes, frozenset(pk.CONNECT_SCOPES))
        self.assertTrue(set(pk.REQUIRED_METHODS) <= hello.methods)
        self.assertEqual((hello.tick_interval_ms, hello.max_payload), (30000, gw.DEFAULT_MAX_SIZE))
        self.assertEqual((link.status, link.connected, link.accepting_jobs), ("up", True, True))
        self.assertEqual(link.heartbeat_fields(),
                         {"gateway": "up", "runtimeVersion": standin.SERVER_VERSION, "admin": True})
        self.assertEqual(link.warnings(), [])

        # a request: "<n>:<uuid8>", strict params, the payload back
        self.assertEqual(await link.request("sessions.list", pk.sessions_list_params(label=LABEL)), {"sessions": []})
        self.assertRegex(gateway.received[-1].frame["id"], r"^2:[0-9a-f]{8}$")
        with self.assertRaises(ValueError):
            await link.request("sessions.create", dict(pk.sessions_create_params(LABEL, "m", JOB_ID), model="x"))
        self.assertEqual(methods_of(gateway), ["connect", "sessions.list"], "a key outside the schema never leaves")
        self.assertNotIn(TOKEN, CAPTURE.text())
        self.assertNoStandinErrors(gateway)

    async def test_challenge_timeout_and_startup_retry(self):
        scale = 0.02
        gateway = await self.standin("startup_sidecars", time_scale=scale)
        sleeps = SleepLog()
        timing = replace(GatewayTiming().scaled(scale), request_timeout=5.0, open_timeout=5.0, close_timeout=1.0)
        link = self.link(gateway.url, timing=timing, sleep=sleeps)
        sleeps.link = link
        link.start()
        self.assertTrue(await link.wait_ready(5))

        self.assertEqual(len(gateway.connections), 3)
        first, second, third = gateway.connections
        # 1. no challenge: the link waits the whole 15 s, sends nothing, then backs off 1 s
        self.assertIsNone(first.challenge_at)
        self.assertGreaterEqual(first.closed - first.opened, 15 * scale - SLACK)
        self.assertEqual(methods_of(gateway, 1), [])
        # 2. a late challenge (6 s, inside the 15 s) is still taken; UNAVAILABLE startup-sidecars then waits
        #    retryAfterMs (1.5 s, inside the package's 0.1-2 s clamp), not the backoff's 2 s
        self.assertGreaterEqual(second.challenge_at - second.opened, 6 * scale - SLACK)
        self.assertEqual(methods_of(gateway, 2), ["connect"])
        self.assertEqual(len(sleeps.delays), 2)
        self.assertAlmostEqual(sleeps.delays[0], 1 * scale)
        self.assertAlmostEqual(sleeps.delays[1], 1.5 * scale)
        self.assertIn("connect.challenge", sleeps.warnings[0][0])
        self.assertIn("startup-sidecars", sleeps.warnings[1][0])
        # 3. up
        self.assertIsNotNone(third.hello_at)
        self.assertEqual((link.attempts, link.connects, link.status), (3, 1, "up"))
        self.assertNoStandinErrors(gateway)

    async def test_tick_watchdog_reconnects(self):
        scale = 0.02
        gateway = await self.standin("tick_silence", time_scale=scale)
        sleeps = SleepLog()
        link = self.link(gateway.url, timing=fast_timing(), sleep=sleeps)
        statuses, events = [], []
        link.on_status(statuses.append)
        link.on_event(events.append)
        link.start()
        self.assertTrue(await link.wait_ready(5))
        tick = link.hello.tick_interval_ms / 1000
        self.assertAlmostEqual(tick, 20 * scale)

        await eventually(lambda: link.connects == 2 and link.status == "up", what="the reconnect")
        self.assertEqual(len(gateway.connections), 2)
        first = gateway.connections[0]
        ticks = [item for item in gateway.sent if item.connection == 1 and isinstance(item.frame, dict)
                 and item.frame.get("event") == "tick"]
        self.assertGreaterEqual(len(ticks), 2, "ticks came every 20 s before the silence")
        self.assertIsNotNone(first.silence_at)
        self.assertGreaterEqual(first.closed, first.silence_at, "never closed while the ticks came")
        quiet = first.closed - first.last_sent
        self.assertGreaterEqual(quiet, 2 * tick - SLACK, "not before two ticks without a frame")
        self.assertLess(quiet, 3 * tick, "two ticks, not three")
        self.assertEqual(first.close_code, gw.WATCHDOG_CLOSE_CODE)
        self.assertIn("2 ticks", link.last_error)
        self.assertEqual(statuses, ["up", "down", "up"])
        self.assertEqual(len(sleeps.delays), 1)
        self.assertAlmostEqual(sleeps.delays[0], 0.01, msg="the backoff's first step after a hello-ok")
        self.assertEqual([event.name for event in events if event.name in ("tick", "connect.challenge")], [],
                         "ticks and challenges stay inside the link")
        self.assertNoStandinErrors(gateway)

    async def test_first_res_resolves_even_if_accepted(self):
        final = {"ok": True, "key": KEY, "sessionId": "s-1", "runStarted": True, "runId": "run-1"}
        gateway = await self.standin({"responses": {"sessions.create": [
            {"after_ms": 0, "payload": {"status": "accepted"}},
            {"after_ms": 150, "payload": final}]}})
        link = self.link(gateway.url, timing=fast_timing())
        link.start()
        self.assertTrue(await link.wait_ready(5))

        payload = await link.request("sessions.create", pk.sessions_create_params(LABEL, "the job message", JOB_ID))
        self.assertEqual(payload, {"status": "accepted"}, "the first res resolves: the bridge never waits for a final")
        await eventually(lambda: any(isinstance(item.frame, dict) and item.frame.get("payload") == final
                                     for item in gateway.sent), what="the second res")
        await eventually(lambda: link.ignored_responses == 1, what="the second res being ignored")
        self.assertEqual((link.status, link.connects), ("up", 1))
        self.assertEqual(await link.request("sessions.list", {}), {"sessions": []})
        self.assertNoStandinErrors(gateway)

    async def test_unknown_res_id_ignored(self):
        stray = {"type": "res", "id": "999:deadbeef", "ok": True, "payload": {"status": "accepted"}}
        message = {"type": "event", "event": "session.message", "payload": {"sessionKey": KEY}, "seq": 7}
        gateway = await self.standin({
            "connections": [{"timeline": [{"after_ms": 0, "send": stray}, {"after_ms": 0, "send": message}]}],
            "responses": {"chat.history": [{"after_ms": 300, "payload": {"messages": []}}]}})
        link = self.link(gateway.url, timing=fast_timing())
        events = []
        link.on_event(events.append)
        link.start()
        self.assertTrue(await link.wait_ready(5))

        await eventually(lambda: link.ignored_responses == 1 and events, what="the stray res and the event")
        self.assertEqual(events, [gw.GatewayEvent("session.message", {"sessionKey": KEY}, 7)])
        # a request that timed out: its late answer is a res for an id nobody waits for any more
        with self.assertRaises(GatewayTimeout):
            await link.request("chat.history", pk.chat_history_params(KEY), timeout=0.1)
        await eventually(lambda: link.ignored_responses == 2, what="the late res being ignored")
        self.assertEqual((link.status, link.connects), ("up", 1), "ignored, never a reconnect")
        self.assertEqual(await link.request("sessions.list", {}), {"sessions": []})
        self.assertNoStandinErrors(gateway)

    async def test_hello_missing_scope_refuses_jobs_an_unlisted_method_does_not(self):
        create = pk.sessions_create_params(LABEL, "the job message", JOB_ID)
        stop_all = pk.sessions_list_params(active_minutes=120, limit=200)
        cases = (({"hello": {"scopes_without": ["operator.questions"]}}, "operator.questions"),
                 ({"hello": {"scopes_without": ["operator.read"]}}, "operator.read"))
        for scenario, missing in cases:
            with self.subTest(missing=missing):
                logged = len(CAPTURE.lines)
                gateway = await self.standin(scenario)
                link = self.link(gateway.url, timing=fast_timing())
                statuses = []
                link.on_status(statuses.append)
                link.start()
                self.assertTrue(await link.wait_connected(5))
                self.assertEqual((link.status, statuses), ("incompatible", ["incompatible"]))
                self.assertFalse(link.hello.compatible)
                self.assertFalse(link.accepting_jobs)
                self.assertFalse(await link.wait_ready(0.05), "jobs stay queued")
                self.assertEqual(link.heartbeat_fields()["gateway"], "incompatible")
                self.assertTrue([line for line in link.warnings() if missing in line], link.warnings())
                with self.assertRaises(GatewayNotReady):
                    await link.request("sessions.create", create)
                self.assertNotIn("sessions.create", methods_of(gateway))
                self.assertEqual(await link.request("sessions.list", stop_all), {"sessions": []},
                                 "stop everything still reaches an incompatible gateway")
                self.assertTrue([line for line in CAPTURE.lines[logged:]
                                 if "incompatible" in line and missing in line], "the log says why")
                self.assertNoStandinErrors(gateway)
                await link.close()

        # a gateway with every method and scope takes the job
        gateway = await self.standin()
        link = self.link(gateway.url, timing=fast_timing())
        link.start()
        self.assertTrue(await link.wait_ready(5))
        self.assertTrue((await link.request("sessions.create", create))["runStarted"])
        self.assertIn("sessions.create", methods_of(gateway))
        await link.close()

        # features.methods is conservative discovery: a required method it leaves out is a warning, jobs still run,
        # and a method that is really gone (this stand-in refuses what it did not list) fails on its own call
        gateway = await self.standin({"hello": {"methods_without": ["question.list"]}})
        link = self.link(gateway.url, timing=fast_timing())
        statuses = []
        link.on_status(statuses.append)
        link.start()
        self.assertTrue(await link.wait_ready(5), "an unlisted method never blocks jobs")
        self.assertEqual((link.status, statuses, link.accepting_jobs), ("up", ["up"], True))
        self.assertEqual(link.heartbeat_fields()["gateway"], "up")
        self.assertEqual(link.warnings(), ["gateway does not list question.list (tried anyway)"])
        self.assertTrue((await link.request("sessions.create", create))["runStarted"])
        with self.assertRaises(GatewayRefused) as raised:
            await link.request("question.list", pk.question_list_params())
        self.assertEqual(raised.exception.code, "INVALID_REQUEST")
        self.assertEqual(methods_of(gateway), ["connect", "sessions.create", "question.list"])
        self.assertNoStandinErrors(gateway)

    async def test_admin_absent_degrades(self):
        gateway = await self.standin({"hello": {"scopes_without": ["operator.admin"]}})
        link = self.link(gateway.url, timing=fast_timing())
        link.start()
        self.assertTrue(await link.wait_ready(5), "operator.admin is optional: jobs still run")
        hello = link.hello
        self.assertEqual((hello.admin, hello.cron_pause, hello.incognito), (False, False, False))
        self.assertEqual(link.heartbeat_fields(),
                         {"gateway": "up", "runtimeVersion": standin.SERVER_VERSION, "admin": False})
        self.assertEqual(link.warnings(), ["no operator.admin: no cron pause on a stop, no incognito sessions"])
        with self.assertRaises(GatewayNotReady):
            await link.request("cron.update", pk.cron_update_params("cron-1", enabled=False))
        with self.assertRaises(GatewayNotReady):
            await link.request("sessions.create", pk.sessions_create_params(LABEL, "m", JOB_ID, incognito=True))
        self.assertEqual([name for name in methods_of(gateway) if name in ("cron.update", "sessions.create")], [],
                         "no cron pause and no incognito session ever reach the gateway")
        self.assertEqual(await link.request("cron.list", pk.cron_list_params()), {}, "reading cron is fine")
        self.assertTrue((await link.request("sessions.create", pk.sessions_create_params(LABEL, "m", JOB_ID)))
                        ["runStarted"])
        self.assertNotIn("incognito", gateway.received[-1].frame["params"])

        # with operator.admin the three are on
        gateway = await self.standin()
        link = self.link(gateway.url, timing=fast_timing())
        link.start()
        self.assertTrue(await link.wait_ready(5))
        self.assertEqual((link.hello.admin, link.hello.cron_pause, link.hello.incognito), (True, True, True))
        self.assertIs(link.heartbeat_fields()["admin"], True)
        self.assertEqual(await link.request("cron.update", pk.cron_update_params("cron-1", enabled=False)), {})
        await link.request("sessions.create", pk.sessions_create_params(LABEL, "m", JOB_ID, incognito=True))
        self.assertIs(gateway.received[-1].frame["params"]["incognito"], True)
        self.assertNoStandinErrors(gateway)

    async def test_wrong_token_backs_off_and_rereads_the_token_file(self):
        gateway = await self.standin()
        token_file = self.write_token(WRONG_TOKEN)
        sleeps = SleepLog()
        link = GatewayLink.from_config(self.config(gateway.url, token_file), timing=fast_timing(), sleep=sleeps)
        sleeps.link = link
        self.addAsyncCleanup(link.close)
        link.start()
        await eventually(lambda: len(sleeps.delays) >= 5, what="five refused connects")
        self.assertEqual(link.status, "down")
        for got, want in zip(sleeps.delays, (0.01, 0.02, 0.04, 0.08, 0.08)):
            self.assertAlmostEqual(got, want)  # 1, 2, 4, 8 … s, scaled, up to backoff_max
        # the gateway's code and its structured details.code (connect-error-details): a wrong token is
        # INVALID_REQUEST with AUTH_TOKEN_MISMATCH, never a code of its own
        self.assertEqual(sleeps.warnings[0], ["gateway down: connect refused: INVALID_REQUEST (AUTH_TOKEN_MISMATCH)"])
        refused = [item for item in gateway.problems if item[2] == ["auth.token does not match the gateway token"]]
        self.assertGreaterEqual(len(refused), 5)

        self.write_token(TOKEN, token_file)
        self.assertTrue(await link.wait_ready(5), "the token file is read again at every connect")
        before = len(sleeps.delays)
        await gateway.drop()
        await eventually(lambda: link.connects == 2 and link.status == "up", what="the reconnect after a drop")
        self.assertAlmostEqual(sleeps.delays[before], 0.01, msg="a hello-ok resets the backoff to its first step")
        seen = CAPTURE.text() + repr(gateway.problems) + repr(sleeps.warnings) + repr(link.last_error)
        self.assertNotIn(WRONG_TOKEN, seen)
        self.assertNotIn(TOKEN, seen)
        self.assertNoStandinErrors(gateway)

    async def test_connect_refusal_keeps_its_detail_code_and_pauses_when_asked(self):
        # connect-error-details (2026.8.1 to 2026.10.7): a refused connect carries details.code. The heartbeat names
        # it, since it decides what to do next (backend mode refused: DEVICE_IDENTITY_REQUIRED or PAIRING_REQUIRED,
        # design 4.2 item 8). pauseReconnect, and the codes that need a person or time (pairing, a device identity,
        # another protocol, the auth rate limit), wait the longest backoff instead of retrying every second.
        refusals = [{"code": "INVALID_REQUEST", "message": "device identity required",
                     "details": {"code": "DEVICE_IDENTITY_REQUIRED"}},
                    {"code": "INVALID_REQUEST", "message": "pairing required",
                     "details": {"code": "PAIRING_REQUIRED", "reason": "not-paired", "pauseReconnect": True}},
                    {"code": "INVALID_REQUEST", "message": "rate limited", "details": {"code": "AUTH_RATE_LIMITED"}},
                    {"code": "FORBIDDEN", "message": "not allowed", "details": {"code": "OPERATOR_ACCESS_DENIED"}},
                    {"code": "INVALID_REQUEST", "message": "slow down", "details": {"pauseReconnect": True}}]
        gateway = await self.standin({"connections": [{"connect_error": error} for error in refusals] + [{}]})
        sleeps = SleepLog()
        link = self.link(gateway.url, timing=fast_timing(), sleep=sleeps)
        sleeps.link = link
        link.start()
        self.assertTrue(await link.wait_ready(5))
        self.assertEqual(sleeps.warnings, [
            ["gateway down: connect refused: INVALID_REQUEST (DEVICE_IDENTITY_REQUIRED)"],
            ["gateway down: connect refused: INVALID_REQUEST (PAIRING_REQUIRED)"],
            ["gateway down: connect refused: INVALID_REQUEST (AUTH_RATE_LIMITED)"],
            ["gateway down: connect refused: FORBIDDEN (OPERATOR_ACCESS_DENIED)"],
            ["gateway down: connect refused: INVALID_REQUEST"]])
        backoff_max = fast_timing().backoff_max
        for got, want in zip(sleeps.delays, (backoff_max, backoff_max, backoff_max, 0.01, backoff_max)):
            self.assertAlmostEqual(got, want)  # the paused ones wait backoff_max; the others take the backoff
        self.assertEqual((link.status, link.connects), ("up", 1))
        self.assertNoStandinErrors(gateway)

    async def test_drop_fails_pending_requests_and_reconnects(self):
        gateway = await self.standin({
            "connections": [{"timeline": [{"after_ms": 150, "close_socket": True}]}, {}],
            "responses": {"chat.history": [{"after_ms": 3000, "payload": {"messages": []}}]}})
        sleeps = SleepLog()
        link = self.link(gateway.url, timing=fast_timing(), sleep=sleeps)
        with self.assertRaises(GatewayDown):
            await link.request("sessions.list", {})  # not started: it fails at once, nothing waits
        link.start()
        self.assertTrue(await link.wait_ready(5))

        started = time.monotonic()
        with self.assertRaises(GatewayDown):
            await link.request("chat.history", pk.chat_history_params(KEY))
        self.assertLess(time.monotonic() - started, 2.0, "the drop fails the request at once, not at its timeout")
        self.assertEqual(methods_of(gateway, 1), ["connect", "chat.history"], "it was on the wire when the drop came")
        self.assertTrue(await link.wait_ready(5))
        self.assertEqual((link.connects, len(gateway.connections)), (2, 2))
        self.assertEqual(len(sleeps.delays), 1)
        self.assertAlmostEqual(sleeps.delays[0], 0.01)
        self.assertIn("1011", link.last_error)
        self.assertNoStandinErrors(gateway)

    async def test_frame_over_max_payload_is_not_sent(self):
        gateway = await self.standin({"hello": {"max_payload": 2048}})
        link = self.link(gateway.url, timing=fast_timing())
        link.start()
        self.assertTrue(await link.wait_ready(5))
        self.assertEqual(link.hello.max_payload, 2048)
        with self.assertRaises(GatewayError) as raised:
            await link.request("chat.send", pk.chat_send_params(KEY, "x" * 4096, "steer-1", queue_mode="steer"))
        self.assertNotIn("xxxx", str(raised.exception))
        self.assertNotIn("chat.send", methods_of(gateway))
        steer = pk.chat_send_params(KEY, "[From Casey via Aster] also check Luton", "steer-2", queue_mode="steer")
        self.assertEqual(await link.request("chat.send", steer), {})
        self.assertEqual((link.status, link.connects), ("up", 1))
        self.assertNoStandinErrors(gateway)

    async def test_refused_request_raises_with_the_code(self):
        gateway = await self.standin({"responses": {"sessions.abort": [
            {"error": {"code": "INVALID_REQUEST", "message": "no such session", "retryable": False}}]}})
        link = self.link(gateway.url, timing=fast_timing())
        link.start()
        self.assertTrue(await link.wait_ready(5))
        with self.assertRaises(GatewayRefused) as raised:
            await link.request("sessions.abort", pk.sessions_abort_params(KEY))
        refusal = raised.exception
        self.assertEqual((refusal.method, refusal.code, refusal.retryable),
                         ("sessions.abort", "INVALID_REQUEST", False))
        self.assertEqual(str(refusal), "sessions.abort refused: INVALID_REQUEST")
        self.assertEqual((link.status, link.connects), ("up", 1))
        self.assertNoStandinErrors(gateway)

    async def test_connect_options_exist_in_this_websockets(self):
        from websockets.asyncio.client import connect

        options = GatewayLink("ws://127.0.0.1:18789", TOKEN).connect_options()
        self.assertEqual(options["max_size"], gw.DEFAULT_MAX_SIZE)
        self.assertEqual((options["ping_interval"], options["ping_timeout"]), (20, 20))
        self.assertIsNone(options["proxy"], "loopback, never through a proxy")
        parameters = inspect.signature(connect).parameters
        self.assertEqual([name for name in options if name not in parameters], [])


class StandinTests(LinkTestCase):

    async def raw(self, url):
        from websockets.asyncio.client import connect

        socket = await connect(url, proxy=None, open_timeout=5)
        self.addAsyncCleanup(socket.close)
        return socket

    async def test_standin_checks_every_frame_against_protocol_keys(self):
        gateway = await self.standin()

        async def connect_with(params):
            socket = await self.raw(gateway.url)
            challenge = json.loads(await socket.recv())
            self.assertEqual((challenge["type"], challenge["event"]), ("event", "connect.challenge"))
            self.assertRegex(challenge["payload"]["nonce"], r"^[0-9a-f]{32}$")
            self.assertIsInstance(challenge["payload"]["ts"], int)
            await socket.send(json.dumps({"type": "req", "id": "1:aaaaaaaa", "method": "connect", "params": params}))
            return socket, json.loads(await socket.recv())

        async def ask(socket, number, method, params):
            await socket.send(json.dumps({"type": "req", "id": f"{number}:bbbbbbbb", "method": method,
                                          "params": params}))
            while True:
                frame = json.loads(await socket.recv())
                if frame["type"] == "res":
                    self.assertEqual(frame["id"], f"{number}:bbbbbbbb")
                    return frame

        def assert_refused(answer, *problems):
            self.assertEqual((answer["ok"], answer["error"]["code"]), (False, "INVALID_REQUEST"))
            self.assertEqual(answer["error"]["details"]["problems"], list(problems))
            self.assertTrue(set(answer["error"]) <= pk.ERROR_KEYS)

        # connect: exactly the schema keys, backend mode, the scopes, then the token
        _, answer = await connect_with(dict(pk.connect_params(TOKEN), device2={}))
        assert_refused(answer, "unknown key: device2")
        cli = pk.connect_params(TOKEN)
        cli["client"]["mode"] = "cli"
        _, answer = await connect_with(cli)
        assert_refused(answer, "client must be gateway-client in backend mode")
        _, answer = await connect_with(dict(pk.connect_params(TOKEN), scopes=["operator.read"]))
        assert_refused(answer, "scopes lack operator.write", "scopes lack operator.questions",
                       "scopes lack operator.approvals")
        _, answer = await connect_with(pk.connect_params(WRONG_TOKEN))
        self.assertEqual((answer["ok"], answer["error"]["code"], answer["error"]["details"]["code"]),
                         (False, "INVALID_REQUEST", "AUTH_TOKEN_MISMATCH"))
        self.assertNotIn(WRONG_TOKEN, json.dumps(answer))
        self.assertNotIn(TOKEN, json.dumps(answer))

        # after hello-ok every request is checked against protocol_keys
        socket, hello = await connect_with(pk.connect_params(TOKEN))
        self.assertTrue(hello["ok"])
        self.assertEqual(hello["payload"]["type"], "hello-ok")
        assert_refused(await ask(socket, 2, "sessions.create",
                                 dict(pk.sessions_create_params(LABEL, "m", JOB_ID), model="x")), "unknown key: model")
        assert_refused(await ask(socket, 3, "sessions.create", {"label": LABEL, "message": "m"}),
                       "missing key: idempotencyKey")
        assert_refused(await ask(socket, 4, "sessions.spawn", {}), "unknown method: sessions.spawn")
        assert_refused(await ask(socket, 5, "connect", pk.connect_params(TOKEN)), "already connected")
        always = await ask(socket, 6, "approval.resolve", {"id": "approval-1", "kind": "exec",
                                                           "decision": "allow-always"})
        self.assertTrue(always["ok"], "the schema allows it, so the stand-in answers it ...")
        self.assertEqual(gateway.policy_violations, [(5, "approval.resolve", ["decision must be allow-once or deny"])],
                         "... and records what Aster never sends")
        created = await ask(socket, 7, "sessions.create", pk.sessions_create_params(LABEL, "the job message", JOB_ID))
        self.assertEqual(set(created["payload"]), {"ok", "key", "sessionId", "runStarted", "runId"},
                         "SessionsCreateResult: runError only as an error object, never null")
        listed = await ask(socket, 8, "sessions.list", pk.sessions_list_params(label=LABEL))
        self.assertEqual([row["key"] for row in listed["payload"]["sessions"]], [created["payload"]["key"]])
        self.assertNoStandinErrors(gateway)

    async def test_standin_refuses_a_frame_before_the_challenge(self):
        gateway = await self.standin({"connections": [{"challenge_after_ms": 300}]})
        socket = await self.raw(gateway.url)
        await socket.send(json.dumps({"type": "req", "id": "1:aaaaaaaa", "method": "connect",
                                      "params": pk.connect_params(TOKEN)}))
        answer = json.loads(await socket.recv())
        self.assertEqual((answer["ok"], answer["error"]["code"]), (False, "INVALID_REQUEST"))
        self.assertEqual(gateway.problems, [(1, "connect", ["frame before connect.challenge"])])
        self.assertIsNone(gateway.connections[0].challenge_at)
        self.assertNoStandinErrors(gateway)

    async def test_standin_refuses_a_method_hello_ok_did_not_list(self):
        # A scenario's methods_without plays a gateway that lacks a method: hello-ok leaves it out and a request for it
        # is refused INVALID_REQUEST, while the methods it listed are still answered on the same connection.
        gateway = await self.standin({"hello": {"methods_without": ["question.resolve"]}})
        socket = await self.raw(gateway.url)
        challenge = json.loads(await socket.recv())
        self.assertEqual(challenge["event"], "connect.challenge")
        await socket.send(json.dumps({"type": "req", "id": "1:aaaaaaaa", "method": "connect",
                                      "params": pk.connect_params(TOKEN)}))
        hello = json.loads(await socket.recv())
        self.assertTrue(hello["ok"])
        listed = hello["payload"]["features"]["methods"]
        self.assertNotIn("question.resolve", listed)
        self.assertIn("question.list", listed)

        async def ask(number, method, params):
            await socket.send(json.dumps({"type": "req", "id": f"{number}:bbbbbbbb", "method": method,
                                          "params": params}))
            while True:  # tick events may come first
                frame = json.loads(await socket.recv())
                if frame["type"] == "res":
                    self.assertEqual(frame["id"], f"{number}:bbbbbbbb")
                    return frame

        answer = await ask(2, "question.resolve", pk.question_cancel_params("record-1"))
        self.assertEqual((answer["ok"], answer["error"]["code"]), (False, "INVALID_REQUEST"))
        self.assertEqual(answer["error"]["details"]["problems"], ["unknown method: question.resolve"])
        self.assertEqual(gateway.problems, [(1, "question.resolve", ["unknown method: question.resolve"])])
        self.assertTrue((await ask(3, "question.list", pk.question_list_params()))["ok"], "a listed method is answered")
        self.assertNoStandinErrors(gateway)


class ScenarioTests(unittest.TestCase):

    def test_scenario_files_load_and_each_is_used_by_a_test(self):
        names = standin.scenario_names()
        self.assertTrue(names)
        sources = "\n".join(path.read_text(encoding="utf-8") for path in sorted(MACHINE.rglob("test_*.py")))
        for name in names:
            with self.subTest(name=name):
                self.assertRegex(name, r"^[a-z0-9_]+$")
                self.assertIsInstance(standin.load_scenario(name), dict)
                self.assertIn(f'"{name}"', sources, "scenarios/ holds only the scenarios a test plays")

    def test_load_scenario_refuses_what_it_does_not_know(self):
        bad = [[], {"timeline": []}, {"about": 3}, {"hello": {"methods_with": []}}, {"hello": {"tick_interval_ms": 0}},
               {"hello": {"scopes_without": "operator.admin"}}, {"connections": {}},
               {"connections": [{"challenge_after": 5}]}, {"connections": [{"challenge_after_ms": -1}]},
               {"connections": [{"connect_error": {"message": "no code"}}]},
               {"connections": [{"timeline": [{"after_ms": 0}]}]},
               {"connections": [{"timeline": [{"after_ms": 0, "silence_ms": 5, "close_socket": True}]}]},
               {"connections": [{"timeline": [{"after_ms": 0, "explode": True}]}]},
               {"responses": {"sessions.spawn": [{"payload": {}}]}}, {"responses": {"chat.send": []}},
               {"responses": {"chat.send": [{"payload": {}, "error": {"code": "X"}}]}}]
        for scenario in bad:
            with self.subTest(scenario=scenario), self.assertRaises(standin.ScenarioError):
                standin.load_scenario(scenario)
        for name in ("../secrets", "tick-silence", "Tick_Silence", "no_such_scenario"):
            with self.subTest(name=name), self.assertRaises(standin.ScenarioError):
                standin.load_scenario(name)
        self.assertEqual(standin.load_scenario(None), {})

    def test_job_run_keys_refuse_what_they_do_not_know(self):
        # P18's additions for the local end-to-end: on_create and on_answer steps, sessions and cron.
        send = {"after_ms": 0, "send": {"type": "event", "event": "chat", "payload": {}}}
        good = {"on_create": [send, {"question": {"id": "ask", "questions": [{"question": "Which?"}]}},
                              {"history": [{"role": "assistant", "content": "x"}]}, {"status": "done"},
                              {"silence_ms": 5}, {"close_socket": True}],
                "on_answer": {"Any": [send]}, "sessions": [{"key": "k", "label": "l", "status": "running"}],
                "cron": [{"id": "c", "enabled": True, "name": "Digest"}]}
        self.assertEqual(standin.load_scenario(good), good)
        bad = [{"on_create": {}}, {"on_create": [{"after_ms": 0}]}, {"on_create": [dict(send, status="done")]},
               {"on_create": [{"send": "raw text"}]}, {"on_create": [{"status": ""}]},
               {"on_create": [{"history": ["not an object"]}]}, {"on_create": [{"question": {"questions": []}}]},
               {"on_create": [{"question": {"id": "no spaces", "questions": [{}]}}]},
               {"on_create": [{"question": {"questions": [{}], "expires_ms": 0}}]},
               {"on_create": [{"question": {"questions": [{}], "options": []}}]},
               {"on_answer": []}, {"on_answer": {"Any": [{"explode": True}]}}, {"sessions": {}},
               {"sessions": [{"key": "k", "label": "l"}]},
               {"sessions": [{"key": "k", "label": "l", "status": "running", "runId": 3}]},
               {"cron": {}}, {"cron": [{"id": "c"}]}, {"cron": [{"id": "", "enabled": True}]},
               {"cron": [{"id": "c", "enabled": True, "when": "daily"}]}]
        for scenario in bad:
            with self.subTest(scenario=scenario), self.assertRaises(standin.ScenarioError):
                standin.load_scenario(scenario)

    def test_job_run_answers(self):
        # The stand-in's own answers for a job's run, without a socket: a session's steps follow sessions.create, a
        # raised question is listed until question.resolve answers it, and the answer picks the on_answer branch.
        gateway = standin.StandinGateway(TOKEN, {
            "on_create": [{"send": {"type": "event", "event": "chat",
                                    "payload": {"sessionKey": "{key}", "runId": "{runId}", "text": "on {key}"}}}],
            "on_answer": {"Heathrow only": [{"status": "done"}]},
            "sessions": [{"key": "agent:main:telegram-7", "label": "Telegram", "status": "running"}],
            "cron": [{"id": "cron-1", "enabled": True}]})
        created = gateway.default_answer("sessions.create", {"label": LABEL, "message": "m", "idempotencyKey": JOB_ID})
        key, run = created["key"], created["runId"]
        self.assertEqual(key, "agent:main:standin-2", "numbered after the session that was already there")
        (steps, session), = gateway.take_follow_ups()
        self.assertEqual(gateway.take_follow_ups(), [])
        self.assertEqual(standin._placed(steps[0]["send"], session)["payload"],
                         {"sessionKey": key, "runId": run, "text": f"on {key}"})
        self.assertEqual(gateway.answers("question.list", {}), [{"payload": {"questions": []}}])
        gateway.raise_question({"id": "airports", "questions": [{"questionId": "airports", "question": "Which?",
                                                                 "options": [{"label": "Any"},
                                                                             {"label": "Heathrow only"}]}]}, session)
        listed = gateway.default_answer("question.list", {})["questions"]
        self.assertEqual([(item["id"], item["sessionKey"], item["runId"], item["status"]) for item in listed],
                         [("airports-1", key, run, "pending")])
        answer = {"id": "airports-1", "answers": {"answers": {"airports": ["Heathrow only"]}}, "resolvedBy": "aster"}
        self.assertEqual(gateway.answers("question.resolve", answer),
                         [{"payload": {"status": "answered", "answers": {"answers": {"airports": ["Heathrow only"]}}}}])
        self.assertEqual(gateway.take_follow_ups(), [([{"status": "done"}], session)])
        self.assertEqual(gateway.default_answer("question.list", {}), {"questions": []})
        # a record no longer pending: INVALID_REQUEST, the gateway's code for it (there is no NOT_FOUND among them);
        # question.get shows what happened to it
        self.assertEqual(gateway.answers("question.resolve", answer)[0]["error"]["code"], "INVALID_REQUEST",
                         "the first answer won")
        got = gateway.default_answer("question.get", {"id": "airports-1"})["question"]
        self.assertEqual((got["id"], got["status"], got["answers"]),
                         ("airports-1", "answered", {"answers": {"airports": ["Heathrow only"]}}))
        for method, params in (("question.resolve", {"id": "never-raised", "cancel": True, "resolvedBy": "aster"}),
                               ("question.get", {"id": "never-raised"})):
            with self.subTest(method=method):
                self.assertEqual(gateway.answers(method, params)[0]["error"]["code"], "INVALID_REQUEST")
        gateway.history[key] = [{"role": "assistant", "content": "done"}]
        self.assertEqual(gateway.default_answer("chat.history", {"sessionKey": key}),
                         {"messages": [{"role": "assistant", "content": "done"}]})
        self.assertEqual(gateway.default_answer("chat.history", {"sessionKey": "other"}), {})
        self.assertEqual(gateway.default_answer("cron.list", {}), {"jobs": [{"id": "cron-1", "enabled": True}]})
        self.assertEqual(gateway.default_answer("cron.update", {"id": "cron-1", "patch": {"enabled": False}}),
                         {"ok": True})
        self.assertEqual(gateway.cron, [{"id": "cron-1", "enabled": False}])
        refused = gateway.answers("cron.update", {"id": "nope", "patch": {"enabled": True}})[0]["error"]
        self.assertEqual((refused["code"], refused["details"]), ("INVALID_REQUEST",
                                                                 {"code": "CRON_JOB_NOT_FOUND", "jobId": "nope"}))
        self.assertEqual(gateway.default_answer("sessions.abort", {"key": "agent:main:telegram-7"})["status"], "aborted")
        plain = standin.StandinGateway(TOKEN)  # without those keys the plain answers stay, as the tests above expect
        for method in ("question.list", "question.resolve", "question.get", "chat.history", "cron.list",
                       "cron.update"):
            with self.subTest(method=method):
                self.assertEqual(plain.default_answer(method, {"id": "x", "sessionKey": "k",
                                                               "patch": {"enabled": True}}), {})

    def test_standin_refuses_to_shadow_the_real_gateway(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        marker = Path(folder.name) / "aster-bridge"
        self.assertEqual(standin.REAL_GATEWAY_PORT, 18789)
        self.assertIsNone(standin.refusal("127.0.0.1", 18789, vm_marker=marker), "the Mac's desk rehearsal")
        marker.mkdir()
        self.assertIn("18789", standin.refusal("127.0.0.1", 18789, vm_marker=marker))
        self.assertIsNone(standin.refusal("127.0.0.1", 18790, vm_marker=marker), "another port")
        for host in ("0.0.0.0", "192.168.1.20", "::", "gateway.example"):
            with self.subTest(host=host):
                self.assertIn("loopback", standin.refusal(host, 18790, vm_marker=marker))
        self.assertIsNone(standin.refusal("::1", 18790, vm_marker=marker))
        with self.assertRaises(ValueError):
            standin.StandinGateway(TOKEN, host="0.0.0.0")
        for argv in (["--host", "0.0.0.0"], ["--scenario", "no_such_scenario"], ["--time-scale", "0"]):
            with self.subTest(argv=argv):
                stderr = io.StringIO()
                with contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as raised:
                    standin.main(["--token", TOKEN, "--port", "0"] + argv)
                self.assertEqual(raised.exception.code, 2)
                self.assertNotIn(TOKEN, stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
