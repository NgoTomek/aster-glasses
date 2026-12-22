#!/usr/bin/env python3
"""Unit tests for tools/voicebench/discretionbench.py (no network, no key, no call, no `say`).

Run: python3 -m unittest discover -s tools
"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "voicebench"))
import discretionbench as db  # noqa: E402


class VadSessionTests(unittest.TestCase):
    def test_arms_change_only_the_listening_fields(self):
        pinned = db.ai_backend.build_voice_session("mini", "server300")
        for name, cfg in db.VAD_ARMS.items():
            s = db.vad_session(cfg)
            td = s["audio"]["input"]["turn_detection"]
            self.assertEqual(td["threshold"], cfg["threshold"], name)
            self.assertFalse(td["create_response"], "VAD arms never create replies")
            self.assertEqual(td["silence_duration_ms"], cfg.get("silence_ms", 300))
            nr = s["audio"]["input"]["noise_reduction"]
            self.assertEqual(nr, {"type": cfg["noise_reduction"]} if cfg["noise_reduction"] else None)
            self.assertEqual(s["instructions"], pinned["instructions"], "the pinned prompt is unchanged")
            self.assertEqual(s["tools"], pinned["tools"])
        # The pinned session itself was not mutated.
        self.assertEqual(db.ai_backend.build_voice_session("mini", "server300")["audio"]["input"]["turn_detection"]["threshold"], 0.5)

    def test_quiet_line_matches_the_phone(self):
        swift = (Path(__file__).resolve().parent.parent / "ios" / "AsterPocket" / "Conversation" / "Logic"
                 / "DiscretionPolicy.swift").read_text(encoding="utf-8")
        self.assertIn(f'static let quietContextLine = "{db.QUIET_LINE}"', swift)
        self.assertIn('when the context says "Output: lens only"', db.ai_backend.VOICE_DISCRETION)


class AnalysisTests(unittest.TestCase):
    def test_analyse_vad_counts_turns_words_and_false_starts(self):
        def ev(t, typ, **kw):
            return {"t_ms": t, "type": typ, "dir": "in", "ev": {"type": typ, **kw}}
        res = {"played": [
            {"label": "whisper-1", "voice": "Whisper", "rms_dbfs": -42.0, "t_start": 1000.0, "t_end": 3000.0,
             "text": "Aster, what's the weather tomorrow?", "expect": ["weather", "tomorrow"]},
            {"label": "soft-2", "voice": "Samantha", "rms_dbfs": -42.0, "t_start": 6000.0, "t_end": 8000.0,
             "text": "Remind me what time the train leaves.", "expect": ["remind", "time", "train", "leaves"]},
        ], "events": [
            ev(1100, "input_audio_buffer.speech_started", item_id="i1"),
            ev(2000, "input_audio_buffer.speech_started", item_id="i2"),
            ev(3500, "input_audio_buffer.speech_stopped", item_id="i2"),
            ev(3600, "conversation.item.input_audio_transcription.completed", item_id="i1", transcript="Aster, what"),
            ev(3700, "conversation.item.input_audio_transcription.completed", item_id="i2", transcript="the weather tomorrow?"),
            ev(5000, "input_audio_buffer.speech_started", item_id="noise"),
        ]}
        out = db.analyse_vad(res)
        w, s = out["rows"]
        self.assertTrue(w["detected"])
        self.assertEqual(w["turns"], 2, "a split whisper is visible")
        self.assertEqual(w["vad_stop_ms"], 500.0)
        self.assertEqual(w["content_words"], "2/2")
        self.assertTrue(w["aster_heard"])
        self.assertFalse(s["detected"])
        self.assertEqual(s["content_words"], "0/4")
        self.assertEqual(out["false_starts"], [5000])

    def test_analyse_replies_text_versus_audio(self):
        res = {"events": [
            {"t_ms": 10, "type": "response.done", "ev": {"response": {"id": "r1", "status": "completed", "output": [
                {"type": "message", "content": [{"type": "output_text", "text": "Canberra."}]}]}}},
            {"t_ms": 20, "type": "output_audio_buffer.started", "ev": {"response_id": "r2"}},
            {"t_ms": 30, "type": "response.done", "ev": {"response": {"id": "r2", "status": "completed", "output": [
                {"type": "message", "content": [{"type": "output_audio", "transcript": "Yes, it's a fruit."}]},
                {"type": "function_call", "name": "show_card"}]}}},
        ]}
        r1, r2 = db.analyse_replies(res)
        self.assertEqual((r1["items"], r1["text"], r1["audio_buffer_started"]), (["output_text"], "Canberra.", False))
        self.assertEqual(r2["items"], ["output_audio", "function_call:show_card"])
        self.assertTrue(r2["audio_buffer_started"])
        self.assertEqual(r2["words"], 4)


class LedgerTests(unittest.TestCase):
    def test_ledger_accumulates(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "ledger.json"
            path.write_text(json.dumps({"budget": "test", "cap_seconds": 300, "session_seconds": 0.0,
                                        "est_cost_usd": 0.0, "calls": []}))
            db.ledger_add(path, {"arm": "V1", "session_seconds": 29.5, "est_cost_usd": 0.0})
            data = db.ledger_add(path, {"arm": "Q", "session_seconds": 20.25, "est_cost_usd": 0.01})
            self.assertEqual(data["session_seconds"], 49.75)
            self.assertEqual(len(data["calls"]), 2)
            self.assertEqual(db.ledger_read(Path(d) / "missing.json")["session_seconds"], 0.0)


if __name__ == "__main__":
    unittest.main()
