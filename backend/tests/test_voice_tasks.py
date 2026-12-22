"""Build B `tasks:"on"` on POST /api/device/voice/call (docs/BUILD_B_PLAN.md B-D4, section 3.3.3). No network."""
import json
import unittest

import ai_backend
from ai_backend import (CANCEL_TASK_TOOL, RESEARCH_TOOL, TASK_RESULT_TOOL, VOICE_TASKS, build_voice_session,
                        instructions_sha, voice_instructions)
from test_voice_session import VoiceCallHTTPTests, multipart_fields

# Patch M4 review fix: visuals "on" (the M4 app); visuals "off" is the M3 session byte for byte (test_visuals_m4).
VARIANTS = [dict(addressing=a, memory=m, camera=c, memo=o, visuals="on")
            for a in ("default", "strict") for m in ("on", "off", "v2", "v2-nooffer")
            for c in ("off", "on") for o in ("off", "on")]


class TasksSessionTests(unittest.TestCase):
    def test_without_the_key_every_session_is_byte_identical(self):
        # The Build A app (installed) never sends `tasks`: its session must not move by one byte.
        for variant in VARIANTS:
            plain = build_voice_session("mini", "server300", charts=False, tool_first=False, **variant)
            off = build_voice_session("mini", "server300", charts=False, tool_first=False, tasks="off", **variant)
            self.assertEqual(json.dumps(plain, sort_keys=True), json.dumps(off, sort_keys=True))
            self.assertNotIn("# Tasks", plain["instructions"])
            self.assertNotIn("cancel_task", [tool["name"] for tool in plain["tools"]])
            research = next(tool for tool in plain["tools"] if tool["name"] == "research")
            self.assertEqual(research, RESEARCH_TOOL)

    def test_tasks_on_changes_exactly_three_things(self):
        for variant in VARIANTS:
            off = build_voice_session("mini", "server300", charts=False, tool_first=False, **variant)
            on = build_voice_session("mini", "server300", charts=False, tool_first=False, tasks="on", **variant)
            # 1. research description; 2. cancel_task + task_result right after research.
            names_off = [tool["name"] for tool in off["tools"]]
            names_on = [tool["name"] for tool in on["tools"]]
            at = names_off.index("research")
            self.assertEqual(names_on, names_off[:at + 1] + ["cancel_task", "task_result"] + names_off[at + 1:])
            research = on["tools"][at]
            self.assertEqual({k: v for k, v in research.items() if k != "description"},
                             {k: v for k, v in RESEARCH_TOOL.items() if k != "description"})
            self.assertTrue(research["description"].startswith("A longer look on the web (about 10 to 20 seconds, "
                                                               "up to three searches)"))
            self.assertIn("Say at most five words first.", research["description"])
            self.assertEqual(on["tools"][at + 1], CANCEL_TASK_TOOL)
            self.assertEqual(on["tools"][at + 2], TASK_RESULT_TOOL)
            # 3. the # Tasks block, between # Current facts and # Tools; nothing else in the text moves.
            text = on["instructions"]
            self.assertEqual(text.replace("\n\n" + VOICE_TASKS, "", 1), off["instructions"])
            self.assertLess(text.index("# Current facts"), text.index("# Tasks"))
            self.assertLess(text.index("# Tasks"), text.index("\n# Tools\n"))
            self.assertNotEqual(instructions_sha(text), instructions_sha(off["instructions"]))
            # Everything else in the session is unchanged.
            self.assertEqual({k: v for k, v in on.items() if k not in {"tools", "instructions"}},
                             {k: v for k, v in off.items() if k not in {"tools", "instructions"}})

    def test_tasks_block_text(self):
        self.assertTrue(VOICE_TASKS.startswith("# Tasks\n- Quick checks, longer looks, looks and voice memos run in "
                                               "the background as numbered tasks."))
        self.assertIn('say only "I\'m on three things already. Cancel one?" and start nothing.', VOICE_TASKS)
        self.assertIn("call cancel_task with its number", VOICE_TASKS)
        self.assertIn("call task_result", VOICE_TASKS)
        self.assertEqual(len(VOICE_TASKS.splitlines()), 8)

    def test_task_tool_schemas(self):
        for tool, name in ((CANCEL_TASK_TOOL, "cancel_task"), (TASK_RESULT_TOOL, "task_result")):
            self.assertEqual(tool["name"], name)
            self.assertEqual(tool["parameters"], {"type": "object", "additionalProperties": False, "required": ["task"],
                                                  "properties": {"task": {"type": "integer", "minimum": 1, "maximum": 99}}})
        self.assertNotIn("meeting", CANCEL_TASK_TOOL["description"])

    def test_bad_tasks_values_are_refused(self):
        for value in ("ON", "yes", "", None, True):
            with self.assertRaises(ai_backend.BackendError):
                build_voice_session("mini", "server300", tasks=value)
            with self.assertRaises(ai_backend.BackendError):
                voice_instructions(tasks=value)


class TasksRouteTests(unittest.TestCase):
    PATH = VoiceCallHTTPTests.PATH
    setUp = VoiceCallHTTPTests.setUp
    tearDown = VoiceCallHTTPTests.tearDown
    pair = VoiceCallHTTPTests.pair
    request = VoiceCallHTTPTests.request
    error_code = VoiceCallHTTPTests.error_code
    assert_refused = VoiceCallHTTPTests.assert_refused

    def test_tasks_on_pins_the_tasks_session_and_returns_its_instructions(self):
        status, _, raw = self.request({**self.body, "tasks": "on"})
        self.assertEqual(status, 200)
        session = json.loads(multipart_fields(self.opener.calls[0][0])["session"])
        self.assertEqual(session, build_voice_session("mini", "server500", tasks="on"))
        answer = json.loads(raw)
        self.assertEqual(answer["instructions"], session["instructions"])
        self.assertEqual(answer["instructionsSha"], instructions_sha(session["instructions"]))
        self.assertNotIn("handoverOverlapSeconds", answer)

    def test_tasks_off_and_absent_are_todays_session(self):
        self.assertEqual(self.request({**self.body, "tasks": "off"})[0], 200)
        self.assertEqual(json.loads(multipart_fields(self.opener.calls[0][0])["session"]),
                         build_voice_session("mini", "server500"))

    def test_bad_values_are_invalid_requests_before_any_paid_call(self):
        for value in ("ON", "true", "", None, 1, True, ["on"], {"on": 1}):
            self.assert_refused(400, "invalid_request", {**self.body, "tasks": value})


if __name__ == "__main__":
    unittest.main()
