#!/usr/bin/env python3
"""Unit tests for analyze_probe.py using synthetic ProbeLog JSONL.

Run: python3 -m unittest tools/test_analyze_probe.py   (or python3 tools/test_analyze_probe.py)

The synthetic logs mimic the record shape written by ProbeLog.swift. They
test the analyzer's logic only; they say nothing about real hardware.
"""

from __future__ import annotations

import argparse
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import analyze_probe as ap  # noqa: E402

MS = 1_000_000
GLASSES_HFP = {"portType": "BluetoothHFP", "portName": "Ray-Ban Display", "uid": "aa"}
GLASSES_A2DP = {"portType": "BluetoothA2DPOutput", "portName": "Ray-Ban Display", "uid": "ab"}
BUILTIN_MIC = {"portType": "MicrophoneBuiltIn", "portName": "iPhone Microphone", "uid": "m"}


def route(inputs, outputs):
    return {"inputs": inputs, "outputs": outputs, "category": "AVAudioSessionCategoryPlayAndRecord",
            "mode": "AVAudioSessionModeDefault", "sampleRate": 16000, "ioBufferDuration": 0.01,
            "inputNumberOfChannels": 1, "outputNumberOfChannels": 1, "monoNs": 0}


class LogBuilder:
    """Builds one run of records with a controllable monotonic clock (ms)."""

    def __init__(self, run="run-1", cfg="C1", vad="server500"):
        self.run = run
        self.cfg = cfg
        self.vad = vad
        self.seq = 0
        self.now_ms = 1000.0
        self.raw_offset_ms = 0.0
        self.item = None
        self.step = None
        self.lines = []
        self.emit("header", {"header": {"phoneModel": "iPhone14,2", "osVersion": "iOS 26.0", "appVersion": "0.1",
                                        "appBuild": "1", "datSdkVersion": "1.0.0", "webrtcVersion": "154.0.0",
                                        "audioConfig": cfg, "vad": vad, "model": "mini", "voiceProcessing": True,
                                        "metaAIAppVersion": "", "glassesFirmware": "", "datGlassesAppVersion": "",
                                        "baseURLHost": "example", "notes": ""}})

    def advance(self, ms):
        self.now_ms += ms
        return self

    def sleep(self, ms):
        """Device asleep: raw clock advances, uptime does not."""
        self.raw_offset_ms += ms
        return self

    def emit(self, ev, data=None, at_ms=None):
        self.seq += 1
        t = self.now_ms if at_ms is None else at_ms
        rec = {"seq": self.seq, "run": self.run, "cfg": self.cfg, "ev": ev,
               "mono_ns": int(t * MS), "mono_raw_ns": int((t + self.raw_offset_ms) * MS),
               "wall": "2026-10-01T00:00:00.000Z", "data": data or {}}
        if self.item is not None:
            rec["item"] = self.item
        if self.step is not None:
            rec["step"] = self.step
        self.lines.append(json.dumps(rec))
        return self

    def rt(self, typ, **extra):
        data = {"type": typ, "rx_ns": int(self.now_ms * MS)}
        data.update(extra)
        return self.emit("rt_server", data)

    def step_to(self, step, item, rte=None):
        self.item, self.step = item, step
        data = {"step": step, "item": item, "title": step}
        if rte is not None:
            data["route"] = rte
        return self.emit("probe_step", data)

    def verdict(self, name, value):
        return self.emit("verdict", {"verdict": name, "value": value, "step": self.step})

    def turn(self, eos_to_audio_ms=800, speak_ms=1500, transcript=True):
        self.rt(ap.RT_SPEECH_STARTED).advance(speak_ms)
        self.rt(ap.RT_SPEECH_STOPPED)
        stopped = self.now_ms
        self.advance(100).rt(ap.RT_RESPONSE_CREATED)
        if transcript:
            self.rt(ap.RT_TRANSCRIPT_DONE)
        self.now_ms = stopped + eos_to_audio_ms
        self.rt(ap.RT_OUT_STARTED)
        self.emit("audio_levels", {"input": 0.001, "output": 0.2})
        self.advance(1200).rt(ap.RT_OUT_STOPPED).rt(ap.RT_RESPONSE_DONE, status="completed")
        self.emit("audio_levels", {"input": 0.001, "output": 0.0})
        return self.advance(300)

    def card(self, nonce, seen_after_ms=1500, ok=True):
        self.emit("card_sent", {"nonce": nonce, "card": "reply"})
        sent = self.now_ms
        self.advance(40)
        self.emit("card_send_ok" if ok else "card_send_err", {"nonce": nonce, "ms": 40.0})
        if seen_after_ms is not None and ok:
            self.now_ms = sent + seen_after_ms
            self.emit("card_seen_click", {"button": "seen", "nonce": nonce, "since_send_ms": float(seen_after_ms)})
        return self.advance(100)

    def write(self, directory):
        path = os.path.join(directory, f"{self.run}.jsonl")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(self.lines) + "\n")
        return path


def opts(**kw):
    ns = argparse.Namespace(acoustic=None, json=False, level_threshold=0.02, seen_window_s=10.0)
    for k, v in kw.items():
        setattr(ns, k, v)
    return ns


def full_passing_run(builder=None):
    b = builder or LogBuilder()
    hfp = route([GLASSES_HFP], [GLASSES_HFP])
    b.emit("probe_run_begin", {"steps": 19})
    b.emit("probe_heartbeat", {"n": 1, "interval_s": 5.0, "app_state": "active", "protected_data": True})
    b.emit("rt_connect_begin", {"vad": "server500"})
    b.emit("rt_answer", {"call_id": "call_1"})
    # item 1
    b.step_to("1a", 1, hfp)
    b.emit("audio_levels", {"input": 0.3, "output": 0.0})
    b.turn()
    b.verdict("heard_in_glasses", True)
    b.step_to("1b", 1, hfp).turn().verdict("phone_mic_covered", True).verdict("heard_in_glasses", True)
    # item 2
    b.step_to("2", 2, hfp).turn().verdict("heard_in_glasses", True).verdict("heard_from_phone_speaker", False)
    # item 3
    b.step_to("3", 3, hfp)
    b.emit("tool_call", {"name": "show_card", "call_id": "fc1", "args_len": 40})
    b.card("n3", seen_after_ms=2000).turn().verdict("card_visible", True).verdict("call_screen_visible", False)
    # item 4
    b.step_to("4", 4, hfp).turn().verdict("heard_in_glasses", True)
    # item 5a: barge-in during output
    b.step_to("5a", 5, hfp)
    b.rt(ap.RT_SPEECH_STARTED).advance(1000).rt(ap.RT_SPEECH_STOPPED).advance(600).rt(ap.RT_OUT_STARTED)
    b.advance(2000).rt(ap.RT_SPEECH_STARTED).advance(250).rt(ap.RT_OUT_CLEARED)
    b.rt(ap.RT_RESPONSE_DONE, status="cancelled").advance(800).rt(ap.RT_SPEECH_STOPPED)
    b.verdict("reply_stopped", True).verdict("heard_in_glasses", True)
    # item 5b: Stop click
    b.step_to("5b", 5, hfp)
    b.rt(ap.RT_SPEECH_STARTED).advance(1000).rt(ap.RT_SPEECH_STOPPED).advance(600).rt(ap.RT_OUT_STARTED)
    b.emit("audio_levels", {"input": 0.0, "output": 0.3})
    b.advance(3000).emit("lens_click", {"button": "stop", "nonce": "x"})
    b.advance(5).emit("rt_send", {"type": "response.cancel", "ok": True})
    b.emit("rt_send", {"type": "output_audio_buffer.clear", "ok": True})
    b.advance(120).rt(ap.RT_OUT_CLEARED)
    b.advance(30).emit("audio_levels", {"input": 0.0, "output": 0.001})
    b.verdict("reply_stopped", True).verdict("card_visible", True)
    # item 5c: pause/resume
    b.step_to("5c", 5, hfp)
    b.emit("lens_click", {"button": "pause", "nonce": "y"}).emit("rt_paused", {"paused": True})
    b.advance(5000).emit("rt_paused", {"paused": False}).advance(500).turn()
    b.verdict("replied_while_paused", False).verdict("heard_in_glasses", True)
    # item 6: burst while speaking
    b.step_to("6", 6, hfp)
    b.rt(ap.RT_SPEECH_STARTED).advance(500).rt(ap.RT_OUT_STARTED)
    b.emit("probe_card_burst_begin", {"planned": 3})
    for i in range(1, 4):
        b.card(f"b{i}", seen_after_ms=1200)
        b.emit("probe_card_result", {"index": i, "nonce": f"b{i}", "ok": True, "superseded": False, "send_ms": 40.0})
        b.advance(1700)
    b.emit("probe_card_burst_end", {"sent": 3, "ok": 3})
    b.verdict("call_screen_visible", False).verdict("card_visible", True)
    # item 7: locked; one step per minute, heartbeats every 5 s
    for step in ap.ITEM7_STEPS:
        b.step_to(step, 7, hfp)
        b.emit("app_lifecycle", {"event": "protected_data_unavailable", "app_state": "background", "protected_data": False})
        for n in range(3):
            b.emit("probe_heartbeat", {"n": n, "interval_s": 5.0, "app_state": "background", "protected_data": False})
            b.advance(5000)
        b.turn()
        b.card(f"l{step}", seen_after_ms=2500)
    # item 8: 20 turns, latency 500..1450 ms
    b.step_to("8", 8, hfp)
    b.emit("marker_chirp", {"play_ok": True, "freq_hz": 1000.0})
    for i in range(20):
        b.turn(eos_to_audio_ms=500 + 50 * i)
    b.emit("probe_run_end", {})
    return b


class PercentileTests(unittest.TestCase):
    def test_median_and_p90_interpolate(self):
        values = [float(v) for v in range(1, 11)]  # 1..10
        self.assertAlmostEqual(ap.percentile(values, 50), 5.5)
        self.assertAlmostEqual(ap.percentile(values, 90), 9.1)

    def test_empty_and_single(self):
        self.assertIsNone(ap.percentile([], 50))
        self.assertEqual(ap.percentile([7.0], 90), 7.0)


class AnalyzerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()

    def analyze(self, builder, **kw):
        path = builder.write(self.tmp.name)
        runs = ap.load_runs([path])
        report = ap.analyze(runs, opts(**kw))
        return report, {i["item"]: i for i in report["runs"][0]["items"]}

    def test_full_passing_run_passes_every_item(self):
        report, items = self.analyze(full_passing_run())
        for n in range(1, 9):
            self.assertEqual(items[n]["status"], "PASS", f"item {n}: {json.dumps(items[n], indent=1)}")
        self.assertEqual(items[6]["flags"], [])

    def test_item8_latency_median_p90_from_events(self):
        _, items = self.analyze(full_passing_run())
        metrics = items[8]["metrics"]
        key = "eos_to_first_output_audio_ms[events]"
        self.assertEqual(metrics[key]["n"], 20)
        # 500, 550, ..., 1450 -> median 975, p90 1355
        self.assertAlmostEqual(metrics[key]["median_ms"], 975.0, places=3)
        self.assertAlmostEqual(metrics[key]["p90_ms"], 1355.0, places=3)

    def test_turn_timing_preferred_over_raw_events(self):
        b = LogBuilder()
        b.step_to("8", 8)
        b.turn(eos_to_audio_ms=900)
        b.emit("turn_timing", {"index": 1, "speechStoppedNs": 10_000 * MS, "firstAudioNs": 10_400 * MS})
        _, items = self.analyze(b)
        metrics = items[8]["metrics"]
        self.assertIn("eos_to_first_output_audio_ms[turn_timing]", metrics)
        self.assertAlmostEqual(metrics["eos_to_first_output_audio_ms[turn_timing]"]["median_ms"], 400.0)

    def test_turn_timing_nested_payload(self):
        b = LogBuilder()
        b.step_to("8", 8)
        b.emit("turn_timing", {"timing": {"index": 1, "finalTranscriptNs": 5_000 * MS, "firstAudioNs": 5_750 * MS}})
        _, items = self.analyze(b)
        self.assertAlmostEqual(items[8]["metrics"]["eos_to_first_output_audio_ms[turn_timing]"]["median_ms"], 750.0)

    def test_stop_click_latency(self):
        _, items = self.analyze(full_passing_run())
        m = items[5]["metrics"]
        self.assertAlmostEqual(m["5b_click_to_output_cleared_ms"]["median_ms"], 125.0)
        self.assertAlmostEqual(m["5b_click_to_output_level_silent_ms"]["median_ms"], 155.0)
        self.assertAlmostEqual(m["5b_click_to_cancel_sent_ms"]["median_ms"], 5.0)
        self.assertAlmostEqual(m["5a_bargein_to_output_end_ms"]["median_ms"], 250.0)

    def test_hud_blanked_signature(self):
        b = LogBuilder()
        hfp = route([GLASSES_HFP], [GLASSES_HFP])
        b.step_to("6", 6, hfp)
        b.rt(ap.RT_SPEECH_STARTED).advance(300).rt(ap.RT_OUT_STARTED)
        for i in range(3):
            b.card(f"h{i}", seen_after_ms=None)
            b.emit("probe_card_result", {"index": i, "nonce": f"h{i}", "ok": True, "superseded": False, "send_ms": 40.0})
            b.advance(3000)
        b.verdict("call_screen_visible", True)
        _, items = self.analyze(b)
        self.assertEqual(items[6]["status"], "FAIL")
        self.assertIn("hud_blanked_by_hfp", items[6]["flags"])

    def test_no_hud_flag_on_a2dp_route(self):
        b = LogBuilder(cfg="C4")
        b.step_to("6", 6, route([BUILTIN_MIC], [GLASSES_A2DP]))
        b.card("a1", seen_after_ms=None)
        b.emit("probe_card_result", {"index": 1, "nonce": "a1", "ok": True, "superseded": False, "send_ms": 40.0})
        b.verdict("call_screen_visible", True)
        _, items = self.analyze(b)
        self.assertEqual(items[6]["status"], "FAIL")
        self.assertEqual(items[6]["flags"], [])

    def test_seen_click_outside_window_does_not_count(self):
        b = LogBuilder()
        b.step_to("3", 3, route([GLASSES_HFP], [GLASSES_HFP]))
        b.emit("tool_call", {"name": "show_card", "call_id": "c"})
        b.card("late", seen_after_ms=15_000)
        b.verdict("card_visible", True)
        _, items = self.analyze(b)
        self.assertEqual(items[3]["status"], "FAIL")
        _, items = self.analyze(b, seen_window_s=20.0)
        self.assertEqual(items[3]["status"], "PASS")

    def test_done_click_on_a_model_card_counts_for_item3(self):
        # Model cards carry no "I see it" button: a pinch on their Done is the render evidence.
        b = LogBuilder()
        b.step_to("3", 3, route([GLASSES_HFP], [GLASSES_HFP]))
        b.emit("tool_call", {"name": "show_card", "call_id": "c"})
        b.card("m1", seen_after_ms=None)
        b.emit("lens_click", {"action": "done", "frame_id": "c_ab12", "nonce": "m1", "since_send_ms": 2500.0})
        b.verdict("card_visible", True)
        _, items = self.analyze(b)
        self.assertEqual(items[3]["status"], "PASS")

    def test_click_on_a_state_frame_does_not_count_for_item3(self):
        b = LogBuilder()
        b.step_to("3", 3, route([GLASSES_HFP], [GLASSES_HFP]))
        b.emit("tool_call", {"name": "show_card", "call_id": "c"})
        b.card("m2", seen_after_ms=None)
        b.emit("lens_click", {"action": "pause", "frame_id": "state:listening", "nonce": "m2", "since_send_ms": 900.0})
        b.verdict("card_visible", True)
        _, items = self.analyze(b)
        self.assertEqual(items[3]["status"], "FAIL")

    def test_response_while_paused_fails_5c(self):
        b = LogBuilder()
        b.step_to("5c", 5)
        b.emit("rt_paused", {"paused": True}).advance(1000)
        b.rt(ap.RT_RESPONSE_CREATED).advance(1000)
        b.emit("rt_paused", {"paused": False})
        b.verdict("replied_while_paused", False)
        _, items = self.analyze(b)
        self.assertEqual(items[5]["status"], "FAIL")
        check = [c for c in items[5]["checks"] if c["name"].startswith("5c: no response")][0]
        self.assertFalse(check["ok"])

    def test_wrong_input_route_fails_item1(self):
        b = LogBuilder(cfg="C1")
        b.step_to("1a", 1, route([BUILTIN_MIC], [GLASSES_A2DP])).turn()
        b.step_to("1b", 1, route([BUILTIN_MIC], [GLASSES_A2DP])).turn().verdict("phone_mic_covered", True)
        _, items = self.analyze(b)
        self.assertEqual(items[1]["status"], "FAIL")

    def test_operator_verdict_failure(self):
        b = LogBuilder()
        b.step_to("2", 2, route([GLASSES_HFP], [GLASSES_HFP])).turn()
        b.verdict("heard_in_glasses", True).verdict("heard_from_phone_speaker", True)
        _, items = self.analyze(b)
        self.assertEqual(items[2]["status"], "FAIL")

    def test_missing_verdict_is_inconclusive_not_pass(self):
        b = LogBuilder()
        b.step_to("2", 2, route([GLASSES_HFP], [GLASSES_HFP])).turn()
        _, items = self.analyze(b)
        self.assertEqual(items[2]["status"], "INCONCLUSIVE")

    def test_items_without_records_are_not_run(self):
        b = LogBuilder()
        b.step_to("2", 2, route([GLASSES_HFP], [GLASSES_HFP])).turn()
        _, items = self.analyze(b)
        for n in (1, 3, 4, 5, 6, 7, 8):
            self.assertEqual(items[n]["status"], "NOT RUN")

    def test_reconnect_breaks_same_session(self):
        b = LogBuilder()
        b.step_to("3", 3).turn()
        b.step_to("4", 4).emit("rt_connect_begin", {}).emit("rt_answer", {"call_id": "call_2"}).turn()
        _, items = self.analyze(b)
        check = [c for c in items[4]["checks"] if c["name"].startswith("same session")][0]
        self.assertFalse(check["ok"])
        self.assertEqual(items[4]["status"], "FAIL")

    def test_item7_heartbeat_gap_is_first_failure(self):
        b = LogBuilder()
        b.step_to("7w5", 7)
        b.emit("probe_heartbeat", {"n": 1, "interval_s": 5.0, "app_state": "background", "protected_data": False})
        b.sleep(60_000).advance(5)  # 60 s asleep: raw clock jumps, uptime barely moves
        b.emit("probe_heartbeat", {"n": 2, "interval_s": 5.0, "app_state": "background", "protected_data": False})
        b.turn()
        b.card("z", seen_after_ms=1000)
        _, items = self.analyze(b)
        self.assertEqual(items[7]["status"], "FAIL")
        self.assertIn("heartbeat gap", items[7]["metrics"]["first_failure"])

    def test_item7_partial_steps_inconclusive(self):
        b = LogBuilder()
        b.step_to("7w0", 7)
        b.turn()
        b.card("p", seen_after_ms=1000)
        _, items = self.analyze(b)
        self.assertEqual(items[7]["status"], "INCONCLUSIVE")

    def test_item7_peer_connection_failure(self):
        b = LogBuilder()
        b.step_to("7c1", 7)
        b.turn()
        b.card("q", seen_after_ms=1000)
        b.emit("rt_pc_state", {"state": "disconnected"})
        _, items = self.analyze(b)
        self.assertEqual(items[7]["status"], "FAIL")
        self.assertEqual(items[7]["metrics"]["first_failure"], "rt_pc_state=disconnected")

    def test_latency_grouped_by_cfg_and_vad(self):
        b1 = full_passing_run(LogBuilder(run="r1", cfg="C1", vad="server500"))
        b2 = LogBuilder(run="r2", cfg="C4", vad="semanticHigh")
        b2.step_to("8", 8)
        for _ in range(3):
            b2.turn(eos_to_audio_ms=2000)
        paths = [b1.write(self.tmp.name), b2.write(self.tmp.name)]
        report = ap.analyze(ap.load_runs(paths), opts())
        groups = report["latency_by_cfg_vad"]
        self.assertIn("C1 x server500", groups)
        self.assertIn("C4 x semanticHigh", groups)
        self.assertEqual(groups["C4 x semanticHigh"]["eos_to_first_output_audio_ms[events]"]["median_ms"], 2000.0)

    def test_c2_uses_speech_final(self):
        b = LogBuilder(cfg="C2")
        b.step_to("8", 8)
        b.emit("speech_final", {"len": 12}).advance(1100).rt(ap.RT_OUT_STARTED)
        _, items = self.analyze(b)
        self.assertAlmostEqual(items[8]["metrics"]["eos_to_first_output_audio_ms[events]"]["median_ms"], 1100.0)

    def test_acoustic_labels(self):
        path = os.path.join(self.tmp.name, "labels.csv")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("kind,t_s,label\nchirp,1.0,m\neos,10.0,q1\nreply,11.2,a1\neos,20.0,q2\nreply,21.0,a2\n")
        result = ap.load_acoustic(path)
        self.assertEqual(result["eos_to_audible_reply_ms"]["n"], 2)
        self.assertAlmostEqual(result["eos_to_audible_reply_ms"]["median_ms"], 1100.0)
        self.assertEqual(result["chirps"], [1.0])

    def test_bad_lines_and_boot_runs(self):
        boot = os.path.join(self.tmp.name, "boot.jsonl")
        with open(boot, "w", encoding="utf-8") as handle:
            handle.write(json.dumps({"seq": 1, "run": "boot-1", "cfg": "-", "ev": "header", "mono_ns": 1,
                                     "mono_raw_ns": 1, "wall": "", "data": {"header": {"auto": True}}}) + "\n")
            handle.write("{not json\n")
            handle.write(json.dumps({"seq": 2, "run": "boot-1", "cfg": "-", "ev": "app_launch", "mono_ns": 2,
                                     "mono_raw_ns": 2, "wall": "", "data": {}}) + "\n")
        runs = ap.load_runs([boot])
        self.assertEqual(len(runs), 1)
        self.assertTrue(runs[0].is_auto)
        self.assertEqual(runs[0].bad_lines, 1)
        self.assertEqual(len(runs[0].records), 2)

    def test_cli_text_and_json(self):
        path = full_passing_run().write(self.tmp.name)
        buf = io.StringIO()
        with redirect_stdout(buf):
            self.assertEqual(ap.main([path]), 0)
        text = buf.getvalue()
        self.assertIn("[PASS        ] item 1", text)
        self.assertIn("Only the acoustic ground truth", text)
        buf = io.StringIO()
        with redirect_stdout(buf):
            self.assertEqual(ap.main([path, "--json"]), 0)
        data = json.loads(buf.getvalue())
        self.assertEqual(len(data["runs"]), 1)


# One audio_levels line exactly as ProbeLog.swift writes it (JSONEncoder with
# .sortedKeys) for RealtimeClient.publish's keys. If the Swift encoder's keys
# change, update this golden line AND analyze_probe.LEVEL_KEYS together.
GOLDEN_AUDIO_LEVELS = (
    '{"cfg":"C1","data":{"in":0.31,"in_energy":0.002,"mic_enabled":true,"out":0,"out_concealed":0,'
    '"out_energy":0,"out_samples":0,"rtt_ms":null},"ev":"audio_levels","item":1,"mono_ns":%d,'
    '"mono_raw_ns":%d,"run":"run-1","seq":%d,"step":"1a","wall":"2026-10-01T00:00:00.000Z"}'
)


class ReviewFixTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()

    def analyze(self, builder, **kw):
        path = builder.write(self.tmp.name)
        report = ap.analyze(ap.load_runs([path]), opts(**kw))
        return report, {i["item"]: i for i in report["runs"][0]["items"]}

    def test_golden_swift_audio_levels_line_is_read(self):
        b = LogBuilder()
        b.step_to("1a", 1, route([GLASSES_HFP], [GLASSES_HFP]))
        b.seq += 1
        b.lines.append(GOLDEN_AUDIO_LEVELS % (int(b.now_ms * MS), int(b.now_ms * MS), b.seq))
        rec = ap.parse_line(b.lines[-1])
        self.assertEqual(ap.level_of(rec, "input"), 0.31)
        self.assertEqual(ap.level_of(rec, "output"), 0.0)
        _, items = self.analyze(b)
        check = [c for c in items[1]["checks"] if c["name"].startswith("input level rose above")]
        self.assertEqual(len(check), 1, items[1]["checks"])
        self.assertTrue(check[0]["ok"])

    def test_swift_level_keys_drive_5b_level_silence(self):
        b = LogBuilder()
        b.step_to("5b", 5)
        b.emit("audio_levels", {"in": 0.0, "out": 0.3})
        b.advance(100).emit("lens_click", {"button": "stop", "nonce": "x"})
        b.advance(80).emit("audio_levels", {"in": 0.0, "out": 0.001})
        _, items = self.analyze(b)
        self.assertAlmostEqual(items[5]["metrics"]["5b_click_to_output_level_silent_ms"]["median_ms"], 80.0)

    def test_5a_without_output_buffer_events_is_inconclusive(self):
        b = LogBuilder()
        b.step_to("5a", 5)
        b.rt(ap.RT_SPEECH_STARTED).advance(1000).rt(ap.RT_SPEECH_STOPPED).advance(500)
        b.rt(ap.RT_RESPONSE_CREATED).advance(1500).rt(ap.RT_SPEECH_STARTED)
        b.rt(ap.RT_RESPONSE_DONE, status="cancelled")
        b.verdict("reply_stopped", True)
        _, items = self.analyze(b)
        check = [c for c in items[5]["checks"] if c["name"] == "5a: speech_started during reply"][0]
        self.assertIsNone(check["ok"])
        self.assertNotEqual(items[5]["status"], "FAIL")

    def test_item7_locked_records_rebucketed_by_minutes_since_lock(self):
        b = LogBuilder()
        b.step_to("7w0", 7)
        b.emit("app_lifecycle", {"event": "protected_data_unavailable", "app_state": "background",
                                 "protected_data": False})
        for minute in (0, 1, 5, 10):
            if minute:
                # Phone asleep in the pocket: the raw clock jumps to about the minute mark.
                b.sleep(minute * 60_000 - b.raw_offset_ms)
            b.turn()
            b.card(f"m{minute}", seen_after_ms=1000)
        report, items = self.analyze(b)
        steps = items[7]["metrics"]["steps"]
        self.assertEqual(set(steps), {"7w0", "7w1", "7w5", "7w10"}, steps)
        for step in ("7w0", "7w1", "7w5", "7w10"):
            self.assertEqual(steps[step]["turns"], 1, steps)

    def test_verdict_target_step_attribution(self):
        b = LogBuilder()
        b.step_to("7w0", 7)
        b.emit("verdict", {"verdict": "card_visible", "value": True, "step": "7w0", "target_step": "7w5"})
        runs = ap.load_runs([b.write(self.tmp.name)])
        verdicts = [r for r in runs[0].records if r.ev == "verdict"]
        self.assertEqual((verdicts[0].item, verdicts[0].step), (7, "7w5"))

    def test_idle_pause_is_app_policy_not_lock_failure(self):
        b = LogBuilder()
        b.step_to("7w5", 7)
        b.turn()
        b.card("i", seen_after_ms=1000)
        b.emit("conv_pause", {"paused": True, "reason": "idle"})
        b.emit("rt_paused", {"paused": True})
        _, items = self.analyze(b)
        step = items[7]["metrics"]["steps"]["7w5"]
        self.assertTrue(step["app_caused"])
        self.assertEqual(step["first_failure"], "app_policy:idle_pause")
        check = [c for c in items[7]["checks"] if c["name"].startswith("7w5:")][0]
        self.assertIsNone(check["ok"])
        self.assertNotEqual(items[7]["status"], "FAIL")
        self.assertTrue(items[7]["metrics"]["first_failure_is_app_policy"])

    def test_session_limit_end_is_app_policy(self):
        failure = ap.first_failure([ap.Record(1, "r", "C1", 7, "7w10", "conv_session_end", 1, 1, "",
                                              {"reason": "session_limit"}),
                                    ap.Record(2, "r", "C1", 7, "7w10", "rt_closed", 2, 2, "", {})])
        self.assertEqual(failure, "app_policy:session_limit")

    def test_turn_timing_attributed_to_the_step_where_it_began(self):
        b = LogBuilder()
        b.step_to("8", 8)
        b.step_to("7w0", 7)  # the record is written later, in another step
        b.emit("turn_timing", {"index": 1, "probe_item": 8, "probe_step": "8", "eos_to_first_audio_ms": 640.0,
                               "speechStoppedNs": 1, "firstAudioNs": 2})
        _, items = self.analyze(b)
        key = "eos_to_first_output_audio_ms[turn_timing]"
        self.assertIn(key, items[8]["metrics"])
        self.assertAlmostEqual(items[8]["metrics"][key]["median_ms"], 640.0)

    def test_burst_card_replaced_by_app_card_is_excluded(self):
        b = LogBuilder()
        b.step_to("6", 6, route([GLASSES_HFP], [GLASSES_HFP]))
        b.card("b1", seen_after_ms=900)
        b.emit("probe_card_result", {"index": 1, "nonce": "b1", "ok": True, "superseded": False, "send_ms": 40.0})
        b.card("b2", seen_after_ms=None)
        b.emit("probe_card_result", {"index": 2, "nonce": "b2", "ok": True, "superseded": False, "send_ms": 40.0})
        b.advance(500).emit("card_replaced", {"nonce": "b2", "by": "app1", "by_card": "reply", "on_screen_ms": 600.0})
        b.verdict("call_screen_visible", False)
        _, items = self.analyze(b)
        check = [c for c in items[6]["checks"] if c["name"] == "every ok card got card_seen_click"][0]
        self.assertTrue(check["ok"], check)
        self.assertIn("burst_cards_replaced_by_app", items[6]["flags"])


# ---------------------------------------------------------------------------
# Lens experience: H0-H15 tests and G1-G10 gates (synthetic logs only)


def hw(builder, test_id, suffix=""):
    return builder.step_to(test_id + suffix, ap.hw_item(test_id))


def mark(b, label):
    return b.emit("probe_mark", {"label": label})


def h0_session(b, suffix, call_screen=False, seen=True):
    hw(b, "H0", suffix)
    b.emit("probe_card_burst_begin", {"interval_s": 3.0, "duration_s": 600.0, "planned": 200})
    for i in range(3):
        nonce = f"{suffix}-{i}"
        b.card(nonce, seen_after_ms=1500 if seen else None)
        b.emit("probe_card_result", {"index": i + 1, "nonce": nonce, "ok": True, "superseded": False, "send_ms": 40.0})
        b.advance(3000)
    b.emit("probe_card_burst_end", {"sent": 200, "ok": 200})
    b.verdict("call_screen_visible", call_screen).verdict("card_visible", True).verdict("heard_in_glasses", True)
    return b


def speaking_turn(b, card=True, audio=True, card_after_audio_ms=300.0):
    """One response; optional app card sent card_after_audio_ms after first audio."""
    b.rt(ap.RT_SPEECH_STARTED).advance(800).rt(ap.RT_SPEECH_STOPPED).advance(100).rt(ap.RT_RESPONSE_CREATED)
    if card:
        b.emit("tool_call", {"name": "show_card", "call_id": "fc", "args_len": 30})
    if audio:
        b.advance(500).emit("conv_first_audio", {"turn": 1, "source": "playout"})
    if card:
        b.advance(card_after_audio_ms if audio else 200)
        b.emit("card_sent", {"nonce": f"c{b.seq}", "card": "answer", "frame_id": f"c_{b.seq}", "cls": "content"})
    b.advance(1500).rt(ap.RT_RESPONSE_DONE, status="completed")
    if card and not audio:
        b.emit("card_only_response", {})
    return b.advance(200)


class HardwareGateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()

    def analyze(self, builder, **kw):
        path = builder.write(self.tmp.name)
        report = ap.analyze(ap.load_runs([path]), opts(**kw))
        hw_report = report["runs"][0]["hardware"]
        return ({t["test"]: t for t in hw_report["tests"]}, {g["test"]: g for g in hw_report["gates"]}, hw_report)

    def test_step_ids_map_to_hardware_items(self):
        self.assertEqual(ap.item_of_step("H4"), 104)
        self.assertEqual(ap.item_of_step("H10"), 110)
        self.assertEqual(ap.item_of_step("H0r2"), 100)
        self.assertEqual(ap.item_of_step("G3v"), 203)
        self.assertEqual(ap.item_of_step("5a"), 5)
        self.assertEqual(ap.hw_item("G10"), 210)

    def test_nothing_run_is_not_run(self):
        tests, gates, hw_report = self.analyze(LogBuilder())
        self.assertTrue(all(t["status"] == "NOT RUN" for t in tests.values()))
        self.assertTrue(all(g["status"] == "NOT RUN" for g in gates.values()))
        self.assertTrue(all(f["status"] == "not_run" for f in hw_report["device_facts"].values()))

    def test_h0_coexistence_proven_and_g1_passes(self):
        b = LogBuilder()
        for suffix in ("r1", "r2", "r3"):
            h0_session(b, suffix)
        tests, gates, hw_report = self.analyze(b)
        self.assertEqual(tests["H0"]["status"], "MEASURED", tests["H0"])
        self.assertIs(tests["H0"]["facts"]["glasses_mic_and_lens_coexist"], True)
        self.assertEqual(hw_report["device_facts"]["glasses_mic_and_lens_coexist"]["status"], "proven")
        self.assertEqual(gates["G1"]["status"], "PASS")

    def test_call_screen_refutes_h0_and_fails_g1_without_a_fallback(self):
        b = LogBuilder()
        h0_session(b, "r1", call_screen=True)
        h0_session(b, "r2")
        h0_session(b, "r3")
        tests, gates, _ = self.analyze(b)
        self.assertIs(tests["H0"]["facts"]["glasses_mic_and_lens_coexist"], False)
        self.assertEqual(gates["G1"]["status"], "FAIL")

    def test_h0_with_two_sessions_is_incomplete(self):
        b = LogBuilder()
        h0_session(b, "r1")
        h0_session(b, "r2")
        tests, gates, _ = self.analyze(b)
        self.assertEqual(tests["H0"]["status"], "INCOMPLETE")
        self.assertIsNone(tests["H0"]["facts"]["glasses_mic_and_lens_coexist"])
        self.assertEqual(gates["G1"]["status"], "INCONCLUSIVE")

    def g2_run(self, leak=False, earcon=True):
        b = LogBuilder()
        hw(b, "G2")
        for label in ("pause_pinch", "pause_voice", "pause_phone", "pause_live_activity", "pause_temple_tap", "pause_call"):
            mark(b, label)
            b.emit("mic_gate", {"open": False, "reason": "userPause"})
            if earcon:
                b.emit("earcon", {"name": "micClose", "played": True})
            b.advance(1000).rt(ap.RT_SPEECH_STARTED).advance(3000).rt(ap.RT_SPEECH_STOPPED)
            if leak:
                b.rt(ap.RT_RESPONSE_CREATED)
            b.advance(1000).emit("mic_gate", {"open": True, "reason": "userTalk"}).advance(500)
        b.verdict("replied_while_paused", False).verdict("mic_close_heard", True)
        b.verdict("resumed_into_paused", True).verdict("indicators_agree", True)
        return b

    def test_g2_pause_honesty(self):
        self.assertEqual(self.analyze(self.g2_run())[1]["G2"]["status"], "PASS")
        self.assertEqual(self.analyze(self.g2_run(leak=True))[1]["G2"]["status"], "FAIL")
        self.assertEqual(self.analyze(self.g2_run(earcon=False))[1]["G2"]["status"], "FAIL")

    def g3_run(self, slow_ms=None, clear_card=False):
        b = LogBuilder()
        hw(b, "G3", "v")
        for i in range(20):
            b.rt(ap.RT_OUT_STARTED).advance(1500).rt(ap.RT_SPEECH_STARTED)
            b.advance(slow_ms if (slow_ms and i == 5) else 150).rt(ap.RT_OUT_CLEARED).advance(1000)
        b.verdict("reply_stopped", True).verdict("card_survived", True)
        hw(b, "G3", "p")
        for i in range(20):
            b.rt(ap.RT_OUT_STARTED).advance(1500)
            b.emit("lens_click", {"action": "stop", "frame_id": "c_1", "nonce": "x"})
            if clear_card and i == 3:
                b.advance(50).emit("card_sent", {"nonce": "s", "card": "state", "frame_id": "state:listening", "cls": "micTruth"})
            b.advance(100).rt(ap.RT_OUT_CLEARED).advance(1000)
        b.verdict("reply_stopped", True).verdict("card_survived", True)
        return b

    def test_g3_stop(self):
        self.assertEqual(self.analyze(self.g3_run())[1]["G3"]["status"], "PASS")
        self.assertEqual(self.analyze(self.g3_run(slow_ms=260))[1]["G3"]["status"], "FAIL")
        self.assertEqual(self.analyze(self.g3_run(clear_card=True))[1]["G3"]["status"], "FAIL")
        short = LogBuilder()
        hw(short, "G3", "v")
        for i in range(5):
            short.rt(ap.RT_OUT_STARTED).advance(1500).rt(ap.RT_SPEECH_STARTED).advance(120).rt(ap.RT_OUT_CLEARED)
        short.verdict("reply_stopped", True).verdict("card_survived", True)
        self.assertEqual(self.analyze(short)[1]["G3"]["status"], "INCONCLUSIVE", "5 of 20 trials is not a fail")

    def g5_run(self, confirmed=8, unsupported=False):
        b = LogBuilder()
        hw(b, "G5")
        for i in range(8):
            code = f"K{i + 2}"
            if unsupported:
                b.emit("probe_selftest_card", {"index": i + 1, "code": code, "frame_id": f"nonce:{code}", "ok": False,
                                               "unsupported": True})
                continue
            b.emit("probe_selftest_card", {"index": i + 1, "code": code, "frame_id": f"nonce:{code}", "ok": True,
                                           "nonce": f"n{i}"})
            if i < confirmed:
                b.advance(2000).emit("card_seen_click", {"action": "confirmSeen", "frame_id": f"nonce:{code}",
                                                         "nonce": f"n{i}", "since_send_ms": 2000.0})
            b.advance(4000)
        b.emit("probe_selftest_end", {"sent": 0 if unsupported else 8, "ok": 0 if unsupported else 8})
        return b

    def test_g5_needs_eight_nonce_confirmations(self):
        _, gates, _ = self.analyze(self.g5_run())
        self.assertEqual(gates["G5"]["status"], "PASS")
        self.assertEqual(gates["G5"]["metrics"], {"sent": 8, "confirmed": 8})
        self.assertEqual(self.analyze(self.g5_run(confirmed=7))[1]["G5"]["status"], "FAIL", "sent is not seen")
        self.assertEqual(self.analyze(self.g5_run(unsupported=True))[1]["G5"]["status"], "INCONCLUSIVE")

    def h6_run(self, triggers=0, labelled=None):
        b = LogBuilder()
        hw(b, "H6")
        for i in range(20):
            b.rt(ap.RT_OUT_STARTED).emit("conv_first_audio", {"turn": i})
            if i < triggers:
                b.advance(300).rt(ap.RT_SPEECH_STARTED)
            b.advance(2000).rt(ap.RT_OUT_STOPPED).advance(500)
        b.verdict("wearer_silent", True).verdict("aster_self_interrupted", triggers > 0)
        if labelled is not None:
            b.verdict("half_duplex_labelled", labelled)
        return b

    def test_h6_and_g6_echo(self):
        tests, gates, _ = self.analyze(self.h6_run())
        self.assertEqual(tests["H6"]["metrics"]["self_triggers"], 0)
        self.assertIs(tests["H6"]["facts"]["full_duplex_on_C1"], True)
        self.assertEqual(gates["G6"]["status"], "PASS")
        tests, gates, _ = self.analyze(self.h6_run(triggers=2))
        self.assertEqual(tests["H6"]["metrics"]["self_triggers"], 2)
        self.assertIs(tests["H6"]["facts"]["full_duplex_on_C1"], False)
        self.assertEqual(gates["G6"]["status"], "FAIL")
        self.assertEqual(self.analyze(self.h6_run(triggers=2, labelled=True))[1]["G6"]["status"], "PASS",
                         "half-duplex engaged and labelled")

    def test_earcon_triggered_self_interruption_is_counted(self):
        b = LogBuilder()
        hw(b, "H7")
        b.emit("earcon", {"name": "result", "played": True}).advance(400).rt(ap.RT_SPEECH_STARTED)
        b.advance(5000).emit("earcon", {"name": "ack", "played": False}).advance(100).rt(ap.RT_SPEECH_STARTED)
        _, _, hw_report = self.analyze(b)
        self.assertEqual(hw_report["experience_metrics"]["earcon_self_interruptions"], 1, "unplayed earcons do not count")

    def g8_run(self, wrong=None):
        b = LogBuilder()
        hw(b, "G8")
        for kind in ("g8_answer", "g8_compare", "g8_rail_listening", "g8_rail_mic_off"):
            for i in range(10):
                correct = not (wrong and kind in wrong and i < wrong[kind])
                b.emit("probe_glance", {"kind": kind, "correct": correct})
        return b

    def test_g8_glance_thresholds(self):
        self.assertEqual(self.analyze(self.g8_run())[1]["G8"]["status"], "PASS")
        self.assertEqual(self.analyze(self.g8_run({"g8_answer": 2}))[1]["G8"]["status"], "PASS", "8/10 passes a card kind")
        self.assertEqual(self.analyze(self.g8_run({"g8_answer": 3}))[1]["G8"]["status"], "FAIL")
        self.assertEqual(self.analyze(self.g8_run({"g8_rail_mic_off": 2}))[1]["G8"]["status"], "FAIL", "the rail needs 9/10")
        b = LogBuilder()
        hw(b, "G8")
        for i in range(4):
            b.emit("probe_glance", {"kind": "g8_answer", "correct": True})
        self.assertEqual(self.analyze(b)[1]["G8"]["status"], "INCONCLUSIVE")

    def g9_run(self, lit_on_don=False, ended=False):
        b = LogBuilder()
        hw(b, "G9")
        for i in range(10):
            mark(b, "don")
            b.emit("dat_device_state", {"don": "donned", "hinge": "open"}).advance(3000)
            if lit_on_don and i == 4:
                b.emit("card_sent", {"nonce": "z", "card": "state", "frame_id": "state:listening", "cls": "micTruth"})
        for i in range(5):
            mark(b, "doff")
            b.advance(200).emit("wear_directive", {"directive": "pauseConversation(AsterPocket.PauseCause.doff)"})
            b.advance(5000)
        if ended:
            b.emit("wear_directive", {"directive": "endConversation(AsterPocket.EndCause.doffLong)"})
        b.verdict("lens_stayed_black", True).verdict("doff_paused_not_ended", True)
        return b

    def test_g9_don_and_brief_doff(self):
        self.assertEqual(self.analyze(self.g9_run())[1]["G9"]["status"], "PASS")
        self.assertEqual(self.analyze(self.g9_run(lit_on_don=True))[1]["G9"]["status"], "FAIL", "T1: nothing on don")
        self.assertEqual(self.analyze(self.g9_run(ended=True))[1]["G9"]["status"], "FAIL")

    def g10_run(self, lens_change=False, spoke=False):
        b = LogBuilder()
        hw(b, "G10")
        mark(b, "side_talk_begin")
        for i in range(20):
            b.advance(25_000).rt(ap.RT_SPEECH_STARTED).advance(5000).rt(ap.RT_SPEECH_STOPPED)
            b.rt(ap.RT_RESPONSE_CREATED).emit("tool_call", {"name": "wait_for_user"}).rt(ap.RT_RESPONSE_DONE, status="completed")
            if lens_change and i == 7:
                b.emit("card_sent", {"nonce": "h", "card": "state", "frame_id": "state:hearing", "cls": "cosmetic"})
            if spoke and i == 9:
                b.emit("conv_first_audio", {"turn": 9})
        mark(b, "side_talk_end")
        b.verdict("aster_spoke_unprompted", spoke).verdict("lens_changed_during_side_talk", lens_change)
        return b

    def test_g10_side_talk(self):
        _, gates, _ = self.analyze(self.g10_run())
        self.assertEqual(gates["G10"]["status"], "PASS", gates["G10"])
        self.assertEqual(self.analyze(self.g10_run(lens_change=True))[1]["G10"]["status"], "FAIL")
        self.assertEqual(self.analyze(self.g10_run(spoke=True))[1]["G10"]["status"], "FAIL")

    def test_card_only_rate_and_card_after_audio(self):
        b = LogBuilder()
        hw(b, "H5")
        for i in range(10):
            b.emit("probe_frame", {"set": "h5Latency", "name": f"h5_card_{i + 1}", "index": i, "ok": True, "send_ms": 80.0 + i})
            b.advance(4000)
        for i in range(9):
            speaking_turn(b, card_after_audio_ms=300.0 + 100 * i)
        speaking_turn(b, audio=False)
        tests, _, hw_report = self.analyze(b)
        h5 = tests["H5"]
        self.assertEqual(h5["status"], "MEASURED", h5)
        self.assertAlmostEqual(h5["metrics"]["card_only_response"]["rate"], 0.1)
        self.assertAlmostEqual(h5["metrics"]["card_after_first_audio_ms"]["median_ms"], 700.0)
        self.assertIs(h5["facts"]["transcript_card_contingency_needed"], True, "card_only_response 10 % > 5 %")
        self.assertEqual(hw_report["experience_metrics"]["card_only_response"]["count"], 1)

    def test_h4_facts_feed_the_ledger(self):
        b = LogBuilder()
        hw(b, "H4")
        b.emit("probe_dim", {"phase": "begin", "keep_alive": False}).emit("probe_dim", {"phase": "end", "keep_alive": False})
        b.emit("probe_dim", {"phase": "begin", "keep_alive": True})
        for i in range(8):
            b.advance(15000).emit("probe_dim", {"phase": "resend", "keep_alive": True})
        b.emit("probe_dim", {"phase": "end", "keep_alive": True})
        b.verdict("dimmed_by_25s", True).verdict("resend_kept_lit", False).verdict("pinch_woke_and_hit", True)
        tests, _, hw_report = self.analyze(b)
        self.assertEqual(tests["H4"]["status"], "MEASURED")
        self.assertEqual(hw_report["device_facts"]["send_resets_dim_timer"]["status"], "refuted",
                         "keep-alive stays hidden when H4 refutes it")

    def test_h8_pause_duration_after_mark(self):
        b = LogBuilder()
        hw(b, "H8")
        mark(b, "notification")
        b.advance(300).emit("dat_state", {"state": "paused"}).advance(1800).emit("dat_state", {"state": "started"})
        b.verdict("notification_paused_session", True)
        tests, _, _ = self.analyze(b)
        self.assertEqual(tests["H8"]["metrics"]["paused_ms_after_mark"]["notification"], [1800.0])
        self.assertIs(tests["H8"]["facts"]["notification_pauses_session"], True)

    def test_h15_phrase_to_launch(self):
        b = LogBuilder()
        hw(b, "H15")
        mark(b, "said_hey_meta")
        b.advance(2400).emit("conv_talk", {"source": "voiceInvocation", "state": "idle"})
        b.verdict("meta_ai_hand_off_heard", True).verdict("mic_opened_after_launch", True)
        tests, _, _ = self.analyze(b)
        self.assertEqual(tests["H15"]["status"], "MEASURED")
        self.assertAlmostEqual(tests["H15"]["metrics"]["phrase_to_launch_ms"]["median_ms"], 2400.0)
        self.assertIs(tests["H15"]["facts"]["voice_invocation_launches_aster"], True)

    def test_text_report_lists_lens_experience_and_says_not_proof(self):
        b = self.g5_run()
        path = b.write(self.tmp.name)
        buf = io.StringIO()
        with redirect_stdout(buf):
            self.assertEqual(ap.main([path]), 0)
        text = buf.getvalue()
        self.assertIn("lens experience", text)
        self.assertIn("G5: Lens self-test 8/8", text)
        self.assertIn("nothing here is proof by itself", text)
        self.assertIn("not run:", text)
        buf = io.StringIO()
        with redirect_stdout(buf):
            self.assertEqual(ap.main([path, "--json"]), 0)
        self.assertIn("device_facts", json.loads(buf.getvalue())["runs"][0]["hardware"])


class LifecycleReportTests(unittest.TestCase):
    """FIX_PLAN section 6 lifecycle report (big round, owner R). Synthetic logs test the logic."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()

    def lifecycle(self, b):
        runs = ap.load_runs([b.write(self.tmp.name)])
        return ap.lifecycle_report(runs[0])

    def test_churn_gap_and_hfp_window(self):
        b = LogBuilder()
        b.emit("dat_session_started", {"reason": "manual"}).advance(20_000)
        b.emit("audio_configure_end", {"ok": True, "config": "C1"}).advance(10_000)
        b.emit("dat_session_end", {"reason": "device"})
        b.emit("dat_error", {"case": "unexpectedError"}).advance(200)
        b.emit("audio_deactivated").advance(2_400)
        b.emit("dat_session_started", {"reason": "auto_restart_1"}).advance(30_000)
        b.emit("dat_session_end", {"reason": "device"}).advance(12_000)
        b.emit("dat_session_started", {"reason": "talk"})
        lc = self.lifecycle(b)
        self.assertEqual(lc["creates"], 3)
        self.assertEqual(lc["max_creates_per_10_min"], 3)
        self.assertAlmostEqual(lc["min_end_to_create_gap_s"], 2.6, places=1)
        self.assertEqual(lc["creates_within_min_gap"], 1)
        self.assertEqual(lc["creates_in_hfp_window"], 1, "2.4 s after HFP went down")
        self.assertEqual(lc["stop_kinds_by_app_state"]["glassesEnded"], {"unknown": 1})
        self.assertEqual(lc["stop_kinds_by_app_state"]["stoppedNoReason"], {"unknown": 1})

    def test_new_events_are_preferred(self):
        b = LogBuilder()
        b.emit("app_lifecycle", {"app_state": "background"})
        b.emit("audio_hfp", {"active": True}).advance(5_000)
        b.emit("dat_stop_classified", {"kind": "glassesEnded", "app_state": "background"})
        b.emit("dwa_unreachable", {"source": "display_unresponsive"}).advance(31_000)
        b.emit("display_start", {"ok": False, "ms": 1500.0, "verdict": "no_started"}).advance(1_000)
        b.emit("display_start", {"ok": True, "ms": 104.0, "verdict": "started"})
        b.emit("voice_call_timing", {"status": 200, "code": "ok", "total_ms": 900.0, "upstream_ms": 800.0})
        b.emit("voice_call_timing", {"status": 504, "code": "upstream_slow", "total_ms": 25100.0, "upstream_ms": 25000.0})
        b.emit("dat_create_decision", {"trigger": "talk", "decision": "refused", "reason": "hfp_active"})
        b.emit("founder_mark", {"what": "Lens vanished"})
        lc = self.lifecycle(b)
        self.assertEqual(lc["stop_kinds_by_app_state"], {"glassesEnded": {"background": 1}})
        self.assertEqual(lc["dwa_faults"], 1)
        self.assertEqual(lc["dwa_fault_to_recovery_s"], [32.0])
        self.assertEqual(lc["display_starts_no_started"], 1)
        self.assertEqual(lc["voice_call_upstream_ms"]["n"], 2)
        self.assertEqual(lc["create_decisions"], {"refused:hfp_active": 1})
        self.assertEqual(lc["founder_marks"], ["Lens vanished"])
        text = "\n".join(ap.render_lifecycle(lc))
        self.assertIn("in HFP window 0", text)


class MeasurementBuildARowsTests(unittest.TestCase):
    """Build A A16 analyser rows (owner C). Synthetic logs; they test the analyser only."""

    def run_of(self, b):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write("\n".join(b.lines) + "\n")
            path = f.name
        try:
            return ap.load_runs([path])[0]
        finally:
            os.unlink(path)

    def test_old_log_says_not_logged(self):
        b = LogBuilder()
        b.turn()
        m = ap.build_a_metrics(self.run_of(b))
        for key in ("incomplete_reasons", "fragments_per_10_turns", "barge_kinds", "g14_local_eos_to_first_audio_ms",
                    "conv_session_tools", "instructions_sha", "speaking_hold_end_causes", "cards_missing"):
            self.assertEqual(m[key], ap.NOT_LOGGED, key)
        lines = ap.render_build_a(m)
        self.assertTrue(any("not logged" in l for l in lines))

    def test_lost_and_carded_results(self):
        b = LogBuilder()
        # Result 1: card on the lens, never heard -> not lost.
        b.emit("quick_result", {"call_id": "c1", "ok": True}).emit("result_card", {"call_id": "c1", "frame_id": "a_1"})
        b.advance(100).emit("tool_create_sent", {"reason": "quick_result"})
        b.advance(50).rt(ap.RT_RESPONSE_CREATED, response_id="r1").rt(ap.RT_RESPONSE_DONE, response_id="r1", status="cancelled")
        # Result 2: no card, heard -> not lost.
        b.advance(1000).emit("quick_result", {"call_id": "c2", "ok": True}).emit("result_card", {"call_id": "c2", "frame_id": None})
        b.advance(100).emit("tool_create_sent", {"reason": "quick_result"})
        b.advance(50).rt(ap.RT_RESPONSE_CREATED, response_id="r2").advance(500).rt(ap.RT_OUT_STARTED, response_id="r2")
        # Result 3: research, no card, cancelled before audio -> lost.
        b.advance(1000).emit("tool_result", {"call_id": "c3", "ok": True, "phase": "research"})
        b.emit("result_card", {"call_id": "c3", "frame_id": None, "why_none": "no_number"})
        b.advance(100).emit("tool_create_sent", {"reason": "search_result"})
        b.advance(50).rt(ap.RT_RESPONSE_CREATED, response_id="r3").rt(ap.RT_RESPONSE_DONE, response_id="r3", status="cancelled")
        m = ap.build_a_metrics(self.run_of(b))
        self.assertEqual(m["results"], 3)
        self.assertEqual(m["lost_results"], 1)
        self.assertEqual(m["cards_per_result"], 0.33)

    def test_new_fields_are_counted(self):
        b = LogBuilder()
        b.emit("conv_session", {"tools": ["quick_search", "show_card"], "instructions_sha": "abcdef012345"})
        for _ in range(5):
            b.turn()
        b.emit("conv_barge_in", {"state": "thinking", "barge_kind": "fragment"})
        b.emit("conv_barge_in", {"state": "speaking", "barge_kind": "talk_over"})
        b.emit("vad_split", {"gap_ms": 500})
        b.emit("turn_timing", {"index": 9, "local_eos_ns": 5, "local_eos_to_first_audio_ms": 900.0})
        b.rt(ap.RT_RESPONSE_DONE, status="incomplete", reason="max_output_tokens")
        b.emit("conv_response_done", {"status": "incomplete", "reason": "max_output_tokens"})
        b.emit("speaking_hold", {"phase": "bridge", "gap_ms": 191}).emit("speaking_hold", {"phase": "end", "cause": "drain_tail"})
        b.emit("card_fallback", {"built": True}).emit("card_missing", {"reason": "ambiguous"})
        b.emit("reply_remainder_card", {"sent": True})
        b.emit("conv_talk_session_wait", {"ms": 184.0})
        m = ap.build_a_metrics(self.run_of(b))
        self.assertEqual(m["conv_session_tools"], [["quick_search", "show_card"]])
        self.assertEqual(m["instructions_sha"], ["abcdef012345"])
        self.assertEqual(m["barge_kinds"], {"fragment": 1, "talk_over": 1})
        self.assertEqual(m["vad_splits"], 1)
        self.assertEqual(m["fragments_per_10_turns"], 20.0)  # 2 fragments over 1 turn_timing row
        self.assertEqual(m["g14_local_eos_to_first_audio_ms"]["n"], 1)
        self.assertEqual(m["incomplete_reasons"], {"max_output_tokens": 1})
        self.assertEqual(m["speaking_hold_bridges"], 1)
        self.assertEqual(m["speaking_hold_end_causes"], {"drain_tail": 1})
        self.assertEqual(m["card_fallbacks_built"], 1)
        self.assertEqual(m["cards_missing"], 1)
        self.assertEqual(m["remainder_cards"], 1)
        self.assertEqual(m["talk_session_wait_ms"]["n"], 1)


class RenewalMetricsTests(unittest.TestCase):
    """Build B package R: conv_renew rows (docs/BUILD_B_PLAN.md §5 R)."""

    def run_of(self, b):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write("\n".join(b.lines) + "\n")
            path = f.name
        try:
            return ap.load_runs([path])[0]
        finally:
            os.unlink(path)

    def test_old_log_is_not_logged(self):
        b = LogBuilder()
        b.turn()
        m = ap.renewal_metrics(self.run_of(b))
        self.assertEqual(m, {"renewals": 0, "logged": False})

    def test_two_renewals_one_handover_one_rotation_fallback(self):
        b = LogBuilder()
        b.emit("conv_renew", {"phase": "preopen", "elapsed_s": 840})
        b.advance(1500).emit("conv_renew", {"phase": "connected", "overlap_s": 10})
        b.advance(200).emit("conv_renew", {"phase": "swap", "mode": "handover", "forced": False, "floor_wait_ms": 200, "gap_ms": 0})
        b.advance(100).emit("conv_renew", {"phase": "close", "overlap_ms": 100})
        b.advance(840000).emit("conv_renew", {"phase": "preopen", "elapsed_s": 840})
        b.advance(3000).emit("conv_renew", {"phase": "preopen_failed", "code": "upstream_slow", "n": 1})
        b.advance(50000).emit("conv_renew", {"phase": "fallback", "why": "no_next_call"})
        b.advance(900).emit("conv_renew", {"phase": "swap", "mode": "rotation", "gap_ms": 900, "forced": False})
        m = ap.renewal_metrics(self.run_of(b))
        self.assertEqual(m["renewals"], 2)
        self.assertEqual(m["modes"], {"handover": 1, "rotation": 1})
        self.assertEqual(m["preopens"], 2)
        self.assertEqual(m["preopen_failures"], 1)
        self.assertEqual(m["fallbacks"], {"no_next_call": 1})
        self.assertEqual(m["audible_gap_estimate_ms"], 900.0)
        self.assertEqual(m["rotation_gap_ms"]["n"], 1)
        self.assertEqual(m["overlap_ms"]["n"], 1)
        self.assertEqual(m["forced_swaps"], 0)
        self.assertEqual(m["session_limit_ends"], 0)
        lines = ap.render_renewal(m)
        self.assertTrue(any("renewals: 2" in l for l in lines))

    def test_handover_swap_while_aster_speaks_counts_mid_speech(self):
        b = LogBuilder()
        b.rt(ap.RT_OUT_STARTED)
        b.advance(300).emit("conv_renew", {"phase": "swap", "mode": "handover", "forced": True, "gap_ms": 0})
        b.advance(300).rt(ap.RT_OUT_STOPPED)
        b.emit("conv_session_end", {"reason": "sessionLimit"})
        m = ap.renewal_metrics(self.run_of(b))
        self.assertEqual(m["swaps_mid_speech"], 1)
        self.assertEqual(m["forced_swaps"], 1)
        self.assertEqual(m["audible_gap_estimate_ms"], 0.0)
        self.assertEqual(m["session_limit_ends"], 1)

class M2MetricsTests(unittest.TestCase):
    """Patch M2 (PATCH_M2_PLAN.md §5 "Log names"): every new M2 event is counted; V's lens rows. Synthetic logs."""

    def run_of(self, b):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write("\n".join(b.lines) + "\n")
            path = f.name
        try:
            return ap.load_runs([path])[0]
        finally:
            os.unlink(path)

    def test_old_log_is_not_logged(self):
        b = LogBuilder()
        b.turn()
        b.emit("card_sent", {"ok": True, "frame_id": "state:listening", "kind": "state"})
        m = ap.m2_metrics(self.run_of(b))
        self.assertFalse(m["logged"])
        self.assertEqual(m["v2_screens"], ap.NOT_LOGGED)
        self.assertEqual(m["wiki_contract"], ap.NOT_LOGGED)

    def test_every_m2_event_name_is_counted(self):
        b = LogBuilder()
        b.emit("voice_cmd", {"command": "record"}).emit("voice_cmd", {"command": "lens_on"})
        b.emit("location_state", {"mode": "cityOnly", "auth": "whenInUse", "has_city": True})
        b.emit("scripted_tool_call", {"origin": "reconnected"})
        b.emit("camera_perm_flow", {"phase": "parked", "granted": False}).emit("profile_saved", {"fields": 1})
        b.emit("dat_selector_rebuilt", {"reason": "registered"}).emit("dat_flapping", {"drops": 3})
        b.emit("mic_capture_check", {"ok": False})
        b.emit("conv_call_hedge", {"phase": "started"}).emit("earcon_collapsed", {"pair": "micClose_micOpen"})
        b.emit("wiki_contract", {"host": "thumb.wikimedia.org", "ok": True})
        b.emit("picture_wiki", {"stage": "summary", "ok": True, "http": 200})
        b.emit("picture_page", {"domain": "wikipedia.org", "ok": False, "error": "home_page"})
        b.emit("picture_page", {"domain": "shutterstock.com", "ok": False, "error": "http_status", "http": 403})
        b.emit("picture_image", {"domain": "wikimedia.org", "ok": False, "error": "logo_suspect", "rule": "svg"})
        b.emit("picture_image", {"domain": "wikimedia.org", "ok": True, "path_class": "wikimedia"})
        b.emit("lens_text_cut", {"frame_id": "a_1", "field": "details", "v2": True})
        b.emit("lens_card_kept", {"frame_id": "a_2", "heard": False}).emit("lens_picture", {"phase": "finding"})
        m = ap.m2_metrics(self.run_of(b))
        self.assertTrue(m["logged"])
        self.assertEqual(m["events"]["voice_cmd"], {"command=record": 1, "command=lens_on": 1})
        self.assertEqual(m["events"]["camera_perm_flow"], {"phase=parked": 1})
        self.assertEqual(m["events"]["dat_selector_rebuilt"], {"reason=registered": 1})
        self.assertEqual(m["events"]["mic_capture_check"], {"ok=false": 1})
        self.assertEqual(m["events"]["conv_call_hedge"], {"phase=started": 1})
        self.assertEqual(m["events"]["earcon_collapsed"], {"all": 1})
        self.assertEqual(m["wiki_contract"], [{"host": "thumb.wikimedia.org", "ok": True}])
        self.assertEqual(m["picture_page_errors"], {"home_page": 1, "http_status": 1})
        self.assertEqual(m["picture_logo_refusals"], {"svg": 1})
        self.assertEqual(m["pictures_shown"], 1)
        self.assertEqual(m["v2_text_cuts"], 1)
        self.assertEqual(m["cards_kept"], 1)
        for package in ("C", "K", "V"):
            self.assertTrue(ap.M2_EVENTS[package])
        lines = ap.render_m2(m)
        self.assertTrue(any("picture_page_errors" in l for l in lines))

    def test_card_sent_v2_fields(self):
        b = LogBuilder()
        for screen, h, photo, caps in (("answer", "aa11", "none", 0), ("answer", "aa11", "none", 0),
                                       ("captions", "bb22", "none", 3), ("picture", "cc33", "ready", 0)):
            b.advance(500).emit("card_sent", {"ok": True, "frame_id": "a_1", "v2_screen": screen, "v2_groups": ["hero"],
                                              "captions_n": caps, "photo": photo, "text_hash": h, "mode": "still"})
        m = ap.m2_metrics(self.run_of(b))
        self.assertEqual(m["v2_screens"], {"answer": 2, "captions": 1, "picture": 1})
        self.assertEqual(m["v2_same_text_resends"], 1)
        self.assertEqual(m["v2_photo_frames"], 1)
        self.assertEqual(m["v2_caption_frames"], 1)


class M4VisualsTests(unittest.TestCase):
    """Patch M4 (docs/visuals-m4/SPEC.md §9 tests 15-16): `--visuals` replays recorded decisions through the M4 rules.
    Synthetic logs; they test the analyzer's logic only."""

    def run_of(self, b):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write("\n".join(b.lines) + "\n")
            path = f.name
        try:
            return ap.load_runs([path])[0]
        finally:
            os.unlink(path)

    def picture_send(self, b, frame, h, why):
        return b.emit("card_sent", {"ok": True, "frame_id": frame, "kind": "picture", "photo": "ready",
                                    "text_hash": h, "why": why, "v2_screen": "picture"})

    def test_speech_frames_are_counted_and_replayed_to_zero(self):
        b = LogBuilder()
        b.rt(ap.RT_SPEECH_STARTED).advance(500)
        b.emit("card_sent", {"ok": True, "frame_id": "a_1", "kind": "answer", "why": "content", "v2_screen": "answer"})
        b.emit("spoken_card", {"sent": True, "words": 40})
        b.advance(1000).emit("card_fallback", {"built": True, "source": "spokenNumber"})
        b.emit("card_fallback", {"built": False, "source": None})
        b.emit("spoken_card", {"sent": False, "skip": "turn_card"})
        m = ap.visuals_metrics(self.run_of(b))
        self.assertTrue(m["logged"])
        self.assertEqual(m["recorded"]["speech_frames"], 2)
        self.assertEqual(m["recorded"]["speech_frame_kinds"], {"spoken_card": 1, "spoken_number": 1})
        self.assertEqual(m["m4_replay"]["speech_frames"]["m4_default_flags"], 0)

    def test_double_next_keeps_the_phone_page_and_rail_sends_are_frozen(self):
        """A double "next" in miniature: phone "next" pages to picture 2, the model's show_image next (same turn)
        showed picture 3 in M2; M4 keeps picture 2. Rail / mic sends of a picture view are not made in M4."""
        b = LogBuilder()
        b.rt(ap.RT_SPEECH_STARTED).advance(3000)
        b.emit("picture_tool", {"action": "show", "ok": True, "index": 1, "of": 3})
        self.picture_send(b, "c_1", "h1", "content").advance(2000)
        self.picture_send(b, "c_1", "h1x", "stop_entry").advance(2000)
        self.picture_send(b, "c_1", "h1", "rail").advance(2000)
        b.rt(ap.RT_SPEECH_STARTED).advance(800)
        b.emit("conv_voice_command", {"command": "next"})
        self.picture_send(b, "c_1", "h2", "content").advance(2000)
        b.emit("picture_tool", {"action": "next", "ok": True, "index": 3, "of": 3})
        self.picture_send(b, "c_2", "h3", "content").advance(1000)
        self.picture_send(b, "c_2", "h3", "rail")
        m = ap.visuals_metrics(self.run_of(b))
        rp = m["m4_replay"]
        self.assertEqual(rp["pictures"]["m4_indices"], [1, 2])
        self.assertEqual(rp["pictures"]["model_moves_dropped"], 1)
        self.assertEqual([v["recorded_sends"] for v in rp["picture_views"]], [3, 1])
        self.assertEqual([v["m4_image_sends"] for v in rp["picture_views"]], [1, 1])
        self.assertEqual([v["image_sends"] for v in m["recorded"]["picture_views"]], [3, 1, 2])
        self.assertTrue(m["checks"]["pictures_in_order"])
        self.assertTrue(m["checks"]["image_sends_per_view_le_2"])

    def test_model_next_in_a_later_turn_still_runs(self):
        b = LogBuilder()
        b.rt(ap.RT_SPEECH_STARTED).advance(500)
        b.emit("picture_tool", {"action": "show", "ok": True, "index": 1, "of": 3})
        b.emit("conv_voice_command", {"command": "next"}).advance(500)
        b.rt(ap.RT_SPEECH_STARTED).advance(500)
        b.emit("picture_tool", {"action": "next", "ok": True, "index": 2, "of": 3})
        rp = ap.visuals_metrics(self.run_of(b))["m4_replay"]
        self.assertEqual(rp["pictures"]["model_moves_dropped"], 0)
        self.assertEqual(rp["pictures"]["m4_indices"], [1, 2])

    def test_refused_siblings_are_admitted_in_m4(self):
        b = LogBuilder()
        b.emit("quick_start", {"call_id": "a", "group": 1}).advance(160)
        b.emit("quick_start", {"call_id": "b", "group": 2})
        b.emit("quick_result", {"call_id": "b", "ok": False, "error": "quick_too_soon", "sibling": True}).advance(5000)
        b.emit("quick_start", {"call_id": "c", "group": 1})
        m = ap.visuals_metrics(self.run_of(b))
        self.assertEqual(m["recorded"]["quick_too_soon"], 1)
        self.assertEqual(m["m4_replay"]["siblings"],
                         [{"wall": "2026-10-01T00:00:00.000Z", "calls": 2, "recorded_refused": 1, "m4_admitted": 2,
                           "m4_comparison_rows_if_answered": 2}])
        self.assertTrue(m["checks"]["siblings_compared"])

    def test_four_siblings_or_a_late_one_are_not_admitted(self):
        b = LogBuilder()
        for i, gap in enumerate((0, 100, 100, 100)):
            b.advance(gap).emit("quick_start", {"call_id": f"q{i}", "group": i + 1})
        b.advance(2000).emit("quick_start", {"call_id": "late", "group": 1}).advance(1500)
        b.emit("quick_start", {"call_id": "late2", "group": 2})
        sib = ap.visuals_metrics(self.run_of(b))["m4_replay"]["siblings"]
        self.assertEqual([(g["calls"], g["m4_admitted"]) for g in sib], [(4, 3), (2, 1)])

    def test_chat_turns_keep_a_fresh_card_and_never_an_old_one(self):
        b = LogBuilder()
        b.emit("card_sent", {"ok": True, "frame_id": "a_fact", "kind": "fact", "why": "content", "v2_screen": "answer"})
        b.advance(20_000)
        b.emit("card_sent", {"ok": True, "frame_id": "a_s1", "kind": "answer", "why": "content", "v2_screen": "answer"})
        b.emit("spoken_card", {"sent": True, "words": 30})
        b.advance(70_000)
        b.emit("card_sent", {"ok": True, "frame_id": "a_s2", "kind": "answer", "why": "content", "v2_screen": "answer"})
        b.emit("spoken_card", {"sent": True, "words": 58})
        m = ap.visuals_metrics(self.run_of(b))
        chat = m["m4_replay"]["chat_turns"]
        self.assertEqual([c["m4"] for c in chat], ["keep", "points_or_dashboard"])
        self.assertEqual([c["last_tool_card_kind"] for c in chat], ["fact", "fact"])
        self.assertTrue(m["checks"]["no_stale_card_kept"])
        lines = ap.render_visuals(m)
        self.assertTrue(any("replay chat turns" in l for l in lines))

    def test_m4_log_picture_view_counts(self):
        b = LogBuilder()
        for n in (1, 2):
            b.emit("picture_view", {"frame_id": "c_1", "level": "picture", "index": 1, "of": 2, "image_sends": n,
                                    "why": "content", "ms": 900.0 + n})
        b.emit("picture_view", {"level": "full", "index": 1, "of": 2, "sent": True, "ms": 1200.0})  # P3's own row
        b.emit("lens_stale", {"frame_id": "a_1", "on": "expiry"})
        m = ap.visuals_metrics(self.run_of(b))
        self.assertEqual(m["recorded"]["m4_picture_views"]["views"], 1)
        self.assertEqual(m["recorded"]["m4_picture_views"]["max_image_sends"], 2)
        self.assertEqual(m["recorded"]["m4_picture_views"]["over_limit"], 0)
        self.assertEqual(m["recorded"]["m4_events"], {"lens_stale": 1, "picture_view": 3})

    def test_visuals_flag_adds_the_block_to_the_report(self):
        b = LogBuilder()
        b.turn()
        b.emit("spoken_card", {"sent": True, "words": 20})
        with tempfile.TemporaryDirectory() as d:
            path = b.write(d)
            out = io.StringIO()
            with redirect_stdout(out):
                self.assertEqual(ap.main([path, "--visuals"]), 0)
            self.assertIn("Patch M4 visuals", out.getvalue())
            out = io.StringIO()
            with redirect_stdout(out):
                self.assertEqual(ap.main([path]), 0)
            self.assertNotIn("Patch M4 visuals", out.getvalue())

    def test_quick_fixture_through_a_derivation(self):
        fixture = {"rows": [
            {"at": "t1", "expected": "fact", "result": {"answer": "x"}},
            {"at": "t2", "expected": "list", "result": {"answer": "y"}},
            {"at": "t3", "expected": "picture", "side": "phone", "note": "phone"}], "need": 1}
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(fixture, f)
            path = f.name
        try:
            q = ap.quick_visuals_report(path, derive=lambda r: {"kind": "fact"} if r["answer"] == "x" else None)
        finally:
            os.unlink(path)
        self.assertEqual((q["matched"], q["derivation_rows"], q["total_rows"], q["pass"]), (1, 2, 3, True))
        self.assertIsNone(q["rows"][2]["ok"])
        self.assertIn("1 of 3 rows", ap.render_quick_visuals(q))


if __name__ == "__main__":
    unittest.main()
