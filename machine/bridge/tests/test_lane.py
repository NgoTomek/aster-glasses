"""Tests for aster_bridge.lane: the bridge's client for aster-api's hands lane (cloud-bridge P18; design §4.8;
WIRE.md §1, §5, §8, §9).

Most tests drive Lane against FakeLaneHTTP, an in-memory aster-api whose replies each test scripts, with a fake clock:
nothing sleeps for real and nothing opens a socket. Where the runtime's own behaviour is the point (B5's fail-closed
confirm, a revoke's aborts), the lane drives the real OpenClawRuntime over test_openclaw_runtime's FakeGateway.
LaneHTTPTests run the real HTTP client against a small server on 127.0.0.1. Every token and value is synthetic.
"""

from __future__ import annotations

import asyncio
import copy
import hashlib
import http.server
import json
import logging
import os
import stat
import tempfile
import threading
import time
import unittest
import uuid
from pathlib import Path

from aster_bridge import VERSION
from aster_bridge import lane as ln
from aster_bridge.config import Config
from aster_bridge.lane import Lane, LaneError, LaneHTTP, LaneTiming
from aster_bridge.openclaw_runtime import OpenClawRuntime, RuntimeTiming
from aster_bridge.state import BridgeState

from . import wire_fixture
from .test_openclaw_runtime import EMAIL, FLIGHTS, T0, Clock, FakeGateway, job_event, question, record

TOKEN = "synthetic-bridge-token-0123456789abcdefABCD"  # 43 characters, the token's form
BRIDGE_ID = "b_1a2b3c4d5e6f"
LOGGER = "aster_bridge"


def unreachable(route="inbox"):
    return LaneError(route, reason="connection refused")


def refused(route, status, code):
    return LaneError(route, status, code)


def page(*seqs, next_seq=None, halted=False, job_id=FLIGHTS):
    events = [{"seq": seq, "jobId": job_id, "type": "steer", "at": "2026-10-24T08:12:30.000Z",
               "body": {"text": f"steer {seq}", "extend": False, "limits": None}} for seq in seqs]
    return {"events": events, "next": seqs[-1] if next_seq is None and seqs else next_seq, "halted": halted,
            "retryAfterMs": None}


def posted(job_id, kind, body=None):
    return {"id": str(uuid.uuid4()), "jobId": job_id, "type": kind, "bridgeAt": "2026-10-24T08:12:06.120Z",
            "body": body or {}}


def on_disk(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


class FakeLaneHTTP:
    """LaneHTTP's surface in memory. Each route's replies are a queue: a dict is the reply, a LaneError is raised, a
    callable makes the reply from the request. An empty queue gives the route's quiet default."""

    def __init__(self):
        self.calls = []
        self.replies = {"inbox": [], "events": [], "heartbeat": [], "pair_start": [], "pair_poll": []}

    def _reply(self, route, default, *args):
        queue = self.replies[route]
        reply = queue.pop(0) if queue else default
        if callable(reply):
            reply = reply(*args)
        if isinstance(reply, Exception):
            raise reply
        return copy.deepcopy(reply)

    async def inbox(self, token, after, wait):
        self.calls.append(("inbox", token, {"after": after, "wait": wait}))
        return self._reply("inbox", {"events": [], "next": after, "halted": False, "retryAfterMs": None}, after, wait)

    async def post_events(self, token, events):
        self.calls.append(("events", token, copy.deepcopy(events)))
        default = {"accepted": len(events), "duplicates": 0, "closed": [], "upSeq": 0}
        return self._reply("events", default, events)

    async def heartbeat(self, token, body):
        self.calls.append(("heartbeat", token, copy.deepcopy(body)))
        return self._reply("heartbeat", {"ok": True, "halted": False, "serverTime": "2026-10-24T08:12:06.120Z"}, body)

    async def pair_start(self, name, runtime, version, token_hash):
        self.calls.append(("pair_start", None, {"name": name, "runtime": runtime, "version": version,
                                                "tokenHash": token_hash}))
        return self._reply("pair_start", {"code": "482913", "words": "maple river candle north", "expiresIn": 600})

    async def pair_poll(self, token, code):
        self.calls.append(("pair_poll", token, {"code": code}))
        return self._reply("pair_poll", {"status": "pending", "bridgeId": None, "fromSeq": None})

    def routes(self):
        return [call[0] for call in self.calls]

    def batches(self):
        return [call[2] for call in self.calls if call[0] == "events"]


class FakeRuntime:
    """The Runtime surface Lane drives, recording what it was handed. apply_page notes the cursor state.json held at
    that moment, so a test can tell the cursor was saved only after the page was applied."""

    name = "openclaw"

    def __init__(self, state):
        self.state = state
        self.pages = []
        self.halted = []
        self.revokes = 0
        self.lane_losses = []
        self.closes = 0
        self.busy = False
        self.counts = {"running": 0, "queued": 0}
        self.fail_next_page = False

    async def apply_page(self, events):
        saved = on_disk(self.state.path)["inboxCursor"] if os.path.exists(self.state.path) else None
        self.pages.append((copy.deepcopy(events), saved))
        if self.fail_next_page:
            self.fail_next_page = False
            raise RuntimeError("the runtime failed while applying the page")

    async def tick(self):
        pass

    def reconcile_halted(self, halted):
        self.halted.append(halted)

    def heartbeat_fields(self):
        return dict(self.counts)

    async def revoke(self):
        self.revokes += 1

    async def lane_lost(self):
        self.lane_losses.append(True)

    async def close(self):
        self.closes += 1


class FakeLink:
    """The GatewayLink parts the heartbeat reads."""

    def __init__(self, status="up", version="2026.10.6", admin=True, warnings=()):
        self.status, self.version, self.admin, self._warnings = status, version, admin, list(warnings)
        self.listeners = []

    def heartbeat_fields(self):
        return {"gateway": self.status, "runtimeVersion": self.version, "admin": self.admin}

    def warnings(self):
        return list(self._warnings)

    def on_status(self, listener):
        self.listeners.append(listener)


class _Capture(logging.Handler):
    def __init__(self):
        super().__init__(logging.DEBUG)
        self.lines = []

    def emit(self, record):
        self.lines.append(self.format(record))


class LaneTestCase(unittest.IsolatedAsyncioTestCase):
    maxDiff = None

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        self.clock = Clock(1000.0)
        self.http = FakeLaneHTTP()
        self.capture = _Capture()
        logger = logging.getLogger(LOGGER)
        saved = (logger.level, logger.propagate)
        logger.addHandler(self.capture)
        logger.setLevel(logging.DEBUG)
        logger.propagate = False
        self.addCleanup(self._restore_logger, logger, saved)
        self.addCleanup(self.no_token_in_logs)

    def _restore_logger(self, logger, saved):
        logger.removeHandler(self.capture)
        logger.setLevel(saved[0])
        logger.propagate = saved[1]

    def no_token_in_logs(self):
        self.assertNotIn(TOKEN, "\n".join(self.capture.lines), "the bridge token never reaches a log")

    def config(self, **changes):
        values = {"api_base": "http://127.0.0.1:9", "state_path": str(self.dir / "state.json"),
                  "busy_file": str(self.dir / "run" / "busy"), "update_status_file": str(self.dir / "update-status")}
        values.update(changes)
        return Config(**values)

    def paired_state(self, cursor=0):
        state = BridgeState(self.dir / "state.json")
        state.token, state.bridge_id, state.name, state.inbox_cursor = TOKEN, BRIDGE_ID, "aster-machine", cursor
        state.save()
        return state

    def lane(self, state, runtime=None, gateway=None, **timing):
        sleeps = []

        async def sleep(delay):  # a fake sleep: the clock moves, the loop gets a turn
            sleeps.append(delay)
            self.clock.advance(delay)
            await asyncio.sleep(0)

        lane = Lane(self.config(), state, self.http, runtime if runtime is not None else FakeRuntime(state),
                    gateway=gateway, timing=LaneTiming(**timing), clock=self.clock, sleep=sleep)
        lane.sleeps = sleeps
        return lane


# -- the inbox ---------------------------------------------------------------------------------------------------------

class InboxTests(LaneTestCase):

    async def test_inbox_cursor_persisted_after_apply(self):
        state = self.paired_state(cursor=4)
        runtime = FakeRuntime(state)
        lane = self.lane(state, runtime)
        self.http.replies["inbox"].append(page(5, 6))
        await lane.poll_inbox()
        self.assertEqual(self.http.calls[0], ("inbox", TOKEN, {"after": 4, "wait": 0}), "the first poll does not wait")
        events, cursor_then = runtime.pages[0]
        self.assertEqual([event["seq"] for event in events], [5, 6])
        self.assertEqual(cursor_then, 4, "the page was applied while state.json still held the old cursor")
        self.assertEqual(on_disk(state.path)["inboxCursor"], 6, "then the new cursor was saved")
        self.assertEqual(runtime.halted, [False], "every reply's halted flag reaches the runtime, after its page")

        # A crash while applying keeps the cursor: the next poll asks from it again.
        runtime.fail_next_page = True
        self.http.replies["inbox"].append(page(7, 8))
        with self.assertRaises(RuntimeError):
            await lane.poll_inbox()
        self.assertEqual(on_disk(state.path)["inboxCursor"], 6)
        self.assertEqual(state.inbox_cursor, 6)

        # The page comes again, with a seq already applied and a repeat: each seq is applied once, in order.
        self.http.replies["inbox"].append(page(8, 6, 7, 8, next_seq=8))
        await lane.poll_inbox()
        self.assertEqual(self.http.calls[-1][2], {"after": 6, "wait": 25})
        self.assertEqual([event["seq"] for event in runtime.pages[-1][0]], [7, 8])
        self.assertEqual(on_disk(state.path)["inboxCursor"], 8)

        # An empty reply whose next is below the cursor (aster-api's downSeq is lower): the bridge goes on from there.
        self.http.replies["inbox"].append({"events": [], "next": 3, "halted": True, "retryAfterMs": None})
        await lane.poll_inbox()
        self.assertEqual(on_disk(state.path)["inboxCursor"], 3)
        self.assertEqual(runtime.halted[-1], True)
        self.assertEqual(len(runtime.pages), 3, "an empty page is not handed to the runtime")

    async def test_first_inbox_poll_after_a_start_does_not_wait(self):
        # Until aster-api's halted flag is in, the runtime starts nothing, applies no decision and allows nothing (a
        # stop_all may be waiting): the polls of a fresh start ask with wait 0 until one is answered, then wait 25 s.
        state = self.paired_state(cursor=4)
        lane = self.lane(state)
        self.http.replies["inbox"] = [unreachable(), page(), page()]
        for _ in range(3):
            await lane.inbox_round()
        self.assertEqual([call[2]["wait"] for call in self.http.calls if call[0] == "inbox"], [0, 0, 25])

    async def test_lane_missing_is_not_a_revoke(self):
        # WIRE.md §1: 404 not_found, 401 auth_required and 403 invalid_token mean aster-api has no lane yet. The bridge
        # keeps its token and tries again with backoff (1, 2, 4 ... 30 s); only 401 bridge_revoked unpairs it.
        state = self.paired_state()
        lane = self.lane(state)
        self.http.replies["inbox"] = [refused("inbox", 404, "not_found"), refused("inbox", 401, "auth_required"),
                                      refused("inbox", 403, "invalid_token"), unreachable(),
                                      refused("inbox", 503, "connection_unavailable"), page(1),
                                      refused("inbox", 404, None)]
        for _ in range(7):
            await lane.inbox_round()
        self.assertEqual(state.token, TOKEN)
        self.assertEqual(on_disk(state.path)["token"], TOKEN)
        self.assertEqual(lane.sleeps, [1.0, 2.0, 4.0, 8.0, 16.0, 1.0], "backoff doubles, and resets after a reply")
        self.assertEqual(lane.exit_status, None)
        text = "\n".join(self.capture.lines)
        self.assertIn(ln.LANE_MISSING, text)

    async def test_unknown_token_is_retried_never_unpaired(self):
        # 401 bridge_unknown (aster-api does not know this token, say over a passing fault on its side) is logged and
        # retried with backoff on every route. The token stays, nothing is revoked, the outbox keeps its events and
        # the lane goes on: forgetting the token for it could unpair the machine. Only 401 bridge_revoked unpairs it.
        state = self.paired_state()
        runtime = FakeRuntime(state)
        lane = self.lane(state, runtime)
        unknown = [refused("inbox", 401, "bridge_unknown")] * 3
        self.http.replies["inbox"] = unknown + [page(1)]
        self.http.replies["events"] = [refused("events", 401, "bridge_unknown")]
        self.http.replies["heartbeat"] = [refused("heartbeat", 401, "bridge_unknown")]
        lane.emit(posted(FLIGHTS, "log", {"text": "Opened the fares page"}))
        for _ in range(4):
            await lane.inbox_round()
        await lane.tick()
        await lane._heartbeat_round()
        self.assertEqual((state.token, on_disk(state.path)["token"], state.bridge_id), (TOKEN, TOKEN, BRIDGE_ID))
        self.assertEqual(lane.sleeps[:3], [1.0, 2.0, 4.0], "backoff, as for any failure")
        self.assertEqual([[event["seq"] for event in events] for events, _ in runtime.pages], [[1]],
                         "the lane goes on once aster-api answers")
        self.assertEqual((runtime.revokes, runtime.closes, lane.exit_status), (0, 0, None))
        self.assertEqual(len(state.outbox), 1, "the event waits for aster-api")
        self.assertIn("does not know this machine's token", "\n".join(self.capture.lines))

    async def test_retry_after_waits_as_aster_api_asks(self):
        state = self.paired_state()
        lane = self.lane(state)
        self.http.replies["inbox"] = [{"events": [], "next": 0, "halted": False, "retryAfterMs": 1000},
                                      LaneError("inbox", 429, "hands_rate_limited", retry_after=60)]
        await lane.inbox_round()
        await lane.inbox_round()
        self.assertEqual(lane.sleeps, [1.0, 60.0])


# -- the outbox --------------------------------------------------------------------------------------------------------

class OutboxTests(LaneTestCase):

    async def test_outbox_survives_restart(self):
        state = self.paired_state()
        lane = self.lane(state)
        events = [posted(FLIGHTS, "started", {"runtime": "openclaw", "sessionLabel": "Aster · Flights WAW"}),
                  posted(FLIGHTS, "progress", {"step": "Google Flights · reading fares", "found": [], "slot": "running"})]
        for event in events:
            lane.emit(event)
        state.save()  # the runtime saves state.json with the tick that posted them
        self.http.replies["events"].append(unreachable("events"))
        await lane.tick()
        self.assertEqual([event["id"] for event in state.outbox], [event["id"] for event in events])

        # The bridge restarts: its outbox comes back from state.json and goes out, ids unchanged.
        state = BridgeState.load(self.dir / "state.json")
        self.assertEqual(state.outbox, events)
        self.clock.advance(5)
        await self.lane(state).tick()
        self.assertEqual(self.http.batches()[-1], events, "the same events, the same ids: aster-api dedupes by id")
        self.assertEqual(state.outbox, [])
        self.assertEqual(on_disk(state.path)["outbox"], [], "the acknowledgement is saved")

        # A retried batch aster-api already has counts as handled too.
        state.enqueue(posted(FLIGHTS, "log", {"text": "Opened the fares page"}))
        self.http.replies["events"].append({"accepted": 0, "duplicates": 1, "closed": [], "upSeq": 9})
        self.clock.advance(5)
        await self.lane(state).tick()
        self.assertEqual(state.outbox, [])

    async def test_outbox_flush_once_per_second(self):
        state = self.paired_state()
        lane = self.lane(state)
        events = [posted(FLIGHTS, "log", {"text": f"line {number}"}) for number in range(45)]
        for event in events:
            lane.emit(event)
        await lane.tick()
        await lane.tick()
        self.clock.advance(0.5)
        await lane.tick()
        self.assertEqual([len(batch) for batch in self.http.batches()], [20], "at most one batch a second")
        self.clock.advance(0.5)
        await lane.tick()
        self.clock.advance(1.0)
        await lane.tick()
        self.clock.advance(1.0)
        await lane.tick()
        self.assertEqual([len(batch) for batch in self.http.batches()], [20, 20, 5])
        self.assertEqual([event["id"] for batch in self.http.batches() for event in batch],
                         [event["id"] for event in events], "in order, each once")
        self.assertEqual(state.outbox, [])

    async def test_refused_batch_goes_one_event_at_a_time(self):
        # WIRE.md §5: a 400 refuses the whole batch; the bridge then posts its events one at a time and drops each one
        # refused, so one bad event never blocks the outbox. A failure that is not a refusal stops and tries later.
        state = self.paired_state()
        lane = self.lane(state)
        good, bad, later = (posted(FLIGHTS, "log", {"text": "good"}), posted(FLIGHTS, "log", {"text": "bad"}),
                            posted(FLIGHTS, "log", {"text": "later"}))
        for event in (good, bad, later):
            lane.emit(event)
        self.http.replies["events"] = [refused("events", 400, "invalid_request"),
                                       {"accepted": 1, "duplicates": 0, "closed": [], "upSeq": 1},
                                       refused("events", 400, "invalid_request"), unreachable("events")]
        await lane.tick()
        self.assertEqual(self.http.batches(), [[good, bad, later], [good], [bad], [later]])
        self.assertEqual(state.outbox, [later], "the refused event is dropped; the one not sent waits")
        self.assertIn("dropped a log event aster-api refused (invalid_request)", "\n".join(self.capture.lines))

    async def test_closed_jobs_are_cancelled_on_the_machine(self):
        # WIRE.md §5: `closed` lists jobs aster-api already closed. The bridge stops their runs: each one it still
        # has open gets a cancel, as if the phone had sent one.
        state = self.paired_state()
        runtime = FakeRuntime(state)
        runtime.jobs = {FLIGHTS: object()}
        lane = self.lane(state, runtime)
        lane.emit(posted(FLIGHTS, "progress", {"step": "Working", "found": [], "slot": "running"}))
        self.http.replies["events"].append({"accepted": 0, "duplicates": 0, "closed": [FLIGHTS, "j_0000000000000000"],
                                            "upSeq": 4})
        await lane.tick()
        self.assertEqual([events for events, _ in runtime.pages],
                         [[{"seq": None, "jobId": FLIGHTS, "type": "cancel", "at": None, "body": {}}]])


# -- the heartbeat -----------------------------------------------------------------------------------------------------

class HeartbeatTests(LaneTestCase):

    async def test_heartbeat_body_keys_and_values(self):
        state = self.paired_state()
        runtime = FakeRuntime(state)
        runtime.counts = {"running": 2, "queued": 1}
        status = self.dir / "update-status"
        status.write_text("ok 2026.10.6\n", encoding="utf-8")
        written = int(round(T0 * 1000)) * 1_000_000
        os.utime(status, ns=(written, written))
        link = FakeLink(warnings=["no operator.admin: no cron pause on a stop, no incognito sessions"])
        lane = Lane(self.config(warnings=("ASTER_BRIDGE_MAX_JOBS must be 1 to 3; using 3",)), state, self.http,
                    runtime, gateway=link, clock=self.clock)
        reply = await lane.heartbeat()
        self.assertEqual(reply["ok"], True)
        route, token, body = self.http.calls[-1]
        self.assertEqual((route, token), ("heartbeat", TOKEN))
        self.assertEqual(body, {"version": VERSION, "runtime": "openclaw", "runtimeVersion": "2026.10.6",
                                "gateway": "up", "running": 2, "queued": 1, "admin": True, "update": "ok",
                                "updateAt": "2026-10-24T08:12:05.200Z",
                                "warnings": ["ASTER_BRIDGE_MAX_JOBS must be 1 to 3; using 3",
                                             "no operator.admin: no cron pause on a stop, no incognito sessions"]})

    async def test_update_status_file_codes(self):
        path = self.dir / "status"
        for text, update in (("ok 2026.10.6", "ok"), ("rolled_back 2026.10.5", "rolled_back"),
                             ("rolled_back_bridge 2026.10.5", "rolled_back_bridge"), ("failed backup", "failed"),
                             ("skipped_busy", None), ("garbage here", None), ("", None)):
            with self.subTest(text=text):
                path.write_text(text + "\n", encoding="utf-8")
                found, at = ln.read_update_status(path)
                self.assertEqual(found, update)
                self.assertEqual(at is None, update is None)
        self.assertEqual(ln.read_update_status(self.dir / "missing"), (None, None))

    async def test_warnings_are_cut_and_capped(self):
        state = self.paired_state()
        link = FakeLink(status="down", version=None, admin=False,
                        warnings=["gateway down: " + "x " * 60, "two", "three"])
        lane = Lane(self.config(warnings=("one", "four", "five", "six")), state, self.http, FakeRuntime(state),
                    gateway=link, clock=self.clock)
        body = lane.heartbeat_body()
        self.assertEqual(len(body["warnings"]), 5)
        self.assertTrue(all(len(line) <= 80 for line in body["warnings"]))
        # aster-api's heartbeat validator takes runtimeVersion as text only: before any hello-ok it is "".
        self.assertEqual((body["gateway"], body["runtimeVersion"], body["admin"]), ("down", "", False))

    async def test_gateway_status_change_sends_a_heartbeat_soon(self):
        # The phone shows the machine online only after a heartbeat that says the gateway is up: a status change does
        # not wait for the next 20 s round.
        state = self.paired_state()
        link = FakeLink(status="down")
        lane = Lane(self.config(), state, self.http, FakeRuntime(state), gateway=link, clock=self.clock)
        self.assertEqual(len(link.listeners), 1)
        await lane.heartbeat()
        self.assertFalse(lane.heartbeat_due())
        self.clock.advance(5)
        link.status = "up"
        link.listeners[0]("up")
        self.assertTrue(lane.heartbeat_due())
        await lane.heartbeat()
        self.assertEqual(self.http.calls[-1][2]["gateway"], "up")
        self.assertFalse(lane.heartbeat_due())
        self.clock.advance(20)
        self.assertTrue(lane.heartbeat_due(), "and every 20 s")


# -- revoke, lane loss and the busy flag -------------------------------------------------------------------------------

class RuntimeLaneTests(LaneTestCase):
    """The lane with the real OpenClawRuntime over FakeGateway (one fake clock for both)."""

    def runtime(self, state, lane, synced=True):
        self.gw = FakeGateway()
        clock = self.clock
        clock.now = T0
        runtime = OpenClawRuntime(self.gw, state, emit=lane.emit, config=self.config(), clock=clock,
                                  timing=RuntimeTiming(question_poll=0.0, approval_poll=0.0))
        lane.runtime = runtime
        self.addAsyncCleanup(runtime.close)
        if synced:  # as after the lane's first inbox reply (aster-api's halted flag)
            runtime.reconcile_halted(runtime.halted)
        return runtime

    async def test_the_lanes_first_reply_opens_the_restart_window(self):
        # a job saved before a restart waits for aster-api's halted flag, which the first poll (wait 0) brings
        state = self.paired_state()
        lane = self.lane(state, runtime=None)
        runtime = self.runtime(state, lane, synced=False)
        await runtime.apply_page([job_event(1, FLIGHTS)])
        await runtime.tick()
        self.assertEqual(self.gw.params("sessions.create"), [])
        self.http.replies["inbox"] = [{"events": [], "next": 0, "halted": False, "retryAfterMs": None}]
        await lane.inbox_round()
        await runtime.tick()
        self.assertEqual(len(self.gw.params("sessions.create")), 1)
        self.assertEqual(self.http.calls[-1][2]["wait"], 0)

    async def test_a_stop_in_a_reply_with_a_stale_halted_flag_holds(self):
        state = self.paired_state()
        lane = self.lane(state, runtime=None)
        runtime = self.runtime(state, lane)
        await runtime.apply_page([job_event(1, FLIGHTS)])
        await runtime.tick()
        stop = {"seq": 1, "jobId": None, "type": "stop_all", "at": "2026-10-24T08:12:30.000Z", "body": {}}
        self.http.replies["inbox"] = [{"events": [stop], "next": 1, "halted": False, "retryAfterMs": None}]
        await lane.poll_inbox()
        await runtime.tick()
        self.assertTrue(runtime.halted, "aster-api read its flag before the stop it sent: the stop stands")
        self.assertEqual([event["body"]["code"] for event in state.outbox if event["type"] == "notice"], ["halted"])

    async def test_revoked_token_aborts_and_exits_3(self):
        state = self.paired_state()
        lane = self.lane(state, runtime=None)
        runtime = self.runtime(state, lane)
        await runtime.apply_page([job_event(1, FLIGHTS)])
        await runtime.tick()
        key = next(iter(self.gw.sessions))
        self.assertTrue(runtime.busy)
        self.http.replies["inbox"].append(refused("inbox", 401, "bridge_revoked"))
        status = await asyncio.wait_for(lane.run(), 5)
        self.assertEqual(status, ln.EXIT_UNPAIRED)
        self.assertEqual(ln.EXIT_UNPAIRED, 3)
        self.assertIn(("sessions.abort", {"key": key, "clearQueued": True}), self.gw.calls)
        saved = on_disk(state.path)
        self.assertEqual((saved["token"], saved["bridgeId"], saved["jobs"], saved["outbox"]), (None, None, {}, []))
        self.assertFalse(os.path.exists(self.config().busy_file), "the busy flag goes with the jobs")
        self.assertIn("run aster-bridge pair", "\n".join(self.capture.lines))

    async def test_confirm_denied_after_lane_loss(self):
        # B5: with aster-api out of reach for 60 s, an open confirm is answered "Don't" and the resolved event waits
        # in the outbox. Before 60 s nothing is answered: nothing is approved or denied without a lane decision.
        state = self.paired_state()
        lane = self.lane(state, runtime=None)
        runtime = self.runtime(state, lane)
        await runtime.apply_page([job_event(1, FLIGHTS)])
        await runtime.tick()
        key = next(iter(self.gw.sessions))
        self.gw.records.append(record("ask-1", key, [question(
            "confirm_send", "Confirm", "Send email to Sam Patel · gmail.com: Running late?", ["Send", "Don't"])],
            T0 + 900))
        await runtime.tick()
        self.assertEqual([event["type"] for event in state.outbox], ["started", "confirm"])
        lane.mark_inbox_ok()  # the last inbox reply came now; from here on aster-api is out of reach
        self.http.replies["events"] = [unreachable("events")] * 10
        self.http.replies["inbox"] = [unreachable()] * 10
        self.clock.advance(59.5)
        await lane.tick()
        self.assertNotIn("question.resolve", [method for method, _ in self.gw.calls])
        self.assertEqual(self.gw.records[0]["status"], "pending")
        self.clock.advance(0.5)
        await lane.tick()
        self.assertEqual(self.gw.records[0]["status"], "answered")
        resolve = [params for method, params in self.gw.calls if method == "question.resolve"]
        self.assertEqual(resolve, [{"id": "ask-1", "answers": {"answers": {"confirm_send": ["Don't"]}},
                                    "resolvedBy": "aster"}])
        self.assertEqual([event["type"] for event in state.outbox], ["started", "confirm", "resolved"])
        self.assertEqual(state.outbox[-1]["body"]["outcome"], "denied")
        self.assertEqual(state.outbox[-1]["body"]["by"], "timeout")

        # aster-api is back: the confirm and its resolved go out, in order.
        self.http.replies["events"] = []
        self.http.replies["inbox"] = [page()]
        self.clock.advance(30)
        await lane.inbox_round()
        await lane.tick()
        self.assertEqual([event["type"] for event in self.http.batches()[-1]], ["started", "confirm", "resolved"])
        self.assertEqual(state.outbox, [])

    async def test_lane_loss_ends_when_aster_api_answers(self):
        # B5 fails confirms closed only while aster-api is out of reach. Once an inbox poll is answered again, lane loss
        # ends: a confirm relayed after that waits for his decision (its own 120 s fail-closed time still runs).
        state = self.paired_state()
        lane = self.lane(state, runtime=None)
        runtime = self.runtime(state, lane)
        await runtime.apply_page([job_event(1, FLIGHTS)])
        await runtime.tick()
        key = next(iter(self.gw.sessions))
        lane.mark_inbox_ok()  # the last answer before the outage
        self.http.replies["inbox"] = [unreachable()]
        await lane.inbox_round()
        self.clock.advance(61)
        await lane.tick()
        self.assertGreaterEqual(lane.lane_down_for, 60)
        self.assertIn("has not answered for", "\n".join(self.capture.lines), "lane loss began")

        # aster-api answers again, then a confirm is relayed
        self.http.replies["inbox"] = [page()]
        await lane.inbox_round()
        self.assertLess(lane.lane_down_for, 1, "lane loss counts from the last answer")
        self.gw.records.append(record("ask-2", key, [question(
            "confirm_send", "Confirm", "Send email to Sam Patel · gmail.com: Running late?", ["Send", "Don't"])],
            T0 + 900))
        await runtime.tick()
        self.assertEqual(state.outbox[-1]["type"], "confirm")

        # 30 s on: over 60 s since the outage began, 30 s since aster-api last answered
        self.clock.advance(30)
        for _ in range(3):
            await lane.tick()
            await runtime.tick()
        self.assertEqual(self.gw.records[-1]["status"], "pending", "the confirm waits for his decision")
        self.assertNotIn("question.resolve", self.gw.methods())
        self.assertNotIn("resolved", [event["type"] for event in state.outbox])
        self.assertLess(lane.lane_down_for, 60)

    async def test_pairing_again_fails_the_old_runs_closed(self):
        # Pairing again over a pairing with open jobs (the service stopped by hand, then aster-bridge pair). On Approve
        # aster-api revokes the old bridge and fails its jobs machine_replaced, but their OpenClaw runs would go on
        # unsupervised, an open confirm left to OpenClaw's own expiry. So each started job's session goes to stopKeys
        # (pairing needs no gateway): the next run answers its open items no and aborts it, as a revoke's leftovers.
        state = self.paired_state()
        lane = self.lane(state, runtime=None)
        runtime = self.runtime(state, lane)
        await runtime.apply_page([job_event(1, FLIGHTS)])
        await runtime.tick()
        key = next(iter(self.gw.sessions))
        self.gw.records.append(record("ask-1", key, [question(
            "confirm_send", "Confirm", "Send email to Sam Patel · gmail.com: Running late?", ["Send", "Don't"])],
            T0 + 900))
        await runtime.tick()
        self.assertEqual(state.outbox[-1]["type"], "confirm")
        await runtime.close()  # sudo systemctl stop aster-bridge

        saved = BridgeState.load(state.path)
        runs = saved.jobs[FLIGHTS]["runIds"]
        self.assertTrue(runs)
        saved.jobs[EMAIL] = {"jobId": EMAIL, "label": "Email Sam", "key": None, "body": {"request": "x"}}  # queued
        older = {"agent:main:older": {"runIds": ["run-0"], "items": False}}  # a revoke's leftover, still to abort
        saved.extra["stopKeys"] = copy.deepcopy(older)
        saved.save()
        self.http.replies["pair_poll"] = [{"status": "approved", "bridgeId": "b_99aa88bb77cc", "fromSeq": 41}]
        await ln.pair_machine(self.http, saved, name="aster-machine", runtime="openclaw", on_code=lambda *_: None,
                              poll_interval=0.01)
        after = on_disk(state.path)
        self.assertEqual((after["bridgeId"], after["jobs"], after["outbox"], after["inboxCursor"]),
                         ("b_99aa88bb77cc", {}, [], 41))
        self.assertEqual(after["stopKeys"], dict(older, **{key: {"runIds": runs, "items": True}}),
                         "the started job's run is kept to stop; the queued job never reached OpenClaw")
        self.assertNotIn("question.resolve", self.gw.methods(), "pairing itself reaches no gateway")

        # The next run, on the same OpenClaw: the open confirm is answered no, then the run is aborted.
        again = OpenClawRuntime(self.gw, BridgeState.load(state.path), emit=lambda event: None, config=self.config(),
                                clock=self.clock, timing=RuntimeTiming(question_poll=0.0, approval_poll=0.0))
        self.addAsyncCleanup(again.close)
        before = len(self.gw.calls)
        await again.tick()
        made = self.gw.calls[before:]
        methods = [method for method, _ in made]
        self.assertIn(("question.resolve", {"id": "ask-1", "answers": {"answers": {"confirm_send": ["Don't"]}},
                                            "resolvedBy": "aster"}), made)
        self.assertIn(("sessions.abort", {"key": key, "clearQueued": True}), made)
        self.assertLess(methods.index("question.resolve"), methods.index("sessions.abort"), "B5: its no first")
        self.assertEqual(self.gw.sessions[key]["status"], "killed")
        self.assertNotIn("stopKeys", on_disk(state.path), "every run landed: nothing left to stop")

    async def test_pairing_again_stops_a_run_whose_create_answer_never_came(self):
        # The bridge died mid-create: sessions.create went out (createSent) and OpenClaw started the run, but its key
        # never reached state.json. Pairing again keeps the job's session label (stopLabels), so the next run looks the
        # session up, answers its open items no and aborts it, instead of forgetting a run that goes on unwatched.
        state = self.paired_state()
        lane = self.lane(state, runtime=None)
        runtime = self.runtime(state, lane)
        self.gw.late["sessions.create"] = 1  # applied; its answer never came
        await runtime.apply_page([job_event(1, FLIGHTS)])
        await runtime.tick()
        await runtime.close()  # sudo systemctl stop aster-bridge
        key = next(iter(self.gw.sessions))
        saved = BridgeState.load(state.path)
        label = saved.jobs[FLIGHTS]["sessionLabel"]
        self.assertEqual((saved.jobs[FLIGHTS]["createSent"], saved.jobs[FLIGHTS]["key"]), (True, None))
        self.gw.records.append(record("ask-1", key, [question(
            "confirm_send", "Confirm", "Send email to Sam Patel · gmail.com: Running late?", ["Send", "Don't"])],
            T0 + 900))
        self.http.replies["pair_poll"] = [{"status": "approved", "bridgeId": "b_99aa88bb77cc", "fromSeq": 41}]
        await ln.pair_machine(self.http, saved, name="aster-machine", runtime="openclaw", on_code=lambda *_: None,
                              poll_interval=0.01)
        after = on_disk(state.path)
        self.assertEqual((after["jobs"], after.get("stopLabels"), after.get("stopKeys"), after["inboxCursor"]),
                         ({}, [label], None, 41))
        self.assertIn("1 job(s) on OpenClaw", "\n".join(self.capture.lines))

        # The next run, on the same OpenClaw: found by its label, its open confirm answered no, then its run aborted.
        again = OpenClawRuntime(self.gw, BridgeState.load(state.path), emit=lambda event: None, config=self.config(),
                                clock=self.clock, timing=RuntimeTiming(question_poll=0.0, approval_poll=0.0))
        self.addAsyncCleanup(again.close)
        before = len(self.gw.calls)
        await again.tick()
        made = self.gw.calls[before:]
        methods = [method for method, _ in made]
        self.assertEqual(made[0], ("sessions.list", {"label": label}))
        self.assertIn(("question.resolve", {"id": "ask-1", "answers": {"answers": {"confirm_send": ["Don't"]}},
                                            "resolvedBy": "aster"}), made)
        self.assertIn(("sessions.abort", {"key": key, "clearQueued": True}), made)
        self.assertLess(methods.index("question.resolve"), methods.index("sessions.abort"), "B5: its no first")
        self.assertEqual(self.gw.sessions[key]["status"], "killed")
        self.assertNotIn("stopLabels", on_disk(state.path), "found and stopped: nothing left to stop")
        self.assertEqual(self.gw.methods().count("sessions.create"), 1)

    async def test_revoke_keeps_the_runs_it_could_not_stop(self):
        # 401 bridge_revoked forgets the token even when the runtime's revoke fails part-way. A started job's run must
        # not go on unsupervised then: its session goes to stopKeys, which a paired bridge aborts when it next runs. A
        # job whose create went out but whose key never came is kept by its session label (stopLabels) the same way.
        state = self.paired_state()
        unbound = "Aster · Gym prices · j_e7a2b5d9c0f41863"
        state.jobs = {FLIGHTS: {"jobId": FLIGHTS, "label": "Flights WAW", "key": "agent:main:aster-1",
                                "runIds": ["run-1"]},
                      EMAIL: {"jobId": EMAIL, "label": "Email Sam", "key": None, "body": {"request": "x"}},
                      "j_e7a2b5d9c0f41863": {"jobId": "j_e7a2b5d9c0f41863", "label": "Gym prices", "key": None,
                                             "createSent": True, "sessionLabel": unbound,
                                             "body": {"request": "y"}}}
        state.save()
        runtime = FakeRuntime(state)

        async def broken_revoke():
            raise RuntimeError("the gateway went away mid-revoke")

        runtime.revoke = broken_revoke
        lane = self.lane(state, runtime)
        self.http.replies["inbox"] = [refused("inbox", 401, "bridge_revoked")]
        self.assertEqual(await asyncio.wait_for(lane.run(), 5), ln.EXIT_UNPAIRED)
        saved = on_disk(state.path)
        self.assertEqual((saved["token"], saved["jobs"]), (None, {}))
        self.assertEqual(saved["stopKeys"], {"agent:main:aster-1": {"runIds": ["run-1"], "items": True}},
                         "the queued job never reached OpenClaw: nothing to stop")
        self.assertEqual(saved["stopLabels"], [unbound], "the job whose create went out may run: kept by its label")

    async def test_busy_flag_while_jobs_run(self):
        state = self.paired_state()
        runtime = FakeRuntime(state)
        lane = self.lane(state, runtime)
        busy = Path(self.config().busy_file)
        busy.parent.mkdir()
        await lane.tick()
        self.assertFalse(busy.exists())
        runtime.busy = True
        await lane.tick()
        self.assertTrue(busy.exists(), "the nightly updater waits while this exists")
        self.assertEqual(stat.S_IMODE(busy.stat().st_mode) & 0o044, 0o044, "claw (the updater) can see it")
        runtime.busy = False
        await lane.tick()
        self.assertFalse(busy.exists())
        runtime.busy = True
        await lane.tick()
        lane.stop()
        self.assertEqual(await lane.run(), 0)
        self.assertFalse(busy.exists(), "a stopped bridge leaves no busy flag behind")

    async def test_stop_closes_the_http_client(self):
        # stop() (SIGTERM) also ends the lane's calls in flight (LaneHTTP.close), so the process need not wait for the
        # inbox long-poll; run() closes it on the way out too (after a revoke, a heartbeat may still be in flight).
        state = self.paired_state()
        closes = []
        self.http.close = lambda: closes.append(True)
        lane = self.lane(state)
        lane.stop()
        self.assertEqual(closes, [True])
        self.assertEqual(await lane.run(), 0)
        self.assertEqual(len(closes), 2)

    async def test_busy_flag_without_its_folder_is_skipped(self):
        state = self.paired_state()
        runtime = FakeRuntime(state)
        runtime.busy = True
        lane = self.lane(state, runtime)
        await lane.tick()
        await lane.tick()
        self.assertFalse(Path(self.config().busy_file).exists())
        notes = [line for line in self.capture.lines if "busy flag" in line]
        self.assertEqual(len(notes), 1, "said once, not on every tick")


# -- pairing -----------------------------------------------------------------------------------------------------------

class PairingTests(LaneTestCase):

    async def test_pairing_sends_the_hash_and_starts_at_from_seq(self):
        # WIRE.md §5: the approved pair poll reply carries fromSeq, the lane's down cursor when the phone approved this
        # machine. Pairing saves it as the inbox cursor with the token, before the daemon's first poll, and polls the
        # inbox no more: aster-api serves nothing at or below it (an old stop_all would abort his runs, an old job
        # would start again), and a job the phone creates between the approve and that first poll is above it.
        state = BridgeState(self.dir / "state.json")
        shown = []
        self.http.replies["pair_poll"] = [{"status": "pending", "bridgeId": None, "fromSeq": None},
                                          {"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": 41}]
        bridge_id = await ln.pair_machine(self.http, state, name="aster-machine", runtime="openclaw",
                                          on_code=lambda code, words, expires: shown.append((code, words, expires)),
                                          poll_interval=0.01)
        self.assertEqual(bridge_id, BRIDGE_ID)
        self.assertEqual(shown, [("482913", "maple river candle north", 600)])
        start = self.http.calls[0]
        token = state.token
        self.assertRegex(token, r"^[A-Za-z0-9_-]{43}$")
        self.assertEqual(start, ("pair_start", None, {"name": "aster-machine", "runtime": "openclaw",
                                                      "version": VERSION,
                                                      "tokenHash": hashlib.sha256(token.encode("ascii")).hexdigest()}))
        self.assertEqual([call[:2] for call in self.http.calls[1:]], [("pair_poll", token), ("pair_poll", token)],
                         "no head poll: the inbox is the daemon's")
        saved = on_disk(state.path)
        self.assertEqual((saved["token"], saved["bridgeId"], saved["name"], saved["inboxCursor"]),
                         (token, BRIDGE_ID, "aster-machine", 41))
        self.assertNotIn(ln.START_AT_HEAD, saved)
        self.assertEqual(stat.S_IMODE(os.stat(state.path).st_mode), 0o600)
        self.assertNotIn(token, "\n".join(self.capture.lines))

        # The daemon (aster-bridge run, a process of its own) polls from fromSeq: the job the phone created between
        # the approve and this poll (seq 42) is on its first page. Its first poll after a start does not wait for
        # the halted flag, as after any start; the next one long-polls from the page's last seq.
        daemon = BridgeState.load(state.path)
        runtime = FakeRuntime(daemon)
        lane = self.lane(daemon, runtime)
        self.http.replies["inbox"] = [{"events": [job_event(42, FLIGHTS)], "next": 42, "halted": False,
                                       "retryAfterMs": None}, page()]
        await lane.inbox_round()
        await lane.inbox_round()
        self.assertEqual([call[2] for call in self.http.calls if call[0] == "inbox"],
                         [{"after": 41, "wait": 0}, {"after": 42, "wait": 25}])
        self.assertEqual([[(event["seq"], event["type"]) for event in events] for events, _ in runtime.pages],
                         [[(42, "job")]], "the job created after the approve reaches the machine")
        self.assertEqual(on_disk(state.path)["inboxCursor"], 42)

    async def test_pairing_again_starts_at_the_new_from_seq_even_0(self):
        # A pairing over an older one: the old cursor and a head poll the old pairing still owed go. fromSeq 0 (a lane
        # that never sent this workspace a down event, the wire fixture's approved example) is a cursor like any other.
        state = self.paired_state(cursor=900)
        state.extra[ln.START_AT_HEAD] = True
        state.extra[ln.LANE_STATE] = {"inboxAt": "2026-10-24T08:12:06.120Z", "gateway": "up"}
        state.save()
        self.http.replies["pair_poll"] = [{"status": "approved", "bridgeId": "b_99aa88bb77cc", "fromSeq": 0}]
        await ln.pair_machine(self.http, state, name="aster-machine", runtime="openclaw", on_code=lambda *_: None,
                              poll_interval=0.01)
        saved = on_disk(state.path)
        self.assertEqual((saved["bridgeId"], saved["inboxCursor"]), ("b_99aa88bb77cc", 0))
        self.assertNotIn(ln.START_AT_HEAD, saved)
        self.assertNotIn(ln.LANE_STATE, saved)
        self.assertNotIn("inbox", self.http.routes())

    async def test_pairing_without_from_seq_falls_back_to_the_head_poll(self):
        # A server without fromSeq (or with one that is not a whole number of 0 or more): the head poll sets the
        # cursor, as before. It skips what came between the approve and it, but never replays the old machine's events.
        for number, reply in enumerate(({"status": "approved", "bridgeId": BRIDGE_ID},
                                        {"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": None},
                                        {"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": -1},
                                        {"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": "41"},
                                        {"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": True},
                                        {"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": 41.5}), start=1):
            with self.subTest(reply=reply):
                self.http = FakeLaneHTTP()
                state = BridgeState(self.dir / f"fallback-{number}.json")
                self.http.replies["pair_poll"] = [reply]
                self.http.replies["inbox"] = [{"events": [], "next": 12, "halted": False, "retryAfterMs": None}]
                await ln.pair_machine(self.http, state, name="aster-machine", runtime="openclaw",
                                      on_code=lambda *_: None, poll_interval=0.01)
                self.assertEqual(self.http.calls[-1], ("inbox", state.token, {"after": ln.HEAD_AFTER, "wait": 0}))
                saved = on_disk(state.path)
                self.assertEqual(saved["inboxCursor"], 12)
                self.assertNotIn(ln.START_AT_HEAD, saved)

    async def test_fallback_head_poll_retried_by_the_daemon_when_it_failed(self):
        state = BridgeState(self.dir / "state.json")
        self.http.replies["pair_poll"] = [{"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": None}]
        self.http.replies["inbox"] = [unreachable()]
        await ln.pair_machine(self.http, state, name="aster-machine", runtime="openclaw", on_code=lambda *_: None,
                              poll_interval=0.01)
        self.assertTrue(on_disk(state.path)[ln.START_AT_HEAD])
        lane = self.lane(state)
        self.http.replies["inbox"] = [{"events": [], "next": 12, "halted": False, "retryAfterMs": None}, page(13)]
        await lane.poll_inbox()
        await lane.poll_inbox()
        self.assertEqual([call[2] for call in self.http.calls if call[0] == "inbox"][-2:],
                         [{"after": ln.HEAD_AFTER, "wait": 0}, {"after": 12, "wait": 25}])
        self.assertNotIn(ln.START_AT_HEAD, on_disk(state.path))
        self.assertEqual(on_disk(state.path)["inboxCursor"], 13)

    async def test_pairing_declined_or_expired(self):
        for status in ("declined", "expired"):
            with self.subTest(status=status):
                state = BridgeState(self.dir / f"{status}.json")
                self.http.replies["pair_poll"] = [{"status": status, "bridgeId": None, "fromSeq": None}]
                with self.assertRaises(ln.PairingFailed) as caught:
                    await ln.pair_machine(self.http, state, name="aster-machine", runtime="openclaw",
                                          on_code=lambda *_: None, poll_interval=0.01)
                self.assertEqual(caught.exception.reason, status)
                self.assertFalse(os.path.exists(state.path), "nothing is saved")

    async def test_pairing_survives_a_poll_that_fails_once(self):
        state = BridgeState(self.dir / "state.json")
        self.http.replies["pair_poll"] = [unreachable("pair_poll"),
                                          {"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": 7}]
        await ln.pair_machine(self.http, state, name="aster-machine", runtime="openclaw", on_code=lambda *_: None,
                              poll_interval=0.01)
        self.assertEqual((state.bridge_id, state.inbox_cursor), (BRIDGE_ID, 7))

    async def test_fake_replies_have_the_wire_fixtures_keys(self):
        # The fake aster-api answers with exactly the keys of the shared wire fixture's replies (WIRE.md §14 item 14:
        # every key always present), so a key the lane adds (the pair poll's fromSeq) reaches these tests too.
        fixture = {route["name"]: route for route in wire_fixture()["routes"]}
        fake = FakeLaneHTTP()
        made = {"inbox": await fake.inbox(TOKEN, 0, 0), "bridge_events": await fake.post_events(TOKEN, []),
                "heartbeat": await fake.heartbeat(TOKEN, {}),
                "pair_start": await fake.pair_start("aster-machine", "openclaw", VERSION, "0" * 64),
                "pair_poll": await fake.pair_poll(TOKEN, "482913")}
        for name, reply in made.items():
            with self.subTest(route=name):
                keys = {frozenset(example["reply"]) for example in fixture[name]["examples"]
                        if example["status"] == 200}
                self.assertEqual(keys, {frozenset(reply)})


# -- the HTTP client ---------------------------------------------------------------------------------------------------

class _Recorder(http.server.BaseHTTPRequestHandler):
    """Answers from the server's script and records each request (method, path, headers, body)."""

    def log_message(self, *args):
        pass

    def _answer(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        self.server.seen.append((self.command, self.path, dict(self.headers.items()), body))
        status, reply, headers = self.server.script.pop(0)
        if callable(reply):  # a reply that waits (a long-poll aster-api holds)
            reply = reply()
        payload = reply if isinstance(reply, bytes) else json.dumps(reply).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            for name, value in headers.items():
                self.send_header(name, value)
            self.end_headers()
            self.wfile.write(payload)
        except OSError:  # the client went away first (a test that closes the client mid-call)
            pass

    do_GET = do_POST = _answer


class LaneHTTPTests(unittest.IsolatedAsyncioTestCase):

    def setUp(self):
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Recorder)
        self.server.seen, self.server.script = [], []
        thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 2)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.http = LaneHTTP(self.base, "https://aster-web.example.com", timeout=5)

    async def test_requests_carry_origin_and_token_only_where_needed(self):
        self.server.script = [(200, {"code": "482913", "words": "maple river candle north", "expiresIn": 600}, {}),
                              (200, {"events": [], "next": 0, "halted": False, "retryAfterMs": None}, {}),
                              (200, {"accepted": 1, "duplicates": 0, "closed": [], "upSeq": 1}, {})]
        await self.http.pair_start("aster-machine", "openclaw", VERSION, "a" * 64)
        await self.http.inbox(TOKEN, 3, 0)
        await self.http.post_events(TOKEN, [posted(FLIGHTS, "log", {"text": "£84 · Ryanair"})])
        (m1, p1, h1, b1), (m2, p2, h2, b2), (m3, p3, h3, b3) = self.server.seen
        self.assertEqual((m1, p1), ("POST", "/api/bridge/pair/start"))
        self.assertNotIn("X-Aster-Bridge", h1, "pair start carries no token")
        self.assertEqual(json.loads(b1), {"name": "aster-machine", "runtime": "openclaw", "version": VERSION,
                                          "tokenHash": "a" * 64})
        self.assertEqual((m2, p2, b2), ("GET", "/api/bridge/inbox?after=3&wait=0", b""))
        self.assertEqual((m3, p3), ("POST", "/api/bridge/events"))
        for headers in (h1, h2, h3):
            self.assertEqual(headers["Origin"], "https://aster-web.example.com")
            self.assertEqual(headers["User-Agent"], f"aster-bridge/{VERSION}")
            self.assertFalse(any(name.lower().startswith("sec-fetch") for name in headers))
        for headers in (h2, h3):
            self.assertEqual(headers["X-Aster-Bridge"], TOKEN)
        self.assertEqual(h3["Content-Type"], "application/json")
        self.assertEqual(json.loads(b3.decode("utf-8"))["events"][0]["body"]["text"], "£84 · Ryanair")

    async def test_errors_carry_status_and_code_never_the_token(self):
        self.server.script = [(401, {"error": {"code": "bridge_revoked", "message": "Pair again."}}, {}),
                              (429, {"error": {"code": "hands_rate_limited", "message": "Slow down."}},
                               {"Retry-After": "60"}),
                              (404, b"<html>not here</html>", {}),
                              (302, {"error": {"code": "moved", "message": "Elsewhere."}},
                               {"Location": "http://127.0.0.1:9/steal"})]
        with self.assertRaises(LaneError) as revoked:
            await self.http.heartbeat(TOKEN, {"version": VERSION})
        self.assertEqual((revoked.exception.status, revoked.exception.code), (401, "bridge_revoked"))
        self.assertTrue(revoked.exception.revoked)
        with self.assertRaises(LaneError) as limited:
            await self.http.inbox(TOKEN, 0, 0)
        self.assertEqual((limited.exception.status, limited.exception.retry_after), (429, 60))
        with self.assertRaises(LaneError) as missing:
            await self.http.inbox(TOKEN, 0, 0)
        self.assertTrue(missing.exception.lane_missing, "a 404 without a lane code: no hands lane there")
        with self.assertRaises(LaneError) as moved:
            await self.http.inbox(TOKEN, 0, 0)
        self.assertEqual(moved.exception.status, 302, "redirects are not followed: the token stays with aster-api")
        self.assertEqual(len(self.server.seen), 4)
        for error in (revoked.exception, limited.exception, missing.exception, moved.exception):
            self.assertNotIn(TOKEN, str(error))

    async def test_close_ends_a_call_in_flight_at_once(self):
        # SIGTERM during the 25 s inbox long-poll: asyncio.run() waits for the thread that holds the request, so the
        # bridge would take up to 35 s to stop. close() shuts the open socket down: the call ends at once, and nothing
        # more reaches aster-api afterwards.
        arrived, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def held():
            arrived.set()
            release.wait(10)
            return {"events": [], "next": 0, "halted": False, "retryAfterMs": None}

        self.server.script = [(200, held, {})]
        call = asyncio.ensure_future(self.http.inbox(TOKEN, 0, 25))
        self.assertTrue(await asyncio.to_thread(arrived.wait, 5), "the long-poll reached aster-api")
        started = time.monotonic()
        self.http.close()
        with self.assertRaises(LaneError) as caught:
            await asyncio.wait_for(call, 5)
        self.assertLess(time.monotonic() - started, 1.0, "the call ended at once")
        self.assertFalse(caught.exception.reached)
        self.assertNotIn(TOKEN, str(caught.exception))
        with self.assertRaises(LaneError):
            await asyncio.wait_for(self.http.heartbeat(TOKEN, {"version": VERSION}), 5)
        self.assertEqual(len(self.server.seen), 1, "nothing is sent after close()")

    async def test_unreachable_is_a_lane_error_without_status(self):
        closed = LaneHTTP("http://127.0.0.1:9", "https://aster-web.example.com", timeout=2)
        with self.assertRaises(LaneError) as caught:
            await closed.inbox(TOKEN, 0, 0)
        self.assertIsNone(caught.exception.status)
        self.assertFalse(caught.exception.reached)

    def test_error_kinds(self):
        self.assertTrue(LaneError("inbox", 404, "not_found").lane_missing)
        self.assertTrue(LaneError("events", 401, "auth_required").lane_missing)
        self.assertTrue(LaneError("events", 403, "invalid_token").lane_missing)
        self.assertFalse(LaneError("pair_poll", 404, "pairing_not_found").lane_missing)
        self.assertFalse(LaneError("inbox", 401, "bridge_revoked").lane_missing)
        self.assertTrue(LaneError("inbox", 401, "bridge_unknown").unknown)
        self.assertEqual(str(LaneError("inbox", 503, "connection_unavailable")), "inbox: 503 connection_unavailable")
        self.assertEqual(str(LaneError("inbox", reason="timed out")), "inbox: aster-api not reachable (timed out)")


class TokenTests(unittest.TestCase):

    def test_token_form_and_hash(self):
        tokens = {ln.new_token() for _ in range(20)}
        self.assertEqual(len(tokens), 20)
        for token in tokens:
            self.assertRegex(token, r"^[A-Za-z0-9_-]{43}$")
        self.assertEqual(ln.token_hash("abc"), hashlib.sha256(b"abc").hexdigest())
        self.assertEqual(ln.format_code("482913"), "482 913")


if __name__ == "__main__":
    unittest.main()
