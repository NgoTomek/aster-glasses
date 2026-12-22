"""Track cal (s1023 C2; docs/s1023/cal-design.md section 2.5 with its Critique M13): with import "on" the session says the
calendar goes on the lens (never "I can't pull up your calendar"), the phone-control line no longer covers showing
things on the lens, "what can you do" has a one-line answer, and the schedule tool covers "pull up my calendar".
Every session without import "on" is unchanged (the M4 digest test in test_m5_import.py). No provider is called."""
import unittest

import ai_backend
from ai_backend import build_voice_session


def instructions(**modes):
    return build_voice_session("mini", "server300", **modes)["instructions"]


class CalendarCapabilityTests(unittest.TestCase):
    def test_import_on_names_the_calendar_on_the_lens(self):
        text = instructions(memory="auto", memory_import="on", visuals="on")
        self.assertEqual(text.count(ai_backend.VOICE_IMPORT_CAPABILITY), 1)
        self.assertIn("you can put any day, week or free/busy answer on the lens (schedule)", text)
        self.assertIn("Never say you can't show their calendar on the lens", text)
        # The no-access answer stays possible (Critique M13): the tool's own line is said.
        self.assertIn("if schedule returns calendar_access not_allowed, say its access_line", text)
        self.assertEqual(text.count(ai_backend.VOICE_IMPORT_ABILITIES_LINE), 1)

    def test_phone_control_line_is_narrowed_only_with_import(self):
        on = instructions(memory="auto", memory_import="on")
        self.assertNotIn(ai_backend.VOICE_PHONE_CONTROL_LINE, on)
        self.assertNotIn("control the phone or change settings", on)
        self.assertEqual(on.count(ai_backend.VOICE_IMPORT_PHONE_LINE), 1)
        for modes in ({}, {"memory": "auto"}, {"memory": "auto", "memory_import": "off"},
                      {"memory": "on", "memory_import": "on"}):
            off = instructions(**modes)
            self.assertIn(ai_backend.VOICE_PHONE_CONTROL_LINE, off, modes)
            self.assertNotIn(ai_backend.VOICE_IMPORT_CAPABILITY, off, modes)
            self.assertNotIn("Asked what you can do", off, modes)

    def test_pictures_are_named_only_when_show_image_is_pinned(self):
        """Critique M13: the phone line never names pictures in a session without show_image."""
        no_images = instructions(memory="auto", memory_import="on", images="off")
        self.assertNotIn("pictures", no_images[no_images.index("# What you can do"):no_images.index("# Tools")])
        with_images = instructions(memory="auto", memory_import="on", images="on")
        self.assertIn(ai_backend.VOICE_IMPORT_PHONE_LINE_IMAGES, with_images)

    def test_what_can_you_do_uses_a_card_kind_the_session_has(self):
        self.assertIn(ai_backend.VOICE_IMPORT_ABILITIES_LINE, instructions(memory="auto", memory_import="on", visuals="on"))
        plain = instructions(memory="auto", memory_import="on", visuals="off")
        self.assertIn(ai_backend.VOICE_IMPORT_ABILITIES_LINE_ANSWER, plain)
        self.assertNotIn("show_card points", plain)

    def test_schedule_tool_covers_pull_up_my_calendar_with_the_same_schema(self):
        tool = ai_backend.SCHEDULE_TOOL
        self.assertIn("pull up / show my calendar", tool["description"])
        self.assertIn("The phone puts the agenda on the lens", tool["description"])
        self.assertIn("Do not call show_card after it.", tool["description"])
        params = tool["parameters"]
        self.assertEqual(params["required"], ["ask"])
        self.assertEqual(params["properties"]["ask"]["enum"], ["next", "now", "day", "free", "week", "find"])
        self.assertEqual(sorted(params["properties"]), ["ask", "day", "minutes", "query", "time"])
        self.assertFalse(params["additionalProperties"])
        session = build_voice_session("mini", "server300", memory="auto", memory_import="on")
        self.assertIn(tool, session["tools"])

    def test_import_capabilities_inserts_even_when_the_memory_line_changes(self):
        """Critique / design item 5: another track may rewrite the memory "auto" line; the schedule line still goes in."""
        rewritten = "# What you can do\n- You remember everything the user says.\n" + ai_backend.VOICE_PHONE_CONTROL_LINE
        out = ai_backend.import_capabilities(rewritten)
        lines = out.split("\n")
        self.assertEqual(lines[1], ai_backend.VOICE_IMPORT_CAPABILITY)
        self.assertIn(ai_backend.VOICE_IMPORT_PHONE_LINE, lines)
        self.assertEqual(lines[-1], ai_backend.VOICE_IMPORT_ABILITIES_LINE_ANSWER)


if __name__ == "__main__":
    unittest.main()
