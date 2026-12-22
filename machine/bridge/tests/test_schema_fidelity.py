"""The requests the bridge builds, and what the stand-in and the FakeGateway answer, against a vendored subset of
@openclaw/gateway-protocol 2026.9.34's protocol.schema.json: the extended-stable release the VM's nightly updater
follows (machine-setup.sh sets update.channel extended-stable). The bridge's other two reference versions, 2026.8.1 (the
design's) and 2026.10.7 (latest), differ only in optional fields for these definitions (WIRE.md section 14).

openclaw_protocol_subset.json is a copy, as data, of the definitions the bridge sends or reads, each self-contained
(no $ref). Its sha256 is pinned below, and its own header names the package, the tarball's integrity and sha256 and
the sha256 of the whole protocol.schema.json it came from, so a change to it is deliberate. The stand-in and the fakes
encode the design's reading of OpenClaw: this checks their shapes, never how OpenClaw behaves (design section 15).
"""

from __future__ import annotations

import hashlib
import json
import unittest
from pathlib import Path

import standin_gateway as standin
from aster_bridge import protocol_keys as pk

from . import mini_schema
from .test_openclaw_runtime import (ANY_PRESENTATION, EXEC, GRANT, PAY, PLUGIN, POST, SEND, SYSTEM, T0, FakeGateway,
                                    agent_event, approval, approval_event, chat, delta, final, question, record,
                                    terminal)
from .test_protocol_keys import CASES

SUBSET = Path(__file__).with_name("openclaw_protocol_subset.json")
SUBSET_SHA256 = "31a140bb5cd5d84fed9b76cd6e9868c513ae612fdb9a673760d32dc94b0e3c9a"
PACKAGE = {"package": "@openclaw/gateway-protocol", "version": "2026.9.34",
           "integrity": ("sha512-L+lfg+420+NwyccCqbiWfFouCt4C4bnM1j/5f4mJoU/qjWGEj6Cdx3Wbs/WTUBKwARxFuj20i/lV9K69G"
                         "JD2kw=="),
           "tarballSha256": "53af6fff100c5eac869ff89846a1e3e8dae5edac6c28149bf9dc2f1d37afc858",
           "schemaSha256": "e724d5ace720d4e28be7bfd186422ba4865931d5f4843fc3b7002df900035349"}
PARAMS = {"connect": "ConnectParams", "sessions.create": "SessionsCreateParams", "sessions.list": "SessionsListParams",
          "sessions.messages.subscribe": "SessionsMessagesSubscribeParams", "sessions.abort": "SessionsAbortParams",
          "chat.send": "ChatSendParams", "chat.history": "ChatHistoryParams", "question.list": "QuestionListParams",
          "question.resolve": "QuestionResolveParams", "question.get": "QuestionGetParams",
          "approval.resolve": "ApprovalResolveParams", "cron.list": "CronListParams", "cron.update": "CronUpdateParams"}
KEY = "agent:main:aster-1"
LABEL = "Aster · Flights WAW · j_3f9a2c7b1d4e5f60"
TOKEN = "synthetic-gateway-token-0004"


def load():
    return json.loads(SUBSET.read_text(encoding="ascii"))


class SchemaFidelityTests(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.definitions = load()["definitions"]

    def valid(self, value, name, what=None):
        """Assert `value` fits the subset's definition `name`."""
        problems = mini_schema.errors(value, self.definitions[name])
        self.assertEqual(problems, [], f"{what or name}: {json.dumps(value, ensure_ascii=False)[:300]}")

    def test_the_subset_is_the_vendored_copy(self):
        self.assertEqual(hashlib.sha256(SUBSET.read_bytes()).hexdigest(), SUBSET_SHA256,
                         "re-vendor it from a verified package (machine/README.md), then pin its new sha256")
        meta = load()["meta"]
        self.assertEqual({name: meta[name] for name in PACKAGE}, PACKAGE)
        self.assertEqual(sorted(PARAMS.values()), sorted(name for name in self.definitions if name in PARAMS.values()))
        self.assertEqual(set(PARAMS) | pk.UNTYPED_METHODS, set(pk.PARAM_KEYS), "every typed method is checked here")
        # the validator itself: it does refuse what the schema refuses
        self.assertTrue(mini_schema.errors({"key": KEY, "includeApprovals": False},
                                           self.definitions["SessionsMessagesSubscribeParams"]))
        self.assertTrue(mini_schema.errors({"key": KEY, "bogus": 1}, self.definitions["SessionsAbortParams"]))
        self.assertTrue(mini_schema.errors({"ok": True}, self.definitions["QuestionResolveResult"]))

    def test_every_request_the_bridge_builds_fits_the_schema(self):
        for number, (method, builder, args, kwargs) in enumerate(CASES, start=1):
            with self.subTest(method=method, builder=builder.__name__, kwargs=sorted(kwargs)):
                params = builder(*args, **kwargs)
                if method in PARAMS:
                    self.valid(params, PARAMS[method])
                self.valid(pk.request_frame(number, method, params), "RequestFrame")

    def test_the_fake_gateway_answers_as_the_schema_says(self):
        gateway = FakeGateway()
        self.valid(gateway._sessions_create({"label": LABEL}), "SessionsCreateResult")
        for row in gateway.sessions.values():
            self.valid(row, "SessionRow")
        for item in (question("airports", "Airports", "Which London airports are OK?", ["Any", "Heathrow only"]),
                     question("time", "Time", "What time?", [], isOther=True),
                     question("token", "Token", "Paste your GitHub token here", [], isSecret=True,
                              secretStore={"name": "GITHUB_TOKEN", "kind": "env"})):
            gateway.records.append(record(f"rec-{item['questionId']}", KEY, [item], T0 + 900))
        self.valid(gateway._question_list({}), "QuestionListResult")
        answered = gateway._question_resolve({"id": "rec-airports", "answers": {"answers": {"airports": ["Any"]}},
                                              "resolvedBy": "aster"})
        self.valid(answered, "QuestionResolveResult")
        self.valid(gateway._question_resolve({"id": "rec-time", "cancel": True, "resolvedBy": "aster"}),
                   "QuestionResolveResult")
        self.valid(gateway._question_get({"id": "rec-airports"}), "QuestionGetResult")
        presentations = {"EXEC": EXEC, "SEND": SEND, "POST": POST, "PAY": PAY, "GRANT": GRANT, "PLUGIN": PLUGIN,
                         "SYSTEM": SYSTEM, "ANY_PRESENTATION": ANY_PRESENTATION}
        for name, presentation in presentations.items():
            with self.subTest(presentation=name):
                self.valid(presentation, "ApprovalPresentation", name)
                self.valid(approval(f"ap-{name}", presentation, T0 + 900), "PendingApprovalSnapshot", name)
                self.valid(dict(approval(f"ap-{name}", presentation, T0 + 900), sourceSessionKey=KEY),
                           "PendingApprovalSnapshot", name)
                self.valid(approval_event(KEY, f"ap-{name}", presentation, T0 + 900), "SessionApprovalEvent", name)
        gateway.approvals["exec"].append(approval("ap-1", EXEC, T0 + 900))
        self.valid(gateway._approval_resolve({"id": "ap-1", "kind": "exec", "decision": "allow-once"}),
                   "ApprovalResolveResult", "the first answer")
        self.valid(gateway._approval_resolve({"id": "ap-1", "kind": "exec", "decision": "deny"}),
                   "ApprovalResolveResult", "a later contender (applied false)")
        for recorded in ("allow-once", "allow-always", "deny", "expired", "cancelled"):
            with self.subTest(recorded=recorded):
                self.valid(terminal("ap-2", recorded), "TerminalApprovalSnapshot", recorded)
        gateway.replay[KEY] = [approval("ap-3", SEND, T0 + 900), dict(approval("ap-4", EXEC, T0 + 900),
                                                                      sourceSessionKey="agent:main:sub-1")]
        self.valid(gateway._sessions_messages_subscribe({"key": KEY, "includeApprovals": True}),
                   "SessionApprovalReplay")
        for payload in (delta(KEY, "run-1", "STEP: x\n"), final(KEY, "run-1", "done"),
                        final(KEY, "run-1", "waiting", yielded=True), chat(KEY, "run-1", "aborted"),
                        chat(KEY, "run-1", "error", errorKind="rate_limit")):
            with self.subTest(state=payload["state"]):
                self.valid(payload, "ChatEvent")
        self.valid(agent_event("run-1", "browser"), "AgentEvent")
        self.valid({"sessionKey": KEY, "runId": "run-1", "text": "STEP: Google Flights · reading fares\n"},
                   "SessionNarrationEvent")
        self.valid({"code": "INVALID_REQUEST", "message": "question is not pending"}, "ErrorShape")

    def test_the_standin_answers_as_the_schema_says(self):
        gateway = standin.StandinGateway(TOKEN, {"on_create": [], "cron": [{"id": "cron-1", "enabled": True}]})
        self.valid(gateway.hello_payload(list(pk.CONNECT_SCOPES)), "HelloOk")
        self.valid(gateway.hello_payload(["operator.read"]), "HelloOk", "a narrower grant")
        created = gateway.default_answer("sessions.create", {"label": LABEL, "message": "m", "idempotencyKey": "k"})
        self.valid(created, "SessionsCreateResult")
        for row in gateway.default_answer("sessions.list", {})["sessions"]:
            self.valid(row, "SessionRow")
        session = {"key": created["key"], "runId": created["runId"], "sessionId": created["sessionId"], "number": 1}
        gateway.raise_question({"id": "airports", "questions": [question("airports", "Airports", "Which?",
                                                                         ["Any", "Heathrow only"])]}, session)
        self.valid(gateway.default_answer("question.list", {}), "QuestionListResult")
        answer = {"id": "airports-1", "answers": {"answers": {"airports": ["Any"]}}, "resolvedBy": "aster"}
        self.valid(gateway.default_answer("question.resolve", answer), "QuestionResolveResult")
        self.valid(gateway.default_answer("question.get", {"id": "airports-1"}), "QuestionGetResult")
        refused = gateway.answers("question.resolve", answer)[0]["error"]
        self.valid(refused, "ErrorShape", "a resolve of a record no longer pending")
        self.valid(gateway.default_answer("approval.resolve", {"id": "ap-1", "kind": "exec", "decision": "deny"}),
                   "ApprovalResolveResult")
        self.valid(gateway.default_answer("sessions.messages.subscribe", {"key": created["key"],
                                                                         "includeApprovals": True}),
                   "SessionApprovalReplay")
        self.valid(gateway.answers("cron.update", {"id": "nope", "patch": {"enabled": True}})[0]["error"], "ErrorShape")
        tick = {"type": "event", "event": "tick", "payload": {"ts": 1}, "seq": 1}
        self.valid(tick, "EventFrame")
        self.valid(tick["payload"], "TickEvent")
        # every scenario file's frames and records, as the stand-in plays them
        for name in standin.scenario_names():
            scenario = standin.load_scenario(name)
            steps = list(scenario.get("on_create", [])) + [step for branch in scenario.get("on_answer", {}).values()
                                                            for step in branch]
            steps += [step for connection in scenario.get("connections", []) for step in connection.get("timeline", [])]
            for number, step in enumerate(steps, start=1):
                with self.subTest(scenario=name, step=number):
                    frame = step.get("send")
                    if isinstance(frame, dict) and frame.get("event") == "chat":
                        self.valid(standin._placed(frame["payload"], session), "ChatEvent", f"{name} step {number}")
                    if "question" in step:
                        played = standin.StandinGateway(TOKEN, scenario)
                        played.raise_question(step["question"], session)
                        self.valid(played.question_record(played.records[0]), "QuestionRecord", name)
            for connection in scenario.get("connections", []):
                if "connect_error" in connection:
                    self.valid(connection["connect_error"], "ErrorShape", f"{name} connect_error")


if __name__ == "__main__":
    unittest.main()
