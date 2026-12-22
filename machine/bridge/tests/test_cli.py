"""Tests for aster-bridge's command line, aster_bridge/__main__.py (cloud-bridge P18; design §4.9, §6.7): run, pair,
status, selftest [--quick|--job|--sites] and unpair, as machine/setup's scripts call them.

main() runs in the test's own thread against a small fake aster-api on 127.0.0.1 (FakeAPI: its replies are scripted
per route and it records every request) and, for the self-test, the stand-in gateway in a thread of its own. The
--sites check runs a fake google-chrome script; nothing here starts a real browser, a real gateway or reaches
aster-api. Every token is synthetic.
"""

from __future__ import annotations

import asyncio
import contextlib
import datetime
import fcntl
import hashlib
import http.server
import importlib.util
import io
import json
import os
import re
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from pathlib import Path
from unittest import mock

from aster_bridge import VERSION
from aster_bridge import __main__ as cli
from aster_bridge import lane as ln
from aster_bridge.openclaw_runtime import session_label
from aster_bridge.runtime import JobRun, PendingItem, kind_limits
from aster_bridge.state import BridgeState

from . import ASTER_IOS, require_websockets

MACHINE = ASTER_IOS / "machine"
SETUP = MACHINE / "setup"
GATEWAY_TOKEN = "synthetic-gateway-token-0042"
BRIDGE_TOKEN = "synthetic-bridge-token-0123456789abcdefABCD"
BRIDGE_ID = "b_1a2b3c4d5e6f"
JOB = "j_3f9a2c7b1d4e5f60"
MISSING = "aster-api has no hands lane yet (needs the next server deploy)"


def started_job(key, run_id="run-7", record_id="ask-7"):
    """A started job's state.json record, as the runtime writes it, with a confirm open on the phone."""
    now = time.time()
    pending = PendingItem(ref="c_0123456789ab", kind="confirm", source="ask_user", record_id=record_id,
                          question_ids=["confirm_send"],
                          questions=[{"questionId": "confirm_send", "header": "Confirm",
                                      "question": "Send email to Sam Patel · gmail.com: Running late?",
                                      "options": [{"label": "Send"}, {"label": "Don't"}]}],
                          labels=["Send", "Don't"], approve_label="Send", deny_label="Don't", seen_at=now,
                          expires_at=now + 900, deadline=now + 120)
    job = JobRun(job_id=JOB, no=1, kind="prices", label="Flights WAW", understood="LON → WAW · Mon 2 Nov",
                 limits=kind_limits("prices"), session_label=session_label(JOB, "Flights WAW"), key=key,
                 session_id="s-0007", run_ids=[run_id], started_at=now - 10, pending=pending)
    return job.to_record()


def unbound_job():
    """A job's state.json record whose sessions.create went out but whose answer never came: it has no key yet."""
    job = JobRun(job_id=JOB, no=1, kind="prices", label="Flights WAW", understood="LON → WAW · Mon 2 Nov",
                 limits=kind_limits("prices"), body={"no": 1, "kind": "prices", "label": "Flights WAW",
                                                     "request": "Cheapest flight to Warsaw on Monday"},
                 queued_at=time.time() - 5, session_label=session_label(JOB, "Flights WAW"), create_sent=True)
    return job.to_record()


def pending_send(key, record_id="ask-9"):
    """An ask_user record the stand-in holds for a session: a send confirm."""
    now = int(time.time() * 1000)
    return {"id": record_id, "sessionKey": key, "runId": "run-9", "createdAtMs": now, "expiresAtMs": now + 900_000,
            "status": "pending", "questions": [{"questionId": "confirm_send", "header": "Confirm",
                                                "question": "Send email to Sam Patel · gmail.com: Running late?",
                                                "options": [{"label": "Send"}, {"label": "Don't"}]}]}


class _Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _answer(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        path = urllib.parse.urlsplit(self.path).path
        body = json.loads(raw) if raw else None
        self.server.api.seen.append({"method": self.command, "path": self.path, "route": path,
                                     "headers": dict(self.headers.items()), "body": body})
        status, reply = self.server.api.reply(self.command, path, self.headers, body)
        payload = json.dumps(reply).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        except OSError:  # the bridge went away first (a test that stops it mid-poll)
            pass

    do_GET = do_POST = _answer


class FakeAPI:
    """A fake aster-api for the bridge routes. script[(method, path)] is a list of (status, reply) or callables
    (headers, body) -> (status, reply); its last entry repeats. Without one: the lane's plain answers."""

    def __init__(self):
        self.seen = []
        self.script = {}
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        self.server.api = self
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02},
                                       daemon=True)
        self.thread.start()

    @property
    def base(self):
        return f"http://127.0.0.1:{self.server.server_address[1]}"

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(2)

    def reply(self, method, path, headers, body):
        queue = self.script.get((method, path))
        if queue:
            entry = queue.pop(0) if len(queue) > 1 else queue[0]
            return entry(headers, body) if callable(entry) else entry
        if path == "/api/bridge/inbox":
            if not headers.get("X-Aster-Bridge"):
                return 401, {"error": {"code": "bridge_unknown", "message": "This machine is not paired."}}
            return 200, {"events": [], "next": 0, "halted": False, "retryAfterMs": None}
        if path == "/api/bridge/events":
            return 200, {"accepted": len(body["events"]), "duplicates": 0, "closed": [], "upSeq": 0}
        if path == "/api/bridge/heartbeat":
            return 200, {"ok": True, "halted": False, "serverTime": "2026-10-24T08:12:06.120Z"}
        return 404, {"error": {"code": "not_found", "message": "That resource is not available."}}

    def requests(self, route):
        return [item for item in self.seen if item["route"] == route]


def lane_error(status, code):
    return status, {"error": {"code": code, "message": "synthetic"}}


def _end(proc):
    """A test's subprocess, ended if it still runs."""
    if proc.poll() is None:
        proc.kill()
    proc.communicate()


class StandinThread:
    """The stand-in gateway on its own event loop in a thread, for main(), which runs its own loop."""

    def __init__(self, scenario=None):
        require_websockets()
        import standin_gateway

        self.gateway = standin_gateway.StandinGateway(GATEWAY_TOKEN, scenario)
        self.loop = asyncio.new_event_loop()
        self.thread = threading.Thread(target=self.loop.run_forever, daemon=True)
        self.thread.start()
        asyncio.run_coroutine_threadsafe(self.gateway.start(), self.loop).result(5)

    @property
    def url(self):
        return self.gateway.url

    def close(self):
        asyncio.run_coroutine_threadsafe(self.gateway.stop(), self.loop).result(5)
        self.loop.call_soon_threadsafe(self.loop.stop)
        self.thread.join(5)
        self.loop.close()


class CLITestCase(unittest.TestCase):
    maxDiff = None

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        self.api = FakeAPI()
        self.addCleanup(self.api.close)
        token_file = self.dir / "gateway.token"
        token_file.write_text(GATEWAY_TOKEN + "\n", encoding="utf-8")
        token_file.chmod(0o600)
        self.env = {"ASTER_API_BASE": self.api.base, "ASTER_ORIGIN": "https://aster-web.example.com",
                    "ASTER_BRIDGE_ENV_FILE": str(self.dir / "no-bridge.env"),
                    "ASTER_BRIDGE_STATE": str(self.dir / "state" / "state.json"),
                    "OPENCLAW_GATEWAY_URL": "ws://127.0.0.1:9", "OPENCLAW_GATEWAY_TOKEN_FILE": str(token_file),
                    "ASTER_BRIDGE_BUSY_FILE": str(self.dir / "busy"),
                    "ASTER_UPDATE_STATUS_FILE": str(self.dir / "update-status"), "PATH": os.environ.get("PATH", "")}
        for name, value in (("PAIR_POLL_SEC", 0.01), ("GATEWAY_WAIT_SEC", 5.0), ("PROC_ROOT", str(self.dir / "proc"))):
            patcher = mock.patch.object(cli, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        euid = mock.patch.object(cli.os, "geteuid", return_value=1000)  # as aster-bridge, even if the suite runs as root
        euid.start()
        self.addCleanup(euid.stop)

    def run_cli(self, *argv, env=None):
        out, err = io.StringIO(), io.StringIO()
        status = cli.main(list(argv), environ=env or self.env, out=out, err=err)
        self.out, self.err = out.getvalue(), err.getvalue()
        return status

    @property
    def state_path(self):
        return Path(self.env["ASTER_BRIDGE_STATE"])

    def paired(self, jobs=None, outbox=0):
        state = BridgeState(self.state_path)
        state.token, state.bridge_id, state.name = BRIDGE_TOKEN, BRIDGE_ID, "aster-machine"
        state.jobs = jobs or {}
        for number in range(outbox):
            state.enqueue({"id": f"0f8fad5b-d9cb-469f-a165-70867728950{number}", "jobId": JOB, "type": "log",
                           "bridgeAt": "2026-10-24T08:12:06.120Z", "body": {"text": "x"}})
        state.save()
        return state

    def saved(self):
        return json.loads(self.state_path.read_text(encoding="utf-8"))

    def standin(self, scenario=None):
        standin = StandinThread(scenario)
        self.addCleanup(standin.close)
        self.env["OPENCLAW_GATEWAY_URL"] = standin.url
        return standin

    def assert_secret_free(self):
        for secret in (BRIDGE_TOKEN, GATEWAY_TOKEN):
            self.assertNotIn(secret, self.out + self.err)


# -- pair --------------------------------------------------------------------------------------------------------------

class PairTests(CLITestCase):

    def test_pair_prints_code_and_words_never_token(self):
        self.api.script[("POST", "/api/bridge/pair/start")] = [
            (200, {"code": "482913", "words": "maple river candle north", "expiresIn": 600})]
        self.api.script[("POST", "/api/bridge/pair/poll")] = [
            (200, {"status": "pending", "bridgeId": None, "fromSeq": None}),
            (200, {"status": "approved", "bridgeId": BRIDGE_ID, "fromSeq": 57})]
        self.assertEqual(self.run_cli("pair", "--name", "aster-machine"), 0, self.out + self.err)
        self.assertIn("Code 482 913 · words: maple river candle north", self.out)
        self.assertIn("Pair a machine", self.out)
        self.assertIn(f"Paired: aster-machine ({BRIDGE_ID})", self.out)
        start = self.api.requests("/api/bridge/pair/start")[0]
        polls = self.api.requests("/api/bridge/pair/poll")
        token = polls[0]["headers"]["X-Aster-Bridge"]
        self.assertRegex(token, r"^[A-Za-z0-9_-]{43}$")
        self.assertNotIn("X-Aster-Bridge", start["headers"])
        self.assertEqual(start["body"], {"name": "aster-machine", "runtime": "openclaw", "version": VERSION,
                                         "tokenHash": hashlib.sha256(token.encode("ascii")).hexdigest()})
        self.assertEqual([poll["body"] for poll in polls], [{"code": "482913"}] * 2)
        self.assertNotIn(token, self.out + self.err, "the token is never printed")
        saved = self.saved()
        self.assertEqual((saved["token"], saved["bridgeId"], saved["name"], saved["inboxCursor"]),
                         (token, BRIDGE_ID, "aster-machine", 57), "the inbox starts at the approved reply's fromSeq")
        self.assertNotIn("startAtHead", saved)
        self.assertEqual(self.api.requests("/api/bridge/inbox"), [], "pairing leaves the inbox to the daemon")
        self.assertEqual(stat.S_IMODE(self.state_path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.state_path.parent.stat().st_mode), 0o700)

    def test_pair_reports_missing_lane(self):
        for status, code in ((404, "not_found"), (401, "auth_required"), (403, "invalid_token")):
            with self.subTest(code=code):
                self.api.script[("POST", "/api/bridge/pair/start")] = [lane_error(status, code)]
                self.assertEqual(self.run_cli("pair"), 1)
                self.assertIn(MISSING, self.out + self.err)
                self.assertFalse(self.state_path.exists(), "nothing is saved")
                self.assertEqual(self.api.requests("/api/bridge/pair/poll"), [])

    def test_pair_declined_expired_or_unreachable(self):
        for status, words in (("declined", "declined on the phone"), ("expired", "expired")):
            with self.subTest(status=status):
                self.api.script[("POST", "/api/bridge/pair/start")] = [
                    (200, {"code": "482913", "words": "maple river candle north", "expiresIn": 600})]
                self.api.script[("POST", "/api/bridge/pair/poll")] = [(200, {"status": status, "bridgeId": None,
                                                                             "fromSeq": None})]
                self.assertEqual(self.run_cli("pair"), 1)
                self.assertIn(words, (self.out + self.err).lower())
                self.assertFalse(self.state_path.exists())
        env = dict(self.env, ASTER_API_BASE="http://127.0.0.1:9")
        self.assertEqual(self.run_cli("pair", env=env), 1)
        self.assertIn("not reachable", self.out + self.err)

    def test_pair_refused_while_the_bridge_runs(self):
        self.state_path.parent.mkdir(mode=0o700)
        with open(str(self.state_path) + ".lock", "a") as held:
            fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(self.run_cli("pair"), 1)
        self.assertIn("systemctl stop aster-bridge", self.out + self.err)
        self.assertEqual(self.api.seen, [], "nothing was sent")

    def test_pair_name_is_checked(self):
        with self.assertRaises(SystemExit) as caught, contextlib.redirect_stderr(io.StringIO()):
            self.run_cli("pair", "--name", "x" * 41)
        self.assertEqual(caught.exception.code, 2)


# -- status, run and unpair --------------------------------------------------------------------------------------------

class StatusRunUnpairTests(CLITestCase):

    def test_status_exits_0_only_when_paired(self):
        # connect-bridge.sh skips pairing when `aster-bridge status` exits 0.
        self.assertEqual(self.run_cli("status"), 1)
        self.assertIn("not paired", self.out)
        self.paired(jobs={JOB: {"jobId": JOB, "label": "Flights WAW", "key": "agent:main:aster-1"},
                          "j_5b7e19c3a8d2f041": {"jobId": "j_5b7e19c3a8d2f041", "label": "Gym prices", "key": None,
                                                 "body": {}}}, outbox=2)
        self.assertEqual(self.run_cli("status"), 0, self.out)
        self.assertIn(f"aster-machine ({BRIDGE_ID})", self.out)
        self.assertIn("Flights WAW (running)", self.out)
        self.assertIn("Gym prices (queued)", self.out)
        self.assertIn("2 events waiting", self.out)
        self.assert_secret_free()
        self.assertEqual(self.api.seen, [], "status reads state.json only")

    def test_run_without_pairing_exits_3(self):
        # The unit's RestartPreventExitStatus=3 keeps an unpaired bridge stopped instead of restarting it every 5 s.
        self.assertEqual(self.run_cli("run"), 3)
        self.assertIn("aster-bridge pair", self.out + self.err)

    def test_sigterm_ends_run_within_a_second_during_a_long_poll(self):
        # systemctl stop or restart aster-bridge sends SIGTERM, mostly while the inbox long-poll waits on aster-api (up
        # to 25 s, with a 35 s timeout). The process must end in about a second, not when aster-api answers. Here
        # aster-api holds every inbox poll for hold_sec; `python -m aster_bridge run` runs as its own process.
        require_websockets()
        hold_sec = 8.0
        self.paired()
        polled, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def held(headers, body):
            polled.set()
            release.wait(hold_sec)
            return 200, {"events": [], "next": 0, "halted": False, "retryAfterMs": None}

        self.api.script[("GET", "/api/bridge/inbox")] = [held]
        env = dict(self.env, PYTHONPATH=str(MACHINE / "bridge"), PYTHONDONTWRITEBYTECODE="1")
        proc = subprocess.Popen([sys.executable, "-m", "aster_bridge", "run"], env=env, cwd=str(self.dir),
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(_end, proc)
        self.assertTrue(polled.wait(20), "the bridge's inbox long-poll reached aster-api")
        time.sleep(0.2)  # the poll now waits on aster-api's answer
        stopped = time.monotonic()
        proc.send_signal(signal.SIGTERM)
        out, err = proc.communicate(timeout=hold_sec + 20)
        took = time.monotonic() - stopped
        self.assertEqual(proc.returncode, 0, err)
        self.assertLess(took, 2.5, f"SIGTERM took {took:.1f} s to end the bridge\n{err}")
        self.assertIn("aster-bridge stopped (exit status 0)", err)
        for secret in (BRIDGE_TOKEN, GATEWAY_TOKEN):
            self.assertNotIn(secret, out + err)
        self.assertEqual(self.saved()["token"], BRIDGE_TOKEN, "a stop keeps the pairing")

    def test_run_exits_3_when_revoked(self):
        self.paired()
        self.api.script[("GET", "/api/bridge/inbox")] = [lane_error(401, "bridge_revoked")]
        self.assertEqual(self.run_cli("run"), 3)
        saved = self.saved()
        self.assertEqual((saved["token"], saved["bridgeId"]), (None, None))
        self.assertIn("aster-bridge pair", self.err)
        self.assert_secret_free()

    def test_unpair_forgets_here_and_says_how_to_finish_on_the_phone(self):
        # aster-api has no bridge route that revokes a token: the phone's Forget this machine does that.
        self.paired(outbox=1)
        self.assertEqual(self.run_cli("unpair"), 0, self.out + self.err)
        saved = self.saved()
        self.assertEqual((saved["token"], saved["bridgeId"], saved["outbox"]), (None, None, []))
        self.assertIn("Forget this machine", self.out)
        self.assertEqual(self.run_cli("unpair"), 0)
        self.assertIn("not paired", self.out)
        self.assert_secret_free()

    def test_unpair_answers_open_confirms_no_and_aborts_the_runs_first(self):
        # Before the pairing is forgotten, as a revoke does (B5): the open confirm answered "Don't", then the run
        # aborted on the gateway. Nothing is left to stop afterwards.
        key = "agent:main:standin-7"
        standin = self.standin({"sessions": [{"key": key, "label": session_label(JOB, "Flights WAW"),
                                              "status": "running", "runId": "run-7"}]})
        self.paired(jobs={JOB: started_job(key)})
        self.assertEqual(self.run_cli("unpair"), 0, self.out + self.err)
        sent = [(item.frame["method"], item.frame.get("params")) for item in standin.gateway.received
                if isinstance(item.frame, dict) and item.frame.get("type") == "req"]
        methods = [method for method, _ in sent]
        self.assertIn(("question.resolve", {"id": "ask-7", "answers": {"answers": {"confirm_send": ["Don't"]}},
                                            "resolvedBy": "aster"}), sent)
        self.assertIn(("sessions.abort", {"key": key, "clearQueued": True}), sent)
        self.assertLess(methods.index("question.resolve"), methods.index("sessions.abort"), "its no first")
        self.assertEqual(standin.gateway.sessions[key]["status"], "killed")
        self.assertEqual((standin.gateway.problems, standin.gateway.policy_violations), ([], []))
        saved = self.saved()
        self.assertEqual((saved["token"], saved["bridgeId"], saved["jobs"]), (None, None, {}))
        self.assertNotIn("stopKeys", saved, "every run landed: nothing left to stop")
        self.assertIn("Forget this machine", self.out)
        self.assert_secret_free()

    def test_unpair_with_the_gateway_down_keeps_the_runs_to_stop(self):
        # The gateway does not answer: the pairing is forgotten all the same, and the run (with its open confirm) is
        # kept in stopKeys, which a paired bridge answers no and aborts when it next runs.
        key = "agent:main:aster-1"
        self.paired(jobs={JOB: started_job(key, run_id="run-1")})
        with mock.patch.object(cli, "GATEWAY_WAIT_SEC", 0.3):
            self.assertEqual(self.run_cli("unpair"), 0, self.out + self.err)
        self.assertIn("The gateway did not answer", self.err)
        saved = self.saved()
        self.assertEqual((saved["token"], saved["bridgeId"], saved["jobs"]), (None, None, {}))
        self.assertEqual(saved["stopKeys"], {key: {"runIds": ["run-1"], "items": True}})
        self.assertIn("Forget this machine", self.out)
        self.assert_secret_free()

    def test_unpair_stops_a_run_whose_create_answer_never_came(self):
        # The bridge died mid-create: the run started on OpenClaw, but state.json has no key for it. unpair looks the
        # session up by its label, answers its open confirm no, then aborts it, before forgetting the pairing.
        key = "agent:main:standin-9"
        standin = self.standin({"sessions": [{"key": key, "label": session_label(JOB, "Flights WAW"),
                                              "status": "running", "runId": "run-9"}]})
        standin.gateway.records.append(pending_send(key))
        self.paired(jobs={JOB: unbound_job()})
        self.assertEqual(self.run_cli("unpair"), 0, self.out + self.err)
        sent = [(item.frame["method"], item.frame.get("params")) for item in standin.gateway.received
                if isinstance(item.frame, dict) and item.frame.get("type") == "req"]
        methods = [method for method, _ in sent]
        self.assertIn(("sessions.list", {"label": session_label(JOB, "Flights WAW")}), sent)
        self.assertIn(("question.resolve", {"id": "ask-9", "answers": {"answers": {"confirm_send": ["Don't"]}},
                                            "resolvedBy": "aster"}), sent)
        self.assertIn(("sessions.abort", {"key": key, "clearQueued": True}), sent)
        self.assertLess(methods.index("question.resolve"), methods.index("sessions.abort"), "its no first")
        self.assertNotIn("sessions.create", methods)
        self.assertEqual(standin.gateway.sessions[key]["status"], "killed")
        self.assertEqual((standin.gateway.problems, standin.gateway.policy_violations), ([], []))
        saved = self.saved()
        self.assertEqual((saved["token"], saved["jobs"]), (None, {}))
        self.assertFalse({"stopKeys", "stopLabels"} & set(saved), "found and stopped: nothing left to stop")
        self.assert_secret_free()

    def test_unpair_with_the_gateway_down_keeps_the_label_to_stop(self):
        self.paired(jobs={JOB: unbound_job()})
        with mock.patch.object(cli, "GATEWAY_WAIT_SEC", 0.3):
            self.assertEqual(self.run_cli("unpair"), 0, self.out + self.err)
        self.assertIn("The gateway did not answer", self.err)
        saved = self.saved()
        self.assertEqual((saved["token"], saved["jobs"]), (None, {}))
        self.assertEqual(saved["stopLabels"], [session_label(JOB, "Flights WAW")])
        self.assertNotIn("stopKeys", saved)
        self.assert_secret_free()


class RootTests(CLITestCase):

    def test_run_pair_and_unpair_refuse_root(self):
        # `sudo aster-bridge pair` without -u aster-bridge runs as root (the wrapper's bridge.env check passes for
        # root). A root-owned 0600 state.json and lock would keep the service from starting: run would exit on its
        # StateError and systemd would restart it every 5 s. So the three commands that write them refuse root, with
        # the command to run instead. status and selftest write nothing and still answer.
        self.paired()
        before = self.state_path.read_bytes()
        commands = {name: mock.AsyncMock(return_value=0) for name in ("_run", "_pair", "_unpair")}
        with mock.patch.object(cli.os, "geteuid", return_value=0), mock.patch.multiple(cli, **commands):
            for argv in (["run"], ["pair", "--name", "aster machine"], ["unpair"]):
                with self.subTest(argv=argv):
                    self.assertEqual(self.run_cli(*argv), 1)
                    self.assertIn("root", self.err)
                    self.assertIn("sudo -u aster-bridge aster-bridge " + shlex.join(argv), self.err)
            self.assertEqual(self.run_cli("status"), 0, self.out + self.err)
        for name, command in commands.items():
            self.assertFalse(command.called, f"{name} never started")
        self.assertEqual(self.state_path.read_bytes(), before, "state.json is untouched")
        self.assertFalse(Path(str(self.state_path) + ".lock").exists(), "no lock file was made")
        self.assertEqual(self.api.seen, [], "nothing was sent")


# -- selftest ----------------------------------------------------------------------------------------------------------

class SelftestTests(CLITestCase):

    def line(self, name):
        match = re.search(rf"^{re.escape(name)}\s+(ok|warn|FAIL|skip)\b\s*(.*)$", self.out, re.M)
        self.assertIsNotNone(match, f"no {name} line in:\n{self.out}")
        return match.group(1), match.group(2)

    def test_quick_checks_gateway_methods_questions_and_pairing(self):
        # The nightly updater runs exactly `aster-bridge selftest --quick` and rolls OpenClaw back when it fails (B18).
        standin = self.standin()
        self.paired()
        self.assertEqual(self.run_cli("selftest", "--quick"), 0, self.out + self.err)
        for name in ("gateway", "scopes", "methods", "questions", "paired"):
            self.assertEqual(self.line(name)[0], "ok", name)
        self.assertIn("protocol 4", self.line("gateway")[1])
        self.assertIn(f"aster-machine ({BRIDGE_ID})", self.line("paired")[1])
        received = [item.frame.get("method") for item in standin.gateway.received if isinstance(item.frame, dict)]
        self.assertEqual(received, ["connect", "question.list"])
        self.assertEqual(standin.gateway.problems, [])
        probe = self.api.requests("/api/bridge/events")
        self.assertEqual([item["body"] for item in probe], [{"events": []}], "pairing is checked with an empty batch")
        self.assertEqual(probe[0]["headers"]["X-Aster-Bridge"], BRIDGE_TOKEN)
        self.assertNotIn("/api/bridge/heartbeat", [item["route"] for item in self.api.seen],
                         "the running bridge's heartbeat is left alone")
        self.assertNotIn("loopback", self.out, "--quick runs the quick checks only")
        self.assert_secret_free()

    def test_quick_fails_on_an_incompatible_gateway(self):
        # A missing scope is what makes a gateway incompatible (an unlisted method only warns, the test below).
        self.standin({"hello": {"scopes_without": ["operator.approvals"]}})
        self.paired()
        self.api.script[("POST", "/api/bridge/events")] = [lane_error(401, "bridge_revoked")]
        self.assertEqual(self.run_cli("selftest", "--quick"), 1)
        status, detail = self.line("scopes")
        self.assertEqual(status, "FAIL")
        self.assertIn("approvals", detail)
        status, detail = self.line("paired")
        self.assertEqual(status, "warn", "the pairing is aster-api's side: it never fails --quick")
        self.assertIn("aster-bridge pair", detail)

    def test_quick_only_warns_on_a_method_the_gateway_does_not_list(self):
        # hello-ok's features.methods is conservative discovery: an unlisted method may still answer, so the nightly
        # updater must not roll a good OpenClaw back for it. The questions line still calls question.list for real.
        self.standin({"hello": {"methods_without": ["approval.resolve"]}})
        self.paired()
        self.assertEqual(self.run_cli("selftest", "--quick"), 0, self.out + self.err)
        status, detail = self.line("methods")
        self.assertEqual(status, "warn")
        self.assertIn("approval.resolve", detail)
        for name in ("gateway", "scopes", "questions", "paired"):
            self.assertEqual(self.line(name)[0], "ok", name)

    def test_quick_only_warns_on_aster_api_problems(self):
        # The nightly updater rolls OpenClaw back when --quick fails. aster-api's side (the lane switched off or not
        # deployed, aster-api out of reach or failing, the machine unpaired or revoked) has nothing to do with the
        # OpenClaw update, so the pairing line only warns there: --quick still passes, and the update is kept.
        self.standin()
        cases = (("unreachable", None, "not reachable"),
                 ("kill switch", lane_error(404, "not_found"), MISSING),
                 ("old server, hosted", lane_error(401, "auth_required"), MISSING),
                 ("old server, local", lane_error(403, "invalid_token"), MISSING),
                 ("revoked", lane_error(401, "bridge_revoked"), "aster-bridge pair"),
                 ("unknown token", lane_error(401, "bridge_unknown"), "aster-bridge pair"),
                 ("firestore down", lane_error(503, "connection_unavailable"), "503"),
                 ("rate limited", lane_error(429, "hands_rate_limited"), "429"),
                 ("unpaired", None, "not paired"))
        for name, reply, words in cases:
            with self.subTest(case=name):
                env = dict(self.env, ASTER_API_BASE="http://127.0.0.1:9") if name == "unreachable" else None
                if name == "unpaired":
                    self.state_path.unlink(missing_ok=True)
                else:
                    self.paired()
                self.api.script[("POST", "/api/bridge/events")] = [reply] if reply else []
                self.assertEqual(self.run_cli("selftest", "--quick", env=env), 0, self.out + self.err)
                for check in ("gateway", "scopes", "methods", "questions"):
                    self.assertEqual(self.line(check)[0], "ok", check)
                status, detail = self.line("paired")
                self.assertEqual(status, "warn")
                self.assertIn(words, detail)
                self.assert_secret_free()

    def test_full_selftest_fails_on_aster_api_problems(self):
        # connect-bridge.sh runs the full self-test right after pairing: there a pairing aster-api refuses is a failure.
        self.standin()
        self.paired()
        self.api.script[("POST", "/api/bridge/events")] = [lane_error(401, "bridge_revoked")]
        self.assertEqual(self.run_cli("selftest"), 1)
        self.assertEqual(self.line("paired")[0], "FAIL")
        self.state_path.unlink()
        self.assertEqual(self.run_cli("selftest"), 1)
        status, detail = self.line("paired")
        self.assertEqual(status, "FAIL")
        self.assertIn("not paired", detail)

    def test_gateway_unreachable_or_token_missing(self):
        with mock.patch.object(cli, "GATEWAY_WAIT_SEC", 0.5):
            self.assertEqual(self.run_cli("selftest", "--quick"), 1)
            self.assertEqual(self.line("gateway")[0], "FAIL")
            os.unlink(self.env["OPENCLAW_GATEWAY_TOKEN_FILE"])
            self.assertEqual(self.run_cli("selftest", "--quick"), 1)
            status, detail = self.line("gateway")
            self.assertEqual(status, "FAIL")
            self.assertIn("gateway token", detail)
        self.assertEqual(self.line("paired")[0], "warn", "not paired: aster-api's side, a warning in --quick")

    def test_full_selftest_checks_the_lane_and_loopback(self):
        standin = self.standin()
        self.paired()
        port = urllib.parse.urlsplit(standin.url).port
        net = self.dir / "proc" / "net"
        net.mkdir(parents=True)
        header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
        (net / "tcp").write_text(header + f"   0: 0100007F:{port:04X} 00000000:0000 0A 00000000:00000000 00:00000000 "
                                          "00000000  1000        0 1 1 0000000000000000 100 0 0 10 0\n")
        (net / "tcp6").write_text(header)
        self.assertEqual(self.run_cli("selftest"), 0, self.out + self.err)
        for name in ("gateway", "scopes", "methods", "events", "questions", "loopback", "aster-api", "paired"):
            self.assertEqual(self.line(name)[0], "ok", name)
        self.assertIn("hands lane on", self.line("aster-api")[1])
        lane_probe = [item for item in self.api.requests("/api/bridge/inbox")]
        self.assertEqual(len(lane_probe), 1)
        self.assertNotIn("X-Aster-Bridge", lane_probe[0]["headers"], "the lane probe carries no token")
        self.assertIn("wait=0", lane_probe[0]["path"])

        (net / "tcp").write_text(header + f"   0: 00000000:{port:04X} 00000000:0000 0A 00000000:00000000 00:00000000 "
                                          "00000000  1000        0 1 1 0000000000000000 100 0 0 10 0\n")
        self.api.script[("GET", "/api/bridge/inbox")] = [lane_error(404, "not_found")]
        self.assertEqual(self.run_cli("selftest"), 1)
        status, detail = self.line("loopback")
        self.assertEqual(status, "FAIL")
        self.assertIn("0.0.0.0", detail)
        status, detail = self.line("aster-api")
        self.assertEqual(status, "FAIL")
        self.assertIn(MISSING, detail)

    def test_loopback_skipped_without_proc(self):
        self.standin()
        self.paired()
        self.run_cli("selftest")
        self.assertEqual(self.line("loopback")[0], "skip")

    def test_job_runs_an_echo_job_end_to_end(self):
        standin = self.standin("flight_prices")
        self.paired()
        self.assertEqual(self.run_cli("selftest", "--job"), 0, self.out + self.err)
        status, detail = self.line("echo job")
        self.assertEqual(status, "ok")
        self.assertRegex(detail, r"started [\d.]+ s · first STEP [\d.]+ s · ASTER_RESULT [\d.]+ s · tool events seen")
        created = [item.frame["params"] for item in standin.gateway.received
                   if isinstance(item.frame, dict) and item.frame.get("method") == "sessions.create"]
        self.assertEqual(len(created), 1)
        self.assertTrue(created[0]["label"].startswith("Aster · Self-test · j_"))
        self.assertIn("echo aster-selftest", created[0]["message"])
        self.assertEqual(self.api.requests("/api/bridge/heartbeat"), [])
        self.assertEqual([item["body"] for item in self.api.requests("/api/bridge/events")], [{"events": []}],
                         "the echo job's events never reach aster-api")

    def test_sites_loads_both_searches_in_a_fresh_chrome(self):
        self.standin()
        self.paired()
        bin_dir = self.dir / "bin"
        bin_dir.mkdir()
        calls = self.dir / "chrome-calls.txt"
        fake = bin_dir / "google-chrome"
        fake.write_text(
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$*\" >> {shlex.quote(str(calls))}\n"
            "case \"$*\" in\n"
            "  *google.com*) printf '<html><head><title>Flights</title></head><body>"
            "<li>£38 Ryanair</li><li>£41 easyJet</li><li>£52 BA</li><li>£60 Vueling</li></body></html>' ;;\n"
            "  *) printf '<html><head><title>Skyscanner</title></head><body>"
            "Are you a person or a robot? Press &amp; hold the button.</body></html>' ;;\n"
            "esac\n", encoding="utf-8")
        fake.chmod(0o755)
        self.env["PATH"] = f"{bin_dir}:{self.env['PATH']}"
        self.assertEqual(self.run_cli("selftest", "--sites"), 0, self.out + self.err)
        status, detail = self.line("sites")
        self.assertEqual(status, "ok")
        self.assertEqual(detail, "Google Flights: fares read · Skyscanner: challenge page")
        lines = calls.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(lines), 2)
        day = datetime.date.today() + datetime.timedelta(days=cli.SITES_DAYS_AHEAD)
        urls = cli.site_urls(day)
        for line, site in zip(lines, ("google-flights", "skyscanner")):
            self.assertTrue(line.endswith(urls[site]), line)
            self.assertIn("--headless=new", line)
            self.assertIn("--dump-dom", line)
            profile = re.search(r"--user-data-dir=(\S+)", line).group(1)
            self.assertFalse(os.path.exists(profile), "the temporary profile is gone afterwards")

    def test_sites_without_chrome_fails(self):
        self.standin()
        self.paired()
        self.env["PATH"] = str(self.dir / "empty")
        self.assertEqual(self.run_cli("selftest", "--sites"), 1)
        status, detail = self.line("sites")
        self.assertEqual(status, "FAIL")
        self.assertIn("google-chrome", detail)

    def test_quick_does_not_combine_with_job_or_sites(self):
        with self.assertRaises(SystemExit) as caught, contextlib.redirect_stderr(io.StringIO()):
            self.run_cli("selftest", "--quick", "--job")
        self.assertEqual(caught.exception.code, 2)


class SitesKeptInStepWithCheckBTests(unittest.TestCase):
    """selftest --sites repeats check B on the machine (machine/setup/README.md), so its searches and its reading of a
    page are check_b_probe.py's own; the bridge carries a copy because only aster_bridge is installed on the VM."""

    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location("check_b_probe_for_cli", SETUP / "check_b_probe.py")
        cls.probe = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.probe)

    def test_same_searches_and_phrases(self):
        day = datetime.date(2026, 11, 8)
        self.assertEqual(cli.site_urls(day), self.probe.search_urls(day))
        self.assertEqual(cli.CHALLENGE_TEXT, self.probe.CHALLENGE_TEXT)
        self.assertEqual(cli.CHALLENGE_TITLE, self.probe.CHALLENGE_TITLE)
        self.assertEqual(cli.CONSENT_TEXT, self.probe.CONSENT_TEXT)
        self.assertEqual(cli.PRICE_RE.pattern, self.probe.PRICE_RE.pattern)
        self.assertEqual(cli.MIN_FARES, self.probe.MIN_FARES)

    def test_page_verdicts(self):
        self.assertEqual(cli.read_page("<title>x</title><p>£38 £41 £52</p>"), "fares read")
        self.assertEqual(cli.read_page("<title>Just a moment...</title><p>£38 £41 £52</p>"), "challenge page")
        self.assertEqual(cli.read_page("<p>Before you continue to Google</p>"), "cookie page")
        self.assertEqual(cli.read_page("<p>£38 only</p><script>var p='£1 £2 £3'</script>"), "no fares")


class ScriptsCallTheCLITests(unittest.TestCase):
    """Every way machine/setup calls the bridge parses here: the scripts' calls are the contract."""

    def test_every_call_the_setup_scripts_make_parses(self):
        calls = set()
        pattern = re.compile(r'(?:BRIDGE_CLI"?|bridge_cli|/usr/local/bin/aster-bridge|\baster[-_]bridge)[ \t]+'
                             r'((?:pair|status|selftest|run|unpair)(?:[ \t]+--[a-z]+)*)')
        for path in sorted(SETUP.glob("*.sh")) + [SETUP / "aster-bridge.service", MACHINE / "README.md"]:
            for match in pattern.finditer(path.read_text(encoding="utf-8")):
                calls.add(tuple(match.group(1).split()))
        self.assertLessEqual({("pair",), ("status",), ("selftest",), ("selftest", "--quick"), ("run",)}, calls)
        parser = cli.build_parser()
        for call in sorted(calls):
            with self.subTest(call=call):
                parser.parse_args(list(call))
        unit = (SETUP / "aster-bridge.service").read_text(encoding="utf-8")
        self.assertIn("ExecStart=/opt/aster-bridge/venv/bin/python -m aster_bridge run", unit)
        self.assertIn("RestartPreventExitStatus=3", unit)
        self.assertEqual(ln.EXIT_UNPAIRED, 3)


if __name__ == "__main__":
    unittest.main()
