"""Offline tests for the M5 fixtures and bench (P6). No network, no keys.

    python3 -m unittest tools/m5bench/test_m5bench.py        (from the tree root)
    python3 tools/m5bench/test_m5bench.py
"""
from __future__ import annotations

import datetime as dt
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
TREE = HERE.parent.parent
FIXTURES = TREE / "docs" / "memory-import-m5" / "fixtures"
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(FIXTURES))
import reference_resolver as rr  # noqa: E402
import replay  # noqa: E402
import score  # noqa: E402

try:
    import PIL  # noqa: F401
    HAVE_PIL = True
except ImportError:
    HAVE_PIL = False


def _truth(name):
    return json.loads((FIXTURES / name).read_text())


def _e(weekday, start, end, title, location=None, weeks=None, **extra):
    return {"weekday": weekday, "start": start, "end": end, "title": title, "location": location, "weeks": weeks,
            **extra}


class FixtureFilesTests(unittest.TestCase):
    def test_resolver_check_passes(self):
        result = subprocess.run([sys.executable, str(FIXTURES / "reference_resolver.py"), "--check"])
        self.assertEqual(result.returncode, 0, "scenarios.json is stale: run reference_resolver.py")

    def test_truth_files_match_generator(self):
        result = subprocess.run([sys.executable, str(FIXTURES / "make_timetable_fixture.py"), "--check-truth"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_every_bench_fixture_and_truth_exists(self):
        for bench in score.BENCH:
            self.assertTrue((FIXTURES / bench["truth"]).exists(), bench["truth"])
            for name in bench.get("files", []):
                self.assertTrue((FIXTURES / name).exists(), name)
            for other in bench.get("union", []) + ([bench["with"]] if bench.get("with") else []):
                self.assertIn(other, score.BENCH_BY_ID)

    def test_truth_entries_are_well_formed(self):
        for path in sorted(FIXTURES.glob("*.truth.json")):
            truth = json.loads(path.read_text())
            if "schedule" not in truth:
                continue
            for e in truth["schedule"]["entries"]:
                with self.subTest(file=path.name, title=e["title"]):
                    self.assertRegex(e["start"], r"^\d{2}:\d{2}$")
                    self.assertRegex(e["end"], r"^\d{2}:\d{2}$")
                    self.assertLessEqual(len(e["title"]), 80)
                    if e.get("dates"):
                        for d in e["dates"]:
                            self.assertEqual(dt.date.fromisoformat(d).isoweekday(), e["weekday"])
                    elif truth["schedule"].get("kind") != "work":
                        self.assertLess(e["start"], e["end"])
                    if e.get("weeks"):
                        self.assertIsNotNone(score.normalise_weeks(e["weeks"])["weeks"])

    def test_fixture_shapes_match_spec_table(self):
        rota = _truth("tt_large_rota.truth.json")["schedule"]
        self.assertEqual(len(rota["entries"]), 130)
        self.assertTrue(any(e["end"] < e["start"] for e in rota["entries"]), "overnight shifts present")
        par = _truth("tt_programme_parallel.truth.json")["schedule"]
        self.assertEqual(len(par["entries"]), 40)
        self.assertTrue(par["has_parallel"])
        weekly = _truth("tt_weekly_pages.truth.json")["schedule"]
        occurrences = sum(len(score.normalise_weeks(e["weeks"])["weeks"]) for e in weekly["entries"])
        self.assertEqual(occurrences, 180)
        self.assertEqual(len(weekly["entries"]), 16)
        for name in ("tt_app_day", "tt_app_3day"):
            s = _truth(f"{name}.truth.json")["schedule"]
            self.assertFalse(s["weekly_pattern"])
            self.assertTrue(all(e.get("dates") for e in s["entries"]))
        grid = _truth("tt_gridlines_only.truth.json")["schedule"]
        self.assertTrue(all(e.get("time_printed") is False for e in grid["entries"]))
        sci = _truth("tt_scientia_grid.truth.json")["schedule"]
        self.assertEqual(sci["week1_source"], "derived")
        self.assertEqual(sci["week1_monday"], "2026-08-10")      # week 9 = Mon 5 Oct 2026, printed once
        ab = _truth("tt_week_ab.truth.json")["schedule"]
        self.assertEqual(ab["cycle"], {"length": 2, "labels": ["A", "B"]})
        self.assertIsNone(ab["week1_monday"])
        a, b = _truth("tt_split_a.truth.json"), _truth("tt_split_b.truth.json")
        v1 = _truth("timetable_v1.truth.json")
        self.assertEqual(len(a["schedule"]["entries"]) + len(b["schedule"]["entries"]), len(v1["schedule"]["entries"]))

    def test_pdf_fixtures(self):
        self.assertEqual(replay.pdf_pages((FIXTURES / "tt_weekly_pages.pdf").read_bytes()), 12)
        self.assertEqual(replay.pdf_pages((FIXTURES / "tt_large_rota.pdf").read_bytes()), 6)
        rotated = (FIXTURES / "tt_rotated.pdf").read_bytes()
        self.assertEqual(replay.pdf_pages(rotated), 1)
        self.assertIn(b"/Rotate 90", rotated)
        self.assertEqual(replay.pdf_pages((FIXTURES / "timetable_v1.pdf").read_bytes()), 1)

    def test_ics_truth_is_v1_over_sixteen_weeks(self):
        ics = (FIXTURES / "tt_v1.ics").read_bytes()
        self.assertIn(b"\r\n", ics)
        text = ics.decode()
        self.assertEqual(text.count("BEGIN:VEVENT"), 10)
        self.assertEqual(text.count("RRULE:FREQ=WEEKLY;COUNT="), 10)
        # Reading week 6 is skipped by EXDATE for the 6 classes whose weeks span it with a gap.
        self.assertEqual(text.count("EXDATE;TZID=Europe/London:202611"), 6)
        occ = _truth("tt_v1.ics.truth.json")["occurrences"]
        v1 = _truth("timetable_v1.truth.json")["schedule"]["entries"]
        self.assertEqual(len(occ), sum(len(score.normalise_weeks(e["weeks"])["weeks"]) for e in v1))
        self.assertTrue(any(o["start"].endswith("+00:00") for o in occ) and any(o["start"].endswith("+01:00")
                                                                                for o in occ))

    def test_login_fixture(self):
        pre = _truth("tt_login.preprocessed.json")
        self.assertEqual(set(pre), {"title", "url", "text", "hasPassword"})
        self.assertTrue(pre["hasPassword"])
        self.assertLess(len(pre["text"].split()), 300)
        self.assertTrue(pre["url"].startswith("https://"))
        self.assertEqual(_truth("tt_login.truth.json")["expected"]["status"], "needsSignIn")


class ResolverRuleTests(unittest.TestCase):
    """The rules a Swift port gets wrong most easily (floor division, positive modulo, parser, note link)."""

    def _set(self, entries, **st):
        base = {"id": "s", "label": "x", "kind": "classes", "timezone": "Europe/London", "validFrom": None,
                "validTo": None, "validToSource": "printed", "week1Monday": None, "anchored": False, "cycle": None,
                "exceptDates": [], "hiddenGroups": [], "status": "active", "createdAt": "2026-09-01T00:00:00Z",
                "updatedAt": "2026-09-01T00:00:00Z"}
        return {"set": base | st, "entries": entries}

    def test_cycle_before_anchor_uses_floor_and_positive_mod(self):
        entry = {"id": "e", "weekday": 1, "start": "09:00", "end": "10:00", "title": "B class", "cycleSlot": 1}
        item = self._set([entry], cycle={"length": 2, "labels": ["A", "B"], "anchorMonday": "2026-10-12",
                                         "anchorSlot": 0})
        self.assertEqual(rr.entry_on(entry, item["set"], dt.date(2026, 10, 5)), (True, None))    # one week before
        self.assertEqual(rr.entry_on(entry, item["set"], dt.date(2026, 9, 28))[0], False)        # two weeks before

    def test_weeks_before_week1_never_match(self):
        entry = {"id": "e", "weekday": 1, "start": "09:00", "end": "10:00", "title": "x", "weeks": [[1, 11]]}
        item = self._set([entry], week1Monday="2026-09-28", anchored=True)
        self.assertFalse(rr.entry_on(entry, item["set"], dt.date(2026, 9, 21))[0])    # week 0
        self.assertEqual(rr.entry_on(entry, item["set"], dt.date(2026, 9, 28)), (True, None))

    def test_parse_time_rules(self):
        cases = {"2pm": (14, 0), "2": (14, 0), "half four": (16, 30), "06:30": (6, 30), "6:30": (18, 30),
                 "7": (7, 0), "12am": (0, 0), "12pm": (12, 0), "noon": (12, 0), "quarter to five": (16, 45),
                 "9:75": None, "13pm": None, "teatime": None}
        for text, want in cases.items():
            self.assertEqual(rr.parse_time(text), want, text)

    def test_thursday_2pm_asked_thursday_3pm_is_next_week(self):
        now = dt.datetime.fromisoformat("2026-10-08T15:00:00+01:00")
        q = rr.resolve_args({"ask": "free", "day": "thursday", "time": "2pm"}, now)
        self.assertEqual(q["start"], "2026-10-15T14:00:00+01:00")
        self.assertEqual(rr.resolve_args({"ask": "day", "day": "blursday"}, now), {"error": "which_day"})

    def test_note_link_ambiguous_title_links_nothing(self):
        entries = [{"id": "a", "weekday": 1, "start": "09:00", "end": "10:00", "title": "Physics Lab"},
                   {"id": "b", "weekday": 2, "start": "09:00", "end": "10:00", "title": "Chemistry Lab"}]
        item = self._set(entries)
        note = {"id": "n", "text": "lab moved to 2.01", "createdAt": "2026-10-01T00:00:00Z", "source": "autoLearned"}
        self.assertEqual(rr.link_notes(item, [note]), {})
        note2 = dict(note, text="physics lab moved to 2.01")
        self.assertEqual(rr.link_notes(item, [note2]), {"a": {"id": "n", "room": "2.01", "time": None}})
        older = dict(note2, createdAt="2026-08-01T00:00:00Z")
        self.assertEqual(rr.link_notes(item, [older]), {})
        typed = dict(note2, source="phoneTyped")
        self.assertEqual(rr.link_notes(item, [typed]), {})

    def test_scenarios_cover_the_spec_list(self):
        ids = [s["id"] for s in json.loads((FIXTURES / "scenarios.json").read_text())["scenarios"]]
        for prefix in [f"S{i}-" for i in range(1, 21)]:
            self.assertTrue(any(i.startswith(prefix) for i in ids), prefix)


class NormaliseWeeksTests(unittest.TestCase):
    def test_t2_table(self):
        n = score.normalise_weeks
        r = lambda *xs: frozenset(w for a, b in xs for w in range(a, b + 1))   # noqa: E731
        self.assertEqual(n("1-5, 7-11")["weeks"], r((1, 5), (7, 11)))
        self.assertEqual(n("Wks 1–5,7–11")["weeks"], r((1, 5), (7, 11)))
        self.assertEqual(n("Weeks 2 - 11")["weeks"], r((2, 11)))
        self.assertEqual(n("odd")["parity"], "odd")
        self.assertEqual(n("Even")["parity"], "even")
        self.assertEqual(n("29/9-27/10, 10/11-8/12", "2026-09-28")["date_ranges"],
                         (("2026-09-29", "2026-10-27"), ("2026-11-10", "2026-12-08")))
        self.assertEqual(n("4/1-29/3", "2026-09-28")["date_ranges"], (("2027-01-04", "2027-03-29"),))
        self.assertTrue(n("weeks one to five")["unknown"])
        self.assertIsNone(n(None)["weeks"])
        self.assertEqual(n([[1, 3], [5, 5]])["weeks"], r((1, 3), (5, 5)))


class ScoreTests(unittest.TestCase):
    TRUTH = {"valid_from": "2026-09-28", "entries": [
        _e(1, "09:00", "11:00", "Algorithms and Data Structures", "Harland Building S2.01", "1-5, 7-11"),
        _e(2, "10:00", "12:00", "Computer Systems", "Mercer Hall 1.70", "1-11"),
        _e(4, "12:00", "13:00", "Discrete Mathematics Seminar", "Mercer Hall 2.40", "2-11")]}

    def out(self, *entries):
        return {"entries": [dict(e, agreement=e.get("agreement", "both")) for e in entries]}

    def test_perfect(self):
        r = score.score_schedule(self.TRUTH, self.out(*[dict(e, weeks=e["weeks"].replace(" ", ""))
                                                        for e in self.TRUTH["entries"]]))
        self.assertEqual((r["f1"], r["wrong_unhedged_times"], r["phantoms"]), (1.0, 0, 0))

    def test_wrong_time_unhedged_vs_hedged(self):
        t = self.TRUTH["entries"]
        r = score.score_schedule(self.TRUTH, self.out(dict(t[0], end="10:30"), t[1], dict(t[2], start="12:30",
                                                                                          agreement="first")))
        self.assertEqual(r["wrong_unhedged_times"], 1)
        self.assertEqual(r["wrong_hedged_times"], 1)
        self.assertEqual(r["correct"], 1)
        self.assertLess(r["f1"], 0.5)

    def test_time_not_printed_is_hedged(self):
        t = self.TRUTH["entries"]
        r = score.score_schedule(self.TRUTH, self.out(dict(t[0], end="10:30", time_printed=False)))
        self.assertEqual((r["wrong_unhedged_times"], r["wrong_hedged_times"]), (0, 1))

    def test_location_weeks_phantom_and_padding(self):
        t = self.TRUTH["entries"]
        r = score.score_schedule(self.TRUTH, self.out(
            dict(t[0], start="9:00", location="harland  building s2.01", weeks="Wks 1–5, 7–11"),
            dict(t[1], location="Mercer Hall 1.71"), dict(t[2], weeks="1-11"),
            _e(5, "10:00", "11:00", "Imaginary Lab", "Nowhere")))
        self.assertEqual(r["correct"], 1)
        self.assertEqual(r["phantoms_unhedged"], 1)
        self.assertEqual(sorted(p["kind"] for p in r["problems"]), ["location", "weeks"])

    def test_groups_and_cycle_slots_keep_parallel_entries_apart(self):
        truth = {"cycle": {"length": 2, "labels": ["A", "B"]}, "entries": [
            _e(1, "14:00", "16:00", "Mechanics Lab", "Room 1", "1-11", group="Lab Group A"),
            _e(1, "14:00", "16:00", "Mechanics Lab", "Room 2", "1-11", group="Lab Group B"),
            _e(2, "09:00", "10:00", "Tort Law", "Law 1", None, cycle_slot=1)]}
        out = self.out(dict(truth["entries"][1]), dict(truth["entries"][0]),
                       dict(truth["entries"][2], cycle_slot="B"))
        r = score.score_schedule(truth, out)
        self.assertEqual(r["correct"], 3)
        swapped = self.out(dict(truth["entries"][0], location="Room 2"), dict(truth["entries"][1], location="Room 1"))
        self.assertEqual(score.score_schedule(truth, swapped)["correct"], 0)

    def test_dated_entries_and_date_ranges(self):
        truth = {"valid_from": "2026-09-28", "entries": [
            _e(3, "09:00", "10:00", "Discrete Mathematics", "Q", None, dates=["2026-10-07"]),
            _e(2, "09:00", "10:00", "Accounting", "H", None,
               date_ranges=[{"from": "2026-09-29", "to": "2026-10-27"}])]}
        good = self.out(dict(truth["entries"][0]), dict(truth["entries"][1], date_ranges="29/9-27/10"))
        self.assertEqual(score.score_schedule(truth, good)["correct"], 2)
        weekly = self.out(dict(truth["entries"][0], dates=None))
        r = score.score_schedule(truth, weekly)
        self.assertEqual((r["matched"], r["dated_entries"]), (0, 0))

    def test_empty_output(self):
        r = score.score_schedule(self.TRUTH, None)
        self.assertEqual((r["f1"], r["output_entries"]), (0.0, 0))


class GateAndReportTests(unittest.TestCase):
    def _record(self, fixture, run, schedule, *, status=200, wall=9000, readers=None, upstream=None):
        return {"v": 1, "fixture": fixture, "run": run, "status": status, "wall_ms": wall,
                "response": {"schedule": schedule, "readers": readers or {"first": "g", "second": "o", "ms": [7000, 8000],
                                                                         "dropped_by_validation": 1}},
                "upstream": upstream or []}

    def _v1_schedule(self, **changes):
        entries = [dict(e, agreement="both") for e in _truth("timetable_v1.truth.json")["schedule"]["entries"]]
        for i, patch in changes.items():
            entries[int(i)].update(patch)
        return {"entries": entries, "weekly_pattern": True, "truncated": False, "replaces_ref": None}

    def test_strict_gate_and_wrong_time(self):
        bench = score.BENCH_BY_ID["v1_png"]
        ok = score.score_run(bench, [self._record("v1_png", 0, self._v1_schedule())])
        self.assertTrue(ok["gate"]["pass"])
        self.assertEqual(ok["drop_rate"], round(1 / 11, 4))
        bad = score.score_run(bench, [self._record("v1_png", 0, self._v1_schedule(**{"0": {"start": "09:30"}}))])
        self.assertFalse(bad["gate"]["pass"])
        self.assertIn("1 wrong unhedged time(s)", bad["gate"]["why"])

    def test_route_failure_fails_even_report_gates(self):
        r = score.score_run(score.BENCH_BY_ID["tt_week_ab"], [self._record("tt_week_ab", 0, None, status=503)])
        self.assertFalse(r["gate"]["pass"])

    def test_hedged_single_day_replace_deadline_gates(self):
        g = _truth("tt_gridlines_only.truth.json")["schedule"]["entries"]
        hedged = {"entries": [dict(e, time_printed=False, agreement="both") for e in g]}
        self.assertTrue(score.score_run(score.BENCH_BY_ID["tt_gridlines_only"],
                                        [self._record("tt_gridlines_only", 0, hedged)])["gate"]["pass"])
        unhedged = {"entries": [dict(e, time_printed=True, agreement="both") for e in g]}
        self.assertFalse(score.score_run(score.BENCH_BY_ID["tt_gridlines_only"],
                                         [self._record("tt_gridlines_only", 0, unhedged)])["gate"]["pass"])
        day = _truth("tt_app_day.truth.json")["schedule"]["entries"]
        weekly = {"entries": [dict(e, dates=None, agreement="both") for e in day], "weekly_pattern": True}
        self.assertFalse(score.score_run(score.BENCH_BY_ID["tt_app_day"],
                                         [self._record("tt_app_day", 0, weekly)])["gate"]["pass"])
        v2 = dict(self._v1_schedule(), replaces_ref="s1")
        self.assertNotIn("replaces_ref", " ".join(score.score_run(
            score.BENCH_BY_ID["v2_after_v1"], [self._record("v2_after_v1", 0, v2)])["gate"]["why"]))
        b = {"entries": [dict(e, agreement="both") for e in _truth("tt_split_b.truth.json")["schedule"]["entries"]],
             "replaces_ref": "s1"}
        self.assertFalse(score.score_run(score.BENCH_BY_ID["tt_split_b"],
                                         [self._record("tt_split_b", 0, b)])["gate"]["pass"])
        rota = {"entries": [dict(e, agreement="both") for e in _truth("tt_large_rota.truth.json")["schedule"]["entries"]]}
        slow = score.score_run(score.BENCH_BY_ID["tt_large_rota"], [self._record("tt_large_rota", 0, rota, wall=51000)])
        self.assertFalse(slow["gate"]["pass"])
        self.assertEqual(slow["f1"], 1.0)

    def test_records_union_percentiles_and_tokens(self):
        a = _truth("tt_split_a.truth.json")["schedule"]["entries"]
        b = _truth("tt_split_b.truth.json")["schedule"]["entries"]
        upstream = [{"host": "generativelanguage.googleapis.com", "status": 200, "ms": 7000,
                     "body": {"usageMetadata": {"candidatesTokenCount": 300, "thoughtsTokenCount": 20}}},
                    {"host": "api.openai.com", "status": 200, "ms": 8000, "body": {"usage": {"output_tokens": 280}}},
                    {"host": "api.anthropic.com", "status": 200, "ms": 9000, "usage": {"output_tokens": 5}}]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            for run, wall in ((0, 8000), (1, 12000)):
                for fid, entries in (("tt_split_a", a), ("tt_split_b", b)):
                    rec = self._record(fid, run, {"entries": [dict(e, agreement="both") for e in entries]},
                                       wall=wall, upstream=upstream)
                    (d / f"{fid}.run{run}.json").write_text(json.dumps(rec))
            (d / "junk.json").write_text("{not json")
            report = score.score_all(score.load_records(d))
        union = report["fixtures"]["split_union"]
        self.assertEqual((union["runs"], union["f1_min"], union["pass"]), (2, 1.0, True))
        self.assertEqual(report["fixtures"]["tt_split_a"]["pass"], None)
        self.assertEqual(report["fixtures"]["tt_split_a"]["output_tokens_mean"], 605)
        self.assertEqual((report["whole"]["wall_p50"], report["whole"]["wall_p90"]), (10000.0, 12000.0))
        self.assertIn("split_union", score.markdown(report))
        self.assertEqual(score.percentile([1, 2, 3, 4], 0.5), 2.5)
        self.assertIsNone(score.percentile([], 0.5))

    def test_cli_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = io.StringIO()
            old = sys.stderr
            sys.stderr = out
            try:
                self.assertEqual(score.main([tmp]), 2)
            finally:
                sys.stderr = old


class ReplayOfflineTests(unittest.TestCase):
    def test_env_reader_allowlist_and_redaction(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = Path(tmp) / ".env.providers"
            env.write_text("# comment\nGEMINI_API_KEY=AIzaFAKEFAKEFAKEFAKE123\nANTHROPIC_API_KEY='sk-ant-fakefakefake'\n"
                           "OTHER_SECRET=nope\nOPENAI_API_KEY=bad key with spaces\n")
            keys = replay.read_provider_env(env)
            self.assertEqual(set(keys), {"GEMINI_API_KEY", "ANTHROPIC_API_KEY"})
            message = replay.redact("failed with AIzaFAKEFAKEFAKEFAKE123 and sk-ant-fakefakefake", keys)
            self.assertNotIn("FAKEFAKE", message)
            self.assertNotIn("fakefakefake", message)
            self.assertEqual(replay.read_provider_env(Path(tmp) / "missing"), {})

    def test_env_files_merge_in_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / "a.env", Path(tmp) / "b.env"
            a.write_text("ASTER_OPENAI_API_KEY=sk-fakeopenaifake\nOTHER=x\n")
            b.write_text("GEMINI_API_KEY=AIzaFAKEFAKEFAKE\nANTHROPIC_API_KEY=sk-ant-fakefake\n")
            keys = replay.read_provider_envs([a, b, Path(tmp) / "missing"])
            self.assertEqual(set(keys), {"ASTER_OPENAI_API_KEY", "GEMINI_API_KEY", "ANTHROPIC_API_KEY"})

    def test_plan_pulls_in_dependencies(self):
        ids = [b["id"] for b in replay.plan(["split_union", "v2_after_v1"])]
        self.assertEqual(ids.index("v1_png") < ids.index("v2_after_v1"), True)
        self.assertEqual(set(ids), {"v1_png", "v2_after_v1", "tt_split_a", "tt_split_b"})
        self.assertNotIn("split_union", [b["id"] for b in replay.plan(None)])

    def test_build_request_shape(self):
        body = replay.build_request(score.BENCH_BY_ID["tt_large_rota"])
        self.assertEqual(set(body), {"job", "origin", "timezone", "at", "parts", "hint", "notes", "schedules"})
        self.assertEqual(body["parts"][0]["pages"], 6)
        self.assertEqual(body["hint"], "timetable")
        prior = score.truth_for(score.BENCH_BY_ID["v1_png"])
        ref = replay.schedule_ref("s1", prior)
        self.assertEqual(ref["weekdays"], [1, 2, 3, 4, 5])
        self.assertLessEqual(len(ref["titles"]), 20)

    @unittest.skipUnless(HAVE_PIL, "Pillow not installed")
    def test_image_part_is_phone_jpeg(self):
        import base64
        from PIL import Image
        part = replay.image_part(FIXTURES / "tt_app_3day.png")
        self.assertEqual(part["mime"], "image/jpeg")
        img = Image.open(io.BytesIO(base64.b64decode(part["data"])))
        self.assertLessEqual(max(img.size), replay.MAX_IMAGE_SIDE)
        self.assertEqual(img.format, "JPEG")
        self.assertFalse(img.getexif())

    @unittest.skipUnless(HAVE_PIL, "Pillow not installed")
    def test_dry_run_validates_with_backend(self):
        out = io.StringIO()
        old = sys.stdout
        sys.stdout = out
        try:
            code = replay.dry_run(replay.plan(["v1_png", "tt_rotated"]))
        finally:
            sys.stdout = old
        self.assertEqual(code, 0, out.getvalue())
        self.assertNotIn("FAILED", out.getvalue())


if __name__ == "__main__":
    unittest.main()
