"""Cloud bridge: the voice session's `hands:"on"` (plan step P13; design section 3.11 with critique B10 folded in;
docs/cloud-bridge/WIRE.md section 1). No network: sessions are built in-process, and the route tests use
test_voice_session's fake OpenAI opener on 127.0.0.1. The lane is switched per server through ASTER_HANDS_LANE, exactly
as Cloud Run would set it.

The installed app never sends `hands`, and a server whose lane is off accepts the key and ignores it, so every session
without hands "on" (and every session while the lane is off) must stay byte-identical to today's. Like
test_voice_tasks, this compares sessions built in the same tree (no stored digests of its own), so another feature's
prompt edit never breaks it for the wrong reason. The one stored digest it checks is main's own pin (test_m5_import's
Patch M4 digest, under tests/session_deltas.py's merge rule), which a prompt edit that follows that rule keeps green.
The anchor canary fails first instead, when a sibling edits one of the four lines that hands "on" rewrites.
"""
import itertools
import json
import unittest
from unittest import mock

import ai_backend
import session_deltas
import test_voice_session
from ai_backend import (CANCEL_TASK_TOOL, TASK_RESULT_TOOL, VOICE_TASKS, BackendError, build_voice_session,
                        instructions_sha, voice_instructions)
from pairing import HandsLimits
from test_hands_routes import lane_env
from test_m5_import import M4_SESSIONS_DIGEST, sessions_digest
from test_voice_session import multipart_fields

# Every phone-selectable option, plus the server's transcription model: 1,280 sessions.
GRID = [dict(addressing=a, memory=m, camera=c, memo=o, images=i, visuals=v, tasks=t, memory_import=p, transcription=x)
        for a, m, c, o, i, v, t, p, x in itertools.product(
            ai_backend.VOICE_ADDRESSING_MODES, ai_backend.VOICE_MEMORY_MODES, ai_backend.VOICE_CAMERA_MODES,
            ai_backend.VOICE_MEMO_MODES, ai_backend.VOICE_IMAGES_MODES, ai_backend.VOICE_VISUALS_MODES,
            ai_backend.VOICE_TASKS_MODES, ai_backend.VOICE_IMPORT_MODES, ai_backend.REALTIME_TRANSCRIPTION_MODELS)]
TASKS_ON = [variant for variant in GRID if variant["tasks"] == "on"]
TASKS_OFF = [variant for variant in GRID if variant["tasks"] == "off"]
JOB_TOOLS = ["do_task", "task_reply", "stop_everything"]
SUFFIX = " Also works for machine jobs."
# Snapshots taken at import, before any hands session is built: the shared tool constants are never changed in place.
CANCEL_TASK_BEFORE = json.loads(json.dumps(CANCEL_TASK_TOOL))
TASK_RESULT_BEFORE = json.loads(json.dumps(TASK_RESULT_TOOL))

# The four lines of today's prompt that hands "on" rewrites, exactly as they read today (design 3.11 plus B10's
# # Current facts line). They are copied here on purpose: a sibling that edits one of them must come here too.
CAPABILITY_ANCHOR = "- You cannot send, buy, book, call or message anything for the user."
CONFIRMATION_ANCHOR = ("You cannot send, buy, book or delete anything for the user; if asked, say so and suggest the "
                       "closest thing.")
FACTS_ANCHOR = ('- For anything that changes (weather, scores, opening hours, prices, travel, news, today\'s events, '
                '"is it open"), call quick_search. Never answer those from memory.')
UNSURE_ANCHOR = "- If a result is marked unsure or failed, say so in one sentence and offer to research it."
ANCHORS = (CAPABILITY_ANCHOR, CONFIRMATION_ANCHOR, FACTS_ANCHOR, UNSURE_ANCHOR)

# What replaces them. The capability and confirmation lines are the design's exact text; the # Current facts line, the
# unsure line, # Machine's routing line and do_task's description carry B10's single rule: quick_search first for
# everyday prices and opening hours; do_task directly only for site-bound work; an unsure quick result with no figure
# escalates.
CAPABILITY = ("- You can hand bigger jobs to your own cloud machine (do_task). It sends, posts or deletes as the user "
              "only after they approve, and it never buys or pays.")
CONFIRMATION = ("You never send, buy, book or delete anything yourself; your machine may send, post or delete only "
                "after the user approves on the lens or the phone, and it never buys or pays.")
FACTS = ('- For anything that changes (weather, scores, opening hours, prices, travel, news, today\'s events, '
         '"is it open"), call quick_search first. Never answer those from memory. Only fares, tickets, rooms or '
         'availability behind a site\'s search form, a site the user names, comparing several sites, and errands or '
         'forms go straight to do_task.')
UNSURE = ('- If a result is marked unsure or failed, say so in one sentence and offer to research it. But if an unsure '
          'quick_search result about a live price, availability or opening hours has no figure, say only "Checking it '
          'live." and call do_task instead.')
# B10's escalation, word for word in all three places that carry it: only a quick_search result escalates, so an unsure
# machine result never starts another do_task.
ESCALATION = "an unsure quick_search result about a live price, availability or opening hours has no figure"
REPLACEMENTS = (CAPABILITY, CONFIRMATION, FACTS, UNSURE)

MACHINE = """# Machine
- You have your own always-on computer in the cloud ("my machine"): a real browser, terminal and files. Jobs on it run in the background while you keep talking. Machine jobs do not count toward the three tasks.
- quick_search stays first for prices, opening hours and "is it open". Call do_task directly only for fares, tickets, rooms or availability behind a site's search form, for anything on a site the user names ("on Skyscanner", "pull up…"), for comparing several sites, and for errands or forms. If an unsure quick_search result about a live price, availability or opening hours has no figure, say only "Checking it live." and call do_task at once instead of offering research.
- do_task returns at once: say at most "On it." and carry on. Progress and the result go on the lens by themselves; the result arrives later as a quoted message. Never invent, guess or round a result.
- Machine jobs are the "machine job" lines in the Tasks lines. cancel_task and task_result work for them. The user's changes to a job ("also check Luton", "keep looking") and their spoken answer to its question go to task_reply with the task number. If the user corrects what the job is ("no, Bilbao"), cancel_task it and call do_task again with the corrected request.
- When a job needs the user (a question, or an OK before it sends, posts or deletes), the lens or the phone shows it with buttons. Never answer for the user and never approve anything. If they say "yes, send it", tell them to approve it on the lens or the phone.
- "Stop everything" or "stop all jobs": call stop_everything. Plain "stop" only stops your speech.
- The machine never buys or pays. If the Tasks lines say the machine is offline or stopped, say so in a few words."""

# The three job tools, exact (design 3.11; do_task's description with B10; WIRE.md's corrected example date).
DO_TASK = {
    "type": "function", "name": "do_task",
    "description": "Hand a job to your own always-on cloud computer (a real browser, terminal and files). Use it for "
                   "fares, tickets, rooms or availability behind a site's search form, for anything on a site the user "
                   "names, for comparing several sites, for errands or forms, and when an unsure quick_search result "
                   "about a live price, availability or opening hours has no figure. Everyday prices and opening hours "
                   "go to quick_search first. Returns started at once with a task number; progress and the result go "
                   "on the lens by themselves, and the result arrives later as a quoted message (about 20 seconds to a "
                   "minute; errands longer). Say at most two words first (\"On it.\").",
    "parameters": {"type": "object", "additionalProperties": False, "required": ["request", "label", "kind"],
                   "properties": {
                       "request": {"type": "string", "maxLength": 1200,
                                   "description": "The whole job in plain words, self-contained: what to find or do, "
                                                  "where (sites the user named), dates, places, limits, and what to "
                                                  "report back. Include the details from this conversation and from "
                                                  "memory that the job needs (home airport, travellers, bag)."},
                       "label": {"type": "string", "maxLength": 20,
                                 "description": "1-3 words for the lens, 20 characters or fewer ('Flights WAW', 'Gym "
                                                "prices'). Never the whole request."},
                       "understood": {"type": "string", "maxLength": 40,
                                      "description": "Always give it: what you understood, as one short line the user "
                                                     "can check on the lens, 40 characters or fewer ('LON → WAW · "
                                                     "Mon 2 Nov · direct')."},
                       "kind": {"type": "string", "enum": ["prices", "lookup", "errand", "other"],
                                "description": "prices: live prices, fares, tickets or availability; lookup: read, "
                                               "pull up or compare pages; errand: multi-step work in the background "
                                               "(forms, drafts, sign-ups); other."}}},
}
TASK_REPLY = {
    "type": "function", "name": "task_reply",
    "description": "Pass the user's own words to a running machine job by its task number: a change ('also check "
                   "Luton', 'under £100'), 'keep looking', more detail, or their spoken answer to the job's question. "
                   "Never answer a question for the user and never approve anything.",
    "parameters": {"type": "object", "additionalProperties": False, "required": ["task", "text"],
                   "properties": {"task": {"type": "integer", "minimum": 1, "maximum": 99},
                                  "text": {"type": "string", "maxLength": 300,
                                           "description": "The user's words, close to how they said them."}}},
}
STOP_EVERYTHING = {
    "type": "function", "name": "stop_everything",
    "description": "Stop every machine job and running task at once, only when the user says to stop everything or "
                   "all jobs. Plain 'stop' stops your speech, never the jobs. 'Resume the machine' is handled by the "
                   "phone.",
    "parameters": {"type": "object", "additionalProperties": False, "properties": {}},
}


def session(**options):
    return build_voice_session("mini", "server300", charts=False, tool_first=False, **options)


def dumped(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False)


def names(built):
    return [tool["name"] for tool in built["tools"]]


def tool(built, name):
    return next(item for item in built["tools"] if item["name"] == name)


def section(text, heading):
    """The block that starts with heading (a "# ..." line) up to the next top-level heading."""
    start = text.index("\n\n" + heading + "\n") + 2
    end = text.find("\n\n# ", start)
    return text[start:] if end == -1 else text[start:end]


class HandsSessionTests(unittest.TestCase):
    def test_hands_off_session_byte_identical(self):
        # The installed app never sends `hands`: without it, and with "off", no session moves by one byte.
        for variant in GRID:
            plain = session(**variant)
            off = session(hands="off", **variant)
            self.assertEqual(dumped(plain), dumped(off))
            # Nothing of the machine leaks into a session without hands: no job tool, no # Machine, no rewrite.
            self.assertNotIn("machine", dumped(plain).lower())
            self.assertNotIn("do_task", dumped(plain))
            for anchor in ANCHORS:
                self.assertEqual(plain["instructions"].count(anchor), 1)
            if variant["tasks"] == "on":
                self.assertEqual(tool(plain, "cancel_task"), CANCEL_TASK_TOOL)
                self.assertEqual(tool(plain, "task_result"), TASK_RESULT_TOOL)
        self.assertEqual(voice_instructions(hands="off"), voice_instructions())
        self.assertEqual(voice_instructions(tasks="on", hands="off"), voice_instructions(tasks="on"))

    def test_hands_off_sessions_keep_mains_digest_pin(self):
        # Main's own pin holds with hands "off" too: test_m5_import's Patch M4 digest over 2,560 sessions (both models,
        # every memory mode, charts and tool_first on and off), once tests/session_deltas.py's deliberate later text
        # changes are undone, with every delta row used. While ASTER_HANDS_LANE is unset server.py passes hands "off",
        # so the session the installed app gets is main's byte for byte under the same merge rule as main's own digest
        # tests. hands "off" adds no text, so it needs no delta row.
        used = set()
        self.assertEqual(sessions_digest(used=used, hands="off"), M4_SESSIONS_DIGEST)
        self.assertEqual(used, set(range(len(session_deltas.SESSION_TEXT_DELTAS))))

    def test_hands_needs_tasks_on(self):
        # Machine jobs live on the task board, so without tasks "on" the key is ignored (as import is without memory
        # "auto"): the session is today's, byte for byte.
        for variant in TASKS_OFF:
            self.assertEqual(dumped(session(hands="on", **variant)), dumped(session(**variant)))
        self.assertEqual(voice_instructions(hands="on"), voice_instructions())
        self.assertTrue(ai_backend.hands_session_on("on", "on"))
        for hands, tasks in (("on", "off"), ("off", "on"), ("off", "off")):
            self.assertFalse(ai_backend.hands_session_on(hands, tasks))

    def test_bad_hands_values_are_refused(self):
        self.assertEqual(ai_backend.VOICE_HANDS_MODES, ("off", "on"))
        for value in ("ON", "On", "yes", "true", "maybe", "", None, True, 1, ["on"]):
            for tasks in ("on", "off"):
                with self.assertRaises(BackendError):
                    build_voice_session("mini", "server300", tasks=tasks, hands=value)
                with self.assertRaises(BackendError):
                    voice_instructions(tasks=tasks, hands=value)

    def test_anchors_present(self):
        # The canary: hands "on" rewrites exactly these four lines of today's prompt. A sibling that edits one of them
        # fails here first (and every hands session raises) instead of leaving today's rule beside the hands one.
        self.assertEqual((ai_backend._HANDS_CAPABILITY_ANCHOR, ai_backend._HANDS_CONFIRMATION_ANCHOR,
                          ai_backend._HANDS_FACTS_ANCHOR, ai_backend._HANDS_UNSURE_ANCHOR), ANCHORS)
        for variant in GRID:
            text = session(**variant)["instructions"]
            for anchor in ANCHORS:
                self.assertEqual(text.count(anchor), 1, anchor)
                self.assertEqual(text.count(anchor + "\n"), 1, anchor)   # each one ends its line
        text = session(tasks="on", visuals="on")["instructions"]
        self.assertIn("\n" + CAPABILITY_ANCHOR + "\n", section(text, "# What you can do"))
        self.assertTrue(section(text, "# Confirmation").endswith(" " + CONFIRMATION_ANCHOR))
        facts = section(text, "# Current facts")
        self.assertIn("\n" + FACTS_ANCHOR + "\n", facts)
        self.assertTrue(facts.endswith("\n" + UNSURE_ANCHOR))

    def test_hands_on_pins_three_tools_in_order(self):
        self.assertEqual((ai_backend.DO_TASK_TOOL, ai_backend.TASK_REPLY_TOOL, ai_backend.STOP_EVERYTHING_TOOL),
                         (DO_TASK, TASK_REPLY, STOP_EVERYTHING))
        self.assertEqual(ai_backend.HANDS_TOOL_NAMES, tuple(JOB_TOOLS))
        for variant in TASKS_ON:
            on = session(hands="on", **variant)
            listed = names(on)
            at = listed.index("task_result")
            self.assertEqual(listed[at - 2:at + 4], ["research", "cancel_task", "task_result"] + JOB_TOOLS)
            self.assertEqual(on["tools"][at + 1:at + 4], [DO_TASK, TASK_REPLY, STOP_EVERYTHING])
            for name in JOB_TOOLS:
                self.assertEqual(listed.count(name), 1)

    def test_job_tool_caps_match_the_wire(self):
        # What the model writes is what the phone POSTs, so the caps equal WIRE.md's create and steer limits; the label
        # has the lens task line's budget, like quick_search's.
        create, properties = HandsLimits.WIRE["create"], ai_backend.DO_TASK_TOOL["parameters"]["properties"]
        self.assertEqual(properties["request"]["maxLength"], create["request"])
        self.assertEqual(properties["label"]["maxLength"], create["label"])
        self.assertEqual(properties["label"]["maxLength"], ai_backend.M4_TOOL_LABEL_CHARS)
        self.assertEqual(properties["understood"]["maxLength"], create["understood"])
        self.assertLessEqual(len("LON → WAW · Mon 2 Nov · direct"), create["understood"])
        self.assertEqual(properties["kind"]["enum"], list(HandsLimits.WIRE["kinds"]))
        text = ai_backend.TASK_REPLY_TOOL["parameters"]["properties"]["text"]["maxLength"]
        self.assertEqual((text, text), (HandsLimits.WIRE["steer"]["text"], HandsLimits.WIRE["decide"]["text"]))

    def test_task_tool_descriptions_mention_jobs(self):
        for variant in TASKS_ON:
            on = session(hands="on", **variant)
            for name, base in (("cancel_task", CANCEL_TASK_TOOL), ("task_result", TASK_RESULT_TOOL)):
                self.assertEqual(tool(on, name), {**base, "description": base["description"] + SUFFIX})
        self.assertEqual(ai_backend.HANDS_TASK_TOOL_SUFFIX, SUFFIX)
        self.assertEqual(CANCEL_TASK_TOOL, CANCEL_TASK_BEFORE)
        self.assertEqual(TASK_RESULT_TOOL, TASK_RESULT_BEFORE)

    def test_hands_on_changes_only_tools_and_instructions(self):
        for variant in TASKS_ON:
            off = session(**variant)
            on = session(hands="on", **variant)
            # 1. Tools: the three job tools right after task_result, and the two task descriptions; nothing else.
            at = names(off).index("task_result")
            self.assertEqual(names(on), names(off)[:at + 1] + JOB_TOOLS + names(off)[at + 1:])
            kept = [item for item in on["tools"] if item["name"] not in JOB_TOOLS]
            for before, after in zip(off["tools"], kept):
                if before["name"] in ("cancel_task", "task_result"):
                    self.assertEqual(after, {**before, "description": before["description"] + SUFFIX})
                else:
                    self.assertEqual(after, before)
            # 2. Instructions: undoing # Machine and the four rewrites gives today's text exactly.
            text = on["instructions"]
            self.assertEqual(text.count("\n\n" + MACHINE + "\n\n"), 1)
            undone = text.replace("\n\n" + MACHINE, "", 1)
            for anchor, replacement in zip(ANCHORS, REPLACEMENTS):
                self.assertEqual(undone.count(replacement), 1)
                undone = undone.replace(replacement, anchor, 1)
            self.assertEqual(undone, off["instructions"])
            self.assertNotEqual(instructions_sha(text), instructions_sha(off["instructions"]))
            # 3. Everything else in the session is unchanged.
            self.assertEqual({key: value for key, value in on.items() if key not in {"tools", "instructions"}},
                             {key: value for key, value in off.items() if key not in {"tools", "instructions"}})
        self.assertEqual(voice_instructions(tasks="on", hands="on"), session(tasks="on", hands="on")["instructions"])

    def test_machine_block_position_and_text(self):
        self.assertEqual(ai_backend.VOICE_MACHINE, MACHINE)
        self.assertEqual(len(MACHINE.splitlines()), 8)
        for variant in TASKS_ON:
            text = session(hands="on", **variant)["instructions"]
            self.assertEqual(text.count("# Machine"), 1)
            # Right after # Tasks and before # What you can do, so r2's cut of the trailing # Addressing never reaches
            # it.
            self.assertIn("\n\n" + VOICE_TASKS + "\n\n" + MACHINE + "\n\n# What you can do\n", text)
            order = [text.index(heading) for heading in ("\n# Current facts\n", "\n# Tasks\n", "\n# Machine\n",
                                                         "\n# What you can do\n", "\n# Tools\n", "\n# Addressing\n")]
            self.assertEqual(order, sorted(order))

    def test_four_replacements_exact(self):
        self.assertEqual((ai_backend.VOICE_HANDS_CAPABILITY, ai_backend.VOICE_HANDS_CONFIRMATION,
                          ai_backend.VOICE_HANDS_FACTS, ai_backend.VOICE_HANDS_UNSURE), REPLACEMENTS)
        text = session(tasks="on", visuals="on", hands="on")["instructions"]
        self.assertIn("\n" + CAPABILITY + "\n", section(text, "# What you can do"))
        self.assertEqual(section(text, "# Confirmation"),
                         "# Confirmation\nReading, searching and answering need no confirmation. " + CONFIRMATION)
        facts = section(text, "# Current facts")
        self.assertIn("\n" + FACTS + "\n", facts)
        self.assertTrue(facts.endswith("\n" + UNSURE))
        for anchor in (CAPABILITY_ANCHOR, CONFIRMATION_ANCHOR, FACTS_ANCHOR):
            self.assertNotIn(anchor, text)
        # Each replacement raises when its anchor is missing: a sibling's edit to the line (simulated here) is never
        # skipped silently, and sessions without hands never look for the anchors.
        base = ai_backend.VOICE_INSTRUCTIONS_BASE
        edits = ((FACTS_ANCHOR, FACTS_ANCHOR.replace("call quick_search.", "call quick_search now.")),
                 (UNSURE_ANCHOR, UNSURE_ANCHOR.replace("offer to research it.", "offer a longer look.")),
                 (CONFIRMATION_ANCHOR, CONFIRMATION_ANCHOR.replace("closest thing.", "nearest thing.")),
                 (UNSURE_ANCHOR, UNSURE_ANCHOR + " Keep it short."),                    # extended on its line
                 (FACTS_ANCHOR, FACTS_ANCHOR + "\n" + FACTS_ANCHOR))                     # doubled
        for anchor, edited in edits:
            with self.subTest(edited=edited[-40:]):
                self.assertEqual(base.count(anchor), 1)
                with mock.patch.object(ai_backend, "VOICE_INSTRUCTIONS_BASE", base.replace(anchor, edited, 1)):
                    with self.assertRaises(RuntimeError):
                        voice_instructions(tasks="on", hands="on")
                    with self.assertRaises(RuntimeError):
                        build_voice_session("mini", "server300", tasks="on", hands="on")
                    self.assertIn(edited, voice_instructions(tasks="on"))
        # The capability line is built in _capabilities: an anchor that no longer matches it raises the same way.
        with mock.patch.object(ai_backend, "_HANDS_CAPABILITY_ANCHOR", CAPABILITY_ANCHOR.replace("message", "text")):
            with self.assertRaises(RuntimeError):
                voice_instructions(tasks="on", hands="on")
            self.assertIn(CAPABILITY_ANCHOR, voice_instructions(tasks="on"))

    def test_machine_block_keeps_quick_search_first_for_prices(self):
        # B10: one rule in four places. Everyday prices and opening hours stay with quick_search (an answer in a few
        # seconds); do_task directly only for site-bound work; an unsure quick result with no figure escalates.
        on = session(tasks="on", visuals="on", hands="on")
        text = on["instructions"]
        machine = section(text, "# Machine")
        description = tool(on, "do_task")["description"]
        for place in (FACTS, machine, description):
            for phrase in ("fares, tickets, rooms or availability behind a site's search form", "a site the user names",
                           "comparing several sites", "errands or forms"):
                self.assertIn(phrase, place)
        self.assertIn("call quick_search first", section(text, "# Current facts"))
        self.assertIn('quick_search stays first for prices, opening hours and "is it open"', machine)
        self.assertIn("Everyday prices and opening hours go to quick_search first.", description)
        for place in (section(text, "# Current facts"), machine, description):
            self.assertEqual(place.count(ESCALATION), 1, place[:40])
        self.assertNotIn("unsure result about", dumped(on), "no unsure result but quick_search's escalates")
        for place in (section(text, "# Current facts"), machine):
            self.assertIn('say only "Checking it live." and call do_task', place)
        # The design's pre-critique wording, which sent everyday prices to the 20-60 s machine, is gone everywhere.
        for stale in ("do_task directly for live prices", "Use it for live prices", "call do_task to check it live"):
            self.assertNotIn(stale, dumped(on))
        # quick_search itself and the rest of # Current facts are unchanged.
        off = session(tasks="on", visuals="on")
        self.assertEqual(tool(on, "quick_search"), tool(off, "quick_search"))
        self.assertEqual(section(text, "# Current facts").replace(FACTS, FACTS_ANCHOR).replace(UNSURE, UNSURE_ANCHOR),
                         section(off["instructions"], "# Current facts"))


class HandsVoiceRouteCase(unittest.TestCase):
    """POST /api/device/voice/call through test_voice_session's harness, on a server built with ASTER_HANDS_LANE set to
    LANE (None: unset)."""
    LANE = "on"
    PATH = test_voice_session.VoiceCallHTTPTests.PATH
    pair = test_voice_session.VoiceCallHTTPTests.pair
    request = test_voice_session.VoiceCallHTTPTests.request
    error_code = test_voice_session.VoiceCallHTTPTests.error_code
    assert_refused = test_voice_session.VoiceCallHTTPTests.assert_refused

    def setUp(self):
        self.boot(self.LANE)

    def boot(self, lane):
        """A fresh server (and relay, devices and fake opener); each one is stopped at cleanup, as tearDown would."""
        with lane_env(lane):
            test_voice_session.VoiceCallHTTPTests.setUp(self)
        server, thread = self.server, self.thread
        self.addCleanup(lambda: (server.shutdown(), server.server_close(), thread.join(2)))

    def call(self, **extra):
        """One voice call in a fresh 20 s window; returns (status, answer, the session sent to OpenAI or None)."""
        self.mono[0] += 21
        self.wall[0] += 21
        before = len(self.opener.calls)
        status, _, raw = self.request({**self.body, **extra})
        sent = (json.loads(multipart_fields(self.opener.calls[-1][0])["session"])
                if len(self.opener.calls) > before else None)
        return status, json.loads(raw), sent


class HandsVoiceRouteTests(HandsVoiceRouteCase):
    def test_voice_call_accepts_hands_and_refuses_bad_value(self):
        self.assertIsNotNone(self.server.hands)
        status, answer, sent = self.call(tasks="on", hands="on")
        self.assertEqual(status, 200)
        expected = build_voice_session("mini", "server500", tasks="on", hands="on")
        self.assertEqual(sent, expected)
        self.assertEqual(names(sent)[names(sent).index("task_result") + 1:][:3], JOB_TOOLS)
        self.assertIn("\n# Machine\n", sent["instructions"])
        self.assertEqual(answer["instructions"], expected["instructions"])
        self.assertEqual(answer["instructionsSha"], instructions_sha(expected["instructions"]))
        # Every other option still reaches the builder beside it.
        options = dict(addressing="strict", memory="auto", camera="on", memo="on", images="on", visuals="on")
        status, answer, sent = self.call(tasks="on", hands="on", **{**options, "import": "on"})
        self.assertEqual(status, 200)
        self.assertEqual(sent, build_voice_session("mini", "server500", tasks="on", hands="on", memory_import="on",
                                                   **options))
        # "off" is today's tasks session.
        status, answer, sent = self.call(tasks="on", hands="off")
        self.assertEqual(status, 200)
        self.assertEqual(sent, build_voice_session("mini", "server500", tasks="on"))
        # Exact values only, refused before any paid call.
        for value in ("maybe", "ON", "On", "true", "", None, 1, True, ["on"], {"on": 1}):
            self.assert_refused(400, "invalid_request", {**self.body, "tasks": "on", "hands": value})

    def test_hands_needs_tasks_on(self):
        # Lane on, but no task board: the key is accepted and ignored, and the session is today's default.
        status, answer, sent = self.call(hands="on")
        self.assertEqual(status, 200)
        today = build_voice_session("mini", "server500")
        self.assertEqual(dumped(sent), dumped(today))
        self.assertEqual(answer["instructionsSha"], instructions_sha(today["instructions"]))
        status, answer, sent = self.call(tasks="off", hands="on")
        self.assertEqual(status, 200)
        self.assertEqual(dumped(sent), dumped(build_voice_session("mini", "server500")))


class HandsVoiceLaneOffTests(HandsVoiceRouteCase):
    LANE = None

    def assert_ignored(self):
        """hands "on" is accepted (200) and the session, instructions and their sha are byte-identical to a call without
        the key; a bad value is still refused."""
        self.assertIsNone(self.server.hands)
        for extra in ({}, {"tasks": "on"}, {"tasks": "on", "camera": "on", "memory": "auto", "visuals": "on"}):
            status, answer, sent = self.call(hands="on", **extra)
            self.assertEqual(status, 200)
            plain_status, plain_answer, plain_sent = self.call(**extra)
            self.assertEqual(plain_status, 200)
            self.assertEqual(dumped(sent), dumped(plain_sent))
            self.assertEqual(answer["instructions"], plain_answer["instructions"])
            self.assertEqual(answer["instructionsSha"], plain_answer["instructionsSha"])
            self.assertNotIn("machine", dumped(sent).lower())
            self.assertEqual(dumped(sent), dumped(build_voice_session("mini", "server500", **extra)))
        self.assert_refused(400, "invalid_request", {**self.body, "tasks": "on", "hands": "maybe"})

    def test_lane_off_ignores_hands(self):
        # ASTER_HANDS_LANE unset (today's deploy): the installed app's session, pinned byte for byte.
        self.assert_ignored()
        status, answer, sent = self.call(hands="on")
        self.assertEqual((status, answer["instructions"]), (200, ai_backend.VOICE_INSTRUCTIONS))
        # Any value but exactly "on" is off, "off" being the kill switch.
        for lane in ("off", "ON", "1", "true", "on "):
            with self.subTest(lane=lane):
                self.boot(lane)
                self.assert_ignored()


if __name__ == "__main__":
    unittest.main()
