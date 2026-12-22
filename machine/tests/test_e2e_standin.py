"""The local end-to-end for Aster's machine (cloud-bridge build plan step P18; design §11.3).

Everything runs in this process, on 127.0.0.1 only:
- aster-api: a local AsterServer(port=0, backend=NoAIBackend(), pairing=PairingRelay()) in local mode (Host
  127.0.0.1:<port>, Origin http://127.0.0.1:<port>), built with ASTER_HANDS_LANE=on set only through mock.patch.dict
  around its construction. Its backend is a test fake that refuses every call, so the default backend loader (which
  reads backend/.env.local) is never used, and nothing reaches a provider or leaves 127.0.0.1.
- the phone: a scripted client of the device routes, with an assistant device token from the in-memory relay;
- the machine: the stand-in OpenClaw gateway (machine/standin) playing a scenario from machine/standin/scenarios;
- the bridge: the real aster_bridge code (config, pairing, lane, runtime and gateway link), paired from the phone.

What a green run proves: our plumbing, end to end (the wire contract, the lane's routes, pairing and revoke, the
inbox and the outbox, the runtime's mapping of questions, confirms, stop everything and deadlines). What it does not
prove: anything about OpenClaw. The stand-in encodes this design's reading of OpenClaw 2026.8.1, so a green run says
nothing about the design's section 15 checks; the VM self-test and the first real jobs settle those.

It needs websockets (the tools venv has it); without it every test skips, except under ASTER_REQUIRE_WEBSOCKETS=1,
where they fail. Every token, name and value is synthetic.
"""

from __future__ import annotations

import asyncio
import http.client
import json
import logging
import os
import secrets
import sys
import tempfile
import threading
import time
import unittest
import uuid
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
MACHINE = HERE.parent
BACKEND = MACHINE.parent / "backend"
for _path in (MACHINE / "bridge", MACHINE / "standin", BACKEND):
    if str(_path) not in sys.path:
        sys.path.append(str(_path))

import standin_gateway  # noqa: E402
from aster_bridge import jobtext  # noqa: E402
from aster_bridge import lane as ln  # noqa: E402
from aster_bridge.config import load_config  # noqa: E402
from aster_bridge.gateway import GatewayLink, GatewayTiming  # noqa: E402
from aster_bridge.openclaw_runtime import OpenClawRuntime, RuntimeTiming, session_label  # noqa: E402
from aster_bridge.state import BridgeState  # noqa: E402
from pairing import PairingRelay  # noqa: E402
from server import AsterServer  # noqa: E402

GATEWAY_TOKEN = "synthetic-gateway-token-e2e-0001"
FLIGHT_REQUEST = "Find the cheapest direct flight from London to Warsaw on Monday 2 November, one adult, cabin bag."
LOGGERS = ("aster_bridge", "standin_gateway")


def require_websockets():
    try:
        import websockets  # noqa: F401
    except ImportError:
        if os.environ.get("ASTER_REQUIRE_WEBSOCKETS") == "1":
            raise AssertionError("websockets is missing and ASTER_REQUIRE_WEBSOCKETS=1: run the gate with "
                                 "~/Library/Caches/aster-venv/bin/python3") from None
        raise unittest.SkipTest("websockets is not installed (pip install -r machine/bridge/requirements.txt)")


class NoAIBackend:
    """aster-api's AI backend in this test: the hands lane never calls one, so any use fails the test."""

    def __getattr__(self, name):
        raise AssertionError(f"the end-to-end never calls the AI backend ({name})")


class _Capture(logging.Handler):
    def __init__(self):
        super().__init__(logging.DEBUG)
        self.lines = []

    def emit(self, record):
        self.lines.append(self.format(record))


class Phone:
    """A scripted phone: the device routes over HTTP with an assistant device token, each call in a worker thread so
    the event loop (the bridge, the stand-in) keeps running while aster-api holds a long-poll."""

    def __init__(self, test, port, device):
        self.test, self.port, self.device = test, port, device
        self.after = 0
        self.events = []

    def _call(self, method, path, body=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        headers = {"Origin": f"http://127.0.0.1:{self.port}", "X-Aster-Device": self.device}
        payload = None
        if body is not None:
            payload = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        try:
            connection.request(method, path, body=payload, headers=headers)
            response = connection.getresponse()
            status, data = response.status, response.read()
        finally:
            connection.close()
        return status, (json.loads(data) if data else None)

    async def call(self, method, path, body=None):
        return await asyncio.to_thread(self._call, method, path, body)

    async def ok(self, method, path, body=None, status=200):
        got, data = await self.call(method, path, body)
        self.test.assertEqual(got, status, data)
        return data

    async def create(self, kind="prices", label="Flights WAW", request=FLIGHT_REQUEST,
                     understood="LON → WAW · Mon 2 Nov · direct"):
        body = {"clientJobId": str(uuid.uuid4()), "kind": kind, "label": label, "understood": understood,
                "request": request, "heard": ["find me the cheapest direct flight to Warsaw on the 2nd"],
                "context": {"timezone": "Europe/London", "local": "2026-10-24T09:12:05+01:00", "city": "London"},
                "offRecord": False}
        return await self.call("POST", "/api/device/hands/jobs", body)

    async def job(self, **fields):
        status, data = await self.create(**fields)
        self.test.assertEqual(status, 201, data)
        return data["job"]["jobId"]

    async def poll(self, wait=1):
        status, data = await self.call("GET", f"/api/device/hands/events?after={self.after}&wait={wait}")
        self.test.assertEqual(status, 200, data)
        self.events.extend(data["events"])
        self.after = data["next"]

    async def wait_for(self, predicate, what, timeout=15):
        deadline = time.monotonic() + timeout
        while True:
            for event in self.events:
                if predicate(event):
                    return event
            if time.monotonic() > deadline:
                seen = [(event["type"], event["jobId"]) for event in self.events]
                raise AssertionError(f"no {what} within {timeout} s; the phone saw {seen}")
            await self.poll()

    async def event(self, job_id, kind, timeout=15):
        return await self.wait_for(lambda event: event["jobId"] == job_id and event["type"] == kind,
                                   f"{kind} for {job_id}", timeout)

    def types(self, job_id):
        return [event["type"] for event in self.events if event["jobId"] == job_id]

    def bodies(self, job_id, kind):
        return [event["body"] for event in self.events if event["jobId"] == job_id and event["type"] == kind]

    async def wait_online(self, timeout=10):
        deadline = time.monotonic() + timeout
        while True:
            status = await self.ok("GET", "/api/device/hands/status")
            if status["machine"]["state"] == "online":
                return status
            self.test.assertLess(time.monotonic(), deadline, f"the machine never came online: {status['machine']}")
            await asyncio.sleep(0.2)

    async def approve_pairing(self, code, words):
        claim = await self.ok("POST", "/api/device/hands/pair/claim", {"code": code})
        self.test.assertEqual(claim["words"], words, "the phone shows the four words the machine printed")
        approved = await self.ok("POST", "/api/device/hands/pair/approve", {"code": code, "approve": True})
        return claim, approved

    async def decide(self, job_id, ref, **fields):
        body = {"jobId": job_id, "ref": ref, "clientId": str(uuid.uuid4()), **fields}
        return await self.ok("POST", "/api/device/hands/decide", body)


class Bridge:
    """One aster-bridge in this process, built from its real config, as `aster-bridge pair` and `run` build it."""

    def __init__(self, test, standin, name, clock=None):
        self.test, self.standin, self.name = test, standin, name
        folder = Path(tempfile.mkdtemp(prefix="bridge-", dir=test.dir))
        token_file = folder / "gateway.token"
        token_file.write_text(GATEWAY_TOKEN + "\n", encoding="utf-8")
        token_file.chmod(0o600)
        base = f"http://127.0.0.1:{test.server.server_port}"
        self.config = load_config(environ={
            "ASTER_API_BASE": base, "ASTER_ORIGIN": base, "ASTER_BRIDGE_ENV_FILE": str(folder / "none.env"),
            "OPENCLAW_GATEWAY_URL": standin.url, "OPENCLAW_GATEWAY_TOKEN_FILE": str(token_file),
            "ASTER_BRIDGE_STATE": str(folder / "state" / "state.json"), "ASTER_BRIDGE_RUNTIME": "standin",
            "ASTER_BRIDGE_BUSY_FILE": str(folder / "busy"), "ASTER_UPDATE_STATUS_FILE": str(folder / "update")})
        self.state = BridgeState.load(self.config.state_path)
        self.http = ln.LaneHTTP.from_config(self.config)
        self.clock = clock or time.time
        self.task = None
        self.link = self.runtime = self.lane = None

    async def pair(self, phone, between=None):
        """`aster-bridge pair`, approved from the phone. `between` (a coroutine function) is what the phone does right
        after its Approve: it runs before the bridge's pair poll reads the approval."""
        approvals = []

        async def approve(code, words):
            approved = await phone.approve_pairing(code, words)
            if between is not None:
                await between()
            return approved

        def show(code, words, expires_in):  # what the terminal prints; the phone types it in
            approvals.append(asyncio.ensure_future(approve(code, words)))

        if between is not None:
            poll = self.http.pair_poll

            async def pair_poll(token, code):  # show() came first, so the phone's task is there
                await asyncio.shield(approvals[0])
                return await poll(token, code)

            self.http.pair_poll = pair_poll
        bridge_id = await ln.pair_machine(self.http, self.state, name=self.name, runtime=self.config.runtime,
                                          on_code=show, poll_interval=0.05)
        (claim, approved), = await asyncio.gather(*approvals)
        self.test.assertEqual(approved["bridge"]["bridgeId"], bridge_id)
        self.claim = claim
        return bridge_id

    async def start(self):
        self.link = GatewayLink.from_config(self.config, timing=GatewayTiming(
            challenge_timeout=5.0, request_timeout=5.0, open_timeout=5.0, close_timeout=1.0, backoff_initial=0.05,
            backoff_max=0.2))
        self.lane = ln.Lane(self.config, self.state, self.http, gateway=self.link, timing=ln.LaneTiming(
            inbox_wait=1, flush_interval=0.1, tick=0.05, backoff_initial=0.05, backoff_max=0.2))
        self.runtime = OpenClawRuntime(self.link, self.state, emit=self.lane.emit, config=self.config,
                                       clock=self.clock, timing=RuntimeTiming(tick=0.05, question_poll=0.1,
                                                                              approval_poll=0.2))
        self.lane.runtime = self.runtime
        self.link.start()
        self.runtime.start()
        self.task = asyncio.ensure_future(self.lane.run())

    async def stop(self):
        if self.lane is not None:
            self.lane.stop()
        if self.task is not None:
            try:
                await asyncio.wait_for(self.task, 10)
            except Exception:  # an exit status or an error already asserted elsewhere
                pass
        if self.runtime is not None:
            await self.runtime.close()
        if self.link is not None:
            await self.link.close()

    def methods(self, method):
        return [item.frame["params"] for item in self.standin.received
                if isinstance(item.frame, dict) and item.frame.get("method") == method]


class EndToEndTests(unittest.IsolatedAsyncioTestCase):
    maxDiff = None

    def setUp(self):  # synchronous work stays out of the event loop (its debug mode flags slow callbacks)
        require_websockets()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        self.capture = _Capture()
        for name in LOGGERS:
            logger = logging.getLogger(name)
            saved = (logger.level, logger.propagate)
            logger.addHandler(self.capture)
            logger.setLevel(logging.DEBUG)
            logger.propagate = False
            self.addCleanup(self._restore, logger, saved)
        relay = PairingRelay()
        owner = secrets.token_urlsafe(32)
        relay.attach(owner)
        pending = relay.start()
        relay.claim(owner, pending["code"], True)
        device = relay.approve(pending["pairSecret"], True)["deviceToken"]
        with mock.patch.dict(os.environ, {"ASTER_HANDS_LANE": "on"}):
            self.server = AsterServer(port=0, backend=NoAIBackend(), pairing=relay)
        self.assertIsNotNone(self.server.hands, "the lane is on in this server")
        self.server_lines = []
        self.server.voice_log = self.server_lines.append
        thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        self.addCleanup(self._stop_server, thread)
        self.phone = Phone(self, self.server.server_port, device)
        self.bridges = []
        self.standins = []
        self.addAsyncCleanup(self._stop_machine)
        self.addCleanup(self._no_secrets_in_logs)

    def _restore(self, logger, saved):
        logger.removeHandler(self.capture)
        logger.setLevel(saved[0])
        logger.propagate = saved[1]

    def _stop_server(self, thread):
        self.server.shutdown()
        self.server.server_close()
        thread.join(5)

    async def _stop_machine(self):
        for bridge in self.bridges:
            await bridge.stop()
        for standin in self.standins:
            await standin.stop()

    def _no_secrets_in_logs(self):
        text = "\n".join(self.capture.lines + self.server_lines)
        self.assertNotIn(GATEWAY_TOKEN, text)
        for bridge in self.bridges:
            if bridge.state.token:
                self.assertNotIn(bridge.state.token, text)
        self.assertNotIn(FLIGHT_REQUEST, "\n".join(self.server_lines), "aster-api logs no job text")

    async def standin(self, scenario):
        gateway = standin_gateway.StandinGateway(GATEWAY_TOKEN, scenario)
        await gateway.start()
        self.standins.append(gateway)
        return gateway

    async def bridge(self, standin, name="aster-machine", clock=None, start=True):
        bridge = Bridge(self, standin, name, clock=clock)
        self.bridges.append(bridge)
        await bridge.pair(self.phone)
        if start:
            await bridge.start()
            await self.phone.wait_online()
        return bridge

    def assert_standin_clean(self, *standins):
        for gateway in standins:
            self.assertEqual((gateway.problems, gateway.policy_violations, gateway.errors), ([], [], []),
                             "every frame the bridge sent passed the stand-in's strict checks")

    # -- the tests -----------------------------------------------------------------------------------------------------

    async def test_flight_prices_end_to_end(self):
        standin = await self.standin("flight_prices")
        bridge = await self.bridge(standin)
        status, created = await self.phone.create()
        self.assertEqual(status, 201, created)
        self.assertEqual(created["machine"]["state"], "online")
        job = created["job"]["jobId"]
        result = await self.phone.event(job, "result")
        self.assertEqual(result["body"], {
            "hero": "£84", "label": "Ryanair · Mon 2 Nov 07:10 STN",
            "rows": [{"label": "easyJet 9:40 LGW", "value": "£91"}],
            "summary": "Cheapest direct: Ryanair 07:10 from Stansted, £84.",
            "sources": [{"name": "Google Flights", "url": "https://www.google.com/travel/flights"}],
            "checkedAt": result["body"]["checkedAt"], "confidence": "checked", "private": False, "stoppedAt": None})
        types = self.phone.types(job)
        self.assertEqual((types[0], types[-1]), ("started", "result"))
        self.assertIn("progress", types)
        self.assertNotIn("failed", types)
        self.assertEqual(self.phone.bodies(job, "started"),
                         [{"runtime": "standin", "sessionLabel": session_label(job, "Flights WAW")}])
        self.assertEqual(self.phone.bodies(job, "progress")[0],
                         {"step": "Google Flights · reading fares", "found": ["£84 Ryanair 07:10 STN"],
                          "slot": "running"})
        jobs = await self.phone.ok("GET", "/api/device/hands/jobs?open=0")
        view = next(item for item in jobs["jobs"] if item["jobId"] == job)
        self.assertEqual((view["state"], view["result"]["hero"], view["lastStep"]),
                         ("done", "£84", "Google Flights · reading fares"))
        created_params = bridge.methods("sessions.create")
        self.assertEqual(len(created_params), 1)
        self.assertEqual(created_params[0]["label"], session_label(job, "Flights WAW"))
        self.assertEqual(created_params[0]["idempotencyKey"], job)
        message = created_params[0]["message"]
        self.assertTrue(message.startswith(f"[Aster job {job} · #1 · prices]"))
        self.assertIn(FLIGHT_REQUEST, message)
        self.assertIn('"find me the cheapest direct flight to Warsaw on the 2nd"', message)
        self.assert_standin_clean(standin)
        self.assertEqual(bridge.state.outbox, [], "every event reached aster-api")

    async def test_question_round_trip(self):
        standin = await self.standin("question_airports")
        await self.bridge(standin)
        job = await self.phone.job()
        question = await self.phone.event(job, "question")
        body = question["body"]
        self.assertEqual((body["header"], body["question"], body["options"], body["multi"], body["other"]),
                         ("Airports", "Which London airports are OK?", ["Any", "Heathrow only", "Not Luton"], False,
                          True))
        self.assertRegex(body["ref"], r"^q_[0-9a-f]{12}$")
        view = await self.phone.ok("GET", "/api/device/hands/jobs?open=1")
        self.assertEqual(view["jobs"][0]["state"], "needs_you")
        self.assertEqual(await self.phone.decide(job, body["ref"], kind="question", choice=2, text=None,
                                                 source="lens"), {"ok": True})
        resolved = await self.phone.event(job, "resolved")
        self.assertEqual(resolved["body"], {"ref": body["ref"], "outcome": "answered", "by": "aster"})
        result = await self.phone.event(job, "result")
        self.assertEqual(result["body"]["hero"], "£112")
        self.assertEqual([(record["status"], record["answers"]) for record in standin.records],
                         [("answered", {"airports": ["Heathrow only"]})])
        self.assert_standin_clean(standin)

    async def confirm_job(self):
        standin = await self.standin("confirm_send")
        await self.bridge(standin)
        job = await self.phone.job(kind="errand", label="Email Sam",
                                   request="Email Sam Patel that I am running 10 minutes late, and say sorry.",
                                   understood="Email Sam · running 10 min late")
        confirm = await self.phone.event(job, "confirm")
        body = confirm["body"]
        self.assertEqual({key: body[key] for key in ("verb", "title", "target", "recipients", "preview", "risk",
                                                     "source")},
                         {"verb": "send", "title": "Send email?", "target": "Sam Patel · gmail.com",
                          "recipients": ["Sam Patel"], "preview": "Running 10 min late, sorry!", "risk": "external",
                          "source": "ask_user"})
        self.assertRegex(body["ref"], r"^c_[0-9a-f]{12}$")
        return standin, job, body["ref"]

    async def test_confirm_send_approve(self):
        standin, job, ref = await self.confirm_job()
        self.assertEqual(await self.phone.decide(job, ref, kind="confirm", decision="approve", source="phone",
                                                 shownMs=2400), {"ok": True})
        resolved = await self.phone.event(job, "resolved")
        self.assertEqual(resolved["body"], {"ref": ref, "outcome": "approved", "by": "aster"})
        result = await self.phone.event(job, "result")
        self.assertEqual((result["body"]["hero"], result["body"]["private"]), ("Sent", True))
        self.assertEqual(standin.records[0]["answers"], {"confirm_send": ["Send"]})
        self.assert_standin_clean(standin)

    async def test_confirm_send_deny(self):
        standin, job, ref = await self.confirm_job()
        self.assertEqual(await self.phone.decide(job, ref, kind="confirm", decision="deny", source="lens",
                                                 shownMs=1800), {"ok": True})
        resolved = await self.phone.event(job, "resolved")
        self.assertEqual(resolved["body"], {"ref": ref, "outcome": "denied", "by": "aster"})
        result = await self.phone.event(job, "result")
        self.assertEqual(result["body"]["hero"], "Not sent")
        self.assertEqual(standin.records[0]["answers"], {"confirm_send": ["Don't"]})
        self.assert_standin_clean(standin)

    async def test_stop_all_end_to_end(self):
        standin = await self.standin("stop_all")
        bridge = await self.bridge(standin)
        first = await self.phone.job()
        second = await self.phone.job(label="Hotels WAW", request="Find a hotel in central Warsaw for 2-4 November.",
                                      understood="Warsaw hotel · 2-4 Nov")
        await self.phone.event(first, "started")
        await self.phone.event(second, "started")
        stopped = await self.phone.ok("POST", "/api/device/hands/stop_all",
                                      {"clientId": str(uuid.uuid4()), "source": "voice"})
        self.assertEqual(stopped, {"ok": True, "jobs": 2, "halted": True})
        halted = await self.phone.wait_for(lambda event: event["type"] == "notice"
                                           and event["body"]["code"] == "halted", "the halted notice")
        self.assertIsNone(halted["jobId"])
        self.assertEqual(halted["body"], {"code": "halted", "header": None, "aborted": 3, "cronPaused": 1})
        for job in (first, second):
            self.assertEqual(self.phone.bodies(job, "cancelled"), [{"by": "stop_all"}])
        keys = {row["key"] for row in standin.sessions.values()}
        self.assertEqual({params["key"] for params in bridge.methods("sessions.abort")}, keys,
                         "every running session was aborted, his own Telegram one too")
        self.assertIn("agent:main:telegram-7", keys)
        self.assertEqual({cron["id"]: cron["enabled"] for cron in standin.cron},
                         {"cron-morning-digest": False, "cron-old-reminder": False})
        status, refused = await self.phone.create(label="Flights KRK")
        self.assertEqual((status, refused["error"]["code"]), (409, "hands_halted"))
        jobs = await self.phone.ok("GET", "/api/device/hands/jobs?open=0")
        self.assertEqual({item["jobId"]: item["state"] for item in jobs["jobs"]}, {first: "stopped", second: "stopped"})

        resumed = await self.phone.ok("POST", "/api/device/hands/resume", {"clientId": str(uuid.uuid4())})
        self.assertEqual(resumed, {"ok": True, "halted": False})
        await self.phone.wait_for(lambda event: event["type"] == "notice" and event["body"]["code"] == "resumed",
                                  "the resumed notice")
        self.assertEqual({cron["id"]: cron["enabled"] for cron in standin.cron},
                         {"cron-morning-digest": True, "cron-old-reminder": False})
        self.assertEqual([params["id"] for params in bridge.methods("cron.update")],
                         ["cron-morning-digest", "cron-morning-digest"], "only the job the stop paused")
        self.assert_standin_clean(standin)

    async def test_gateway_drop_mid_job_recovers(self):
        standin = await self.standin("drop_socket")
        bridge = await self.bridge(standin)
        job = await self.phone.job()
        result = await self.phone.event(job, "result")
        self.assertEqual(result["body"]["hero"], "£84")
        self.assertNotIn("failed", self.phone.types(job))
        self.assertGreaterEqual(len(standin.connections), 2, "the bridge connected again after the drop")
        history = [item for item in standin.received
                   if isinstance(item.frame, dict) and item.frame.get("method") == "chat.history"]
        self.assertTrue(history and all(item.connection >= 2 for item in history),
                        "the result was read back from chat.history after the reconnect")
        self.assertEqual(len(bridge.methods("sessions.create")), 1, "the job was adopted, never started twice")
        self.assert_standin_clean(standin)

    async def test_bridge_replaced_old_bridge_stops(self):
        slow = await self.standin("slow_90s")
        old = await self.bridge(slow, name="mac-standin")
        first = await self.phone.job()
        await self.phone.event(first, "started")
        old_key = next(row["key"] for row in slow.sessions.values() if row["label"] == session_label(first,
                                                                                                    "Flights WAW"))

        fresh = await self.standin("flight_prices")
        new = await self.bridge(fresh, name="aster-machine", start=False)
        self.assertEqual(new.claim["replaces"], "mac-standin", "the phone said which machine it replaces")
        failed = await self.phone.event(first, "failed")
        self.assertEqual(failed["body"]["code"], "machine_replaced")
        self.assertEqual(await asyncio.wait_for(old.task, 15), ln.EXIT_UNPAIRED)
        saved = json.loads(Path(old.config.state_path).read_text(encoding="utf-8"))
        self.assertEqual((saved["token"], saved["bridgeId"], saved["jobs"]), (None, None, {}))
        self.assertIn({"key": old_key, "clearQueued": True}, old.methods("sessions.abort"),
                      "the replaced bridge stopped its run")

        await new.start()
        await self.phone.wait_online()
        second = await self.phone.job(label="Flights KRK", understood="LON → KRK · Mon 2 Nov")
        result = await self.phone.event(second, "result")
        self.assertEqual(result["body"]["hero"], "£84")
        labels = [params["label"] for params in new.methods("sessions.create")]
        self.assertEqual(labels, [session_label(second, "Flights KRK")],
                         "the new machine never replays the old machine's jobs")
        self.assert_standin_clean(slow, fresh)

    async def test_a_job_made_while_pairing_reaches_the_new_machine(self):
        # WIRE.md §5: a newly paired bridge starts its inbox at fromSeq, the lane's down cursor when the phone approved
        # it. A job the phone makes between that Approve and the bridge's first inbox poll reaches the new machine (a
        # head poll skipped it: it waited out queuedMaxSec and failed machine_offline), and nothing the replaced
        # machine was sent ever does: its jobs, a stop everything and the resume after it.
        slow = await self.standin("slow_90s")
        await self.bridge(slow, name="mac-standin")
        first = await self.phone.job()
        await self.phone.event(first, "started")
        await self.phone.ok("POST", "/api/device/hands/stop_all", {"clientId": str(uuid.uuid4()), "source": "voice"})
        await self.phone.wait_for(lambda event: event["type"] == "notice" and event["body"]["code"] == "halted",
                                  "the halted notice")
        await self.phone.ok("POST", "/api/device/hands/resume", {"clientId": str(uuid.uuid4())})
        await self.phone.wait_for(lambda event: event["type"] == "notice" and event["body"]["code"] == "resumed",
                                  "the resumed notice")
        second = await self.phone.job(label="Hotels WAW", request="Find a hotel in central Warsaw for 2-4 November.",
                                      understood="Warsaw hotel · 2-4 Nov")
        await self.phone.event(second, "started")

        # the new machine has his own running session and an enabled cron job: a replayed stop_all would abort and
        # pause them
        telegram = {"key": "agent:main:telegram-7", "label": "Telegram · Casey", "status": "running",
                    "runId": "run-telegram-7"}
        fresh = await self.standin(dict(standin_gateway.load_scenario("flight_prices"), sessions=[telegram],
                                        cron=[{"id": "cron-morning-digest", "name": "Morning digest",
                                               "enabled": True}]))
        new = Bridge(self, fresh, "aster-machine")
        self.bridges.append(new)
        made, replies, polls = [], [], []

        async def make_errand():  # the machine shows offline until its first heartbeat: an errand is queued
            made.append(await self.phone.job(kind="errand", label="Email Sam",
                                             request="Email Sam Patel that I am running 10 minutes late, and say "
                                                     "sorry.", understood="Email Sam · running 10 min late"))

        pair_poll, inbox = new.http.pair_poll, new.http.inbox

        async def recorded_pair_poll(token, code):
            replies.append(await pair_poll(token, code))
            return replies[-1]

        async def recorded_inbox(token, after, wait):
            reply = await inbox(token, after, wait)
            polls.append((after, [event["seq"] for event in reply["events"]]))
            return reply

        new.http.pair_poll, new.http.inbox = recorded_pair_poll, recorded_inbox
        await new.pair(self.phone, between=make_errand)
        from_seq = replies[-1]["fromSeq"]
        self.assertEqual(replies[-1]["status"], "approved")
        self.assertGreater(from_seq, 0, "the replaced machine was sent down events")
        self.assertEqual((new.state.inbox_cursor, polls), (from_seq, []),
                         "pairing saved fromSeq as the cursor and left the inbox to the daemon")

        await new.start()
        await self.phone.wait_online()
        errand, = made
        await self.phone.event(errand, "started")
        result = await self.phone.event(errand, "result")
        self.assertEqual(result["body"]["hero"], "£84")
        self.assertEqual(polls[0][0], from_seq, "the first inbox poll asks from fromSeq")
        self.assertNotIn(ln.HEAD_AFTER, [after for after, _ in polls], "no head poll")
        self.assertTrue(all(seq > from_seq for _, seqs in polls for seq in seqs),
                        f"nothing at or below fromSeq {from_seq} was served: {polls}")
        self.assertEqual([params["label"] for params in new.methods("sessions.create")],
                         [session_label(errand, "Email Sam")], "only the job made after the approve ran")
        self.assertNotIn(telegram["key"], [params["key"] for params in new.methods("sessions.abort")],
                         "no stop everything replayed")
        self.assertEqual((new.methods("cron.update"), [cron["enabled"] for cron in fresh.cron]), ([], [True]))
        self.assertEqual(self.phone.bodies(second, "failed")[0]["code"], "machine_replaced")
        self.assert_standin_clean(slow, fresh)

    async def test_slow_job_estimate_at_60s(self):
        skew = [0.0]
        standin = await self.standin("slow_90s")
        bridge = await self.bridge(standin, clock=lambda: time.time() + skew[0])
        job = await self.phone.job()
        await self.phone.wait_for(lambda event: event["jobId"] == job and event["type"] == "progress"
                                  and "£91 easyJet 9:40 LGW" in event["body"]["found"], "both found lines")
        key = next(row["key"] for row in standin.sessions.values() if row["label"] == session_label(job, "Flights WAW"))

        skew[0] = 46.0  # 46 s of running time: past the 45 s wrap-up
        deadline = time.monotonic() + 10
        while not [params for params in bridge.methods("chat.send") if params["message"] == jobtext.WRAP_UP_MESSAGE]:
            self.assertLess(time.monotonic(), deadline, "the wrap-up steer was sent")
            await asyncio.sleep(0.05)
        wrap = [params for params in bridge.methods("chat.send") if params["message"] == jobtext.WRAP_UP_MESSAGE]
        self.assertEqual(wrap, [{"sessionKey": key, "message": jobtext.WRAP_UP_MESSAGE,
                                 "idempotencyKey": f"{job}:wrap:45", "queueMode": "steer"}])

        skew[0] = 61.0  # past the 60 s hard stop: the run is aborted and the found lines become the answer
        result = await self.phone.event(job, "result")
        body = result["body"]
        self.assertEqual((body["confidence"], body["stoppedAt"], body["hero"]), ("estimate", 60, "£84"))
        self.assertEqual(body["rows"], [{"label": "easyJet 9:40 LGW", "value": "£91"}])
        self.assertTrue(body["summary"].startswith("Best found in a minute: "))
        self.assertIn({"key": key, "clearQueued": True}, bridge.methods("sessions.abort"))
        jobs = await self.phone.ok("GET", "/api/device/hands/jobs?open=0")
        self.assertEqual(jobs["jobs"][0]["state"], "done")
        self.assert_standin_clean(standin)


if __name__ == "__main__":
    unittest.main()
