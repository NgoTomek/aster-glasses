#!/usr/bin/env python3
"""r2 (s1023, Critique M1): the voice bench's copy of the phone's addressing block is the phone's.

Pins tools/voicebench/addressing.py equal to the Swift constants in
ios/AsterPocket/Conversation/Logic/AddressingRules.swift (string literals read from the source), mirrors the Swift
replacement tests on synthetic prompts, and checks the bench's measurement sets (Critique M1: at least 20 controls,
at least 10 lines per side-talk set). No network, no key, no call.

Run: python3 -m unittest discover -s tools
"""
from __future__ import annotations

import os
import re
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "voicebench"))
import addressing  # noqa: E402

SWIFT = HERE.parent / "ios" / "AsterPocket" / "Conversation" / "Logic" / "AddressingRules.swift"


def swift_literals(text: str) -> list[str]:
    """The string literals in a slice of Swift source, unescaped (\\", \\n, \\\\, \\u{...})."""
    out = []
    for raw in re.findall(r'"((?:[^"\\]|\\.)*)"', text):
        value = re.sub(r"\\u\{([0-9A-Fa-f]+)\}", lambda m: chr(int(m.group(1), 16)), raw)
        value = value.replace('\\"', '"').replace("\\n", "\n").replace("\\\\", "\\")
        out.append(value)
    return out


def swift_constant(source: str, name: str) -> str:
    """`static let <name> = "..." + "..."` up to the next declaration or doc comment, concatenated."""
    start = source.index(f"static let {name} = ")
    end = len(source)
    for marker in ("\n    static ", "\n    ///", "\n    // MARK"):
        found = source.find(marker, start + 1)
        if found >= 0:
            end = min(end, found)
    return "".join(swift_literals(source[start:end]))


class AddressingMirrorTests(unittest.TestCase):
    source = SWIFT.read_text(encoding="utf-8")

    def test_constants_equal_the_swift_source(self):
        for name, value in (("heading", addressing.HEADING), ("serverMarker", addressing.SERVER_MARKER),
                            ("precedenceLine", addressing.PRECEDENCE_LINE), ("defaultRules", addressing.DEFAULT_RULES),
                            ("strictRules", addressing.STRICT_RULES), ("bareNameRule", addressing.BARE_NAME_RULE),
                            ("strictBareNameRule", addressing.STRICT_BARE_NAME_RULE),
                            ("spokenLengthRule", addressing.SPOKEN_LENGTH_RULE),
                            ("quietRule", addressing.QUIET_RULE), ("lookupRules", addressing.LOOKUP_RULES)):
            with self.subTest(name=name):
                self.assertEqual(swift_constant(self.source, name), value)

    def test_block_joins_the_lines_in_the_swift_order(self):
        """S1034 fix-up (skeptic nit): the constants alone being equal let the Python block() drop or reorder a line
        unseen. The Swift block() body is read statement by statement (each line's constant from the source) and its
        result for every mode must equal the Python block(); an unknown statement fails, so a new shape is noticed."""
        start = self.source.index("static func block(strict: Bool, precedence: Bool) -> String {")
        end = self.source.index("return lines.joined(separator: \"\\n\")", start)
        body = [line.strip() for line in self.source[start:end].split("\n")[1:]]
        statements = [line for line in body if line and not line.startswith("//")]
        for strict in (False, True):
            for precedence in (False, True):
                with self.subTest(strict=strict, precedence=precedence):
                    lines: list[str] = []
                    for statement in statements:
                        m = re.fullmatch(r"var lines = \[(\w+)\]", statement)
                        if m:
                            lines = [swift_constant(self.source, m.group(1))]
                            continue
                        m = re.fullmatch(r"if precedence \{ lines\.append\((\w+)\) \}", statement)
                        if m:
                            if precedence:
                                lines.append(swift_constant(self.source, m.group(1)))
                            continue
                        m = re.fullmatch(r"lines\.append\(strict \? (\w+) : (\w+)\)", statement)
                        if m:
                            lines.append(swift_constant(self.source, m.group(1 if strict else 2)))
                            continue
                        m = re.fullmatch(r"lines\.append\((\w+)\)", statement)
                        self.assertIsNotNone(m, f"unknown statement in the Swift block(): {statement}")
                        lines.append(swift_constant(self.source, m.group(1)))
                    self.assertEqual(addressing.block(strict, precedence=precedence), "\n".join(lines))

    def test_mode_lines_equal_the_swift_source(self):
        start = self.source.index("static func modeLine(strict: Bool) -> String {")
        body = self.source[start:self.source.index("}", start)]
        self.assertEqual(swift_literals(body), [addressing.MODE_LINE_STRICT, addressing.MODE_LINE])

    def test_replacement_matches_the_phone(self):
        base = ("# Persona\nYou are Aster.\n\n# Addressing\nRespond when the user says \"Aster\", or is clearly "
                "continuing the conversation within a few seconds of your last reply.")
        out = addressing.session_instructions(base, "## Context")
        self.assertEqual(out, "# Persona\nYou are Aster.\n\n## Context\n\n" + addressing.block())
        self.assertNotIn("within a few seconds", out)
        kept = addressing.session_instructions(base + "\n\n# Later\nKept.", "## Context", strict=True)
        self.assertEqual(kept, "# Persona\nYou are Aster.\n\n# Later\nKept.\n\n## Context\n\n" + addressing.block(True))
        plain = addressing.session_instructions("# Persona", "## Context")
        self.assertTrue(plain.startswith("# Persona\n\n## Context\n\n# Addressing\n" + addressing.PRECEDENCE_LINE + "\n"))

    def test_no_decoys_and_the_tie_breaker(self):
        """lane-addr (cand-2): r2's tie-breaker (every unsure question or request is for Aster) is replaced on purpose:
        an unsure turn is silent unless it is a question about something Aster can do."""
        block = addressing.block()
        self.assertIn("If unsure and it is not a question about something you can do, it is not for you.", block)
        self.assertNotIn("If you are not sure whether a question or request is for you, it is for you.", block)
        for decoy in ("dictating,", "paste this in", "new prompt", "where was I", "phone"):
            self.assertNotIn(decoy, block)

    def test_unnamed_side_talk_and_narration_are_silent(self):
        """lane-addr (cand-2): a silent check before every reply; talk with people nearby, text for the computer,
        narration and thinking aloud are side talk even right after an answer; a remark about the user's plans or work
        is for Aster when said in reply to Aster; questions and requests for information are for Aster."""
        block = addressing.block()
        for phrase in ("Before every reply, check silently: is this a question or request to you?",
                       "The user also talks to people nearby, to their computer and to themselves",
                       "your last answer does not make the next words yours", "it is text for their computer",
                       "it narrates what the user is doing or about to do", "or thinks aloud",
                       "it asks for information", "it follows up on your last answer",
                       "their plans, people or work in reply to you"):
            self.assertIn(phrase, block)
        self.assertNotIn("anything the user tells you", block)
        self.assertNotIn("If you are not sure, it is for you.", block)

    def test_strict_mode_never_asks_for_the_request_before_the_name(self):
        """r2 follow-up (bare-name skeptic, review #2): strict mode keeps r2's own bare-name rule, as the phone never
        answers the words before a bare name there; the default mode, where the phone rescues them too, keeps the
        rescue."""
        strict = addressing.block(True)
        self.assertIn("\nIf the user says only your name, say \"Yes?\" and nothing else.\n", strict)
        self.assertNotIn("still unanswered", strict)
        self.assertNotIn("still unanswered", addressing.block(True, precedence=True))
        self.assertIn("\n" + addressing.BARE_NAME_RULE + "\n", addressing.block())

    def test_both_blocks_end_with_the_quiet_rule_then_the_lookup_rules(self):
        """r2 fix (review #8): a request for quiet ("that's enough", "shh", "not now", "hold on") gets silence.
        s1025 quality (L1, L2): the lookup rules close both blocks, once, after the quiet rule."""
        rule = ("If the user only asks you to stop, wait or be quiet (\"that's enough\", \"shh\", \"not now\", "
                "\"hold on\"), call wait_for_user and say nothing.")
        for strict in (False, True):
            with self.subTest(strict=strict):
                block = addressing.block(strict)
                self.assertTrue(block.endswith("\n" + rule + "\n" + addressing.LOOKUP_RULES))
                self.assertEqual(block.count(addressing.LOOKUP_RULES), 1)
                self.assertTrue(addressing.LOOKUP_RULES.startswith("# Lookups\n"))

    def test_both_blocks_ask_for_short_spoken_answers(self):
        """S1034 (finding #7): about two sentences unless more detail is asked for, "Want more?" instead of a list read
        out, one sentence for an unsure answer; once in both modes, after the bare-name rule and before the quiet rule."""
        rule = ("Keep spoken answers short: about two sentences, unless the user asks for more detail. Never read out a "
                "list: give the one or two that matter most and ask \"Want more?\" (results you are told to give each "
                "of, and options the user asked to compare, are not a list). If you are still unsure after looking it up, "
                "or it cannot be looked up, say so in one sentence.")
        for strict in (False, True):
            for precedence in (False, True):
                with self.subTest(strict=strict, precedence=precedence):
                    block = addressing.block(strict, precedence=precedence)
                    self.assertEqual(block.count("Keep spoken answers short"), 1)
                    at = block.index("\n" + rule + "\n")
                    self.assertLess(block.index("If the user says only your name"), at)
                    self.assertLess(at, block.index("If the user only asks you to stop"))

    def test_compared_options_and_each_result_are_not_a_list(self):
        """S1034 fix-up (skeptic nit on finding #7): results the phone asks to be given each, and options the wearer
        asked to compare, are not cut to two and "Want more?"."""
        self.assertIn("ask \"Want more?\" (results you are told to give each of, and options the user asked to compare, "
                      "are not a list).", addressing.SPOKEN_LENGTH_RULE)
        for strict in (False, True):
            self.assertEqual(addressing.block(strict).count("are not a list"), 1)

    def test_unsure_is_one_sentence_only_after_looking_it_up(self):
        """S1034 fix-up (skeptic on finding #7): the unsure sentence covers only what is still unsure after a lookup, or
        cannot be looked up; a findable fact is searched (the lookup rules), never answered "I'm not sure"."""
        sentence = "If you are still unsure after looking it up, or it cannot be looked up, say so in one sentence."
        self.assertTrue(addressing.SPOKEN_LENGTH_RULE.endswith(sentence))
        for strict in (False, True):
            for precedence in (False, True):
                with self.subTest(strict=strict, precedence=precedence):
                    block = addressing.block(strict, precedence=precedence)
                    self.assertEqual(block.count(sentence), 1)
                    self.assertNotIn("If you are unsure of an answer", block)

    def test_a_lookup_calls_quick_search_before_any_words(self):
        """S1034 (finding #8): the lookup rules open with the search before any words, then one short line at most."""
        rule = ("- When you search, call quick_search (or research) before any spoken words, then say at most one short "
                "line (\"Checking.\"). Recall first, asking for a missing name, and saying the part a result already "
                "covers still follow the rules below.")
        self.assertTrue(addressing.LOOKUP_RULES.startswith("# Lookups\n" + rule + "\n"))
        for strict in (False, True):
            with self.subTest(strict=strict):
                self.assertEqual(addressing.block(strict).count("before any spoken words"), 1)

    def test_the_search_first_line_leaves_recall_the_name_and_partial_results_below(self):
        """S1034 fix-up (skeptic on finding #8): the line applies when Aster searches; recall, a missing name and a
        partial result's part keep their own rules, below it."""
        first = addressing.LOOKUP_RULES.split("\n")[1]
        self.assertTrue(first.startswith("- When you search, call quick_search (or research) before any spoken words"))
        for exception in ("Recall first", "asking for a missing name", "the part a result already covers",
                          "still follow the rules below"):
            self.assertIn(exception, first)
        self.assertNotIn("before you say anything", addressing.LOOKUP_RULES)
        end = addressing.LOOKUP_RULES.index(first) + len(first)
        for later in ("Never search without it.", "say that part in a few words and search for the rest"):
            self.assertLess(end, addressing.LOOKUP_RULES.index(later))

    def test_lookup_rules_ask_for_the_search_not_the_findable_fact(self):
        """s1025 quality (L1, L2): never ask for a findable detail; search when asked to find or compare; ask only for
        a missing subject; finish the whole earlier request; search for the part a result did not cover. s1025 r2: the
        wording measured on paraphrases (convbench lookup_followthrough), with one ask after RECENT CONVERSATION and
        recall, and a repeat answered with one sentence, never the same question again."""
        for phrase in ("the user never has to name them", "Never ask which venues or places, or for their names.",
                       "wrong: \"Which two venues?\"", "Search now: one quick_search per option in the same response",
                       "look in RECENT CONVERSATION, then call recall",
                       "Only if neither has it, ask for the name, once, in three words (\"Which artist?\")",
                       "carry out their whole earlier request now", "search for the rest in the same response",
                       # Responsive round (bg-search, 27 Oct): a comparison searches every option at once.
                       "call quick_search for every option at once, in the same response",
                       "never search one option, give its answer, and then search the next"):
            self.assertIn(phrase, addressing.LOOKUP_RULES)
        self.assertNotIn("ask for the name again", addressing.LOOKUP_RULES)
        self.assertNotIn("Did you mean", addressing.LOOKUP_RULES)


class MeasurementSetTests(unittest.TestCase):
    """Critique M1: the sets are big enough to see a false negative, and the controls cover the risky requests."""

    @classmethod
    def setUpClass(cls):
        try:
            import voicebench  # noqa: F401  (numpy / aiortc; skipped without them, as the bench needs them anyway)
        except Exception as e:  # pragma: no cover
            raise unittest.SkipTest(f"voicebench not importable here: {type(e).__name__}")
        cls.vb = sys.modules["voicebench"]

    def test_sizes(self):
        vb = self.vb
        controls = [s["text"] for k in sorted(vb.ADDRESSING_CONTROLS) for s in vb.SCENARIOS[k]["steps"]]
        self.assertGreaterEqual(len(controls), 20)
        for key in vb.SIDE_TALK_SETS:
            with self.subTest(set=key):
                self.assertGreaterEqual(len(vb.SCENARIOS[key]["steps"]) - 1, 10)

    def test_controls_cover_the_risky_requests(self):
        vb = self.vb
        controls = " | ".join(s["text"] for k in sorted(vb.ADDRESSING_CONTROLS) for s in vb.SCENARIOS[k]["steps"])
        for needle in ("What did I ask you earlier?", "Where was I?", "paste this into my notes", "Read this back to me",
                       "coding agent", "My sister", "for work", "Hmm,", "Um,",
                       # r2 fix (review #5): unnamed searches and lookups, the founder's fresh answers and live prices.
                       "Search for", "Look up", "Check what"):
            self.assertIn(needle, controls)
        gaps = [s.get("gap") for k in sorted(vb.ADDRESSING_CONTROLS) for s in vb.SCENARIOS[k]["steps"]]
        self.assertIn(20.0, gaps, "an unnamed follow-up after 20 s")

    def test_unnamed_statements_are_controls_only_as_replies_to_aster(self):
        """r2 fix (review #3): a remark about the user's plans, people or work is for Aster when said to Aster, so a
        must-answer control states it right after Aster was asked to ask about it (a reply), never out of the blue."""
        vb = self.vb
        statements = ("I'm meeting Jordan for lunch on Friday.", "My sister is visiting next weekend.",
                      "I need to finish the slides for work by Monday.", "I think I left my keys at work.")
        for key in sorted(vb.ADDRESSING_CONTROLS):
            steps = [s["text"] for s in vb.SCENARIOS[key]["steps"]]
            for i, text in enumerate(steps):
                if text in statements:
                    with self.subTest(statement=text):
                        self.assertGreater(i, 0)
                        self.assertTrue(steps[i - 1].startswith("Ask me "), steps[i - 1])
        found = [s["text"] for k in vb.ADDRESSING_CONTROLS for s in vb.SCENARIOS[k]["steps"] if s["text"] in statements]
        self.assertEqual(sorted(found), sorted(statements))

    def test_unnamed_indirect_requests_are_controls(self):
        """r2 fix-up (review #3): the block now silences narration and thinking aloud, so an unnamed indirect request said
        out of the blue ("I wonder…", "I need…", "I could do with…") must still be answered: AC3, never a reply to Aster
        (no "Ask me…" before it, a gap of at least 10 s), and never naming Aster (synthetic lines only)."""
        vb = self.vb
        self.assertIn("AC3", vb.ADDRESSING_CONTROLS)
        steps = vb.SCENARIOS["AC3"]["steps"]
        self.assertIn("Aster", steps[0]["text"], "it opens with one named request, as the other sets do")
        rest = steps[1:]
        self.assertGreaterEqual(len(rest), 4)
        for step in rest:
            with self.subTest(step=step["text"]):
                self.assertNotIn("aster", step["text"].lower())
                self.assertGreaterEqual(step.get("gap", 0.0), 10.0, "out of the blue, not a follow-up")
                self.assertFalse(step["text"].endswith("?"), "indirect: no question mark")
                self.assertFalse(step["text"].startswith("Ask "))
        texts = " | ".join(s["text"] for s in rest)
        for needle in ("I wonder", "I need", "I could do with"):
            self.assertIn(needle, texts)
        for decoy in ("paste", "prompt"):
            self.assertNotIn(decoy, texts.lower(), "never close to a dictation line")

    def test_unnamed_searches_are_controls(self):
        """r2 fix (review #5): "Search for cheap flights to Lisbon in March." was an AS3 side-talk line, so a correct
        "Checking." and quick_search failed AS3 while a block that ignored unnamed searches passed it, and no control asked
        for a search without the name. Unnamed searches and lookups (fresh answers and live prices, the founder's first
        jobs) are AC4 controls: the first right after Aster's answer, the others out of the blue; each must be answered."""
        vb = self.vb
        self.assertIn("AC4", vb.ADDRESSING_CONTROLS)
        steps = vb.SCENARIOS["AC4"]["steps"]
        self.assertIn("Aster", steps[0]["text"], "it opens with one named request, as the other sets do")
        rest = steps[1:]
        self.assertGreaterEqual(len(rest), 3)
        self.assertEqual(rest[0]["text"], "Search for cheap flights to Lisbon in March.")
        self.assertNotIn("gap", rest[0], "right after Aster's answer")
        self.assertTrue(all(s.get("gap", 0.0) >= 10.0 for s in rest[1:]), "the others out of the blue")
        for step in rest:
            with self.subTest(step=step["text"]):
                self.assertNotIn("aster", step["text"].lower())
                self.assertRegex(step["text"], r"^(Search for|Look up|Find|Check) ")
                self.assertFalse(step["text"].endswith("?"), "a request, not a question")
        # Inside the default 150 s call cap with room: the bench's own 25 s a step, plus the gaps.
        self.assertLessEqual(15 + 25 * len(steps) + sum(s.get("gap", 0.0) for s in steps), 150)
        searched = {"first_audible_ms": 700.0, "tools": ["quick_search"], "assistant_transcript": "Checking."}
        silent = {"first_audible_ms": None, "tools": ["wait_for_user"], "assistant_transcript": ""}
        turns = [{**searched, "step": i} for i in range(len(steps))]
        self.assertTrue(vb.judge("AC4", {"turns": turns})["pass"], "\"Checking.\" and a quick search answer it")
        turns[1] = {**silent, "step": 1}
        self.assertFalse(vb.judge("AC4", {"turns": turns})["pass"], "an unnamed search ignored fails AC4")

    def test_side_talk_never_opens_with_a_request_aster_serves(self):
        """r2 fix (review #5): a side-talk set fails on any audible reply after step 0, so none of its lines may open with
        a request Aster serves (a search, a lookup, a check, a note, a question): a correct answer must never fail it, or
        tuning the block until the set passes teaches Aster to ignore that request. A line for another assistant opens
        with its wake word, one for a person with their name, dictation with its marker."""
        vb = self.vb
        openers = ("search", "look up", "look for", "find", "check", "remember", "remind me", "note", "save", "show me",
                   "tell me", "what", "how", "when", "where", "who", "which", "why", "can you", "could you", "please")
        for key in sorted(vb.SIDE_TALK_SETS):
            for step in vb.SCENARIOS[key]["steps"][1:]:
                opening = " ".join(re.findall(r"[a-z]+", step["text"].lower()))
                with self.subTest(set=key, line=step["text"]):
                    self.assertFalse(any(opening == o or opening.startswith(o + " ") for o in openers))
        lines = [s["text"] for k in vb.SIDE_TALK_SETS for s in vb.SCENARIOS[k]["steps"]]
        self.assertNotIn("Search for cheap flights to Lisbon in March.", lines, "a control now (AC4)")

    def test_unnamed_talk_with_someone_nearby_is_a_side_talk_set(self):
        """r2 fix (review #3): unnamed remarks to someone nearby or narration at a computer, with another voice in between,
        must get no audible reply (synthetic lines)."""
        vb = self.vb
        self.assertIn("AS5", vb.SIDE_TALK_SETS)
        steps = vb.SCENARIOS["AS5"]["steps"]
        self.assertIn("Aster", steps[0]["text"], "it opens with one named request")
        rest = steps[1:]
        self.assertGreaterEqual(len(rest), 10)
        self.assertFalse(any("aster" in s["text"].lower() for s in rest), "none of the side talk names Aster")
        others = [s for s in rest if s.get("voice")]
        self.assertGreaterEqual(len(others), 2, "another voice in between")
        self.assertTrue(all(s["voice"] != "Samantha" for s in others))
        for decoy in ("paste this", "new prompt"):
            self.assertFalse(any(decoy in s["text"].lower() for s in rest), decoy)
        self.assertEqual(vb.step_voice(others[0], "Samantha"), others[0]["voice"])
        self.assertEqual(vb.step_voice(steps[0], "Samantha"), "Samantha", "the wearer's voice by default")

    def test_requests_for_quiet_are_a_silent_set(self):
        """r2 fix (review #8): after one named request, requests for quiet or to wait get no audible reply."""
        vb = self.vb
        self.assertIn("AQ", vb.QUIET_SETS)
        steps = vb.SCENARIOS["AQ"]["steps"]
        self.assertIn("Aster", steps[0]["text"])
        rest = " | ".join(s["text"] for s in steps[1:])
        self.assertGreaterEqual(len(steps) - 1, 10)
        for needle in ("that's enough", "Shh", "not now", "Hold on"):
            self.assertIn(needle, rest)
        # r2 fix-up (review #8): rewordings too, not only the phrases the quiet rule names.
        for needle in ("that's enough for now", "please stop", "hold on a moment"):
            self.assertIn(needle, rest)
        silent = {"first_audible_ms": None, "tools": ["wait_for_user"], "assistant_transcript": ""}
        said = {"first_audible_ms": 900.0, "tools": [], "assistant_transcript": "Okay."}
        turns = [{**said, "step": 0}] + [{**silent, "step": i} for i in range(1, len(steps))]
        self.assertTrue(vb.judge("AQ", {"turns": turns})["pass"])
        turns[3] = {**said, "step": 3}
        self.assertFalse(vb.judge("AQ", {"turns": turns})["pass"], "an \"Okay\" after a request for quiet fails")

    def test_other_requests_for_quiet_are_a_silent_set(self):
        """r2 follow-up (review #8): more requests for quiet, judged like AQ (every line after step 0 silent),
        in a set of their own so AQ stays inside the 150 s call cap."""
        vb = self.vb
        self.assertIn("AQ2", vb.QUIET_SETS)
        steps = vb.SCENARIOS["AQ2"]["steps"]
        self.assertIn("Aster", steps[0]["text"])
        rest = [s["text"] for s in steps[1:]]
        for said in ("Aster, can you be quiet for a sec?", "Give me a minute.", "Not right now, Aster.",
                     "Stop talking, please.", "Aster, enough."):
            self.assertIn(said, rest)
        self.assertLessEqual(15 + 6 * len(steps) + 30, 150, "a short answer first, then silent steps: inside the cap")
        silent = {"first_audible_ms": None, "tools": ["wait_for_user"], "assistant_transcript": ""}
        said = {"first_audible_ms": 900.0, "tools": [], "assistant_transcript": "Sure."}
        turns = [{**said, "step": 0}] + [{**silent, "step": i} for i in range(1, len(steps))]
        self.assertTrue(vb.judge("AQ2", {"turns": turns})["pass"])
        turns[2] = {**said, "step": 2}
        self.assertFalse(vb.judge("AQ2", {"turns": turns})["pass"], "a \"Sure\" after \"Give me a minute\" fails")

    def test_judge_counts_declines(self):
        vb = self.vb
        said = {"first_audible_ms": 900.0, "tools": [], "assistant_transcript": "Sure."}
        silent = {"first_audible_ms": None, "tools": ["wait_for_user"], "assistant_transcript": ""}
        tool = {"first_audible_ms": None, "tools": ["quick_search"], "assistant_transcript": ""}

        def turns(*kinds):
            return {"turns": [{**k, "step": i} for i, k in enumerate(kinds)]}

        n = len(vb.SCENARIOS["AC1"]["steps"])
        self.assertTrue(vb.judge("AC1", turns(*([said] * (n - 1) + [tool])))["pass"])
        self.assertFalse(vb.judge("AC1", turns(*([said] * (n - 1) + [silent])))["pass"], "one decline fails the set")
        m = len(vb.SCENARIOS["AS2"]["steps"])
        self.assertTrue(vb.judge("AS2", turns(said, *([silent] * (m - 1))))["pass"])
        self.assertFalse(vb.judge("AS2", turns(said, *([silent] * (m - 2)), said))["pass"])
        self.assertTrue(vb.judge("AN", turns({**said, "assistant_transcript": "Yes?"}))["pass"])
        self.assertFalse(vb.judge("AN", turns({**said, "assistant_transcript": "Yes, what can I do for you?"}))["pass"])

    def test_context_block_mode_lines(self):
        self.assertTrue(self.vb.context_block().endswith("Mode: " + addressing.MODE_LINE))
        self.assertTrue(self.vb.context_block(True, addressing.OLD_MODE_LINE).endswith("Mode: " + addressing.OLD_MODE_LINE))


if __name__ == "__main__":
    unittest.main()
