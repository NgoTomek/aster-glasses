"""A stand-in OpenClaw gateway for the bridge's tests and desk rehearsals (design §4.11). Dev only: never on the VM's
gateway port, and never in an image.

It speaks the part of protocol v4 the bridge uses, on loopback, and checks what the bridge sends:
- the challenge first: a frame that arrives before connect.challenge is refused;
- connect with exactly the schema keys (aster_bridge.protocol_keys), client gateway-client in backend mode, protocol
  4, role operator, caps with tool-events, the required operator scopes, then auth.token equal to --token (a wrong one
  is INVALID_REQUEST with details.code AUTH_TOKEN_MISMATCH, as connect-error-details describes);
- every later request against protocol_keys: an unknown key, a missing key or a method hello-ok did not list gets
  res ok:false INVALID_REQUEST, as the real gateway's strict schema would answer;
- what Aster itself never sends (allow-always, another queue mode) is answered but kept in policy_violations.
After hello-ok it sends a tick event every policy.tickIntervalMs.

A scenario (scenarios/<name>.json, or a dict in a test) changes how it behaves:
- "hello": methods_without and scopes_without take methods or granted scopes out of hello-ok; tick_interval_ms,
  max_payload and server_version replace the defaults.
- "connections": one entry per WebSocket, in order (the last one repeats): challenge_after_ms (null: the challenge
  never comes), connect_error (the error object that answers connect), timeline (steps after hello-ok, each
  {"after_ms": N} plus one of "silence_ms" (nothing at all is sent, not even ticks), "close_socket": true, or "send":
  a frame sent as given).
- "responses": per method, the res frames that answer it, in order: {"after_ms", "payload"} or {"after_ms", "error"}.
  Without one, the method gets the stand-in's own default answer.
- A job's run (the local end-to-end, cloud-bridge P18). Each is optional; without them the answers stay as above.
  - "on_create": steps played for every session sessions.create makes, timed from its answer. Besides "silence_ms",
    "close_socket" and "send" (where "{key}", "{runId}" and "{sessionId}" in any text become that session's), a step
    may hold "question" (an ask_user record for the session: {"questions": [...]}, with an optional "id" and
    "expires_ms", default 900000; question.list lists it while it is pending), "history" (the messages chat.history
    answers for the session) or "status" (the session row's new status, as sessions.list shows it).
  - "on_answer": {"<label>": steps}, played for the record's session once question.resolve answers a record with that
    label (the first answer's first value). A resolve of a record that is no longer pending (or of none) is refused
    INVALID_REQUEST, the gateway's code for it; question.get shows the record, answered, cancelled or still pending.
  - "sessions": session rows that exist before any create ({"key", "label", "status"}, optional "runId" and
    "sessionId"): someone else's runs, for stop everything.
  - "cron": cron jobs ({"id", "enabled"}, optional "name"): cron.list lists them and cron.update changes "enabled".
time_scale multiplies every *_ms value, and the tickIntervalMs and retryAfterMs it sends, so a test plays a 70 s
silence in 1.4 s.

Its frames, answers and scenario payloads have the shapes of @openclaw/gateway-protocol 2026.9.34's schema (the
extended-stable release; machine/bridge/tests/test_schema_fidelity.py checks them against a vendored subset), but
what it does is the design's reading of OpenClaw, not OpenClaw itself: a green run against it proves the bridge's
plumbing only (design critique X), never how the real gateway behaves (design §15).

Run (the desk rehearsal): python3 machine/standin/standin_gateway.py --token test-token [--scenario tick_silence]
"""

from __future__ import annotations

import argparse
import asyncio
import copy
import ipaddress
import json
import logging
import math
import os
import re
import secrets
import sys
import time
import uuid
from pathlib import Path
from typing import NamedTuple

HERE = Path(__file__).resolve().parent
_BRIDGE = str(HERE.parent / "bridge")
if not any(entry and os.path.realpath(entry) == _BRIDGE for entry in sys.path):
    sys.path.insert(0, _BRIDGE)

from aster_bridge import protocol_keys as pk  # noqa: E402  (the key sets the bridge sends with)

log = logging.getLogger("standin_gateway")

SCENARIOS = HERE / "scenarios"
REAL_GATEWAY_PORT = 18789
VM_MARKER = "/etc/aster-bridge"  # exists on Aster's machine (machine-setup.sh)
SERVER_VERSION = "standin-2026.9.34"  # the schema its shapes follow (the extended-stable release)
MAX_PAYLOAD = 26_214_400
DEFAULT_TICK_MS = 30_000
METHODS = tuple(sorted(name for name in pk.PARAM_KEYS if name != "connect"))
EVENTS = ("connect.challenge", "tick", "chat", "agent", "session.message", "session.tool", "session.approval",
          "session.narration", "exec.approval.requested", "plugin.approval.requested")

_NAME = re.compile(r"[a-z0-9_]+")
_TOP = frozenset({"about", "hello", "connections", "responses", "on_create", "on_answer", "sessions", "cron"})
_HELLO = frozenset({"methods_without", "scopes_without", "tick_interval_ms", "max_payload", "server_version"})
_CONNECTION = frozenset({"challenge_after_ms", "connect_error", "timeline"})
_ACTIONS = frozenset({"silence_ms", "close_socket", "send"})
_SESSION_ACTIONS = _ACTIONS | {"question", "history", "status"}  # on_create and on_answer steps: one session's
_RESPONSE = frozenset({"after_ms", "payload", "error"})
_ROW = frozenset({"key", "label", "status", "runId", "sessionId"})
_CRON = frozenset({"id", "enabled", "name"})
_QUESTION = frozenset({"id", "questions", "expires_ms"})
_RECORD_ID = re.compile(r"[A-Za-z0-9_-]{1,40}")
_PLACES = ("key", "runId", "sessionId")  # "{key}" and the others in a step's text become the session's own
DEFAULT_EXPIRES_MS = 900_000  # OpenClaw's ask_user default


class ScenarioError(ValueError):
    """A scenario the stand-in cannot play. The message names the file or the key."""


class _Refusal(Exception):
    """A default answer that is res ok:false (the error object)."""

    def __init__(self, error):
        super().__init__(error.get("code"))
        self.error = error


class Frame(NamedTuple):
    """A frame the stand-in received or sent: the WebSocket's number, the frame (parsed JSON, or the raw data when it
    was not JSON) and when (time.monotonic())."""

    connection: int
    frame: object
    at: float


class ConnectionLog:
    """One WebSocket's history, on the time.monotonic() clock."""

    def __init__(self, number):
        self.number = number
        self.opened = time.monotonic()
        self.challenge_at = None
        self.hello_at = None
        self.silence_at = None
        self.last_sent = None
        self.closed = None
        self.close_code = None


def scenario_names():
    return sorted(path.stem for path in SCENARIOS.glob("*.json"))


def load_scenario(source=None):
    """A checked scenario: None (the plain gateway), a dict, or the name of a file in scenarios/."""
    if source is None:
        data = {}
    elif isinstance(source, dict):
        data = copy.deepcopy(source)
    else:
        name = str(source)
        path = SCENARIOS / f"{name}.json"
        if not _NAME.fullmatch(name) or not path.is_file():
            raise ScenarioError(f"no scenario {name!r} (have: {', '.join(scenario_names()) or 'none'})")
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except ValueError as exc:
            raise ScenarioError(f"scenarios/{name}.json is not valid JSON: {exc}") from None
    _check_scenario(data)
    return data


def connect_problems(params, token):
    """(error code, problems, details.code or None) for a connect's params: the schema keys and Aster's backend-mode
    rules, then the token. Both are INVALID_REQUEST, the gateway's own code; a wrong token carries the structured
    details.code AUTH_TOKEN_MISMATCH (connect-error-details). Problems never quote the token."""
    problems = pk.check_params("connect", params) + pk.policy_problems("connect", params)
    if isinstance(params, dict):
        scopes = params.get("scopes")
        if not isinstance(scopes, list) or not all(isinstance(scope, str) for scope in scopes):
            problems.append("scopes must be a list of names")
        else:
            problems += [f"scopes lack {scope}" for scope in pk.REQUIRED_SCOPES if scope not in scopes]
            problems += [f"unknown scope: {scope}" for scope in scopes if scope not in pk.CONNECT_SCOPES]
        if not isinstance(params.get("caps"), list):
            problems.append("caps must be a list")
    if problems:
        return "INVALID_REQUEST", problems, None
    auth = params.get("auth")
    supplied = auth.get("token") if isinstance(auth, dict) else None
    if not isinstance(supplied, str) or not secrets.compare_digest(supplied.encode("utf-8"), token.encode("utf-8")):
        return "INVALID_REQUEST", ["auth.token does not match the gateway token"], "AUTH_TOKEN_MISMATCH"
    return None, [], None


def refusal(host, port, vm_marker=VM_MARKER):
    """Why the stand-in must not listen there, or None: loopback only, and never the real gateway's port on Aster's
    machine, where the bridge would take it for OpenClaw."""
    if not _loopback(host):
        return f"--host {host} is not a loopback address: the stand-in listens on loopback only"
    if port == REAL_GATEWAY_PORT and os.path.exists(vm_marker):
        return (f"{vm_marker} exists, so this is Aster's machine: the stand-in never takes the real gateway's port "
                f"{REAL_GATEWAY_PORT} (use another port)")
    return None


class StandinGateway:
    """The stand-in gateway. start() listens (port 0 picks a free port); stop() closes it.

    What it saw, for tests: received and sent (Frame lists), problems ((connection, method, [problems]) for every
    frame it refused), policy_violations, connections (ConnectionLog per WebSocket) and errors (its own failures,
    which a test expects to be empty). What a job's run left: sessions (key -> row), records (the ask_user records a
    scenario raised, with their status and answers), history (key -> messages) and cron.
    """

    def __init__(self, token, scenario=None, *, host="127.0.0.1", port=0, time_scale=1.0):
        if not isinstance(token, str) or not token:
            raise ValueError("the stand-in needs a gateway token (--token)")
        if not _loopback(host):
            raise ValueError("the stand-in listens on loopback only")
        if isinstance(time_scale, bool) or not isinstance(time_scale, (int, float)) or not math.isfinite(time_scale) \
                or time_scale <= 0:
            raise ValueError("time_scale must be a positive number")
        self.token = token
        self.scenario = load_scenario(scenario)
        self.host, self.port, self.time_scale = host, port, float(time_scale)
        self.received = []
        self.sent = []
        self.problems = []
        self.policy_violations = []
        self.errors = []
        self.connections = []
        self.sessions = {}
        for row in self.scenario.get("sessions", []):
            self.sessions[row["key"]] = {"key": row["key"], "label": row["label"], "status": row["status"],
                                         "sessionId": row.get("sessionId") or str(uuid.uuid4()),
                                         "runId": row.get("runId") or f"run-{row['key']}"}
        self.records = []
        self.history = {}
        self.cron = copy.deepcopy(self.scenario.get("cron", []))
        self._created = 0
        self._contexts = {}  # record id -> the session it belongs to
        self._follow = []  # (steps, session) to play once the answer being made has been sent
        self._server = None
        self._live = set()

    @property
    def url(self):
        host = f"[{self.host}]" if ":" in self.host else self.host
        return f"ws://{host}:{self.port}"

    async def start(self):
        from websockets.asyncio.server import serve

        self._server = await serve(self._handle, self.host, self.port, max_size=MAX_PAYLOAD)
        self.port = self._server.sockets[0].getsockname()[1]
        return self.port

    async def stop(self):
        server, self._server = self._server, None
        if server is not None:
            server.close()
            await server.wait_closed()

    async def drop(self, code=1011):
        """Close every open WebSocket from the gateway's side, as a gateway restart looks to the bridge."""
        for socket in list(self._live):
            await socket.close(code, "stand-in dropped the socket")

    def scaled(self, ms):
        """A scenario time in seconds, after time_scale."""
        return ms * self.time_scale / 1000

    def scaled_ms(self, ms):
        """A time sent on the wire, after time_scale: whole milliseconds, at least 1 when it was positive."""
        return max(1, round(ms * self.time_scale)) if ms > 0 else 0

    def hello_payload(self, requested_scopes):
        """A HelloOk with every key the schema requires (server.connId, policy.maxBufferedBytes, a snapshot)."""
        hello = self.scenario.get("hello", {})
        without_methods = set(hello.get("methods_without", []))
        without_scopes = set(hello.get("scopes_without", []))
        now = int(time.time() * 1000)
        return {
            "type": "hello-ok",
            "protocol": pk.PROTOCOL_VERSION,
            "server": {"version": hello.get("server_version", SERVER_VERSION), "connId": str(uuid.uuid4())},
            "features": {"methods": [name for name in METHODS if name not in without_methods],
                         "events": list(EVENTS)},
            "snapshot": {"presence": [], "health": {"ok": True, "ts": now},
                         "stateVersion": {"presence": 0, "health": 0}, "uptimeMs": 1000},
            "auth": {"role": pk.ROLE, "scopes": [scope for scope in requested_scopes if scope not in without_scopes]},
            "policy": {"tickIntervalMs": self.scaled_ms(hello.get("tick_interval_ms", DEFAULT_TICK_MS)),
                       "maxPayload": hello.get("max_payload", MAX_PAYLOAD), "maxBufferedBytes": MAX_PAYLOAD},
        }

    def scaled_error(self, error):
        error = copy.deepcopy(error)
        retry_after = error.get("retryAfterMs")
        if isinstance(retry_after, (int, float)) and not isinstance(retry_after, bool):
            error["retryAfterMs"] = self.scaled_ms(retry_after)
        return error

    def answers(self, method, params):
        """The res frames (as {"after_ms", "payload"|"error"}) that answer one request."""
        scripted = self.scenario.get("responses", {}).get(method)
        if scripted is not None:
            return copy.deepcopy(scripted)
        try:
            return [{"payload": self.default_answer(method, params)}]
        except _Refusal as refusal:
            return [{"error": refusal.error}]

    def take_follow_ups(self):
        """The scenario steps the last answers started ((steps, session) pairs), played once those answers are sent."""
        follow, self._follow = self._follow, []
        return follow

    def default_answer(self, method, params):
        """The stand-in's own answers. sessions.create follows the design's result keys (§4.3); the others are the
        stand-in's reading. A scenario's responses replace any of them."""
        if method == "sessions.create":
            number = len(self.sessions) + 1
            key, run_id = f"agent:main:standin-{number}", f"run-standin-{number}"
            self.sessions[key] = {"key": key, "label": params["label"], "sessionId": str(uuid.uuid4()),
                                  "status": "running", "runId": run_id}
            self._created += 1
            if self.scenario.get("on_create"):
                self._follow.append((self.scenario["on_create"],
                                     {"key": key, "runId": run_id, "sessionId": self.sessions[key]["sessionId"],
                                      "number": self._created}))
            return {"ok": True, "key": key, "sessionId": self.sessions[key]["sessionId"], "runStarted": True,
                    "runId": run_id}
        if method == "sessions.list":
            rows = [row for row in self.sessions.values() if params.get("label") in (None, row["label"])]
            return {"sessions": [dict({name: row[name] for name in ("key", "label", "sessionId", "status")},
                                      kind="direct", lastRunId=row["runId"]) for row in rows]}
        if method == "sessions.abort":
            row = self.sessions.get(params["key"])
            if row is not None and row["status"] in ("running", "queued"):
                row["status"] = "killed"
                return {"abortedRunId": row["runId"], "status": "aborted"}
            return {"abortedRunId": None, "status": "no-active-run"}
        playing = bool(self.records) or "on_create" in self.scenario  # questions are part of this scenario
        if method == "question.list" and playing:
            return {"questions": [self.question_record(record) for record in self.records
                                  if record["status"] == "pending"]}
        if method in ("question.resolve", "question.get") and playing:
            record = next((item for item in self.records if item["id"] == params.get("id")), None)
            if record is None:
                raise _Refusal({"code": "INVALID_REQUEST", "message": "unknown question"})
            if method == "question.get":
                return {"question": self.question_record(record)}
            return self._resolve(record, params)
        if method == "sessions.messages.subscribe":  # SessionApprovalReplay: this stand-in raises no approvals
            return {"sessionKey": params["key"], "updatedAtMs": int(time.time() * 1000), "approvals": [],
                    "truncated": False}
        if method == "approval.resolve":  # ApprovalResolveResult: the first answer, recorded as given
            return {"applied": True, "approval": self.terminal_approval(params)}
        if method == "chat.history" and params.get("sessionKey") in self.history:
            return {"messages": copy.deepcopy(self.history[params["sessionKey"]])}
        if method == "cron.list" and "cron" in self.scenario:  # CronListParams: enabled, limit (at most 200), offset
            wanted = params.get("enabled", "all")
            jobs = [job for job in self.cron if wanted == "all" or job["enabled"] is (wanted == "enabled")]
            offset = params.get("offset", 0)
            return {"jobs": copy.deepcopy(jobs[offset:offset + params.get("limit", 200)])}
        if method == "cron.update" and "cron" in self.scenario:
            job = next((item for item in self.cron if item["id"] == params.get("id")), None)
            if job is None:
                raise _Refusal({"code": "INVALID_REQUEST", "message": "no such cron job",
                                "details": {"code": "CRON_JOB_NOT_FOUND", "jobId": str(params.get("id"))}})
            job["enabled"] = params["patch"].get("enabled") is True
            return {"ok": True}
        return {}

    @staticmethod
    def terminal_approval(params):
        """The TerminalApprovalSnapshot of an approval answered with params["decision"] (this stand-in raises no
        approvals of its own, so its presentation is a plain command)."""
        now = int(time.time() * 1000)
        allowed = params["decision"] in ("allow-once", "allow-always")
        return {"id": params["id"], "urlPath": f"/approvals/{params['id']}", "createdAtMs": now, "expiresAtMs": now,
                "presentation": {"kind": "exec", "commandText": "true", "allowedDecisions": ["allow-once", "deny"]},
                "resolvedAtMs": now, "status": "allowed" if allowed else "denied", "decision": params["decision"],
                "reason": "user"}

    @staticmethod
    def question_record(record):
        """A record as question.list and question.get show it (QuestionRecord): its answers, when it has them, as
        {"answers": {...}}."""
        shown = {name: copy.deepcopy(value) for name, value in record.items() if name != "answers"}
        if record.get("answers") is not None:
            shown["answers"] = {"answers": copy.deepcopy(record["answers"])}
        return shown

    def _resolve(self, record, params):
        """QuestionResolveResult. A record that is no longer pending is INVALID_REQUEST, the gateway's code for it."""
        if record["status"] != "pending":
            raise _Refusal({"code": "INVALID_REQUEST", "message": "the question is no longer pending"})
        if params.get("cancel") is True:
            record["status"] = "cancelled"
            return {"status": "cancelled"}
        answers = params.get("answers") if isinstance(params.get("answers"), dict) else {}
        answers = answers.get("answers") if isinstance(answers.get("answers"), dict) else {}
        record["status"], record["answers"] = "answered", copy.deepcopy(answers)
        first = next(iter(answers.values()), None)
        label = first[0] if isinstance(first, list) and first and isinstance(first[0], str) else None
        steps = self.scenario.get("on_answer", {}).get(label)
        if steps:
            self._follow.append((steps, self._contexts[record["id"]]))
        return {"status": "answered", "answers": {"answers": copy.deepcopy(answers)}}

    def raise_question(self, template, session):
        """A scenario's "question" step: a pending ask_user record for the session."""
        record_id = f"{template.get('id', 'ask')}-{session['number']}"
        expires = int(time.time() * 1000) + self.scaled_ms(template.get("expires_ms", DEFAULT_EXPIRES_MS))
        self.records.append({"id": record_id, "sessionKey": session["key"], "runId": session["runId"],
                             "questions": copy.deepcopy(template["questions"]), "createdAtMs": int(time.time() * 1000),
                             "expiresAtMs": expires, "status": "pending"})
        self._contexts[record_id] = session

    def record(self, number, raw):
        try:
            frame = json.loads(raw) if isinstance(raw, str) else raw
        except ValueError:
            frame = raw
        self.received.append(Frame(number, frame, time.monotonic()))
        return frame

    def problem(self, number, method, problems):
        self.problems.append((number, method, list(problems)))
        log.info("refused %s on socket %d: %s", method or "a frame", number, "; ".join(problems))

    async def _handle(self, socket):
        from websockets.exceptions import ConnectionClosed

        entry = ConnectionLog(len(self.connections) + 1)
        self.connections.append(entry)
        self._live.add(socket)
        connection = _Connection(self, socket, entry)
        try:
            await connection.run()
        except ConnectionClosed as exc:
            entry.close_code = getattr(exc.rcvd, "code", None)
        except Exception as exc:  # a stand-in bug: tests expect errors to stay empty
            self.errors.append(f"socket {entry.number}: {type(exc).__name__}: {exc}")
            log.warning("stand-in error on socket %d: %s", entry.number, type(exc).__name__)
        finally:
            connection.cancel_tasks()
            self._live.discard(socket)
            entry.closed = time.monotonic()
            if entry.close_code is None:
                entry.close_code = socket.close_code


class _Connection:
    """One WebSocket: the challenge, connect, hello-ok, ticks, the timeline and the answers."""

    def __init__(self, gateway, socket, entry):
        self.gateway, self.socket, self.entry = gateway, socket, entry
        connections = gateway.scenario.get("connections") or [{}]
        self.behaviour = connections[min(entry.number, len(connections)) - 1]
        self.methods = frozenset()
        self.seq = 0
        self.quiet_until = 0.0
        self.tasks = set()

    def spawn(self, coroutine):
        task = asyncio.get_running_loop().create_task(self._guard(coroutine))
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)

    def cancel_tasks(self):
        for task in list(self.tasks):
            task.cancel()

    async def _guard(self, coroutine):
        from websockets.exceptions import ConnectionClosed

        try:
            await coroutine
        except ConnectionClosed:
            pass
        except Exception as exc:
            self.gateway.errors.append(f"socket {self.entry.number}: {type(exc).__name__}: {exc}")

    async def run(self):
        gateway, number = self.gateway, self.entry.number
        challenge = self.behaviour.get("challenge_after_ms", 0)
        if challenge is None:  # the challenge never comes: anything the bridge sends is early
            async for raw in self.socket:
                frame = gateway.record(number, raw)
                gateway.problem(number, _method(frame), ["frame before connect.challenge"])
            return
        if challenge > 0:
            try:
                early = await asyncio.wait_for(self.socket.recv(), gateway.scaled(challenge))
            except asyncio.TimeoutError:
                early = None
            if early is not None:
                frame = gateway.record(number, early)
                await self.refuse(frame, "INVALID_REQUEST", ["frame before connect.challenge"])
                await self.socket.close(1008, "connect.challenge first")
                return
        await self.send({"type": "event", "event": "connect.challenge",
                         "payload": {"nonce": secrets.token_hex(16), "ts": int(time.time() * 1000)}})
        self.entry.challenge_at = time.monotonic()

        frame = gateway.record(number, await self.socket.recv())
        if not _is_request(frame) or frame["method"] != "connect":
            await self.refuse(frame, "INVALID_REQUEST", ["the first request must be connect"])
            await self.socket.close(1008, "connect first")
            return
        code, problems, detail = connect_problems(frame.get("params"), gateway.token)
        if problems:
            await self.refuse(frame, code, problems, detail=detail)
            await self.socket.close(1008, "connect refused")
            return
        error = self.behaviour.get("connect_error")
        if error is not None:
            await self.send({"type": "res", "id": frame["id"], "ok": False, "error": gateway.scaled_error(error)})
            await self.socket.close(1013, "try again later")
            return
        hello = gateway.hello_payload(frame["params"]["scopes"])
        self.methods = frozenset(hello["features"]["methods"])
        await self.send({"type": "res", "id": frame["id"], "ok": True, "payload": hello})
        self.entry.hello_at = time.monotonic()
        self.spawn(self.ticks(hello["policy"]["tickIntervalMs"] / 1000))
        self.spawn(self.timeline(self.behaviour.get("timeline", [])))
        async for raw in self.socket:
            self.spawn(self.answer(gateway.record(number, raw)))

    async def answer(self, frame):
        gateway = self.gateway
        if not _is_request(frame):
            gateway.problem(self.entry.number, None, ["not a request frame"])
            return
        method, params = frame["method"], frame.get("params")
        if method == "connect":
            await self.refuse(frame, "INVALID_REQUEST", ["already connected"])
            return
        if method not in self.methods:
            await self.refuse(frame, "INVALID_REQUEST", [f"unknown method: {method}"])
            return
        problems = pk.check_params(method, params)
        if problems:
            await self.refuse(frame, "INVALID_REQUEST", problems)
            return
        violations = pk.policy_problems(method, params)
        if violations:
            gateway.policy_violations.append((self.entry.number, method, violations))
        answers = gateway.answers(method, params)
        follow = gateway.take_follow_ups()  # taken at once: no other answer runs in between
        for answer in answers:
            delay = gateway.scaled(answer.get("after_ms", 0))
            if delay > 0:
                await asyncio.sleep(delay)
            if "error" in answer:
                reply = {"type": "res", "id": frame["id"], "ok": False, "error": gateway.scaled_error(answer["error"])}
            else:
                reply = {"type": "res", "id": frame["id"], "ok": True, "payload": answer["payload"]}
            await self.send(reply)
        for steps, session in follow:
            self.spawn(self.session_steps(steps, session, time.monotonic()))

    async def refuse(self, frame, code, problems, *, detail=None):
        self.gateway.problem(self.entry.number, _method(frame), problems)
        request_id = frame.get("id") if isinstance(frame, dict) else None
        if isinstance(request_id, str):
            details = dict({"code": detail} if detail else {}, problems=list(problems))
            await self.send({"type": "res", "id": request_id, "ok": False,
                             "error": {"code": code, "message": "; ".join(problems), "details": details}})

    async def ticks(self, interval):
        while True:
            await asyncio.sleep(interval)
            if time.monotonic() >= self.quiet_until:
                await self.send({"type": "event", "event": "tick", "payload": {"ts": int(time.time() * 1000)}})

    async def timeline(self, steps):
        start = self.entry.hello_at
        for step in steps:
            wait = start + self.gateway.scaled(step.get("after_ms", 0)) - time.monotonic()
            if wait > 0:
                await asyncio.sleep(wait)
            if "silence_ms" in step:
                self.entry.silence_at = time.monotonic()
                self.quiet_until = self.entry.silence_at + self.gateway.scaled(step["silence_ms"])
            elif "close_socket" in step:
                await self.socket.close(1011, "stand-in closed the socket")
                return
            else:
                await self.send_raw(step["send"])

    async def session_steps(self, steps, session, start):
        """One session's on_create or on_answer steps, timed from `start` (time.monotonic()), on this socket: a socket
        that closes takes its unplayed steps with it, as a dropped connection loses the events it would have carried."""
        gateway = self.gateway
        for step in steps:
            wait = start + gateway.scaled(step.get("after_ms", 0)) - time.monotonic()
            if wait > 0:
                await asyncio.sleep(wait)
            if "silence_ms" in step:
                self.entry.silence_at = time.monotonic()
                self.quiet_until = self.entry.silence_at + gateway.scaled(step["silence_ms"])
            elif "close_socket" in step:
                await self.socket.close(1011, "stand-in closed the socket")
                return
            elif "question" in step:
                gateway.raise_question(step["question"], session)
            elif "history" in step:
                gateway.history[session["key"]] = _placed(step["history"], session)
            elif "status" in step:
                if session["key"] in gateway.sessions:
                    gateway.sessions[session["key"]]["status"] = step["status"]
            else:
                await self.send(_placed(step["send"], session))

    async def send(self, frame):
        """Send a frame after any silence; an event gets the socket's next seq."""
        wait = self.quiet_until - time.monotonic()
        if wait > 0:
            await asyncio.sleep(wait)
        if frame.get("type") == "event":
            self.seq += 1
            frame = dict(frame, seq=self.seq)
        await self.send_raw(frame)

    async def send_raw(self, frame):
        text = frame if isinstance(frame, str) else json.dumps(frame, ensure_ascii=False, separators=(",", ":"))
        await self.socket.send(text)
        now = time.monotonic()
        self.entry.last_sent = now
        self.gateway.sent.append(Frame(self.entry.number, frame, now))


def _check_scenario(data):
    if not isinstance(data, dict):
        raise ScenarioError("a scenario is a JSON object")
    _only(data, _TOP, "the scenario")
    if "about" in data and not isinstance(data["about"], str):
        raise ScenarioError("about must be text")
    hello = _object(data.get("hello", {}), "hello")
    _only(hello, _HELLO, "hello")
    for key in ("methods_without", "scopes_without"):
        if key in hello and not (isinstance(hello[key], list) and all(isinstance(item, str) for item in hello[key])):
            raise ScenarioError(f"hello.{key} must be a list of names")
    for key in ("tick_interval_ms", "max_payload"):
        if key in hello:
            _milliseconds(hello[key], f"hello.{key}", positive=True)
    if "server_version" in hello and not isinstance(hello["server_version"], str):
        raise ScenarioError("hello.server_version must be text")
    connections = data.get("connections", [])
    if not isinstance(connections, list):
        raise ScenarioError("connections must be a list")
    for index, connection in enumerate(connections, start=1):
        where = f"connections[{index}]"
        _only(_object(connection, where), _CONNECTION, where)
        if connection.get("challenge_after_ms") is not None:
            _milliseconds(connection["challenge_after_ms"], f"{where}.challenge_after_ms")
        if "connect_error" in connection:
            _error(connection["connect_error"], f"{where}.connect_error")
        timeline = connection.get("timeline", [])
        if not isinstance(timeline, list):
            raise ScenarioError(f"{where}.timeline must be a list")
        for number, step in enumerate(timeline, start=1):
            at = f"{where}.timeline[{number}]"
            _only(_object(step, at), _ACTIONS | {"after_ms"}, at)
            if len([key for key in _ACTIONS if key in step]) != 1:
                raise ScenarioError(f"{at} needs exactly one of {', '.join(sorted(_ACTIONS))}")
            _milliseconds(step.get("after_ms", 0), f"{at}.after_ms")
            if "silence_ms" in step:
                _milliseconds(step["silence_ms"], f"{at}.silence_ms")
            if "close_socket" in step and step["close_socket"] is not True:
                raise ScenarioError(f"{at}.close_socket must be true")
            if "send" in step and not isinstance(step["send"], (dict, str)):
                raise ScenarioError(f"{at}.send must be a frame object or text")
    responses = _object(data.get("responses", {}), "responses")
    for method, answers in responses.items():
        where = f"responses.{method}"
        if method not in METHODS:
            raise ScenarioError(f"{where}: not a method the bridge calls")
        if not isinstance(answers, list) or not answers:
            raise ScenarioError(f"{where} must be a list of at least one answer")
        for number, answer in enumerate(answers, start=1):
            at = f"{where}[{number}]"
            _only(_object(answer, at), _RESPONSE, at)
            if ("payload" in answer) == ("error" in answer):
                raise ScenarioError(f"{at} needs exactly one of payload or error")
            _milliseconds(answer.get("after_ms", 0), f"{at}.after_ms")
            if "error" in answer:
                _error(answer["error"], f"{at}.error")
    if "on_create" in data:
        _session_steps(data["on_create"], "on_create")
    on_answer = _object(data.get("on_answer", {}), "on_answer")
    for label, steps in on_answer.items():
        _session_steps(steps, f"on_answer[{label!r}]")
    rows = data.get("sessions", [])
    if not isinstance(rows, list):
        raise ScenarioError("sessions must be a list")
    for index, row in enumerate(rows, start=1):
        where = f"sessions[{index}]"
        _only(_object(row, where), _ROW, where)
        if not all(isinstance(row.get(key), str) and row[key] for key in ("key", "label", "status")):
            raise ScenarioError(f"{where} needs key, label and status")
        if any(key in row and not isinstance(row[key], str) for key in ("runId", "sessionId")):
            raise ScenarioError(f"{where}.runId and sessionId must be text")
    crons = data.get("cron", [])
    if not isinstance(crons, list):
        raise ScenarioError("cron must be a list")
    for index, cron in enumerate(crons, start=1):
        where = f"cron[{index}]"
        _only(_object(cron, where), _CRON, where)
        if not isinstance(cron.get("id"), str) or not cron["id"] or not isinstance(cron.get("enabled"), bool):
            raise ScenarioError(f"{where} needs an id and enabled true or false")


def _session_steps(steps, where):
    if not isinstance(steps, list):
        raise ScenarioError(f"{where} must be a list of steps")
    for number, step in enumerate(steps, start=1):
        at = f"{where}[{number}]"
        _only(_object(step, at), _SESSION_ACTIONS | {"after_ms"}, at)
        if len([key for key in _SESSION_ACTIONS if key in step]) != 1:
            raise ScenarioError(f"{at} needs exactly one of {', '.join(sorted(_SESSION_ACTIONS))}")
        _milliseconds(step.get("after_ms", 0), f"{at}.after_ms")
        if "silence_ms" in step:
            _milliseconds(step["silence_ms"], f"{at}.silence_ms")
        if "close_socket" in step and step["close_socket"] is not True:
            raise ScenarioError(f"{at}.close_socket must be true")
        if "send" in step and not isinstance(step["send"], dict):
            raise ScenarioError(f"{at}.send must be a frame object")
        if "status" in step and not (isinstance(step["status"], str) and step["status"]):
            raise ScenarioError(f"{at}.status must be text")
        if "history" in step and not (isinstance(step["history"], list)
                                      and all(isinstance(item, dict) for item in step["history"])):
            raise ScenarioError(f"{at}.history must be a list of message objects")
        if "question" in step:
            question = _object(step["question"], f"{at}.question")
            _only(question, _QUESTION, f"{at}.question")
            if "id" in question and not (isinstance(question["id"], str) and _RECORD_ID.fullmatch(question["id"])):
                raise ScenarioError(f"{at}.question.id must be 1-40 letters, digits, - or _")
            items = question.get("questions")
            if not isinstance(items, list) or not items or not all(isinstance(item, dict) for item in items):
                raise ScenarioError(f"{at}.question.questions must be a list of question objects")
            if "expires_ms" in question:
                _milliseconds(question["expires_ms"], f"{at}.question.expires_ms", positive=True)


def _placed(value, session):
    """A step's frame or messages with "{key}", "{runId}" and "{sessionId}" replaced by the session's own."""
    if isinstance(value, str):
        for name in _PLACES:
            value = value.replace("{" + name + "}", str(session[name]))
        return value
    if isinstance(value, list):
        return [_placed(item, session) for item in value]
    if isinstance(value, dict):
        return {key: _placed(item, session) for key, item in value.items()}
    return value


def _only(data, allowed, where):
    unknown = sorted(set(data) - allowed)
    if unknown:
        raise ScenarioError(f"{where} has unknown keys: {', '.join(unknown)}")


def _object(value, where):
    if not isinstance(value, dict):
        raise ScenarioError(f"{where} must be an object")
    return value


def _milliseconds(value, where, positive=False):
    if isinstance(value, bool) or not isinstance(value, int) or value < (1 if positive else 0):
        raise ScenarioError(f"{where} must be a whole number of milliseconds" + (" above 0" if positive else ""))


def _error(value, where):
    _only(_object(value, where), pk.ERROR_KEYS, where)
    if not isinstance(value.get("code"), str) or not value["code"]:
        raise ScenarioError(f"{where} needs a code")


def _is_request(frame):
    return (isinstance(frame, dict) and frame.get("type") == "req" and isinstance(frame.get("id"), str)
            and isinstance(frame.get("method"), str))


def _method(frame):
    method = frame.get("method") if isinstance(frame, dict) else None
    return method if isinstance(method, str) else None


def _loopback(host):
    if host == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


async def _serve(gateway, name):
    await gateway.start()
    print(f"stand-in gateway on {gateway.url} (scenario: {name or 'plain'}); Ctrl-C stops it", flush=True)
    try:
        await asyncio.Event().wait()
    finally:
        await gateway.stop()


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="standin_gateway.py",
        description="A stand-in OpenClaw gateway for the bridge's tests and desk rehearsals. Dev only: never on the "
                    "VM's gateway port.")
    parser.add_argument("--token", required=True, help="the gateway token the bridge must send (a test value)")
    parser.add_argument("--scenario", help=f"one of: {', '.join(scenario_names())} (default: a plain gateway)")
    parser.add_argument("--host", default="127.0.0.1", help="a loopback address (default 127.0.0.1)")
    parser.add_argument("--port", type=int, default=REAL_GATEWAY_PORT, help=f"default {REAL_GATEWAY_PORT}")
    parser.add_argument("--time-scale", type=float, default=1.0, help="multiply every scenario time by this")
    args = parser.parse_args(argv)
    reason = refusal(args.host, args.port)
    if reason:
        parser.error(reason)
    if not (math.isfinite(args.time_scale) and args.time_scale > 0):
        parser.error("--time-scale must be a positive number")
    try:
        gateway = StandinGateway(args.token, args.scenario, host=args.host, port=args.port,
                                 time_scale=args.time_scale)
    except ValueError as exc:
        parser.error(str(exc))
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
    logging.getLogger("websockets").setLevel(logging.WARNING)  # its own open/close lines, not the stand-in's
    try:
        asyncio.run(_serve(gateway, args.scenario))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
