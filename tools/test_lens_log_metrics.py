"""Tests for tools/lens_log_metrics.py (STABILITY_SPEC section 6.4). Standard library only."""
import io
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lens_log_metrics as llm  # noqa: E402


def row(ev, t, **data):
    return {"ev": ev, "mono_ns": int(t * 1e9), "data": data}


def sent(t, frame_id, cls="micTruth", why=None):
    d = {"frame_id": frame_id, "cls": cls, "ok": True}
    if why:
        d["why"] = why
    return row("card_sent", t, **d)


class M2MetricsTests(unittest.TestCase):
    """Patch M2 V14: the card_sent v2 fields and the new lens / picture events."""

    def test_old_log_has_no_v2_rows(self):
        m = llm.metrics([sent(0.0, "state:listening", why="mic")])
        self.assertIsNone(m["v2_screens"])
        self.assertIsNone(m["same_text_resends"])
        self.assertEqual(m["cards_kept"], 0)

    def test_v2_fields_and_events(self):
        def v2(t, fid, screen, h, photo="none", caps=0, why="content"):
            r = sent(t, fid, "content", why=why)
            r["data"].update({"v2_screen": screen, "v2_groups": ["hero"], "text_hash": h, "photo": photo,
                              "captions_n": caps, "mode": "still"})
            return r
        rows = [
            v2(0.0, "a_1", "answer", "aaaa1111"), v2(1.0, "a_1", "answer", "aaaa1111", why="rail"),
            v2(2.0, "state:listening", "captions", "bbbb2222", caps=3), v2(3.0, "a_2", "picture", "cccc3333", photo="ready"),
            v2(4.0, "a_2", "picture", "cccc3333", photo="ready", why="mode"),
            row("lens_text_cut", 4.1, v2=True), row("lens_text_cut", 4.2),
            row("lens_card_kept", 4.3, heard=False), row("picture_image", 4.4, ok=True),
            row("picture_image", 4.5, ok=False, error="logo_suspect"), row("lens_picture", 4.6, phase="not_found"),
        ]
        m = llm.metrics(rows)
        self.assertEqual(m["v2_screens"], {"answer": 2, "captions": 1, "picture": 2})
        self.assertEqual(m["same_text_resends"], 2)
        self.assertEqual(m["photo_frames"], 2)
        self.assertEqual(m["caption_frames"], 1)
        self.assertEqual(m["v2_text_cuts"], 1)
        self.assertEqual(m["text_cuts"], 2)
        self.assertEqual(m["mode_sends"], 1)
        self.assertEqual(m["cards_kept"], 1)
        self.assertEqual(m["pictures_shown"], 1)
        self.assertEqual(m["picture_misses"], 1)


class MetricsTests(unittest.TestCase):
    def test_run3_shapes(self):
        # Run 3 pattern: duplicate connecting, banner -> listening -> card, speaking flap.
        rows = [
            sent(0.0, "state:connecting"), row("card_replaced", 0.6, on_screen_ms=600), sent(0.6, "state:connecting"),
            row("card_replaced", 1.0, on_screen_ms=400), sent(1.0, "state:working_card", "content"),
            row("card_replaced", 4.0, on_screen_ms=3000), sent(4.0, "state:listening"),
            row("card_replaced", 4.8, on_screen_ms=800), sent(4.8, "a_card1", "content"),
            row("card_replaced", 6.0, on_screen_ms=1200), sent(6.0, "state:speaking"),
            row("card_replaced", 8.0, on_screen_ms=2000), sent(8.0, "state:listening"),
            row("card_replaced", 8.6, on_screen_ms=600), sent(8.6, "state:speaking"),
        ]
        m = llm.metrics(rows)
        self.assertEqual(m["sends"], 8)
        self.assertEqual(m["identical_resends"], 1)
        self.assertEqual(m["banner_gaps"], 1)
        self.assertEqual(m["speaking_flaps"], 1)
        self.assertEqual(m["cards_shown"], 1)
        self.assertEqual(m["mic_sends"], 6)
        self.assertEqual(m["content_sends"], 2)
        self.assertEqual(m["short_frames_all"], 3)

    def test_new_log_why_and_exclusions(self):
        rows = [
            sent(0.0, "state:listening", why="mic"),
            row("card_replaced", 0.3, on_screen_ms=300), sent(0.3, "state:speaking", why="stop_entry"),
            row("card_replaced", 2.0, on_screen_ms=1700), sent(2.0, "state:listening", why="rail"),
            row("card_replaced", 2.5, on_screen_ms=500), sent(2.5, "state:thinking", "cosmetic", why="entry"),
            row("lens_send_skipped", 2.6, why="identical_onscreen"),
            row("lens_send_skipped", 2.7, why="cosmetic_short"),
            row("card_fallback", 3.0, built=True), row("card_missing", 3.1), row("lens_text_cut", 3.2),
            row("speaking_hold", 3.3, phase="bridge"),
        ]
        m = llm.metrics(rows)
        self.assertEqual(m["stop_entry_sends"], 1)
        self.assertEqual(m["rail_sends"], 1)
        self.assertEqual(m["cosmetic_sends"], 1)
        self.assertEqual(m["min_on_screen_ms"], 1700.0, "mic / stop entry / entry replacements excluded")
        self.assertEqual(m["min_on_screen_ms_all"], 300.0)
        self.assertEqual(m["short_frames"], 0)
        self.assertEqual(m["skipped_identical"], 1)
        self.assertEqual(m["skipped_cosmetic_short"], 1)
        self.assertEqual((m["card_fallbacks"], m["cards_missing"], m["text_cuts"], m["speaking_bridges"]), (1, 1, 1, 1))

    def test_window(self):
        rows = [sent(1.0, "state:listening"), sent(5.0, "state:speaking"), sent(9.0, "state:listening")]
        self.assertEqual(llm.metrics(rows, start=4, end=10)["sends"], 2)

    def test_failed_sends_are_not_counted(self):
        rows = [row("card_sent", 1.0, frame_id="state:listening", cls="micTruth", ok=False)]
        self.assertEqual(llm.metrics(rows)["sends"], 0)


class RailTests(unittest.TestCase):
    def test_spec_widths(self):
        def one(word, buttons, quiet=False):
            return round(llm.rail_widths(word, buttons, quiet)[0])
        self.assertEqual(one("Listening", ["pause"]), 510)
        self.assertEqual(one("Mic off", ["talk"]), 396)
        self.assertEqual(one("Listening", ["pause", "quiet"]), 703)
        self.assertEqual(one("Working", ["hide", "cancel"]), 654)

    def test_every_button_row_fits(self):
        for word, buttons, quiet in llm.CATALOGUE:
            self.assertLessEqual(llm.rail_widths(word, buttons, quiet)[1], llm.RAIL_MAX, (word, buttons))

    def test_print_rails(self):
        out = io.StringIO()
        llm.print_rails(out)
        self.assertIn("Listening · Pause · Quiet", out.getvalue())
        self.assertNotIn("TOO WIDE", out.getvalue())


class FixtureTests(unittest.TestCase):
    def test_extract_has_no_text(self):
        rows = [
            row("conv_state", 10.0, **{"from": "off", "to": "connecting"}),
            row("rt_server", 11.0, type="input_audio_buffer.speech_started"),
            row("rt_server", 11.5, type="conversation.item.input_audio_transcription.completed", transcript="secret words"),
            row("playout_drained", 12.0, drained_ns=int(11.9e9)),
            row("quick_result", 13.0, fact=True, facts=2, sources=1, image=False, answer="secret answer"),
        ]
        fx = llm.extract_fixture(rows)
        kinds = [e["kind"] for e in fx["events"]]
        self.assertEqual(kinds, ["state", "speech_started", "drained", "quick_result"])
        self.assertAlmostEqual(fx["events"][2]["drained_s"], 1.9, places=3)
        self.assertNotIn("secret", json.dumps(fx))

    def test_cli_writes_fixture(self):
        with tempfile.TemporaryDirectory() as d:
            log = os.path.join(d, "probe.jsonl")
            with open(log, "w") as f:
                f.write(json.dumps(row("conv_state", 1.0, to="listening")) + "\n")
            out = os.path.join(d, "fx.json")
            self.assertEqual(llm.main([log, "--extract-fixture", out]), 0)
            with open(out) as f:
                self.assertEqual(json.load(f)["events"][0]["to"], "listening")


if __name__ == "__main__":
    unittest.main()
