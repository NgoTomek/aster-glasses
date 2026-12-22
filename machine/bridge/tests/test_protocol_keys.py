"""Tests for aster_bridge.protocol_keys: every frame the bridge builds uses only schema keys (cloud-bridge P15)."""

from __future__ import annotations

import json
import unittest

from aster_bridge import protocol_keys as pk

from . import ASTER_IOS, WIRE_DOC

KEY = "agent:main:aster-j_3f9a2c7b1d4e5f60"
LABEL = "Aster · Flights WAW · j_3f9a2c7b1d4e5f60"
TOKEN = "synthetic-gateway-token"

# (method, builder, args, kwargs): every builder, with each optional key it can add
CASES = [
    ("connect", pk.connect_params, (TOKEN,), {}),
    ("sessions.create", pk.sessions_create_params, (LABEL, "the job message", "j_3f9a2c7b1d4e5f60"), {}),
    ("sessions.create", pk.sessions_create_params, (LABEL, "the job message", "j_3f9a2c7b1d4e5f60"),
     {"incognito": True, "permission_mode": "guarded"}),
    ("sessions.list", pk.sessions_list_params, (), {"label": LABEL}),
    ("sessions.list", pk.sessions_list_params, (), {"active_minutes": 120, "limit": 200}),
    ("sessions.messages.subscribe", pk.sessions_subscribe_params, (KEY,), {}),
    ("sessions.abort", pk.sessions_abort_params, (KEY,), {}),
    ("chat.send", pk.chat_send_params, (KEY, "[From Casey via Aster] also check Luton", "steer-1"),
     {"queue_mode": "steer"}),
    ("chat.send", pk.chat_send_params, (KEY, "Reply with only one line: ASTER_RESULT", "repair-1"), {}),
    ("chat.history", pk.chat_history_params, (KEY,), {}),
    ("question.list", pk.question_list_params, (), {}),
    ("question.resolve", pk.question_answer_params, ("record-1", {"airports": ["Any"]}), {}),
    ("question.resolve", pk.question_cancel_params, ("record-2",), {}),
    ("question.get", pk.question_get_params, ("record-3",), {}),
    ("approval.resolve", pk.approval_resolve_params, ("approval-1", "exec", "allow-once"), {}),
    ("approval.resolve", pk.approval_resolve_params, ("approval-2", "plugin", "deny"), {}),
    ("approval.resolve", pk.approval_resolve_params, ("approval-3", "system-agent", "deny"), {}),
    ("exec.approval.list", pk.exec_approval_list_params, (), {}),
    ("plugin.approval.list", pk.plugin_approval_list_params, (), {}),
    ("cron.list", pk.cron_list_params, (), {}),
    ("cron.list", pk.cron_list_params, (), {"offset": 400}),
    ("cron.update", pk.cron_update_params, ("cron-1",), {"enabled": False}),
    ("cron.update", pk.cron_update_params, ("cron-1",), {"enabled": True}),
]


class ProtocolKeysTests(unittest.TestCase):
    maxDiff = None

    def test_every_request_uses_schema_keys(self):
        self.assertEqual({case[0] for case in CASES}, set(pk.PARAM_KEYS), "a case for every method")
        self.assertEqual(set(pk.BUILDERS), set(pk.PARAM_KEYS), "a builder for every method, and no other")
        every_builder = {builder for builders in pk.BUILDERS.values() for builder in builders}
        self.assertEqual({case[1] for case in CASES}, every_builder, "every builder is exercised")
        self.assertEqual(set(pk.REQUIRED_KEYS), set(pk.PARAM_KEYS))
        self.assertTrue({owner for owner, _ in pk.NESTED_KEYS} <= set(pk.PARAM_KEYS))
        self.assertTrue(pk.STRICT_METHODS <= set(pk.PARAM_KEYS))
        self.assertEqual(set(pk.PARAM_KEYS) - pk.STRICT_METHODS, {"exec.approval.list", "plugin.approval.list"},
                         "every typed params schema the bridge uses is closed; only the two list methods are untyped")

        for number, (method, builder, args, kwargs) in enumerate(CASES, start=1):
            with self.subTest(method=method, builder=builder.__name__, kwargs=sorted(kwargs)):
                self.assertIn(builder, pk.BUILDERS[method])
                params = builder(*args, **kwargs)
                self.assertTrue(set(params) <= pk.PARAM_KEYS[method], sorted(set(params) - pk.PARAM_KEYS[method]))
                self.assertTrue(pk.REQUIRED_KEYS[method] <= set(params))
                for (owner, key), allowed in pk.NESTED_KEYS.items():
                    if owner == method and key in params:
                        self.assertTrue(set(params[key]) <= allowed, f"{key} keys")
                self.assertEqual(pk.check_params(method, params), [])
                self.assertEqual(pk.policy_problems(method, params), [])
                frame = pk.request_frame(number, method, params)
                self.assertEqual(set(frame), pk.FRAME_KEYS["req"])
                self.assertEqual((frame["type"], frame["method"], frame["params"]), ("req", method, params))
                self.assertRegex(frame["id"], r"^%d:[0-9a-f]{8}$" % number)
                json.dumps(frame)

    def test_connect_params_backend_mode(self):
        self.assertEqual(pk.connect_params(TOKEN), {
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
        self.assertEqual(pk.PROTOCOL_VERSION, 4)
        with self.assertRaises(ValueError):
            pk.connect_params("")

    def test_check_params_finds_keys_outside_what_aster_sends(self):
        # PARAM_KEYS are the keys Aster sends, a subset of the schema's (every typed params schema the bridge uses is
        # closed in 2026.8.1, 2026.9.34 and 2026.10.7). These keys exist in none of them, so a strict gateway refuses
        # them too; keys the schema has but Aster never sends (sessions.create model, client.deviceFamily) are left out
        # of these sets on purpose, not because the gateway would refuse them.
        create = pk.sessions_create_params(LABEL, "m", "k")
        self.assertEqual(pk.check_params("sessions.create", dict(create, bogus="x")), ["unknown key: bogus"])
        self.assertEqual(pk.check_params("sessions.abort", {"clearQueued": True}), ["missing key: key"])
        connect = pk.connect_params(TOKEN)
        connect["client"]["foo"] = "server"
        self.assertEqual(pk.check_params("connect", connect), ["unknown key: client.foo"])
        self.assertEqual(pk.check_params("cron.update", {"id": "cron-1", "patch": True}), ["patch is not an object"])
        self.assertEqual(pk.check_params("question.resolve", {"id": "record-1", "resolvedBy": "aster"}),
                         ["needs exactly one of answers or cancel"])
        self.assertEqual(pk.check_params("question.resolve", {"id": "record-1", "resolvedBy": "aster", "cancel": True,
                                                              "answers": {"answers": {"q": ["Any"]}}}),
                         ["needs exactly one of answers or cancel"])
        self.assertEqual(pk.check_params("question.resolve", {"id": "record-1", "resolvedBy": "aster",
                                                              "answers": {"answers": {"q": "Any"}}}),
                         ["answers.answers must map question ids to lists of strings"])
        self.assertEqual(pk.check_params("question.list", {"sessionKey": KEY}), ["unknown key: sessionKey"])
        self.assertEqual(pk.check_params("sessions.spawn", {}), ["unknown method: sessions.spawn"])
        self.assertEqual(pk.check_params("question.list", []), ["params is not an object"])

    def test_builders_refuse_what_aster_never_sends(self):
        with self.assertRaises(ValueError):
            pk.approval_resolve_params("approval-1", "exec", "allow-always")
        with self.assertRaises(ValueError):
            pk.approval_resolve_params("approval-1", "payment", "deny")
        with self.assertRaises(ValueError):
            pk.chat_send_params(KEY, "m", "k", queue_mode="followup")
        with self.assertRaises(ValueError):
            pk.sessions_create_params(LABEL, "m", "k", permission_mode="root")
        with self.assertRaises(ValueError):
            pk.question_answer_params("record-1", {})
        with self.assertRaises(ValueError):
            pk.question_answer_params("record-1", {"q": "Any"})
        always = {"id": "approval-1", "kind": "exec", "decision": "allow-always"}
        self.assertEqual(pk.check_params("approval.resolve", always), [], "the schema allows it")
        self.assertEqual(pk.policy_problems("approval.resolve", always), ["decision must be allow-once or deny"])
        for method, params in (("approval.resolve", always), ("sessions.abort", {"key": KEY, "force": True}),
                               ("agent.run", {}), ("question.resolve", {"id": "r", "cancel": True, "resolvedBy": "x"})):
            with self.subTest(method=method), self.assertRaises(ValueError):
                pk.request_frame(1, method, params)
        bad = pk.connect_params(TOKEN)
        bad["extra"] = 1
        with self.assertRaises(ValueError) as raised:
            pk.request_frame(1, "connect", bad)
        self.assertNotIn(TOKEN, str(raised.exception), "an error never carries the token")
        self.assertIn("unknown key: extra", str(raised.exception))

    def test_cron_list_pages_through_enabled_jobs(self):
        # CronListParams (2026.8.1 to 2026.10.7): limit at most 200, offset, enabled "all" | "enabled" | "disabled"
        self.assertEqual(pk.cron_list_params(), {"enabled": "enabled", "limit": 200, "offset": 0})
        self.assertEqual(pk.cron_list_params(offset=200), {"enabled": "enabled", "limit": 200, "offset": 200})
        self.assertEqual(pk.CRON_PAGE, 200)
        for params in ({}, {"enabled": "all", "limit": 200, "offset": 0}, {"enabled": "enabled", "limit": 201,
                                                                           "offset": 0},
                       {"enabled": "enabled", "limit": 200, "offset": -1}):
            with self.subTest(params=params), self.assertRaises(ValueError):
                pk.request_frame(1, "cron.list", params)

    def test_builders_pin_the_values_aster_sends(self):
        # clearQueued false would leave queued turns that resume after stop everything; includeApprovals false (which
        # the schema refuses: it is const true) would hide a job's approvals from its subscription
        self.assertEqual(pk.sessions_abort_params(KEY), {"key": KEY, "clearQueued": True})
        self.assertEqual(pk.sessions_subscribe_params(KEY), {"key": KEY, "includeApprovals": True})
        with self.assertRaises(TypeError):
            pk.sessions_abort_params(KEY, clear_queued=False)
        with self.assertRaises(TypeError):
            pk.sessions_subscribe_params(KEY, include_approvals=False)
        refused = [("sessions.abort", {"key": KEY, "clearQueued": False}, "clearQueued must be true"),
                   ("sessions.abort", {"key": KEY}, "missing key: clearQueued"),
                   ("sessions.messages.subscribe", {"key": KEY}, "missing key: includeApprovals"),
                   ("sessions.messages.subscribe", {"key": KEY, "includeApprovals": False},
                    "includeApprovals must be true"),
                   ("sessions.create", dict(pk.sessions_create_params(LABEL, "m", "k"), incognito=False),
                    "incognito only as true"),
                   ("cron.update", {"id": "cron-1", "patch": {"enabled": "no"}}, "patch.enabled must be true or false")]
        for method, params, problem in refused:
            with self.subTest(method=method, params=params):
                self.assertIn(problem, pk.check_params(method, params) + pk.policy_problems(method, params))
                with self.assertRaises(ValueError):
                    pk.request_frame(1, method, params)

    def test_compatibility_lists_and_the_checked_releases(self):
        self.assertEqual(pk.REQUIRED_METHODS, ("sessions.create", "sessions.messages.subscribe", "sessions.list",
                                               "chat.send", "sessions.abort", "question.list", "question.resolve",
                                               "approval.resolve"))
        self.assertTrue(set(pk.REQUIRED_METHODS) <= set(pk.PARAM_KEYS))
        # operator.read: sessions.list, sessions.messages.subscribe, chat.history and cron.list need it (the schema's
        # methods table, 2026.8.1 to 2026.10.7); REQUIRED_METHODS is what the self-test reports, never a gate
        self.assertEqual(pk.REQUIRED_SCOPES, ("operator.read", "operator.write", "operator.questions",
                                              "operator.approvals"))
        self.assertTrue(set(pk.REQUIRED_SCOPES) <= set(pk.CONNECT_SCOPES))
        self.assertEqual(pk.FRAME_KEYS, {"req": {"type", "id", "method", "params"},
                                         "res": {"type", "id", "ok", "payload", "error"},
                                         "event": {"type", "event", "payload", "seq", "stateVersion"}})
        self.assertEqual(pk.ERROR_KEYS, {"code", "message", "details", "retryable", "retryAfterMs"})
        doc = " ".join(pk.__doc__.split()).lower()
        self.assertIn("checked against the published schema of 2026.8.1, 2026.9.34 and 2026.10.7", doc)
        self.assertIn("checked by the vm self-test against hello-ok", doc)
        # the releases checked (npm tarball sha256s, integrity verified) are written down where people look, and the
        # vendored schema subset the fidelity test reads comes from the extended-stable one
        self.assertEqual(sorted(pk.CHECKED_RELEASES), ["2026.10.7", "2026.8.1", "2026.9.34"])
        wire = WIRE_DOC.read_text(encoding="utf-8")
        readme = (ASTER_IOS / "machine" / "README.md").read_text(encoding="utf-8")
        for version, sha256 in pk.CHECKED_RELEASES.items():
            with self.subTest(version=version):
                self.assertRegex(sha256, r"^[0-9a-f]{64}$")
                for name, text in (("WIRE.md", wire), ("machine/README.md", readme)):
                    self.assertIn(f"| {version} |", text, f"{name} names {version}")
                    self.assertIn(sha256, text, f"{name} has {version}'s sha256")
        subset = json.loads((ASTER_IOS / "machine" / "bridge" / "tests" / "openclaw_protocol_subset.json")
                            .read_text(encoding="ascii"))["meta"]
        self.assertEqual((subset["version"], subset["tarballSha256"]),
                         ("2026.9.34", pk.CHECKED_RELEASES["2026.9.34"]))


if __name__ == "__main__":
    unittest.main()
