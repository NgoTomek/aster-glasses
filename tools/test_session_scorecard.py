#!/usr/bin/env python3
"""Tests for session_scorecard.py with synthetic fixture logs (fixtures/session_scorecard/).

The fixtures copy the shapes of real ProbeLog boot events and AsterPocket .ips crash reports; every value
and identifier in them is made up and there is no private text. Run: python3 tools/test_session_scorecard.py
"""

from __future__ import annotations

import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent))
import session_scorecard as sc  # noqa: E402

FX = Path(__file__).resolve().parent / "fixtures" / "session_scorecard"


def cards_for(paths=None, crashes=None, min_talk=10.0):
    logs = sc.discover_logs(paths or [FX])
    crash_files = sc.discover_crashes(crashes or [FX])
    return sc.build_cards(logs, crash_files, min_talk, symbolicator=None)


class FixtureSessionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cards, cls.unmatched, cls.launches = cards_for()
        cls.by_run = {c["run"]: c for c in cls.cards}

    def test_sessions_and_launches(self):
        self.assertEqual(self.launches, 3)
        self.assertEqual(sorted(self.by_run), ["boot-fx000001", "boot-fx000002"])  # fx000003 never talked

    def test_build_identity_from_header(self):
        b = self.by_run["boot-fx000001"]["build"]
        self.assertEqual(b["key"], "0.1.0(1)-aaaabbbb@1002T2000")  # s1023: the build date tells Debug builds apart
        self.assertEqual(b["uuid_source"], "header")
        self.assertEqual(b["build_date"], "2026-10-02T20:00:00Z")

    def test_build_identity_falls_back_to_crash_slice_uuid(self):
        b = self.by_run["boot-fx000002"]["build"]
        self.assertEqual(b["key"], "0.1.0(1)-11111111")
        self.assertEqual(b["uuid_source"], "crash")

    def test_conversation_and_lens_time(self):
        c = self.by_run["boot-fx000001"]
        self.assertEqual(c["conversation_s"], 40.0)   # 10-30, 40-45, 50-55, 60-70
        self.assertEqual(c["paused_s"], 20.0)
        self.assertEqual(c["lens_up_pct"], 87.5)      # 35 of 40 s
        self.assertEqual(c["lens_down_s_by_cause"], {"glassesEnded": 4.0, "starting": 0.9})  # 10.0-10.1 not_started is under 0.5 s
        self.assertEqual(c["conversations"], 1)
        self.assertEqual(c["turns"], 3)

    def test_lens_losses_by_cause_and_recovery(self):
        c = self.by_run["boot-fx000001"]
        self.assertEqual(c["lens_loss_count"], 1)   # available -> idle after the end is not a loss
        self.assertEqual(c["lens_losses"]["glassesEnded"]["count"], 1)
        self.assertAlmostEqual(c["lens_losses"]["glassesEnded"]["recovery_p50_s"], 4.0)
        self.assertAlmostEqual(c["lens_losses"]["glassesEnded"]["recovery_clock_p50_s"], 4.0)
        self.assertEqual(c["lens_unrecovered"], 0)

    def test_mic_closes_split_expected_and_unexpected(self):
        c = self.by_run["boot-fx000001"]
        self.assertEqual(c["mic_closes_unexpected"], {"doff": 1, "interruption": 1})
        self.assertEqual(c["mic_closes_expected"], {"userPause": 1, "ended:userVoice": 1})
        self.assertEqual(c["mic_closes_unexpected_count"], 2)

    def test_first_audio_and_quick_search_percentiles(self):
        c = self.by_run["boot-fx000001"]
        self.assertEqual(c["first_audio_s"], {"n": 3, "p50": 1.4, "p90": 1.88})
        q = c["quick_search_s"]
        self.assertEqual((q["n"], q["ok"], q["p50"], q["p90"]), (3, 2, 4.0, 4.8))
        self.assertEqual(q["failures"], {"search_timeout": 1})

    def test_errors_and_card_fallback(self):
        c = self.by_run["boot-fx000001"]
        self.assertEqual(c["errors"], {
            "api:/api/device/search/quick:504": 1, "card_send:display_timeout": 1, "dat:unexpectedError": 1,
            "quick:search_timeout": 1, "start:upstream_timeout": 1})
        self.assertEqual(c["card_fallback"], {"lens": 1, "no_number": 2})

    def test_targets(self):
        self.assertEqual(self.by_run["boot-fx000001"]["targets"],
                         {"crashes": "PASS", "lens_up": "FAIL", "mic_closes": "FAIL", "first_audio": "PASS"})
        self.assertEqual(self.by_run["boot-fx000002"]["targets"],
                         {"crashes": "FAIL", "lens_up": "PASS", "mic_closes": "PASS", "first_audio": "PASS"})

    def test_crash_matched_to_boot_with_top_aster_frame(self):
        c = self.by_run["boot-fx000002"]
        self.assertEqual(len(c["crashes"]), 1)
        crash = c["crashes"][0]
        self.assertEqual(crash["top_aster_frame"]["symbol"], "LensController.install(id:content:) + 2104")
        self.assertEqual(crash["top_aster_frame"]["image"], "AsterPocket.debug.dylib")
        self.assertEqual(crash["exception"], "EXC_CRASH SIGABRT")
        self.assertEqual(c["bad_lines"], 1)  # the partial last line of a crashed launch
        self.assertEqual(self.by_run["boot-fx000001"]["crashes"], [])

    def test_unmatched_crash_is_listed_unsymbolicated(self):
        self.assertEqual(len(self.unmatched), 1)
        self.assertEqual(self.unmatched[0]["top_aster_frame"]["symbol"], "AsterPocket.debug.dylib+0x1000 (unsymbolicated)")

    def test_render_is_plain_and_has_verdicts(self):
        text = sc.render(self.cards, self.unmatched)
        self.assertIn("FAIL: lens_up, mic_closes", text)
        self.assertIn("glassesEnded x1 (back after 4.0s of talk, 4s on the clock (median))", text)
        self.assertIn("doff 1, interruption 1", text)
        self.assertIn("Crash reports not tied to a scored session (1)", text)
        self.assertNotIn("Session ended by device", text)  # free-text errors are reduced to codes
        self.assertNotIn("synthetic", text)


class HelperTests(unittest.TestCase):
    def test_percentile(self):
        self.assertIsNone(sc.percentile([], 50))
        self.assertEqual(sc.percentile([2.0], 90), 2.0)
        self.assertAlmostEqual(sc.percentile([1, 2, 3, 4], 50), 2.5)
        self.assertAlmostEqual(sc.percentile([0.6, 1.4, 2.0], 90), 1.88)

    def test_parse_time_both_formats(self):
        a = sc.parse_time("2026-10-02T13:48:32.157Z")
        b = sc.parse_time("2026-10-02 14:48:32.1570 +0100")
        self.assertEqual(a, b)
        self.assertIsNone(sc.parse_time("not a time"))

    def test_lens_never_up_shows_cause(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        rows = [
            {"seq": 1, "run": "boot-x", "ev": "header", "mono_ns": 0, "wall": "2026-10-02T10:00:00.000Z", "data": {"header": {}}},
            {"seq": 2, "run": "boot-x", "ev": "lens_loss_cause", "mono_ns": 1_000_000_000, "wall": "2026-10-02T10:00:01.000Z", "data": {"cause": "reconnectPaused"}},
            {"seq": 3, "run": "boot-x", "ev": "conv_state", "mono_ns": 2_000_000_000, "wall": "2026-10-02T10:00:02.000Z", "data": {"from": "off", "to": "listening"}},
            {"seq": 4, "run": "boot-x", "ev": "conv_state", "mono_ns": 22_000_000_000, "wall": "2026-10-02T10:00:22.000Z", "data": {"from": "listening", "to": "off"}},
        ]
        path = tmp / "probe-2026-10-02T10-00-00.000Z-boot-x.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in rows))
        card = sc.score_boot(sc.load_boots([path])[0])
        self.assertEqual(card["lens_up_pct"], 0.0)
        self.assertEqual(card["lens_down_s_by_cause"], {"reconnectPaused": 20.0})
        self.assertEqual(card["targets"]["lens_up"], "FAIL")
        self.assertEqual(card["targets"]["first_audio"], "NO DATA")

    def test_loss_across_a_pause_counts_talk_time_only(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        seq = [(0, "header", {"header": {}}), (1, "conv_state", {"from": "off", "to": "listening"}),
               (1, "lens_availability", {"from": "idle", "state": "available"}),
               (5, "lens_loss_cause", {"cause": "doffed"}), (5, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
               (7, "conv_state", {"from": "listening", "to": "paused(doff)"}),
               (100, "conv_state", {"from": "paused(doff)", "to": "listening"}),
               (103, "lens_availability", {"from": "lost(lens_off)", "state": "available"}),
               (110, "conv_state", {"from": "listening", "to": "off"})]
        rows = [{"seq": i, "run": "boot-p", "ev": ev, "mono_ns": int(t * 1e9), "wall": "2026-10-02T10:00:00.000Z", "data": d}
                for i, (t, ev, d) in enumerate(seq)]
        path = tmp / "probe-2026-10-02T10-00-00.000Z-boot-p.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in rows))
        card = sc.score_boot(sc.load_boots([path])[0])
        loss = card["lens_losses"]["doffed"]
        self.assertEqual((loss["count"], loss["recovered"]), (1, 1))
        self.assertAlmostEqual(loss["recovery_p50_s"], 5.0)        # 5-7 and 100-103 s of talk
        self.assertAlmostEqual(loss["recovery_clock_p50_s"], 98.0)
        self.assertEqual(card["conversation_s"], 16.0)
        self.assertEqual(card["paused_s"], 93.0)

    def test_recent_context_items_against_session_starts(self):
        # s1023 history (critique point 19): RECENT CONVERSATION at every new session, counts only.
        # Review finding tests-tools#4: one renewal and one cold start each carry nothing, so "renewals carrying this
        # conversation" (the hardware check of the chat-history fix) and "cold starts with earlier talk" are pinned on both
        # sides, and a recall tool_result that is not the reply is not counted.
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        seq = [(0, "header", {"header": {}}), (1, "conv_state", {"from": "off", "to": "listening"}),
               (2, "recent_context_item", {"kind": "cold", "sent": True, "turns": 2, "current_turns": 0, "conversations": 1,
                                           "tokens": 300, "earlier": "ok"}),
               (2, "conv_connected", {"kind": "cold"}),
               (40, "recent_ask", {"tool": "quick_search", "archived": True}),
               (60, "tool_result", {"name": "recall", "ok": True, "phase": "reply"}),
               # Not the reply (today only research progress uses another phase): not a recall answer.
               (70, "tool_result", {"name": "recall", "ok": True, "phase": "research"}),
               (900, "recent_context_item", {"kind": "renewal", "sent": True, "turns": 5, "current_turns": 3,
                                             "conversations": 1, "tokens": 700, "earlier": "ok"}),
               (900, "conv_connected", {"kind": "renewal"}),
               (950, "recent_context_item", {"kind": "refresh", "sent": False, "trigger": "deleted"}),
               (960, "conv_connected", {"kind": "reconnect"}),
               # The 23 Oct symptom: a renewal whose item carried none of this conversation.
               (1800, "recent_context_item", {"kind": "renewal", "sent": True, "turns": 2, "current_turns": 0,
                                              "conversations": 1, "tokens": 250, "earlier": "ok"}),
               (1800, "conv_connected", {"kind": "renewal"}),
               (1900, "conv_state", {"from": "listening", "to": "off"}),
               # A new conversation that carried no earlier one (the archive was locked): nothing to send.
               (2000, "conv_state", {"from": "off", "to": "listening"}),
               (2001, "recent_context_item", {"kind": "cold", "sent": False, "turns": 0, "current_turns": 0,
                                              "conversations": 0, "tokens": 0, "earlier": "locked", "reason": "empty"}),
               (2001, "conv_connected", {"kind": "cold"}),
               (2100, "conv_state", {"from": "listening", "to": "off"})]
        rows = [{"seq": i, "run": "boot-h", "ev": ev, "mono_ns": int(t * 1e9), "wall": "2026-10-24T10:00:00.000Z", "data": d}
                for i, (t, ev, d) in enumerate(seq)]
        path = tmp / "probe-2026-10-24T10-00-00.000Z-boot-h.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in rows))
        card = sc.score_boot(sc.load_boots([path])[0])
        rc = card["recent_context"]
        self.assertTrue(rc["s1023_build"])
        self.assertEqual((rc["session_starts"], rc["items"], rc["sent"], rc["missing"]), (5, 4, 3, 1))
        self.assertEqual((rc["renewals"], rc["renewals_with_current"]), (2, 1))
        self.assertEqual((rc["colds"], rc["colds_with_earlier"]), (2, 1))
        self.assertEqual((rc["refreshes"], rc["asks"], rc["recall_ok"], rc["recall_not_ok"]), (1, 1, 1, 0))
        self.assertNotIn("history", card["targets"], "reported, never a target")
        text = sc.render([card])
        self.assertIn("history: 5 session start(s), 4 RECENT CONVERSATION item(s) (3 sent, 1 missing)", text)
        self.assertIn("renewals carrying this conversation 1/2", text)
        self.assertIn("cold starts with earlier talk 1/2", text)
        self.assertIn("recall ok 1/1", text)
        # A build before s1023 says so instead of counting zeros.
        old = sc.score_boot(sc.load_boots([FX / "probe-2026-10-02T10-00-00.000Z-boot-fx000001.jsonl"])[0])
        self.assertFalse(old["recent_context"]["logged"])
        self.assertFalse(old["recent_context"]["s1023_build"])
        self.assertIsNone(old["recent_context"]["missing"])
        self.assertIn("history: not logged", sc.render([old]))

    def test_rotated_file_continues_previous_launch(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        src = FX / "probe-2026-10-02T10-00-00.000Z-boot-fx000001.jsonl"
        lines = src.read_text().splitlines()
        head, rest = lines[:30], lines[30:]
        (tmp / "probe-2026-10-02T10-00-00.000Z-boot-fx000001.jsonl").write_text("\n".join(head) + "\n")
        first_rest = json.loads(rest[0])
        rotated_header = {"seq": 0, "run": "boot-rot00001", "ev": "header", "mono_ns": first_rest["mono_ns"],
                          "wall": first_rest["wall"], "data": {"header": {"auto": True}, "rotated": True}}
        (tmp / "probe-2026-10-02T10-00-35.000Z-boot-rot00001.jsonl").write_text(
            json.dumps(rotated_header) + "\n" + "\n".join(rest) + "\n")
        cards, _, launches = cards_for([tmp], [tmp])
        self.assertEqual(launches, 1)
        self.assertEqual(cards[0]["conversation_s"], 40.0)
        self.assertEqual(len(cards[0]["files"]), 2)

    @staticmethod
    def _boot(tmp, run, seq, header=None):
        rows = [{"seq": i, "run": run, "ev": ev, "mono_ns": int(t * 1e9), "wall": "2026-10-23T21:00:00.000Z", "data": d}
                for i, (t, ev, d) in enumerate([(0, "header", {"header": header or {}})] + seq)]
        path = tmp / f"probe-2026-10-23T21-00-00.000Z-{run}.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in rows))
        return path

    def test_same_uuid_different_build_dates_are_two_builds(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        talk = [(1, "conv_state", {"from": "off", "to": "listening"}), (30, "conv_state", {"from": "listening", "to": "off"})]
        stub = "de7e0000-0000-4000-8000-000000000000"   # a Debug build's stub UUID, shared by every Debug build
        a = self._boot(tmp, "boot-a", talk, {"appVersion": "0.1.0", "appBuild": "1", "buildUUID": stub,
                                             "buildDate": "2026-10-02T21:34:45Z"})
        b = self._boot(tmp, "boot-b", talk, {"appVersion": "0.1.0", "appBuild": "1", "buildUUID": stub,
                                             "buildDate": "2026-10-03T11:26:15Z"})
        keys = [sc.score_boot(sc.load_boots([p])[0])["build"]["key"] for p in (a, b)]
        self.assertEqual(keys, ["0.1.0(1)-de7e0000@1002T2134", "0.1.0(1)-de7e0000@1003T1126"])
        self.assertIsNone(sc.build_stamp(None))
        self.assertIsNone(sc.build_stamp("not a date"))

    def test_held_time_is_labelled_phone_in_use(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        held = {"phase": "held", "trigger": "sessionEnded", "why": "phone_in_use", "app_state": "background",
                "protected_data": True, "lock_notice_age_s": None}
        seq = [(1, "conv_state", {"from": "off", "to": "listening"}),
               (1, "lens_availability", {"from": "idle", "state": "available"}),
               (20, "lens_loss_cause", {"cause": "glassesEnded"}),
               (20, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
               (20, "lens_loss_cause", {"cause": "waitingForPause"}),
               (25, "dat_create_held", held),
               (40, "dat_create_held", {"phase": "released", "by": "app_active", "trigger": "sessionEnded", "held_s": 15}),
               (42, "lens_display_start_held", {"reason": "attached", "why": "phone_in_use", "app_state": "background",
                                                "protected_data": True, "lock_notice_age_s": None}),
               (44, "lens_display_gate", {"phase": "open", "by": "app_active", "reason": "attached", "held_s": 2}),
               (45, "lens_availability", {"from": "lost(lens_off)", "state": "available"}),
               (101, "conv_state", {"from": "listening", "to": "off"})]
        card = sc.score_boot(sc.load_boots([self._boot(tmp, "boot-h", seq)])[0])
        self.assertEqual(card["lens_down_s_by_cause"], {"phone_in_use": 17.0, "waitingForPause": 8.0})
        self.assertEqual((card["lens_held_s"], card["lens_holds"], card["lens_held_locked_s"]), (17.0, 2, 0.0))
        self.assertEqual(card["lens_losses"]["glassesEnded"]["count"], 1)  # the loss keeps its cause; held is its time
        self.assertAlmostEqual(card["lens_losses"]["glassesEnded"]["recovery_p50_s"], 25.0)
        text = sc.render([card])
        self.assertIn("lens held while the phone was in use: 17s of talk, 2 hold(s) (counts as lens down)", text)
        self.assertNotIn("held while locked", text)

    def test_a_hold_while_locked_is_flagged(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)

        def seq(notice_t, hold_t):
            return [(1, "conv_state", {"from": "off", "to": "listening"}),
                    (1, "lens_availability", {"from": "idle", "state": "available"}),
                    (notice_t, "app_lifecycle", {"event": "protected_data_unavailable", "app_state": "active",
                                                 "protected_data": True}),
                    (notice_t + 1.4, "app_lifecycle", {"event": "did_become_active", "app_state": "active",
                                                       "protected_data": True}),   # the stray activation (CR-1)
                    (hold_t, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
                    (hold_t, "dat_create_held", {"phase": "held", "trigger": "sessionEnded", "why": "phone_in_use"}),
                    (40, "dat_create_held", {"phase": "cleared", "by": "conversation_end", "trigger": "sessionEnded"}),
                    (40, "conv_state", {"from": "listening", "to": "off"})]

        card = sc.score_boot(sc.load_boots([self._boot(tmp, "boot-l", seq(10, 20))])[0])
        self.assertEqual(card["lens_held_s"], 20.0)
        self.assertEqual(card["lens_held_locked_s"], 20.0, "a hold while the phone was locked is a wrong one")
        self.assertIn("held while locked 20s (a wrong hold)", sc.render([card]))
        # Within the 4 s lock settle (+1 s) a hold is expected: a notice at 18 counts only from 23.
        late = sc.score_boot(sc.load_boots([self._boot(tmp, "boot-m", seq(18, 20))])[0])
        self.assertEqual(late["lens_held_s"], 20.0)
        self.assertEqual(late["lens_held_locked_s"], 17.0)

    # Review finding tests-tools#4: every way a hold ends. Held time is lens-down time labelled phone_in_use; once the
    # hold is over, the lens-down time after it keeps its own cause.
    HELD = {"phase": "held", "trigger": "sessionEnded", "why": "phone_in_use", "app_state": "background",
            "protected_data": True, "lock_notice_age_s": None}

    def _score(self, run, seq):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        return sc.score_boot(sc.load_boots([self._boot(tmp, run, seq)])[0])

    def test_lens_up_ends_a_hold_that_logged_no_release(self):
        seq = [(1, "conv_state", {"from": "off", "to": "listening"}),
               (1, "lens_availability", {"from": "idle", "state": "available"}),
               (10, "lens_loss_cause", {"cause": "glassesEnded"}),
               (10, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
               (10, "lens_loss_cause", {"cause": "waitingForPause"}),
               (12, "dat_create_held", self.HELD),
               # The lens comes back with no released / cleared logged: the hold is over all the same.
               (20, "lens_loss_cause", {"cause": None}),
               (20, "lens_availability", {"from": "lost(lens_off)", "state": "available"}),
               # A later loss with its own cause: its down time is the doff, not phone use.
               (30, "lens_loss_cause", {"cause": "doffed"}),
               (30, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
               (40, "lens_loss_cause", {"cause": None}),
               (40, "lens_availability", {"from": "lost(lens_off)", "state": "available"}),
               (50, "conv_state", {"from": "listening", "to": "off"})]
        card = self._score("boot-u", seq)
        self.assertEqual(card["lens_down_s_by_cause"], {"doffed": 10.0, "phone_in_use": 8.0, "waitingForPause": 2.0})
        self.assertEqual((card["lens_held_s"], card["lens_holds"], card["lens_held_locked_s"]), (8.0, 1, 0.0))
        self.assertEqual(sorted(card["lens_losses"]), ["doffed", "glassesEnded"])
        self.assertIn("lens held while the phone was in use: 8s of talk, 1 hold(s) (counts as lens down)", sc.render([card]))

    def test_the_conversation_end_ends_a_hold(self):
        seq = [(1, "conv_state", {"from": "off", "to": "listening"}),
               (1, "lens_availability", {"from": "idle", "state": "available"}),
               (10, "lens_loss_cause", {"cause": "glassesEnded"}),
               (10, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
               (10, "lens_loss_cause", {"cause": "waitingForPause"}),
               (12, "dat_create_held", self.HELD),
               # The conversation ends with the create still held; only conv_state says the hold is over.
               (20, "conv_state", {"from": "listening", "to": "off"}),
               (20, "lens_loss_cause", {"cause": None}),
               (20, "lens_availability", {"from": "lost(lens_off)", "state": "idle"}),
               # A new conversation whose lens is slow to start: that is not phone use.
               (30, "conv_state", {"from": "off", "to": "connecting"}),
               (30, "lens_availability", {"from": "idle", "state": "starting"}),
               (32, "conv_state", {"from": "connecting", "to": "listening"}),
               (36, "lens_availability", {"from": "starting", "state": "available"}),
               (50, "conv_state", {"from": "listening", "to": "off"})]
        card = self._score("boot-e", seq)
        self.assertEqual(card["lens_down_s_by_cause"], {"phone_in_use": 8.0, "starting": 6.0, "waitingForPause": 2.0})
        self.assertEqual((card["lens_held_s"], card["lens_holds"]), (8.0, 1))

    def test_cleared_ends_a_create_hold_and_a_display_hold_mid_conversation(self):
        seq = [(1, "conv_state", {"from": "off", "to": "listening"}),
               (1, "lens_availability", {"from": "idle", "state": "available"}),
               (10, "lens_loss_cause", {"cause": "glassesEnded"}),
               (10, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
               (10, "lens_loss_cause", {"cause": "waitingForPause"}),
               (12, "dat_create_held", self.HELD),
               # The glasses session is stopped: the held create is dropped and the lens stays down for its own reason.
               (20, "dat_create_held", {"phase": "cleared", "by": "stop", "trigger": "sessionEnded", "held_s": 8.0}),
               (20, "lens_loss_cause", {"cause": "disconnected"}),
               (30, "lens_loss_cause", {"cause": None}),
               (30, "lens_availability", {"from": "lost(lens_off)", "state": "available"}),
               (40, "lens_loss_cause", {"cause": "glassesEnded"}),
               (40, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
               (42, "lens_display_start_held", {"reason": "attached", "why": "phone_in_use", "app_state": "background",
                                                "protected_data": True, "lock_notice_age_s": None}),
               # The wearer hides the lens: the held display start is dropped; the hidden lens is not phone use.
               (45, "lens_hidden", {"source": "voice"}),
               (45, "lens_availability", {"from": "lost(lens_off)", "state": "hidden"}),
               (45, "lens_display_gate", {"phase": "cleared", "by": "hidden", "reason": "attached", "held_s": 3.0}),
               (55, "conv_state", {"from": "listening", "to": "off"})]
        card = self._score("boot-c", seq)
        self.assertEqual(card["lens_down_s_by_cause"],
                         {"disconnected": 10.0, "glassesEnded": 12.0, "phone_in_use": 11.0, "waitingForPause": 2.0})
        self.assertEqual((card["lens_held_s"], card["lens_holds"]), (11.0, 2))

    def test_an_unlock_before_a_hold_is_not_held_while_locked(self):
        seq = [(1, "conv_state", {"from": "off", "to": "listening"}),
               (1, "lens_availability", {"from": "idle", "state": "available"}),
               (5, "app_lifecycle", {"event": "protected_data_unavailable", "app_state": "background",
                                     "protected_data": True}),
               (8, "app_lifecycle", {"event": "protected_data_available", "app_state": "background",
                                     "protected_data": True}),   # unlocked again before the hold
               (20, "lens_loss_cause", {"cause": "glassesEnded"}),
               (20, "lens_availability", {"from": "available", "state": "lost(lens_off)"}),
               (20, "lens_loss_cause", {"cause": "waitingForPause"}),
               (21, "dat_create_held", self.HELD),
               (35, "dat_create_held", {"phase": "released", "by": "app_active", "trigger": "sessionEnded", "held_s": 14.0}),
               (37, "lens_loss_cause", {"cause": None}),
               (37, "lens_availability", {"from": "lost(lens_off)", "state": "available"}),
               (50, "conv_state", {"from": "listening", "to": "off"})]
        card = self._score("boot-k", seq)
        self.assertEqual((card["lens_held_s"], card["lens_holds"], card["lens_held_locked_s"]), (14.0, 1, 0.0))
        text = sc.render([card])
        self.assertIn("lens held while the phone was in use: 14s of talk, 1 hold(s) (counts as lens down)", text)
        self.assertNotIn("held while locked", text)

    # Review finding tests-tools#0: two session starts and no RECENT CONVERSATION item.
    TALK_WITHOUT_ITEMS = [(1, "conv_state", {"from": "off", "to": "listening"}),
                          (2, "conv_connected", {"kind": "cold"}),
                          (900, "conv_connected", {"kind": "renewal"}),
                          (1000, "conv_state", {"from": "listening", "to": "off"})]

    def test_a_missing_item_on_an_s1023_build_is_a_regression(self):
        # An s1023 build logs journal_state at every launch (journal on or off) and an item at every session start, so
        # session starts without one mean the wiring was lost, not that the build is old.
        talk = self.TALK_WITHOUT_ITEMS
        launch = [(0.5, "journal_state", {"enabled": False, "files": 0, "bytes": 0, "retention": "d7"})]
        card = self._score("boot-r", launch + talk)
        rc = card["recent_context"]
        self.assertEqual((rc["s1023_build"], rc["logged"], rc["session_starts"], rc["items"], rc["missing"]),
                         (True, False, 2, 0, 2))
        self.assertNotIn("history", card["targets"], "reported, never a target")
        text = sc.render([card])
        self.assertIn("history: REGRESSION: 2 session start(s) and no RECENT CONVERSATION item (2 missing)", text)
        self.assertNotIn("a build before s1023", text)
        # A lookup the history code logged marks an s1023 build too.
        ask = [(40, "recent_ask", {"tool": "quick_search", "archived": True})]
        by_ask = self._score("boot-q", talk[:2] + ask + talk[2:])
        self.assertEqual((by_ask["recent_context"]["s1023_build"], by_ask["recent_context"]["missing"]), (True, 2))
        self.assertIn("history: REGRESSION: 2 session start(s)", sc.render([by_ask]))
        # An item is itself an s1023 event: with no other one in the log, one item for two session starts is one missing.
        item = [(2, "recent_context_item", {"kind": "cold", "sent": True, "turns": 2, "current_turns": 0,
                                            "conversations": 1, "tokens": 300, "earlier": "ok"})]
        partial = self._score("boot-t", talk[:1] + item + talk[1:])
        self.assertEqual((partial["recent_context"]["s1023_build"], partial["recent_context"]["missing"]), (True, 1))
        self.assertIn("history: 2 session start(s), 1 RECENT CONVERSATION item(s) (1 sent, 1 missing)", sc.render([partial]))
        # An s1023 launch whose talk never reached a session start has nothing to check.
        no_start = self._score("boot-s", launch + [talk[0], talk[-1]])
        self.assertEqual(no_start["recent_context"]["missing"], 0)
        self.assertIn("history: no session start in this launch", sc.render([no_start]))

    def test_a_launch_without_s1023_events_is_a_build_before_s1023(self):
        card = self._score("boot-p", self.TALK_WITHOUT_ITEMS)
        rc = card["recent_context"]
        self.assertEqual((rc["s1023_build"], rc["logged"], rc["session_starts"], rc["missing"]), (False, False, 2, None))
        text = sc.render([card])
        self.assertIn("history: not logged (a build before s1023)", text)
        self.assertNotIn("REGRESSION", text)

    def test_counts_leave_cards_and_alerts(self):
        # Wave 2 leave-now L18 (docs/wave2/leave-now-design.md section 9): the session's leave cards and phone alerts,
        # counted from leave_card and leave_notice (codes and counts only). Reported, never a target.
        state = {"on": True, "auth": "always", "precise": True, "calendar": "full", "tfl": True, "mode": "auto",
                 "background": False}
        talk = [(1, "conv_state", {"from": "off", "to": "listening"}),
                (300, "conv_state", {"from": "listening", "to": "off"})]
        leave = [
            # A heads-up waits for the floor, then goes up while he is clearly engaged, so its alert goes (critique A1).
            (10, "leave_notice", {"op": "schedule", "kind": "heads_up", "lead_s": 600, "auth": "time_sensitive",
                                  "sound": True}),
            (20, "leave_card", {"kind": "heads_up", "path": "conversation", "decision": "hold", "why": "floor",
                                "held_s": 30}),
            (50, "leave_card", {"kind": "heads_up", "path": "conversation", "decision": "lens", "sent": True,
                                "reason": None, "engaged": True, "alert_kept": False, "day_used": 1, "trip_used": 1}),
            (51, "leave_notice", {"op": "cancel", "kind": "heads_up", "auth": "time_sensitive"}),
            (80, "leave_card", {"kind": "heads_up", "path": "conversation", "cleared": "done", "dismissed": True}),
            # The change card goes up while he is not engaged: its alert stays, updated and silent.
            (100, "leave_card", {"kind": "change", "path": "conversation", "decision": "lens", "sent": True,
                                 "reason": None, "engaged": False, "alert_kept": True, "day_used": 2, "trip_used": 2}),
            (101, "leave_notice", {"op": "update", "kind": "change", "lead_s": 120, "auth": "time_sensitive",
                                   "sound": False}),
            (130, "leave_card", {"kind": "change", "path": "conversation", "cleared": "replaced", "dismissed": False}),
            # The next trip's heads-up meets a lens he dismissed: the phone posts it at once, silently.
            (150, "leave_card", {"kind": "heads_up", "path": "conversation", "decision": "lens", "sent": False,
                                 "reason": "dismissed", "engaged": False, "alert_kept": True, "day_used": 2,
                                 "trip_used": 0}),
            (151, "leave_card", {"kind": "heads_up", "path": "conversation", "decision": "phone"}),
            (152, "leave_notice", {"op": "post", "kind": "heads_up", "lead_s": 0, "auth": "time_sensitive",
                                   "sound": False}),
            # He asks: the card goes up, then its one in-place update. A later ask finds the lens off, and a later
            # update finds its card gone.
            (200, "leave_card", {"kind": "asked", "path": "asked", "update": False, "sent": True, "reason": None}),
            (203, "leave_card", {"kind": "asked", "path": "asked", "update": True, "sent": True, "reason": None}),
            (250, "leave_card", {"kind": "asked", "path": "asked", "update": False, "sent": False,
                                 "reason": "lens_off"}),
            (255, "leave_card", {"kind": "asked", "path": "asked", "update": True, "sent": False, "reason": "gone"}),
            # A delivered alert taken out of Notification Center, and an add that failed.
            (260, "leave_notice", {"op": "remove_delivered", "kind": "heads_up", "auth": "time_sensitive"}),
            (270, "leave_notice", {"op": "add_failed", "code": 1}),
            # Never text: a value that does not look like a code counts as "other".
            (280, "leave_card", {"kind": "heads_up", "path": "conversation", "decision": "hold", "why": "Bush House"}),
        ]
        card = self._score("boot-lv", [(0.5, "leave_state", state)] + talk[:1] + leave + talk[1:])
        lv = card["leave"]
        c, a = lv["cards"], lv["alerts"]
        self.assertEqual((lv["logged"], lv["on"]), (True, True))
        self.assertEqual(c["sent"], {"conversation": 2, "asked": 1})
        self.assertEqual(c["kinds"], {"heads_up": 1, "change": 1, "asked": 1})
        self.assertEqual((c["engaged"], c["alert_kept"]), (1, 1))
        self.assertEqual(c["not_sent"], {"dismissed": 1, "lens_off": 1})
        self.assertEqual((c["updates"], c["updates_not_sent"]), (1, 1))
        self.assertEqual(c["held"], {"floor": 1, "other": 1})
        self.assertEqual(c["decisions"], {"hold": 2, "phone": 1})
        self.assertEqual(c["cleared"], {"done": 1, "replaced": 1})
        self.assertEqual((c["dismissed"], c["day_used_max"]), (1, 2))
        self.assertEqual(a["ops"], {"schedule": 1, "update": 1, "post": 1, "cancel": 1, "remove_delivered": 1,
                                    "add_failed": 1})
        self.assertEqual((a["set"], a["silent"], a["auth"]), (3, 2, "time_sensitive"))
        self.assertEqual(a["kinds"], {"heads_up": 2, "change": 1})
        self.assertNotIn("leave", card["targets"], "reported, never a target")
        self.assertNotIn("Bush House", json.dumps(lv))
        text = sc.render([card])
        # "sent", never "on the lens" or "shown": a sent card is not a seen card (critique A1, PM 2).
        self.assertIn("  leave cards: 3 sent to the lens (conversation 2, asked 1) · kinds asked 1, change 1, heads_up 1"
                      " · engaged 1, alert kept 1 · not sent: dismissed 1, lens_off 1"
                      " · asked card updates 1 (1 not sent) · waited: floor 1, other 1 · to the phone 1"
                      " · off the lens: done 1, replaced 1 (1 by his Done) · day count up to 2", text.splitlines())
        self.assertIn("  leave alerts: scheduled 1, updated 1, posted at once 1 (2 of 3 silent) · cancelled 1 · "
                      "taken out of Notification Center 1 · failed 1 · kinds heads_up 2, change 1 · "
                      "permission time_sensitive", text.splitlines())
        self.assertNotIn("Bush House", text)
        for line in (line for line in text.splitlines() if line.startswith("  leave ")):
            self.assertNotIn("on the lens", line)
            self.assertNotIn("shown", line)
        # A launch whose only leave activity is a phone alert (critique A1's fallback: the lens off, or he is not engaged):
        # counted, and printed as an alert with no card, never as "none".
        alert_only = self._score("boot-la", [(0.5, "leave_state", state)] + talk[:1]
                                 + [(10, "leave_notice", {"op": "schedule", "kind": "heads_up", "lead_s": 600,
                                                          "auth": "time_sensitive", "sound": True})] + talk[1:])
        la = alert_only["leave"]
        self.assertEqual(la["cards"]["sent"], {})
        self.assertEqual((la["alerts"]["ops"], la["alerts"]["set"], la["alerts"]["silent"]), ({"schedule": 1}, 1, 0))
        lines = sc.render([alert_only]).splitlines()
        self.assertIn("  leave cards: none", lines)
        self.assertIn("  leave alerts: scheduled 1 (0 of 1 silent) · kinds heads_up 1 · permission time_sensitive", lines)
        self.assertFalse(any(line.startswith("  leave cards and alerts:") for line in lines), lines)
        # Time to leave on (or off) with nothing due says so; a build without leave-now prints nothing.
        quiet = self._score("boot-lq", [(0.5, "leave_state", state)] + talk)
        self.assertIn("  leave cards and alerts: none (Time to leave on)", sc.render([quiet]).splitlines())
        off = self._score("boot-lo", [(0.5, "leave_state", dict(state, on=False))] + talk)
        self.assertIn("  leave cards and alerts: none (Time to leave off)", sc.render([off]).splitlines())
        before = self._score("boot-lb", talk)
        self.assertFalse(before["leave"]["logged"])
        self.assertNotIn("leave cards", sc.render([before]))

    def test_largest_copy_of_a_log_wins(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        name = "probe-2026-10-02T10-00-00.000Z-boot-fx000001.jsonl"
        (tmp / "runA" / "Documents" / "probe").mkdir(parents=True)
        (tmp / "runB" / "Documents" / "probe").mkdir(parents=True)
        full = (FX / name).read_text()
        (tmp / "runA" / "Documents" / "probe" / name).write_text("\n".join(full.splitlines()[:10]) + "\n")
        (tmp / "runB" / "Documents" / "probe" / name).write_text(full)
        logs = sc.discover_logs([tmp])
        self.assertEqual(len(logs), 1)
        self.assertIn("runB", str(logs[0]))


class HistoryAndPullTests(unittest.TestCase):
    def test_history_appends_once_per_session_keyed_by_build(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        cards, _, _ = cards_for()
        hist = tmp / "scorecards" / "history.jsonl"
        self.assertEqual(sc.append_history(cards, hist, now="2026-10-02T21:00:00+00:00"), 2)
        self.assertEqual(sc.append_history(cards, hist, now="2026-10-02T21:05:00+00:00"), 0)
        rows = [json.loads(l) for l in hist.read_text().splitlines()]
        self.assertEqual([r["build"] for r in rows], ["0.1.0(1)-aaaabbbb@1002T2000", "0.1.0(1)-11111111"])
        self.assertEqual(rows[0]["targets"]["lens_up"], "FAIL")
        self.assertEqual(rows[1]["crashes"], 1)

    def test_pull_when_phone_unreachable_returns_none(self):
        calls = []

        def runner(cmd, **kw):
            calls.append(cmd)
            return SimpleNamespace(returncode=1, stdout="", stderr="unavailable")

        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        folder, msg = sc.pull(tmp, "DEVICE", runner=runner, stamp="s1")
        self.assertIsNone(folder)
        self.assertIn("not reachable", msg)
        self.assertEqual(len(calls), 1)

    def test_pull_copies_documents_and_only_aster_crashes(self):
        calls = []

        def runner(cmd, **kw):
            calls.append(cmd)
            if "info" in cmd:
                listing = Path(cmd[cmd.index("--json-output") + 1])
                listing.write_text(json.dumps({"result": {"files": [
                    {"relativePath": "AsterPocket-2026-10-02-145049.ips"},
                    {"relativePath": "Retired/AsterPocket-2026-10-01-101010.ips"},
                    {"relativePath": "OtherApp-2026-10-02-145049.ips"},
                    {"relativePath": "JetsamEvent-2026-10-02.ips"}]}}))
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        folder, msg = sc.pull(tmp, "DEVICE", runner=runner, stamp="s2")
        self.assertEqual(folder, tmp / "s2")
        docs = [c for c in calls if "appDataContainer" in c]
        self.assertEqual(len(docs), 1)
        self.assertEqual(docs[0][docs[0].index("--domain-identifier") + 1], "app.aster.pocket")
        self.assertEqual(docs[0][docs[0].index("--source") + 1], "Documents")
        crash_sources = [c[c.index("--source") + 1] for c in calls if "copy" in c and "systemCrashLogs" in c]
        self.assertEqual(crash_sources, ["AsterPocket-2026-10-02-145049.ips", "Retired/AsterPocket-2026-10-01-101010.ips"])
        self.assertIn("2 of 2", msg)

    def test_main_runs_on_fixture_folder_without_phone(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        shutil.copytree(FX, tmp / "run1")
        hist = tmp / "history.jsonl"
        import io
        import contextlib
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = sc.main(["--root", str(tmp), "--no-pull", "--history", str(hist), "--json", "--symbols"])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("2 session(s)", out)
        self.assertTrue(hist.exists())
        payload = json.loads(out[out.index("\n{") + 1:])
        self.assertEqual(len(payload["sessions"]), 2)


if __name__ == "__main__":
    unittest.main()
