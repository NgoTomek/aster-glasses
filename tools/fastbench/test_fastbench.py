#!/usr/bin/env python3
"""Tests for the fast-answers tools (docs/wave2/fast-answers-design.md §11.4 and §12.4; build plan FA0-3, FA1-3).

- pipeline_report.py: the §1 table (where a lookup's time goes) from any probe log, numbers and codes only.
- tools/fixtures/fast_answer_cases.json: the shared synthetic fixture. The phone's hostless tests (FastAnswerIntentTests,
  SpeculativeLookupTests, FastAnswerRulesTests) and the Python replay read the same rows, so both ports agree.
- spec_replay.py: the Python port of the lookup detector and the strict match (§5.1-§5.2), reading the app's own
  FastAnswerRules.json by path, and the R-I replay over journal exports (counts only).

No network, no keys, no device. Synthetic text only.
Run: python3 -m unittest discover -s tools   (fastbench is a package)   or   python3 tools/fastbench/test_fastbench.py
"""

from __future__ import annotations

import contextlib
import io
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
FIXTURE = ROOT / "tools" / "fixtures" / "fast_answer_cases.json"
RULES = ROOT / "ios" / "AsterPocket" / "Conversation" / "Logic" / "FastAnswerRules.json"
sys.path.insert(0, str(HERE))

# The handoff's secret scan (docs/next/MAC_MINI_HANDOFF.md, "The secret scan"), the same alternatives.
SECRET_SCAN = re.compile(r"sk-[A-Za-z0-9_-]{20,}|sk-ant-[A-Za-z0-9_-]{10,}|AIza[0-9A-Za-z_-]{30,}"
                         r"|-----BEGIN [A-Z ]*PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}"
                         r"|AKIA[0-9A-Z]{16}|xai-[A-Za-z0-9]{20,}|gsk_[A-Za-z0-9]{20,}")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)")
URL = re.compile(r"https?://|www\.")
# Digit runs with single spaces or dashes inside ("+44 7700 900123", "4111-1111-1111-1111").
DIGIT_RUN = re.compile(r"\+?\d(?:[ \-]?\d)*")

# §5.1's reasons, plus `long` (critique A2).
REASONS = {"short", "command", "phone_intent", "calendar", "leave", "brief", "errand", "memory", "personal", "picture",
           "look", "record", "side_talk", "private", "general", "anaphora", "no_cue", "cancelled", "long"}
APP_PARSERS = {"command", "phone_intent", "calendar", "leave", "brief"}
CUE_GROUPS = {"price", "hours", "sport", "news", "events", "travel", "markets", "nearby", "weather_other"}
MISS_REASONS = {"unexplained", "numbers", "reverse"}
FRESHNESS = {"news_live", "day_relative", "line_status", "other"}


def fixture() -> dict:
    return json.loads(FIXTURE.read_text(encoding="utf-8"))


# ----------------------------------------------------------------------------------------------- synthetic probe log

BASE_NS = 1_000_000_000_000


class ProbeLog:
    """Writes ProbeLog JSONL records (the app's Probe/ProbeLog.swift shape) at `at` ms offsets, per run."""

    def __init__(self) -> None:
        self.records: list[dict] = []
        self.seq: dict[str, int] = {}

    def add(self, run: str, at: float, ev: str, **data) -> None:
        self.seq[run] = self.seq.get(run, 0) + 1
        ns = BASE_NS + int(at * 1_000_000)
        self.records.append({"seq": self.seq[run], "run": run, "cfg": "C1", "item": None, "step": None, "ev": ev,
                             "mono_ns": ns, "mono_raw_ns": ns, "wall": "2026-10-24T15:30:00.000Z", "data": data})

    def rt(self, run: str, at: float, type_: str, **data) -> None:
        self.add(run, at, "rt_server", type=type_, rx_ns=BASE_NS + int(at * 1_000_000), bytes=120, **data)

    def write(self, path: Path) -> Path:
        path.write_text("".join(json.dumps(r) + "\n" for r in self.records), encoding="utf-8")
        return path


SENTINEL = "Zanzibar marmalade question"  # free text the report must never print


def synthetic_log() -> ProbeLog:
    log = ProbeLog()
    a = "run-a"
    # Turn 1: a lookup with a card (gemini wins).
    log.add(a, 9_990, "turn_timing", local_eos_ns=BASE_NS + 9_400_000_000, speechStoppedNs=BASE_NS + 10_000_000_000)
    log.rt(a, 10_000, "input_audio_buffer.speech_stopped", item_id="item_1", audio_end_ms=4200)
    log.rt(a, 10_008, "response.created", response_id="resp_1")
    log.rt(a, 10_450, "conversation.item.input_audio_transcription.completed", item_id="item_1", len=33)
    log.rt(a, 11_270, "response.function_call_arguments.done", call_id="call_1", name="quick_search", args_len=40)
    log.add(a, 11_280, "quick_start", call_id="call_1", query_len=33, query=SENTINEL, place=False, group=1)
    log.add(a, 15_050, "quick_result", call_id="call_1", ok=True, ms=3770.0, server_ms=3330, provider="gemini",
            unsure=False, facts=2, sources=3, error=None)
    log.add(a, 15_051, "quick_arm", call_id="call_1", arm="gemini", ms=3090, gate="pass", won=True)
    log.add(a, 15_052, "quick_arm", call_id="call_1", arm="openai", ms=None, gate="abandoned", won=False)
    log.add(a, 15_130, "result_card", call_id="call_1", frame_id="frame_1", why_none=None)
    log.add(a, 15_130, "quick_delivered", call_id="call_1", moved_on=False, card=True, unsure=False)
    log.rt(a, 16_000, "output_audio_buffer.started", response_id="resp_2")
    # Turn 2: an older build's row (provider null, no server_ms), unsure, no card.
    log.rt(a, 30_000, "input_audio_buffer.speech_stopped", item_id="item_2", audio_end_ms=9000)
    log.rt(a, 30_600, "conversation.item.input_audio_transcription.completed", item_id="item_2", len=20)
    log.rt(a, 31_500, "response.function_call_arguments.done", call_id="call_2", name="quick_search", args_len=30)
    log.add(a, 31_520, "quick_start", call_id="call_2", query_len=20, place=False, group=1)
    log.add(a, 35_520, "quick_result", call_id="call_2", ok=True, ms=4000.0, provider=None, unsure=True, error=None)
    log.add(a, 35_600, "result_card", call_id="call_2", frame_id=None, why_none="unsure")
    log.add(a, 35_600, "quick_delivered", call_id="call_2", moved_on=False, card=False, unsure=True)
    log.rt(a, 36_500, "output_audio_buffer.started", response_id="resp_4")
    log.rt(a, 37_000, "error", code="bad_request", message=SENTINEL, event_id=None)
    # Turn 3: a refused lookup.
    log.rt(a, 50_000, "input_audio_buffer.speech_stopped", item_id="item_3", audio_end_ms=15000)
    log.rt(a, 50_500, "conversation.item.input_audio_transcription.completed", item_id="item_3", len=25)
    log.rt(a, 51_200, "response.function_call_arguments.done", call_id="call_3", name="quick_search", args_len=30)
    log.add(a, 51_210, "quick_start", call_id="call_3", query_len=25, place=False, group=1)
    log.add(a, 53_210, "quick_result", call_id="call_3", ok=False, ms=2000.0, error="quick_too_soon")
    log.add(a, 53_300, "quick_delivered", call_id="call_3", error="quick_too_soon")
    # Turn 4: no lookup (another tool), still a transcript.
    log.rt(a, 70_000, "input_audio_buffer.speech_stopped", item_id="item_4", audio_end_ms=21000)
    log.rt(a, 70_700, "conversation.item.input_audio_transcription.completed", item_id="item_4", len=18)
    log.rt(a, 71_000, "response.function_call_arguments.done", call_id="call_4", name="show_card", args_len=60)
    log.add(a, 72_000, "conv_rt_error", code="x", message=SENTINEL)
    # A fast_turn row as FA0-2 writes it (path none: nothing speculative ran).
    log.add(a, 16_001, "fast_turn", path="none", preamble=True, s_to_card_ms=5130, s_to_answer_ms=6000,
            transcript_ms=450, provider=None, query_len=33, freshness="other")
    # Another boot whose clock overlaps run-a: its speech_stopped must never become run-a's S.
    b = "run-b"
    log.rt(b, 11_000, "input_audio_buffer.speech_stopped", item_id="item_b1", audio_end_ms=3000)
    log.rt(b, 11_400, "conversation.item.input_audio_transcription.completed", item_id="item_b1", len=12)
    return log


class PipelineReportTests(unittest.TestCase):
    def test_pipeline_report_on_a_synthetic_log(self):
        import pipeline_report as pr

        with tempfile.TemporaryDirectory() as tmp:
            path = synthetic_log().write(Path(tmp) / "probe-boot-aaaa0001.jsonl")
            rep = pr.report([path])
            # The same pull read twice (or two pulls of one boot) counts once: dedupe by (run, seq).
            again = pr.report([path, path])
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = pr.main([str(path)])
            out_json = io.StringIO()
            with contextlib.redirect_stdout(out_json):
                pr.main([str(path), "--json"])

        rows = rep["rows"]
        self.assertEqual(rep["lookups"], 3)                      # quick_search calls only (show_card is not one)
        self.assertEqual(rep["runs"], 2)
        self.assertEqual(rows["s_to_args"]["n"], 3)
        self.assertEqual(rows["s_to_args"]["p50_ms"], 1270.0)    # run-b's speech_stopped is never run-a's S
        self.assertAlmostEqual(rows["s_to_args"]["p90_ms"], 1454.0)
        self.assertEqual(rows["args_to_start"]["p50_ms"], 10.0)
        self.assertEqual((rows["quick_ms"]["n"], rows["quick_ms"]["p50_ms"]), (2, 3885.0))   # successful searches
        self.assertEqual((rows["server_ms"]["n"], rows["server_ms"]["p50_ms"]), (1, 3330.0))
        self.assertEqual((rows["winning_arm_ms"]["n"], rows["winning_arm_ms"]["p50_ms"]), (1, 3090.0))
        self.assertEqual(rows["result_to_delivered"]["p50_ms"], 80.0)
        self.assertEqual(rows["delivered_to_answer"]["p50_ms"], 885.0)
        self.assertEqual((rows["s_to_card"]["n"], rows["s_to_card"]["p50_ms"]), (1, 5130.0))
        self.assertEqual((rows["s_to_answer"]["n"], rows["s_to_answer"]["p50_ms"]), (2, 6250.0))
        self.assertEqual((rows["transcript_all"]["n"], rows["transcript_all"]["p50_ms"]), (5, 500.0))
        self.assertEqual((rows["transcript_lookup"]["n"], rows["transcript_lookup"]["p50_ms"]), (3, 500.0))
        self.assertEqual((rows["vad_lag"]["n"], rows["vad_lag"]["p50_ms"]), (1, 600.0))
        # A null provider is unknown, never a fast-arm win (F2 builds map an unknown provider to nil).
        self.assertEqual(rep["winners"], {"gemini": 1, "unknown": 1})
        self.assertEqual(rep["unsure"], {"unsure": 1, "results": 2})
        self.assertEqual(rep["failures"], {"quick_too_soon": 1})
        self.assertEqual(rep["fast_turn"]["paths"], {"none": 1})
        self.assertEqual(rep["fast_turn"]["providers"], {"unknown": 1})
        self.assertEqual(again["rows"], rep["rows"])
        self.assertEqual(again["duplicates"], rep["records"])

        self.assertEqual(code, 0)
        for text in (out.getvalue(), out_json.getvalue()):
            self.assertNotIn("Zanzibar", text)
            self.assertNotIn("marmalade", text)
        printed = out.getvalue()
        self.assertIn("1.27", printed)                           # S -> quick_search arguments p50, in seconds
        self.assertIn("gemini 1", printed)
        self.assertIn("unknown 1", printed)
        self.assertEqual(json.loads(out_json.getvalue())["rows"]["s_to_args"]["p50_ms"], 1270.0)
        # Numbers and codes only: every word printed is a known label, a code from the log's enums or a number.
        words = set(re.findall(r"[A-Za-z_][A-Za-z_'-]*", printed))
        self.assertLessEqual(words - pr.PRINTED_WORDS - {"gemini", "unknown", "quick_too_soon", "none"}, set())

    def test_moved_on_delivery_stays_out_of_the_spoken_answer(self):
        import pipeline_report as pr

        log = ProbeLog()
        r = "run-m"
        log.rt(r, 1_000, "input_audio_buffer.speech_stopped", item_id="i1")
        log.rt(r, 2_000, "response.function_call_arguments.done", call_id="c1", name="quick_search")
        log.add(r, 6_000, "quick_result", call_id="c1", ok=True, ms=4000.0, provider="openai", unsure=False)
        # He asked something else meanwhile: the result goes in silently (no answer of its own).
        log.add(r, 9_000, "quick_delivered", call_id="c1", moved_on=True, card=False, unsure=False)
        log.rt(r, 9_500, "output_audio_buffer.started", response_id="resp_other")
        with tempfile.TemporaryDirectory() as tmp:
            rep = pr.report([log.write(Path(tmp) / "probe-boot-m.jsonl")])
        self.assertEqual(rep["moved_on"], 1)
        self.assertEqual(rep["rows"]["result_to_delivered"]["n"], 1)
        self.assertEqual(rep["rows"]["delivered_to_answer"]["n"], 0)
        self.assertEqual(rep["rows"]["s_to_answer"]["n"], 0)

    def test_report_without_lookups_says_no_data(self):
        import pipeline_report as pr

        log = ProbeLog()
        log.rt("run-x", 1_000, "input_audio_buffer.speech_stopped", item_id="i1")
        with tempfile.TemporaryDirectory() as tmp:
            path = log.write(Path(tmp) / "probe-boot-x.jsonl")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = pr.main([str(path)])
            rep = pr.report([path])
        self.assertEqual(code, 0)
        self.assertEqual(rep["lookups"], 0)
        self.assertEqual(rep["rows"]["s_to_args"], {"n": 0, "p50_ms": None, "p90_ms": None})
        self.assertIn("NO DATA", out.getvalue())

    def test_free_text_in_a_code_field_prints_as_other(self):
        import pipeline_report as pr

        # Every field the report prints from the log (a provider, an error, a fast_turn path) carries free text here.
        log = ProbeLog()
        r = "run-f"
        log.rt(r, 1_000, "input_audio_buffer.speech_stopped", item_id="i1")
        log.rt(r, 2_000, "response.function_call_arguments.done", call_id="c1", name="quick_search")
        log.add(r, 5_000, "quick_result", call_id="c1", ok=True, ms=3000.0, provider=SENTINEL, unsure=False)
        log.rt(r, 20_000, "input_audio_buffer.speech_stopped", item_id="i2")
        log.rt(r, 21_000, "response.function_call_arguments.done", call_id="c2", name="quick_search")
        log.add(r, 22_000, "quick_result", call_id="c2", ok=False, ms=1000.0, error=SENTINEL)
        log.add(r, 23_000, "fast_turn", path=SENTINEL, provider=SENTINEL, s_to_card_ms=4000, s_to_answer_ms=5000)
        with tempfile.TemporaryDirectory() as tmp:
            path = log.write(Path(tmp) / "probe-boot-f.jsonl")
            rep = pr.report([path])
            outputs = []
            for extra in ([], ["--json"]):
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    self.assertEqual(pr.main([str(path)] + extra), 0)
                outputs.append(out.getvalue())
        self.assertEqual(rep["winners"], {"other": 1})
        self.assertEqual(rep["failures"], {"other": 1})
        self.assertEqual(rep["fast_turn"]["paths"], {"other": 1})
        self.assertEqual(rep["fast_turn"]["providers"], {"other": 1})
        self.assertEqual(list(rep["fast_turn"]["by_path"]), ["other"])
        table, as_json = outputs
        self.assertIn("winners: other 1", table)
        self.assertIn("failures: other 1", table)
        self.assertIn("fast_turn paths: other 1 · providers: other 1", table)
        self.assertEqual(json.loads(as_json)["failures"], {"other": 1})
        for text in outputs:
            for word in SENTINEL.split():
                self.assertNotIn(word.lower(), text.lower(), word)

    def test_s_window_and_each_transcript_against_its_own_item(self):
        import pipeline_report as pr

        log = ProbeLog()
        r = "run-w"
        log.rt(r, 1_000, "input_audio_buffer.speech_stopped", item_id="i1")
        log.rt(r, 1_400, "conversation.item.input_audio_transcription.completed", item_id="i1")
        log.rt(r, 30_500, "response.function_call_arguments.done", call_id="c1", name="quick_search")  # 29.5 s after S
        log.rt(r, 62_000, "response.function_call_arguments.done", call_id="c2", name="quick_search")  # 61 s: no S
        log.rt(r, 70_000, "input_audio_buffer.speech_stopped", item_id="i2")
        log.rt(r, 70_300, "input_audio_buffer.speech_stopped", item_id="i3")
        # i2's transcript lands after i3 stopped: its lag is from i2's own speech_stopped (800 ms), not i3's (500 ms).
        log.rt(r, 70_800, "conversation.item.input_audio_transcription.completed", item_id="i2")
        with tempfile.TemporaryDirectory() as tmp:
            rep = pr.report([log.write(Path(tmp) / "probe-boot-w.jsonl")])
        rows = rep["rows"]
        self.assertEqual(rep["lookups"], 2)
        self.assertEqual((rows["s_to_args"]["n"], rows["s_to_args"]["p50_ms"]), (1, 29_500.0))
        self.assertEqual((rows["transcript_lookup"]["n"], rows["transcript_lookup"]["p50_ms"]), (1, 400.0))
        self.assertEqual(rows["transcript_all"], {"n": 2, "p50_ms": 600.0, "p90_ms": 760.0})


# ------------------------------------------------------------------------------------------------- shared fixture

class FixtureTests(unittest.TestCase):
    def test_fixture_is_synthetic_and_well_formed(self):
        fx = fixture()
        self.assertEqual(fx["version"], 1)
        self.assertIs(fx["synthetic"], True)
        cases, matches, fresh = fx["cases"], fx["match_cases"], fx["freshness_cases"]
        self.assertTrue(70 <= len(cases) <= 100, len(cases))     # "about 80 synthetic utterances"

        # Every detector case: an utterance, a verdict, a reason or a confidence, and compound.
        ids = [c["id"] for c in cases]
        self.assertEqual(len(ids), len(set(ids)), "case ids are unique")
        for c in cases:
            where = c["id"]
            self.assertRegex(c["id"], r"^[a-z0-9]+(?:-[a-z0-9]+)*$", where)
            self.assertLessEqual(set(c), {"id", "utterance", "verdict", "confidence", "reason", "compound", "query", "cues",
                                          "needs", "pins"}, where)
            self.assertIsInstance(c["utterance"], str, where)
            self.assertTrue(0 < len(c["utterance"].strip()) <= 300, where)
            self.assertIn(c["verdict"], {"lookup", "skip"}, where)
            self.assertIsInstance(c["compound"], bool, where)
            if c["verdict"] == "lookup":
                self.assertIn(c.get("confidence"), {"medium", "high"}, where)
                self.assertNotIn("reason", c, where)
                self.assertIsInstance(c.get("query"), str, where)
                self.assertTrue(0 < len(c["query"]) <= 100, where)
                self.assertEqual(c["query"], " ".join(c["query"].split()).lower(), where)
                self.assertTrue(set(c.get("cues", [])) <= CUE_GROUPS and c.get("cues"), where)
                if c["compound"]:
                    self.assertGreaterEqual(len(c["cues"]), 2, where)
            else:
                self.assertIn(c.get("reason"), REASONS, where)
                self.assertNotIn("confidence", c, where)
                self.assertNotIn("query", c, where)
                self.assertFalse(c["compound"], where)
            if "needs" in c:
                # An app parser the pure detector cannot own claims the line; a test without it injects a stand-in.
                self.assertIn(c["needs"], APP_PARSERS, where)
                self.assertEqual((c["verdict"], c["reason"]), ("skip", c["needs"]), where)
            for pin in c.get("pins", []):
                self.assertRegex(pin, r"^(?:A\d+|B\d+|C|5\.\d+|leave-now-B)$", where)

        # Every reason the detector can give has a row.
        self.assertEqual({c["reason"] for c in cases if c["verdict"] == "skip"}, REASONS)
        self.assertGreaterEqual(sum(c["verdict"] == "lookup" for c in cases), 25)

        def utterances(**where):
            return [c for c in cases if all(c.get(k) == v for k, v in where.items())]

        # cloud-bridge critique B10: a fare search behind a site's form is an errand for do_task, never a quick lookup.
        b10 = [c for c in cases if c["utterance"] == "Flights to Warsaw on the 2nd"]
        self.assertEqual([(c["verdict"], c["reason"]) for c in b10], [("skip", "errand")])
        self.assertIn("B10", b10[0]["pins"])
        # A2: a long question is sent as its content words; still over 100 characters it is skipped.
        a2 = [c for c in cases if "A2" in c.get("pins", [])]
        self.assertTrue(any(c["verdict"] == "lookup" and len(c["utterance"]) > 60 and len(c["query"].split()) <= 12
                            for c in a2))
        self.assertTrue(any(c["verdict"] == "lookup" and len(c["query"].split()) == 12 for c in a2))
        self.assertTrue(any(c.get("reason") == "long" for c in a2))
        # A3: any "my" is personal (travel included); "near me" stays a lookup.
        a3 = [c for c in cases if "A3" in c.get("pins", [])]
        self.assertIn(("skip", "personal"), [(c["verdict"], c.get("reason")) for c in a3 if "my train" in c["utterance"]])
        self.assertTrue(any(c["verdict"] == "lookup" for c in a3 if "near me" in c["utterance"].lower()))
        # A6: private data is found on the raw text (before normalising erases "@", "+" and dashes); "£" is a cue.
        a6 = [c for c in cases if "A6" in c.get("pins", [])]
        private = [c["utterance"] for c in a6 if c.get("reason") == "private"]
        for needle in ("@example.com", " at example dot com", "+44 7700 900", "4111-1111-1111-1111", "PIN"):
            self.assertTrue(any(needle in u for u in private), needle)
        self.assertTrue(any(re.search(r"\d{6}", u) and "@" not in u and "+" not in u for u in private))
        cue_rows = [c["utterance"] for c in a6 if c["verdict"] == "lookup"]
        for needle in ("£", "quid", "pounds"):
            self.assertTrue(any(needle in u for u in cue_rows), needle)
        # C: other assistants' wake words and speech to a named person are side talk; a brand possessive is not.
        side = [c["utterance"].lower() for c in utterances(reason="side_talk")]
        for needle in ("hey siri", "alexa", "hey google", "hey meta", "sam,", "sarah's"):
            self.assertTrue(any(needle in u for u in side), needle)
        self.assertTrue(any("sainsbury's" in c["utterance"].lower() for c in utterances(verdict="lookup")))
        # C: a capitalised word before a comma, or after "hey", is side talk only when it is a person's name. An
        # acknowledgement or a misheard "Aster" ("Master", noted in ai_backend.py's transcription comments) is not.
        lookups = [c["utterance"] for c in utterances(verdict="lookup")]
        for opener in ("Cool, ", "Perfect, and ", "Master, ", "Hey Master, ", "Hi there, "):
            self.assertTrue(any(u.startswith(opener) for u in lookups), opener)
        # An app parser claims a line before an errand phrase is looked at.
        self.assertTrue(any("needs" in c and " go and " in f" {c['utterance'].lower()} " for c in cases))
        # leave-now B: travel time is not a cue.
        self.assertTrue(any(c["utterance"].lower().startswith("how long to get to") and c["verdict"] == "skip"
                            for c in cases))

        # §5.2's match examples (adopt, or miss with the reason).
        mids = [m["id"] for m in matches]
        self.assertEqual(len(mids), len(set(mids)))
        self.assertGreaterEqual(len(matches), 15)
        for m in matches:
            where = m["id"]
            self.assertLessEqual(set(m), {"id", "utterance", "model_query", "adopt", "miss", "compound", "spec_place",
                                          "spec_query", "pins"}, where)
            self.assertIsInstance(m["adopt"], bool, where)
            self.assertEqual("miss" in m, not m["adopt"], where)
            if not m["adopt"]:
                self.assertIn(m["miss"], MISS_REASONS, where)
            if "spec_place" in m:
                self.assertLessEqual(set(m["spec_place"]), {"city", "country"}, where)
        pairs = {(m["utterance"].lower(), m["model_query"]): m for m in matches}
        for utt, query, adopt in (("how much is a flat white at pret", "Pret flat white price", True),
                                  ("how much is a flat white at pret", "Costa flat white price", False),
                                  ("what time does the pret on oxford street close today", "Pret Oxford Street closing time", True),
                                  ("is the elizabeth line running ok", "Elizabeth line status", True),
                                  ("who won the arsenal game last night", "Arsenal result 23 October", True),
                                  ("who won the arsenal game last night", "Arsenal Chelsea result", False),
                                  ("weather in leeds and the next train there", "weather Leeds today", False)):
            self.assertIn((utt, query), pairs)
            self.assertIs(pairs[(utt, query)]["adopt"], adopt, (utt, query))
        self.assertTrue(any(m.get("spec_place") and m["adopt"] for m in matches))     # A3: the city the spec sent
        self.assertTrue(any("A3" in m.get("pins", []) and not m["adopt"] for m in matches))
        self.assertEqual({m["miss"] for m in matches if not m["adopt"]}, MISS_REASONS)
        # §5.2 rule 2: a number the model swapped in is never neutral. A day number is neutral only beside a month (when
        # he said a relative day), a year only when he said no year or the same one, and a number he said never is.
        for utt, query, adopt in (("is the 25 bus running today", "12 bus status", False),
                                  ("is the 25 bus running today", "25 bus status", True),
                                  ("how much is a zone travelcard today", "zone 1 travelcard price", False),
                                  ("how much was a pint in 1990", "pint price 2026", False),
                                  ("how much was a pint in 1990", "pint price 1990", True),
                                  ("who won the arsenal game last night", "Arsenal result 23", False),
                                  ("who won the arsenal game last night", "Arsenal result October 23rd", True)):
            self.assertIn((utt, query), pairs)
            self.assertEqual((pairs[(utt, query)]["adopt"], pairs[(utt, query)].get("miss")),
                             (adopt, None if adopt else "numbers"), (utt, query))
        # A number he said counts in reverse coverage even where it could be a day: the model dropping all three
        # bus numbers covers too little of what he asked.
        self.assertEqual(pairs[("are the 25, 73 and 205 buses running today", "bus status today")].get("miss"), "reverse")
        # A2: the model's words and numbers are explained by what the spec searched. A word, an alias form or a
        # number the keyword cut dropped ("railcard", "Pret", "3") explains nothing, even though he said it.
        cut = [m for m in matches if "spec_query" in m]
        self.assertGreaterEqual(len(cut), 3)
        for m in cut:
            self.assertFalse(m["adopt"], m["id"])
            self.assertTrue(any(w in m["utterance"].lower() and w not in m["spec_query"].split()
                                for w in m["model_query"].lower().split()), m["id"])
        self.assertEqual({m["miss"] for m in cut}, {"unexplained", "numbers"})

        # A7's three freshness classes (FastAnswerRules.freshnessClass), on queries.
        for f in fresh:
            self.assertEqual(set(f), {"query", "class"})
            self.assertIn(f["class"], FRESHNESS)
        classes = {f["query"]: f["class"] for f in fresh}
        self.assertEqual(classes.get("who won the arsenal game last night"), "news_live")
        self.assertEqual(classes.get("what time does boots close today"), "day_relative")
        self.assertEqual(classes.get("is the elizabeth line running ok"), "line_status")
        self.assertEqual(classes.get("how much is a flat white at pret"), "other")

        # Synthetic only: no secret, reserved example domains, the Ofcom drama range, the well-known test card.
        text = FIXTURE.read_text(encoding="utf-8")
        self.assertIsNotNone(SECRET_SCAN.search("sk-" + "a1B2" * 6), "the scan pattern catches a key-shaped string")
        self.assertIsNone(SECRET_SCAN.search(text))
        self.assertIsNone(URL.search(text))
        domains = EMAIL.findall(text)
        self.assertTrue(domains)
        self.assertLessEqual(set(domains), {"example.com"})
        everything = [c["utterance"] for c in cases] + [m["utterance"] for m in matches] + [m["model_query"] for m in matches]
        for line in everything:
            for run in DIGIT_RUN.findall(line):
                digits = re.sub(r"\D", "", run)
                if run.startswith("+") or (digits.startswith("0") and len(digits) >= 10):
                    self.assertRegex(digits, r"^(?:447700900\d{3}|07700900\d{3})$", line)
                elif len(digits) >= 13:
                    self.assertEqual(digits, "4111111111111111", line)


# ----------------------------------------------------------------------------------------- the Python port and R-I

def expected_verdict(case: dict) -> dict:
    if case["verdict"] == "lookup":
        return {"kind": "lookup", "confidence": case["confidence"], "compound": case["compound"],
                "query": case["query"], "cues": case["cues"]}
    return {"kind": "skip", "reason": case["reason"], "compound": False}


def got_verdict(v) -> dict:
    if v.kind == "lookup":
        return {"kind": "lookup", "confidence": v.confidence, "compound": v.compound, "query": v.query,
                "cues": list(v.cues)}
    return {"kind": "skip", "reason": v.reason, "compound": v.compound}


class PortParityTests(unittest.TestCase):
    def test_shared_fixture_parity(self):
        import spec_replay as sr

        rules = sr.load_rules(RULES)
        fx = fixture()
        plain = 0
        for case in fx["cases"]:
            if "needs" in case:
                # The pure port owns no app parser: a stand-in for it must win over every later step, cues included.
                stand_in = [lambda raw, reason=case["needs"]: reason]
                got = got_verdict(sr.classify(case["utterance"], rules, exclusions=stand_in))
            else:
                plain += 1
                got = got_verdict(sr.classify(case["utterance"], rules))
            self.assertEqual(got, expected_verdict(case), case["id"])
        self.assertGreaterEqual(plain, 80)
        for m in fx["match_cases"]:
            if "spec_query" in m:
                # The row's spec query is what the detector sends for that utterance (A2's keyword cut included).
                self.assertEqual(sr.classify(m["utterance"], rules).query, m["spec_query"], m["id"])
            got = sr.match(m["utterance"], m["model_query"], rules, compound=m.get("compound", False),
                           place=m.get("spec_place"), spec_query=m.get("spec_query"))
            self.assertEqual((got.adopt, got.reason), (m["adopt"], m.get("miss")), m["id"])
            self.assertTrue(0 <= got.reverse <= 100, m["id"])
        for f in fx["freshness_cases"]:
            self.assertEqual(sr.freshness_class(f["query"], rules), f["class"], f["query"])

    def test_audit_sees_swapped_numbers_and_unsearched_words(self):
        import spec_replay as sr

        rules = sr.load_rules(RULES)
        # R-I's audit (an adoption naming something he did not say) never takes a number for neutral just because a
        # day or a year could be one: a day number counts only beside a month, a year only when he said none or that one.
        for utterance, query, unsaid in (("is the 25 bus running today", "12 bus status", 1),
                                         ("how much is a zone travelcard today", "zone 1 travelcard price", 1),
                                         ("how much was a pint in 1990", "pint price 2026", 1),
                                         ("who won the arsenal game last night", "Arsenal result 23", 1),
                                         ("who won the arsenal game last night", "Arsenal result 23 October", 0),
                                         ("who won the arsenal game last night", "Arsenal result October 23rd", 0),
                                         ("how much is the iphone 17", "iPhone 17 price 2026", 0),
                                         ("how much was a pint in 1990", "pint price 1990", 0)):
            self.assertEqual(sr.unsaid_entities(utterance, query, rules), unsaid, (utterance, query))
        # A number relates only to itself: no stemming ("1990s"), no edit distance ("10000" / "10001").
        self.assertEqual([sr.related(a, b, rules) for a, b in (("1990s", "1990"), ("10000", "10001"), ("25", "25"),
                                                               ("buses", "bus"))], [False, False, True, True])
        # A2: a word he said that the keyword cut dropped was never searched, so the audit counts it too.
        line = next(c for c in fixture()["cases"] if c["id"] == "long-question-twelve-words")["utterance"]
        self.assertEqual(sr.unsaid_entities(line, "Kings Cross Edinburgh return Railcard price", rules), 1)
        self.assertEqual(sr.unsaid_entities(line, "Kings Cross Edinburgh return price", rules), 0)

    def test_rules_file_is_the_shared_contract(self):
        import spec_replay as sr

        raw = json.loads(RULES.read_text(encoding="utf-8"))
        self.assertEqual(raw["version"], 1)
        rules = sr.load_rules(RULES)
        # Every phrase is already in the detector's normal form, so Swift and Python compare the same strings.
        for key, phrases in sr.phrase_lists(raw):
            self.assertTrue(phrases, key)
            self.assertEqual(len(phrases), len(set(phrases)), f"{key} has duplicates")
            for phrase in phrases:
                self.assertEqual(sr.normalise(phrase), phrase, f"{key}: {phrase!r} is not normalised")
        self.assertEqual(raw["raw_price_cues"], ["£"])
        # The regular expressions are data too, compiled as they are by both ports (no named groups: ICU differs).
        self.assertEqual(set(raw["patterns"]), {"email", "spoken_email", "digit_run", "greeting_name", "leading_name",
                                                "possessive", "year", "day_number"})
        for name, pattern in raw["patterns"].items():
            self.assertNotIn("(?P", pattern, name)
            re.compile(pattern)
        # §5.1's nine cue groups; leave-now B: travel time is not a cue (a web search for it has no origin).
        self.assertEqual(list(raw["cue_groups"]), ["price", "hours", "sport", "news", "events", "travel", "markets",
                                                   "nearby", "weather_other"])
        travel = raw["cue_groups"]["travel"]
        self.assertNotIn("how long to get", travel)
        self.assertNotIn("how far", travel)
        # A7's three freshness classes, in precedence order.
        self.assertEqual(raw["freshness"]["order"], ["line_status", "news_live", "day_relative"])
        # A2's limits and §5.2's thresholds live in the file, not in either port.
        limits = raw["limits"]
        self.assertEqual((limits["keyword_over_chars"], limits["keyword_max_words"], limits["skip_over_chars"],
                          limits["query_max_chars"]), (60, 12, 100, 160))
        self.assertEqual((limits["reverse_min"], limits["reverse_min_compound"]), (0.5, 0.8))
        # A missing or broken file is an error for the replay (the app turns the feature off instead).
        with tempfile.TemporaryDirectory() as tmp:
            broken = Path(tmp) / "FastAnswerRules.json"
            broken.write_text('{"version": 1}', encoding="utf-8")
            with self.assertRaises(sr.RulesError):
                sr.load_rules(broken)
            with self.assertRaises(sr.RulesError):
                sr.load_rules(Path(tmp) / "missing.json")
        self.assertIsNotNone(rules)


CONV_ID = "5E1F0C2A-0000-4000-8000-00000000F00D"


def journal(tmp: Path, rows: list) -> Path:
    folder = tmp / "20261024-153000" / "Documents" / "conversations"
    folder.mkdir(parents=True)
    path = folder / "conv-20261024-153000-5e1f0c2a.jsonl"
    path.write_text("".join(json.dumps(r) + "\n" for r in rows) + '{"t": "you", "text": "torn', encoding="utf-8")
    return tmp / "20261024-153000"


class Journal:
    """Journal rows (the app's conversation journal JSONL shape) for one synthetic conversation."""

    def __init__(self) -> None:
        self.rows: list = [{"t": "header", "v": 1, "conversation": CONV_ID, "started": "2026-10-24T15:30:00.000Z",
                            "source": "live", "run": "run-j"}]
        self.seq = 0

    def you(self, text: str, item: str, **flags) -> None:
        self.seq += 1
        self.rows.append({"t": "you", "item": item, "addressed": True, "late": False, "side_talk": False, "text": text,
                          "seq": self.seq, **flags})

    def searched(self, item: str, *queries: str, dropped: bool = False) -> None:
        """The response that answered `item` made one quick_search call per query, in order."""
        rid = f"resp_{item}"
        calls = [f"call_{item}_{i}" for i in range(len(queries))]
        self.rows.append({"t": "response", "response": rid, "item": item, "status": "completed", "origin": "wearer",
                          "answered": True, "audio": True, "calls": calls})
        for call, query in zip(calls, queries):
            if dropped:
                self.rows.append({"t": "call", "name": "quick_search", "call": call, "response": rid,
                                  "args": {"query": query}, "dropped": "turn_detected"})
            else:
                self.rows.append({"t": "tool", "name": "quick_search", "call": call, "response": rid,
                                  "args": {"query": query}, "ok": True, "ms": 3800.0})


def bulk_journal(adopted: int = 0, fired_only: int = 0, searched_only: int = 0) -> list:
    """Lines that fire and are searched with an adopting query; lines that fire but are never searched; lines the
    model searched that never fire."""
    j = Journal()
    for i in range(adopted):
        j.you("What time does Boots close today?", f"a{i}")
        j.searched(f"a{i}", "Boots closing time")
    for i in range(fired_only):
        j.you("Is the Elizabeth line running OK?", f"f{i}")
    for i in range(searched_only):
        j.you("What's the capital of Portugal?", f"s{i}")
        j.searched(f"s{i}", "Portugal capital city")
    return j.rows


def synthetic_journal() -> list:
    j = Journal()
    rows, you, searched = j.rows, j.you, j.searched
    you("Aster, how much is a flat white at Pret?", "i1")                 # fired, searched, adopted
    searched("i1", "Pret flat white price")
    you("Who won the Arsenal game last night?", "i2")                     # fired, searched, miss unexplained
    searched("i2", "Arsenal Chelsea result")
    you("How do I poach an egg?", "i3")                                   # skip general
    you("Is the Elizabeth line running OK?", "i4")                        # fired, never searched
    you("What's the capital of Portugal?", "i5")                          # not fired, searched: miss none
    searched("i5", "Portugal capital city", dropped=True)
    you("[private]", "i6", private=True, len=24)                          # private: not replayed
    you("Is the Victoria line running?", "i7", late=True)                 # late transcript: fires nothing
    you("Hey Siri, what's the Arsenal score?", "i8", side_talk=True)       # skip side_talk
    you("Is the Jubilee line running?", "i9", side_talk=True)             # side talk the model declined, still fires
    you("What time does the Boots in Leeds close?", "i10")                # adopted, but only by a fuzzy name
    searched("i10", "Boots Leeks closing time")
    return rows


class ReplayTests(unittest.TestCase):
    WORDS = ("flat white", "Pret", "Arsenal", "Chelsea", "poach", "Elizabeth", "Portugal", "capital", "Victoria",
             "Siri", "Jubilee", "Boots", "Leeds", "Leeks", "egg", "price", "closing")

    def test_replay_counts_bars_and_splits(self):
        import spec_replay as sr

        with tempfile.TemporaryDirectory() as tmp:
            folder = journal(Path(tmp), synthetic_journal())
            rep = sr.replay([folder], sr.load_rules(RULES))
        self.assertEqual((rep["conversations"], rep["torn"]), (1, 1))
        self.assertEqual((rep["lines"], rep["private"], rep["memo"], rep["late"]), (8, 1, 0, 1))
        self.assertEqual((rep["fired"], rep["searched"], rep["fired_searched"]), (5, 4, 3))
        self.assertEqual((rep["adopted"], rep["wrong_entity"], rep["fired_side_talk"]), (2, 1, 1))
        self.assertEqual((rep["precision"], rep["recall"], rep["adoption"]), (0.6, 0.75, 0.5))
        self.assertEqual({k: v["verdict"] for k, v in rep["bars"].items()},
                         {"precision": "FAIL", "adoption": "PASS", "wrong_entity": "FAIL"})
        self.assertEqual(rep["misses"], {"none": 1, "unexplained": 1})
        self.assertEqual(rep["skips"], {"general": 1, "no_cue": 1, "side_talk": 1})
        self.assertEqual(sum(b["lines"] for b in rep["by_length"].values()), 8)
        self.assertEqual(sum(b["fired"] for b in rep["by_freshness"].values()), 5)
        self.assertEqual(rep["by_freshness"]["line_status"]["fired"], 2)
        self.assertEqual(rep["by_freshness"]["news_live"]["fired_searched"], 1)
        self.assertEqual(rep["by_length"]["le60"]["adopted"], 2)
        # With nothing to judge, the bars say NO DATA, never PASS.
        with tempfile.TemporaryDirectory() as tmp:
            empty = sr.replay([Path(tmp)], sr.load_rules(RULES))
        self.assertEqual({v["verdict"] for v in empty["bars"].values()}, {"NO DATA"})

    def test_bars_are_judged_on_exact_counts(self):
        import spec_replay as sr

        # A share under its bar fails even where two decimals would round it up to the bar, and the table cuts the
        # share to two decimals (never rounds it up), so a failing value never prints as the bar itself.
        for name, num, den, verdict, shown in (("precision", 23, 33, "FAIL", "0.69"),
                                               ("precision", 16, 23, "FAIL", "0.69"),
                                               ("precision", 39, 56, "FAIL", "0.69"),
                                               ("precision", 7, 10, "PASS", "0.70"),
                                               ("precision", 14, 20, "PASS", "0.70"),
                                               ("adoption", 50, 101, "FAIL", "0.49"),
                                               ("adoption", 1, 2, "PASS", "0.50"),
                                               ("adoption", 0, 0, "NO DATA", "-")):
            self.assertEqual(sr.bar_verdict(name, num, den), verdict, (name, num, den))
            self.assertEqual(sr.shown(num, den), shown, (name, num, den))
        # wrong_entity counts wrong adoptions out of the adoptions: any is a FAIL; no adoption is NO DATA.
        self.assertEqual([sr.bar_verdict("wrong_entity", n, d) for n, d in ((0, 5), (1, 5), (0, 0))],
                         ["PASS", "FAIL", "NO DATA"])
        # The replay judges its own counts the same way.
        rules = sr.load_rules(RULES)
        for counts, bar, num_den, verdict, shown in (
                ({"adopted": 23, "fired_only": 10}, "precision", (23, 33), "FAIL", "0.69"),
                ({"adopted": 7, "fired_only": 3}, "precision", (7, 10), "PASS", "0.70"),
                ({"adopted": 50, "searched_only": 51}, "adoption", (50, 101), "FAIL", "0.49")):
            with tempfile.TemporaryDirectory() as tmp:
                rep = sr.replay([journal(Path(tmp), bulk_journal(**counts))], rules)
            entry = rep["bars"][bar]
            self.assertEqual(((entry["num"], entry["den"]), entry["verdict"]), (num_den, verdict), counts)
            label = {"precision": "detector precision", "adoption": "adoption"}[bar]
            line = next(l for l in sr.render(rep).splitlines() if l.startswith(label + " "))
            self.assertRegex(line, rf"^{label}\s+{re.escape(shown)}\s+{entry['bar']:.2f}\s+{verdict}\s", counts)

    def test_replay_options_and_edges(self):
        import spec_replay as sr

        j = Journal()
        j.you("Aster, is Pret still open please?", "e1")              # named; the step-1 text is 18 characters
        j.searched("e1", "Costa opening hours", "Pret opening hours")  # the response's second query adopts
        j.you("Is there a pharmacy near me?", "e2")                   # not named
        j.searched("e2", "pharmacy near me London")                   # adopts only when the spec sent London
        j.you("[memo]", "e3", memo=True)                              # a memo line is never replayed
        rules = sr.load_rules(RULES)
        reps = {}
        for name, options in (("plain", {}), ("city", {"place": {"city": "London", "country": "GB"}}),
                              ("strict", {"strict": True})):
            with tempfile.TemporaryDirectory() as tmp:
                reps[name] = sr.replay([journal(Path(tmp), j.rows)], rules, **options)
            if name == "city":
                with tempfile.TemporaryDirectory() as tmp:
                    out = io.StringIO()
                    with contextlib.redirect_stdout(out):
                        sr.main([str(journal(Path(tmp), j.rows)), "--rules", str(RULES), "--json",
                                 "--city", "London", "--country", "GB"])
                self.assertEqual(json.loads(out.getvalue())["adopted"], 2)
        plain, city, strict = reps["plain"], reps["city"], reps["strict"]
        self.assertEqual((plain["lines"], plain["memo"]), (2, 1))
        self.assertEqual((plain["fired"], plain["searched"], plain["adopted"]), (2, 2, 1))
        self.assertEqual(plain["misses"], {"unexplained": 1})
        self.assertEqual((city["adopted"], city["misses"]), (2, {}))
        self.assertEqual((strict["fired"], strict["adopted"], strict["skips"]), (1, 1, {"strict_no_name": 1}))
        # The length split measures the step-1 text (his words without the name and politeness), not the raw line.
        self.assertEqual((plain["by_length"]["le30"]["lines"], plain["by_length"]["le60"]["lines"]), (2, 0))

    def test_replay_prints_counts_only(self):
        import spec_replay as sr

        with tempfile.TemporaryDirectory() as tmp:
            folder = journal(Path(tmp), synthetic_journal())
            outputs = []
            for extra in ([], ["--json"], ["--strict", "--city", "London"]):
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    self.assertEqual(sr.main([str(folder), "--rules", str(RULES)] + extra), 0)
                outputs.append(out.getvalue())
        for text in outputs:
            for word in self.WORDS:
                self.assertNotIn(word.lower(), text.lower(), word)
        self.assertIn("0.60", outputs[0])
        self.assertIn("skips: general 1 · no_cue 1 · side_talk 1", outputs[0])
        self.assertIn("misses: none 1 · unexplained 1", outputs[0])
        self.assertEqual(json.loads(outputs[1])["adopted"], 2)
        codes = set(re.findall(r"[A-Za-z_][A-Za-z_'-]*", " ".join(sr.PRINTED_CODES)))
        words = set(re.findall(r"[A-Za-z_][A-Za-z_'-]*", outputs[0] + outputs[2]))
        self.assertLessEqual(words - sr.PRINTED_WORDS - codes, set())

    def test_dump_stays_under_devicelogs(self):
        import spec_replay as sr

        with tempfile.TemporaryDirectory() as logs, tempfile.TemporaryDirectory() as elsewhere:
            root = Path(logs)
            pull = journal(root, synthetic_journal())
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                sr.main([str(pull), "--rules", str(RULES), "--dump"], devicelogs=root)
            dump = pull / "fast_replay.md"
            self.assertTrue(dump.is_file())
            self.assertIn("Pret", dump.read_text(encoding="utf-8"))   # local review copy: his words stay on this Mac
            self.assertNotIn("Pret", out.getvalue())
            # A journal outside the devicelogs folder: the dump still lands under it, in a fresh stamp folder.
            other = journal(Path(elsewhere), synthetic_journal())
            with contextlib.redirect_stdout(io.StringIO()):
                sr.main([str(other), "--rules", str(RULES), "--dump"], devicelogs=root)
            self.assertFalse((other / "fast_replay.md").exists())
            dumps = sorted(root.glob("*/fast_replay.md"))
            self.assertEqual(len(dumps), 2)
            for path in dumps:
                self.assertEqual(path.parent.parent.resolve(), root.resolve())


if __name__ == "__main__":
    unittest.main()
