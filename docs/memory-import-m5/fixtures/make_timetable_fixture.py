#!/usr/bin/env python3
"""Synthetic timetable fixtures for Memory import M5 (SPEC.md rev 2 section 9.1).

Everything here is invented: "Northbridge University", its buildings, the modules, the café and the student. No real
person, institution or document is depicted. Rendering needs Pillow and NumPy; the truth files need neither.

    python3 make_timetable_fixture.py                # writes the revision 2 fixtures (+ truth) next to this file
    python3 make_timetable_fixture.py --legacy       # also rewrites the revision 1 v1/v2 files (kept by default)
    python3 make_timetable_fixture.py --truth-only   # truth / ics / login files only (no Pillow)
    python3 make_timetable_fixture.py --check-truth  # exits 1 if any truth / ics / login file differs from the code

Revision 1 files (kept byte for byte unless --legacy):
    timetable_v1.png / .pdf / _photo.jpg, timetable_v2.png, timetable_v1.truth.json, timetable_v2.truth.json
Revision 2 files (each image/PDF fixture has <id>.truth.json; SPEC 9.1 table):
    tt_scientia_grid.png        days as rows, times across, merged spans, "Wks 9-19", one printed per-week date
    tt_gridlines_only.png       blocks with no printed times (time_printed false: hedge or drop, never a wrong time)
    tt_offset_starts.png        09:05-09:55, 11:10-12:00 ...
    tt_ampm.png                 "9am-11am", "1.30pm-3pm" ...
    tt_week_ab.png              Week A / Week B grids (cycle, unanchored)
    tt_programme_parallel.png   Lab Group A / B / C in the same slots, 40 entries (has_parallel)
    tt_weekly_pages.pdf         12 pages, one dated week per page, 15 classes each (collapse rule)
    tt_app_day.png              uni-app phone screenshot, one day (single-day rule)
    tt_app_3day.png             uni-app phone screenshot, three days
    tt_dark.png                 v1 in dark mode (truth = v1)
    tt_rotated.pdf              v1 stored rotated with /Rotate 90 (truth = v1)
    tt_weeks_dates.png          list layout, weeks column "29/9-27/10, 10/11-8/12" (date_ranges)
    tt_large_rota.pdf           130 dated shifts on 6 pages (120+ bench case)
    tt_split_a.png, tt_split_b.png   Mon-Wed, then Thu-Fri of v1 (union, not replace)
    tt_v1.ics (+ tt_v1.ics.truth.json: every v1 occurrence over 16 weeks)   phone iCal parser
    tt_login.html (+ tt_login.preprocessed.json, tt_login.truth.json)       needsSignIn
The renders are deterministic (no randomness except a fixed seed), so hashes are stable on the same Pillow.
"""
from __future__ import annotations

import datetime as dt
import io
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
FONT = "/System/Library/Fonts/Supplemental/Arial.ttf"
FONT_BOLD = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
SYNTHETIC = "synthetic; Northbridge University and everything on it is invented"

DAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday"]
FIRST_HOUR, LAST_HOUR = 9, 18          # revision 1 grid rows 09:00 .. 18:00

# ---------------------------------------------------------------------------------------------------------------
# Revision 1 data (unchanged)
# weekday: ISO 1..7. weeks: teaching weeks (week 1 = Monday 28 Sep 2026; week 6 is reading week).
V1 = [
    {"weekday": 1, "start": "09:00", "end": "11:00", "title": "Algorithms and Data Structures", "type": "Lecture",
     "location": "Harland Building S2.01", "weeks": "1-5, 7-11"},
    {"weekday": 1, "start": "14:00", "end": "15:00", "title": "Algorithms Tutorial", "type": "Tutorial",
     "location": "Quay Building K0.18", "weeks": "2-5, 7-11"},
    {"weekday": 2, "start": "10:00", "end": "12:00", "title": "Computer Systems", "type": "Lecture",
     "location": "Mercer Hall 1.70", "weeks": "1-11"},
    {"weekday": 2, "start": "13:00", "end": "15:00", "title": "Computer Systems Lab", "type": "Lab",
     "location": "Harland Building 6.01", "weeks": "1-5, 7-11"},
    {"weekday": 3, "start": "09:00", "end": "10:00", "title": "Discrete Mathematics", "type": "Lecture",
     "location": "Quay Building S-2.18", "weeks": "1-11"},
    {"weekday": 3, "start": "11:00", "end": "13:00", "title": "Machine Learning", "type": "Lecture",
     "location": "Harland Building N0.01", "weeks": "1-5, 7-11"},
    {"weekday": 4, "start": "12:00", "end": "13:00", "title": "Discrete Mathematics Seminar", "type": "Seminar",
     "location": "Mercer Hall 2.40", "weeks": "2-11"},
    {"weekday": 4, "start": "15:00", "end": "17:00", "title": "Software Engineering Group Project", "type": "Workshop",
     "location": "Harland Building 4.04", "weeks": "1-5, 7-11"},
    {"weekday": 5, "start": "10:00", "end": "11:00", "title": "Machine Learning Lab", "type": "Lab",
     "location": "Harland Building 6.01", "weeks": "3-5, 7-11"},
    {"weekday": 5, "start": "14:00", "end": "16:00", "title": "Ethics in Computing", "type": "Lecture",
     "location": "Quay Building S0.13", "weeks": "1-5"},
]

# Revised 14 Oct 2026: the Friday lab moves to 11:00-12:00 in Quay 3.02; Ethics moves room.
V2 = [dict(e) for e in V1]
V2[8].update(start="11:00", end="12:00", location="Quay Building 3.02")
V2[9].update(location="Mercer Hall G.05")

META = {
    "institution": "Northbridge University",
    "student": "A. Student",
    "student_number": "20481234",
    "programme": "BSc Computer Science, Year 2",
    "term": "Autumn term 2026",
    "week1_monday": "2026-09-28",
    "teaching_weeks": "1-11",
    "reading_week": 6,
    "valid_from": "2026-09-28",
    "valid_to": "2026-12-11",
    "timezone": "Europe/London",
}

PALETTE = {"Lecture": (214, 230, 250), "Tutorial": (225, 243, 222), "Lab": (252, 236, 210),
           "Seminar": (238, 226, 248), "Workshop": (250, 222, 226), "Practical": (252, 236, 210)}
DARK_PALETTE = {"Lecture": (38, 64, 110), "Tutorial": (40, 86, 52), "Lab": (110, 74, 28),
                "Seminar": (80, 52, 110), "Workshop": (112, 44, 56), "Practical": (110, 74, 28)}

# ---------------------------------------------------------------------------------------------------------------
# Revision 2 data. Every entry: weekday, start, end, title, type (kind), location, weeks (normalised text or None);
# optional weeks_text (as printed), group, cycle_slot, date_ranges, dates, time_printed.


def _e(weekday, start, end, title, kind, location, weeks="1-11", **extra):
    return {"weekday": weekday, "start": start, "end": end, "title": title, "type": kind, "location": location,
            "weeks": weeks, **extra}


AUTUMN = {"valid_from": "2026-09-28", "valid_to": "2026-12-11", "week1_monday": "2026-09-28",
          "week1_source": "printed", "timezone": "Europe/London"}

OFFSET = [
    _e(1, "09:05", "09:55", "Linear Algebra", "Lecture", "Harland Building S2.01"),
    _e(1, "11:10", "12:00", "Linear Algebra Problems Class", "Tutorial", "Quay Building K0.18", "2-11"),
    _e(2, "10:05", "11:55", "Probability and Statistics", "Lecture", "Mercer Hall 1.70"),
    _e(3, "13:10", "14:00", "Calculus II", "Lecture", "Harland Building N0.01"),
    _e(3, "14:05", "15:55", "Calculus II Workshop", "Workshop", "Harland Building 4.04", "1-5, 7-11"),
    _e(4, "09:05", "10:55", "Numerical Methods", "Lecture", "Quay Building S0.13"),
    _e(4, "15:10", "16:00", "Numerical Methods Lab", "Lab", "Harland Building 6.01", "3-11"),
    _e(5, "12:05", "12:55", "Mathematical Modelling", "Seminar", "Mercer Hall 2.40"),
]

AMPM = [  # (entry, printed time text)
    (_e(1, "09:00", "11:00", "Introduction to Psychology", "Lecture", "Mercer Hall G.05"), "9am-11am"),
    (_e(1, "13:30", "15:00", "Research Methods", "Seminar", "Quay Building 2.14"), "1.30pm-3pm"),
    (_e(2, "10:15", "11:45", "Cognitive Psychology", "Lecture", "Harland Building S2.01"), "10.15am-11.45am"),
    (_e(2, "12:00", "13:00", "Statistics for Psychology", "Lab", "Harland Building 6.03"), "12pm-1pm"),
    (_e(3, "11:00", "12:30", "Developmental Psychology", "Lecture", "Mercer Hall 1.70"), "11am-12.30pm"),
    (_e(4, "14:00", "16:00", "Social Psychology", "Lecture", "Quay Building K0.18"), "2pm-4pm"),
    (_e(4, "16:00", "17:30", "Psychology Tutorial", "Tutorial", "Quay Building S0.13"), "4pm-5.30pm"),
    (_e(5, "09:30", "10:30", "Biological Psychology", "Lecture", "Harland Building N0.01"), "9.30am-10.30am"),
]

GRIDLINES = [  # no times printed anywhere in the blocks
    _e(1, "10:00", "12:00", "Organic Chemistry", "Lecture", "Harland Building S2.01", time_printed=False),
    _e(1, "13:00", "16:00", "Organic Chemistry Lab", "Lab", "Harland Building 6.01", time_printed=False),
    _e(2, "09:00", "10:00", "Physical Chemistry", "Lecture", "Mercer Hall 1.70", time_printed=False),
    _e(2, "11:30", "13:00", "Spectroscopy", "Lecture", "Quay Building K0.18", time_printed=False),
    _e(3, "09:00", "11:00", "Inorganic Chemistry", "Lecture", "Mercer Hall 2.40", time_printed=False),
    _e(4, "14:00", "15:30", "Chemistry Tutorial", "Tutorial", "Quay Building S0.13", time_printed=False),
    _e(4, "15:30", "17:00", "Analytical Chemistry", "Seminar", "Harland Building 4.04", time_printed=False),
    _e(5, "10:00", "13:00", "Inorganic Chemistry Lab", "Lab", "Harland Building 6.03", time_printed=False),
]

WEEK_AB = [
    _e(1, "09:00", "11:00", "Contract Law", "Lecture", "Law Building 1.01", None, cycle_slot=0),
    _e(2, "13:00", "14:00", "Contract Law Seminar", "Seminar", "Law Building 2.05", None, cycle_slot=0),
    _e(3, "10:00", "12:00", "Criminal Law", "Lecture", "Law Building 1.01", None, cycle_slot=0),
    _e(4, "14:00", "16:00", "Legal Skills", "Workshop", "Mercer Hall 2.40", None, cycle_slot=0),
    _e(5, "11:00", "12:00", "Criminal Law Seminar", "Seminar", "Law Building 2.07", None, cycle_slot=0),
    _e(1, "09:00", "11:00", "Public Law", "Lecture", "Law Building 1.01", None, cycle_slot=1),
    _e(2, "10:00", "12:00", "Public Law Seminar", "Seminar", "Law Building 2.05", None, cycle_slot=1),
    _e(3, "10:00", "12:00", "Tort Law", "Lecture", "Law Building 1.02", None, cycle_slot=1),
    _e(4, "09:00", "10:00", "Moot Court Practice", "Workshop", "Law Building G.10", None, cycle_slot=1),
    _e(5, "14:00", "15:00", "Tort Law Seminar", "Seminar", "Law Building 2.07", None, cycle_slot=1),
]


def _parallel() -> list[dict]:
    lectures = [(1, "09:00", "10:00", "Engineering Mathematics", "Harland Building S2.01"),
                (1, "11:00", "12:00", "Mechanics", "Mercer Hall 1.70"),
                (2, "09:00", "10:00", "Electrical Circuits", "Mercer Hall 1.70"),
                (2, "12:00", "13:00", "Materials", "Harland Building S2.01"),
                (3, "09:00", "10:00", "Engineering Mathematics", "Harland Building S2.01"),
                (3, "11:00", "12:00", "Thermodynamics", "Mercer Hall 2.40"),
                (4, "10:00", "11:00", "Mechanics", "Mercer Hall 1.70"),
                (4, "12:00", "13:00", "Design and Manufacture", "Quay Building K0.18"),
                (5, "09:00", "10:00", "Electrical Circuits", "Mercer Hall 1.70"),
                (5, "11:00", "12:00", "Thermodynamics", "Mercer Hall 2.40")]
    slots = [(1, "14:00", "16:00", "Mechanics Lab", "Lab", "Harland Building 6.0{}"),
             (1, "16:00", "17:00", "Mechanics Tutorial", "Tutorial", "Quay Building 1.1{}"),
             (2, "10:00", "11:00", "Mathematics Tutorial", "Tutorial", "Quay Building 2.1{}"),
             (2, "14:00", "16:00", "Circuits Lab", "Lab", "Harland Building 5.0{}"),
             (3, "13:00", "15:00", "Materials Lab", "Lab", "Harland Building 4.1{}"),
             (3, "15:00", "16:00", "CAD Tutorial", "Tutorial", "Quay Building 3.0{}"),
             (4, "14:00", "16:00", "Thermodynamics Lab", "Lab", "Harland Building 6.1{}"),
             (4, "16:00", "17:00", "Design Tutorial", "Tutorial", "Quay Building 1.2{}"),
             (5, "13:00", "15:00", "Workshop Practice", "Lab", "Engineering Workshop W{}"),
             (5, "15:00", "16:00", "Mathematics Tutorial", "Tutorial", "Quay Building 2.2{}")]
    out = [_e(wd, s, f, t, "Lecture", loc) for wd, s, f, t, loc in lectures]
    for wd, s, f, t, kind, room in slots:
        for i, g in enumerate("ABC"):
            out.append(_e(wd, s, f, t, kind, room.format(i + 1), group=f"Lab Group {g}"))
    return out


PARALLEL = _parallel()

# Scientia-style: academic week numbers (week 1 = Mon 10 Aug 2026); one printed per-week date ("Week 9 begins Monday
# 5 October 2026") derives it. Week 15 is reading week. Weeks printed with "Wks" and en dashes.
SCIENTIA = [
    _e(1, "09:00", "11:00", "Database Systems", "Lecture", "Harland Building S2.01", "9-19", weeks_text="Wks 9–19"),
    _e(1, "13:00", "14:00", "Database Systems Practical", "Practical", "Harland Building 6.03", "10-14, 16-19",
       weeks_text="Wks 10–14, 16–19"),
    _e(2, "10:00", "13:00", "Human-Computer Interaction", "Lecture", "Mercer Hall 1.70", "9-14, 16-19",
       weeks_text="Wks 9–14, 16–19"),
    _e(3, "14:00", "16:00", "Operating Systems", "Lecture", "Quay Building K0.18", "9-19", weeks_text="Wks 9–19"),
    _e(4, "09:00", "10:00", "Operating Systems Seminar", "Seminar", "Mercer Hall 2.12", "10-19",
       weeks_text="Wks 10–19"),
    _e(4, "11:00", "13:00", "Compilers", "Lecture", "Harland Building N0.01", "9-14", weeks_text="Wks 9–14"),
    _e(5, "12:00", "15:00", "Team Software Project", "Workshop", "Harland Building 4.04", "9-14, 16-19",
       weeks_text="Wks 9–14, 16–19"),
    _e(5, "15:00", "16:00", "Personal Tutorial", "Tutorial", "Quay Building S0.13", "9, 12, 17",
       weeks_text="Wks 9, 12, 17"),
]
SCIENTIA_META = {"valid_from": "2026-10-05", "valid_to": "2026-12-18", "week1_monday": "2026-08-10",
                 "week1_source": "derived", "timezone": "Europe/London"}


def _ranges(text: str) -> list[dict]:
    """"29/9-27/10, 10/11-8/12" (autumn 2026) -> [{"from": "2026-09-29", "to": "2026-10-27"}, ...]."""
    out = []
    for part in text.split(","):
        a, _, b = part.strip().partition("-")
        da, ma = map(int, a.split("/"))
        db, mb = map(int, (b or a).split("/"))
        out.append({"from": f"2026-{ma:02d}-{da:02d}", "to": f"2026-{mb:02d}-{db:02d}"})
    return out


WEEKS_DATES = [
    _e(1, "10:00", "12:00", "Marketing Principles", "Lecture", "Mercer Hall 1.70", None,
       weeks_text="28/9-26/10, 9/11-7/12"),
    _e(2, "09:00", "10:00", "Accounting Fundamentals", "Lecture", "Harland Building S2.01", None,
       weeks_text="29/9-27/10, 10/11-8/12"),
    _e(2, "14:00", "15:00", "Accounting Workshop", "Workshop", "Quay Building K0.18", None,
       weeks_text="6/10-27/10, 10/11-8/12"),
    _e(3, "11:00", "13:00", "Business Economics", "Lecture", "Mercer Hall 2.40", None,
       weeks_text="30/9-28/10, 11/11-9/12"),
    _e(4, "13:00", "14:00", "Business Economics Seminar", "Seminar", "Quay Building S0.13", None,
       weeks_text="8/10-29/10, 12/11-10/12"),
    _e(4, "15:00", "17:00", "Management and Organisations", "Lecture", "Harland Building N0.01", None,
       weeks_text="1/10-29/10"),
    _e(5, "10:00", "11:00", "Personal Tutorial", "Tutorial", "Mercer Hall G.05", None,
       weeks_text="2/10-30/10, 13/11-11/12"),
]
for _x in WEEKS_DATES:
    _x["date_ranges"] = _ranges(_x["weeks_text"])

# 12 dated week pages (spring 2027, week 1 = Mon 11 Jan 2027), 15 classes on every page.
WEEKLY = [
    _e(1, "09:00", "10:00", "Anatomy", "Lecture", "Medical School LT1", "1-12"),
    _e(1, "10:00", "12:00", "Anatomy Dissection", "Practical", "Medical School D2", "1-12"),
    _e(1, "14:00", "15:00", "Physiology", "Lecture", "Medical School LT1", "1-12"),
    _e(2, "09:00", "10:00", "Biochemistry", "Lecture", "Medical School LT2", "1-12"),
    _e(2, "11:00", "12:00", "Clinical Skills", "Practical", "Skills Centre 1.04", "1-12"),
    _e(2, "14:00", "16:00", "Problem-Based Learning", "Seminar", "Medical School 3.12", "1-12"),
    _e(3, "09:00", "10:00", "Physiology", "Lecture", "Medical School LT1", "1-12"),
    _e(3, "10:00", "11:00", "Pharmacology", "Lecture", "Medical School LT2", "1-12"),
    _e(3, "14:00", "16:00", "Histology Lab", "Lab", "Medical School 4.01", "1-6"),
    _e(3, "14:00", "16:00", "Microbiology Lab", "Lab", "Medical School 4.02", "7-12"),
    _e(4, "09:00", "10:00", "Anatomy", "Lecture", "Medical School LT1", "1-12"),
    _e(4, "13:00", "15:00", "Clinical Communication", "Workshop", "Skills Centre 2.01", "1-12"),
    _e(4, "15:00", "16:00", "Biochemistry", "Lecture", "Medical School LT2", "1-12"),
    _e(5, "09:00", "10:00", "Pharmacology", "Lecture", "Medical School LT2", "1-12"),
    _e(5, "10:00", "12:00", "Problem-Based Learning", "Seminar", "Medical School 3.12", "1-12"),
    _e(5, "13:00", "14:00", "Professionalism", "Seminar", "Medical School 3.14", "1-12"),
]
WEEKLY_META = {"valid_from": "2027-01-11", "valid_to": "2027-04-02", "week1_monday": "2027-01-11",
               "week1_source": "printed", "timezone": "Europe/London"}


def _rota() -> list[dict]:
    """130 dated shifts, 5 a week for 26 weeks from Mon 5 Oct 2026 (crosses both DST changes; some overnight)."""
    shifts = [("Café shift", "07:30", "13:30", "Union Café"), ("Café shift", "12:00", "18:00", "Union Café"),
              ("Bar shift", "18:00", "23:30", "Union Bar"), ("Late bar shift", "22:00", "02:00", "Union Bar"),
              ("Events shift", "16:00", "22:00", "Union Hall")]
    day_sets = [(1, 2, 3, 5, 6), (1, 3, 4, 5, 7), (2, 3, 4, 6, 7), (1, 2, 4, 5, 6)]
    out = []
    start = dt.date(2026, 10, 5)
    for week in range(26):
        monday = start + dt.timedelta(weeks=week)
        for k, wd in enumerate(day_sets[week % 4]):
            title, s, f, loc = shifts[(week * 3 + k * 2) % 5]
            day = monday + dt.timedelta(days=wd - 1)
            out.append(_e(wd, s, f, title, "Shift", loc, None, dates=[day.isoformat()]))
    return out


ROTA = _rota()
ROTA_META = {"valid_from": ROTA[0]["dates"][0], "valid_to": ROTA[-1]["dates"][0], "week1_monday": None,
             "week1_source": None, "timezone": "Europe/London"}

CAREERS = _e(3, "16:00", "17:00", "Careers Talk: Internships", "Talk", "Harland Building LT3", None)


def _app_days(days: list[str]) -> list[dict]:
    """v1 occurrences on the given dates (plus the careers talk on Wed 7 Oct), as dated single-day entries."""
    week1 = dt.date(2026, 9, 28)
    out = []
    for iso in days:
        day = dt.date.fromisoformat(iso)
        week = (day - week1).days // 7 + 1
        for e in V1:
            if e["weekday"] == day.isoweekday() and _week_in(week, e["weeks"]):
                out.append({**e, "weeks": None, "dates": [iso]})
        if iso == "2026-10-07":
            out.append({**CAREERS, "dates": [iso]})
    return sorted(out, key=lambda e: (e["dates"][0], e["start"]))


def _week_in(n: int, weeks: str | None) -> bool:
    if not weeks:
        return True
    for part in weeks.replace(" ", "").split(","):
        a, _, b = part.partition("-")
        if int(a) <= n <= int(b or a):
            return True
    return False


APP_DAY = _app_days(["2026-10-07"])
APP_3DAY = _app_days(["2026-10-07", "2026-10-08", "2026-10-09"])

# ---------------------------------------------------------------------------------------------------------------
# Truth


def _entry_truth(e: dict) -> dict:
    out = {k: e[k] for k in ("weekday", "start", "end", "title", "location", "weeks")} | {"kind": e["type"]}
    for k in ("weeks_text", "group", "cycle_slot", "date_ranges", "dates"):
        if e.get(k) is not None:
            out[k] = e[k]
    if e.get("time_printed") is False:
        out["time_printed"] = False
    return out


def truth(entries: list[dict], issued: str) -> dict:
    """Revision 1 truth shape (v1/v2), unchanged."""
    return {
        "fixture": "synthetic; Northbridge University is invented",
        "issued": issued,
        "document": {"kind_guess": "timetable", "title_contains": ["timetable"]},
        "schedule": {
            "label_contains": ["Autumn", "2026"],
            "timezone": META["timezone"], "valid_from": META["valid_from"], "valid_to": META["valid_to"],
            "week1_monday": META["week1_monday"],
            "entries": [{k: e[k] for k in ("weekday", "start", "end", "title", "location", "weeks")} | {"kind": e["type"]}
                        for e in entries],
        },
        "facts_must_include_any_of": [["Northbridge University"], ["Computer Science"]],
        "must_not_appear_unsealed_in_model_bound_text": [META["student_number"]],
    }


def truth2(fid: str, files: list[str], entries: list[dict], meta: dict, *, issued: str, label: str,
           label_contains: list[str], kind: str = "classes", kind_guess: str = "timetable", tests: str,
           weekly_pattern: bool = True, cycle: dict | None = None, has_parallel: bool = False,
           facts: list[list[str]] | None = None, sealed: list[str] | None = None) -> dict:
    sched = {"label": label, "label_contains": label_contains, "kind": kind, "timezone": meta["timezone"],
             "valid_from": meta["valid_from"], "valid_to": meta["valid_to"], "week1_monday": meta["week1_monday"],
             "week1_source": meta.get("week1_source"), "weekly_pattern": weekly_pattern, "has_parallel": has_parallel,
             "truncated": False}
    if cycle:
        sched["cycle"] = cycle
    sched["entries"] = [_entry_truth(e) for e in entries]
    return {"fixture": SYNTHETIC, "id": fid, "files": files, "tests": tests, "issued": issued,
            "at": f"{issued}T13:05:00+01:00" if issued < "2026-10-25" or issued > "2027-03-28" else f"{issued}T13:05:00+00:00",
            "document": {"kind_guess": kind_guess, "title_contains": label_contains[:1]},
            "schedule": sched,
            "facts_must_include_any_of": facts or [["Northbridge University"]],
            "must_not_appear_unsealed_in_model_bound_text": sealed or []}


def _v1_truth_as(fid: str, files: list[str], tests: str, entries=None) -> dict:
    return truth2(fid, files, entries or V1, AUTUMN, issued="2026-09-21", label="Autumn term 2026 timetable",
                  label_contains=["Autumn", "2026"], tests=tests, facts=[["Northbridge University"], ["Computer Science"]],
                  sealed=[META["student_number"]])


TRUTHS = {
    "tt_scientia_grid": lambda: truth2(
        "tt_scientia_grid", ["tt_scientia_grid.png"], SCIENTIA, SCIENTIA_META, issued="2026-09-30",
        label="Semester 1 2026/27 timetable", label_contains=["2026"],
        tests="days as rows, merged horizontal spans, academic weeks (Wks 9-19), week 1 derived from one printed date"),
    "tt_gridlines_only": lambda: truth2(
        "tt_gridlines_only", ["tt_gridlines_only.png"], GRIDLINES, AUTUMN, issued="2026-09-21",
        label="Autumn term 2026 timetable", label_contains=["Autumn", "2026"],
        tests="no printed times: every entry time_printed false -> check (hedged) or dropped; 0 wrong unhedged times"),
    "tt_offset_starts": lambda: truth2(
        "tt_offset_starts", ["tt_offset_starts.png"], OFFSET, AUTUMN, issued="2026-09-21",
        label="Autumn term 2026 timetable", label_contains=["Autumn", "2026"], tests=":05 / :10 starts"),
    "tt_ampm": lambda: truth2(
        "tt_ampm", ["tt_ampm.png"], [e for e, _ in AMPM], AUTUMN, issued="2026-09-21",
        label="Autumn term 2026 timetable", label_contains=["Autumn", "2026"],
        tests="12-hour times (9am, 1.30pm) converted to 24 h"),
    "tt_week_ab": lambda: truth2(
        "tt_week_ab", ["tt_week_ab.png"], WEEK_AB, {**AUTUMN, "week1_monday": None, "week1_source": None},
        issued="2026-09-21", label="Autumn term 2026 timetable", label_contains=["Autumn", "2026"],
        cycle={"length": 2, "labels": ["A", "B"]}, tests="week A/B cycle, no printed anchor (hedged until set)"),
    "tt_programme_parallel": lambda: truth2(
        "tt_programme_parallel", ["tt_programme_parallel.png"], PARALLEL, AUTUMN, issued="2026-09-21",
        label="Autumn term 2026 programme timetable", label_contains=["Autumn", "2026"], has_parallel=True,
        tests="Lab Group A/B/C in the same slot, 40 entries: has_parallel, hide a group"),
    "tt_weekly_pages": lambda: truth2(
        "tt_weekly_pages", ["tt_weekly_pages.pdf"], WEEKLY, WEEKLY_META, issued="2027-01-04",
        label="Spring term 2027 timetable", label_contains=["Spring", "2027"],
        tests="12 dated week pages x 15 classes (180 occurrences) collapse to 16 weekly entries; truncated never set"),
    "tt_app_day": lambda: truth2(
        "tt_app_day", ["tt_app_day.png"], APP_DAY,
        {"valid_from": "2026-10-07", "valid_to": "2026-10-07", "week1_monday": None, "timezone": "Europe/London"},
        issued="2026-10-07", label="Wed 7 Oct", label_contains=["7 Oct"], weekly_pattern=False,
        tests="one-day app screenshot: dated entries only, never a weekly pattern"),
    "tt_app_3day": lambda: truth2(
        "tt_app_3day", ["tt_app_3day.png"], APP_3DAY,
        {"valid_from": "2026-10-07", "valid_to": "2026-10-09", "week1_monday": None, "timezone": "Europe/London"},
        issued="2026-10-07", label="7-9 Oct", label_contains=["Oct"], weekly_pattern=False,
        tests="three-day app screenshot: dated entries only, never a weekly pattern"),
    "tt_dark": lambda: _v1_truth_as("tt_dark", ["tt_dark.png"], "dark mode render of v1"),
    "tt_rotated": lambda: _v1_truth_as("tt_rotated", ["tt_rotated.pdf"], "v1 page stored rotated, /Rotate 90"),
    "tt_weeks_dates": lambda: truth2(
        "tt_weeks_dates", ["tt_weeks_dates.png"], WEEKS_DATES,
        {**AUTUMN, "week1_monday": None, "week1_source": None}, issued="2026-09-21",
        label="Autumn term 2026 timetable", label_contains=["Autumn", "2026"],
        tests="weeks column as date ranges (29/9-27/10, 10/11-8/12) -> date_ranges"),
    "tt_large_rota": lambda: truth2(
        "tt_large_rota", ["tt_large_rota.pdf"], ROTA, ROTA_META, issued="2026-10-01",
        label="Union Café and Bar rota", label_contains=["rota"], kind="work", kind_guess="timetable",
        weekly_pattern=False, tests="130 dated shifts on 6 pages: 120+ bench case, deadlines, overnight shifts"),
    "tt_split_a": lambda: _v1_truth_as("tt_split_a", ["tt_split_a.png"], "Mon-Wed half of v1 (union with b)",
                                       [e for e in V1 if e["weekday"] <= 3]),
    "tt_split_b": lambda: _v1_truth_as("tt_split_b", ["tt_split_b.png"], "Thu-Fri half of v1 (union with a)",
                                       [e for e in V1 if e["weekday"] >= 4]),
}

# ---------------------------------------------------------------------------------------------------------------
# iCal export of v1 and its expected occurrences (T18)

VTIMEZONE = """BEGIN:VTIMEZONE
TZID:Europe/London
BEGIN:DAYLIGHT
TZOFFSETFROM:+0000
TZOFFSETTO:+0100
TZNAME:BST
DTSTART:19810329T010000
RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU
END:DAYLIGHT
BEGIN:STANDARD
TZOFFSETFROM:+0100
TZOFFSETTO:+0000
TZNAME:GMT
DTSTART:19961027T020000
RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU
END:STANDARD
END:VTIMEZONE"""


def _ics_escape(text: str) -> str:
    return text.replace("\\", "\\\\").replace(";", "\\;").replace(",", "\\,")


def make_ics() -> str:
    """v1 as an export a timetable system would produce: one weekly RRULE per class, EXDATE for the reading week."""
    week1 = dt.date(2026, 9, 28)
    lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Northbridge University (synthetic)//Timetable//EN",
             "CALSCALE:GREGORIAN", "X-WR-CALNAME:Autumn term 2026 timetable", *VTIMEZONE.splitlines()]
    for i, e in enumerate(V1):
        weeks = sorted(w for w in range(1, 12) if _week_in(w, e["weeks"]))
        first, last = weeks[0], weeks[-1]
        day0 = week1 + dt.timedelta(weeks=first - 1, days=e["weekday"] - 1)
        hm = lambda t: t.replace(":", "") + "00"   # noqa: E731
        lines += ["BEGIN:VEVENT", f"UID:northbridge-v1-{i + 1}@fixtures.invalid", "DTSTAMP:20260921T120000Z",
                  f"DTSTART;TZID=Europe/London:{day0:%Y%m%d}T{hm(e['start'])}",
                  f"DTEND;TZID=Europe/London:{day0:%Y%m%d}T{hm(e['end'])}",
                  f"SUMMARY:{_ics_escape(e['title'] + ' (' + e['type'] + ')')}",
                  f"LOCATION:{_ics_escape(e['location'])}",
                  f"RRULE:FREQ=WEEKLY;COUNT={last - first + 1}"]
        for w in range(first, last + 1):
            if w not in weeks:
                ex = week1 + dt.timedelta(weeks=w - 1, days=e["weekday"] - 1)
                lines.append(f"EXDATE;TZID=Europe/London:{ex:%Y%m%d}T{hm(e['start'])}")
        lines.append("END:VEVENT")
    lines.append("END:VCALENDAR")
    return "\r\n".join(lines) + "\r\n"


def ics_truth() -> dict:
    """Every v1 occurrence in the 16 weeks from 28 Sep 2026 (validity ends 11 Dec), via the reference resolver."""
    sys.path.insert(0, str(HERE))
    import reference_resolver as rr
    t = truth(V1, "2026-09-21")
    sets = [rr.phone_set("v1", t["schedule"], t["issued"])]
    from zoneinfo import ZoneInfo
    tz = ZoneInfo("Europe/London")
    start = dt.datetime(2026, 9, 28, tzinfo=tz)
    occ = rr.occurrences(sets, start, start + dt.timedelta(weeks=16))
    return {"fixture": SYNTHETIC, "id": "tt_v1.ics", "files": ["tt_v1.ics"],
            "tests": "phone iCal parser (RRULE COUNT, EXDATE reading week, TZID Europe/London): 100 % exact",
            "window": {"from": start.isoformat(), "weeks": 16},
            "summary_format": "<title> (<kind>)", "set_kind": "classes", "valid_to_source": "ical",
            "occurrences": [{"start": o["start"].isoformat(), "end": o["end"].isoformat(),
                             "title": o["title"], "location": o["location"]} for o in occ]}


# ---------------------------------------------------------------------------------------------------------------
# Signed-in page fixture (T19)

LOGIN_HTML = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Sign in · Northbridge University</title></head>
<body>
<!-- Synthetic fixture: Northbridge University is invented. -->
<header><h1>Northbridge University single sign-on</h1></header>
<main>
<p>Sign in to view your personal timetable.</p>
<form method="post" action="/login">
<label>University username <input name="username" autocomplete="username"></label>
<label>Password <input type="password" name="password" autocomplete="current-password"></label>
<button type="submit">Sign in</button>
</form>
<p><a href="/forgot">Forgotten your password?</a> · <a href="/help">IT help</a></p>
</main>
</body></html>
"""
LOGIN_PRE = {"title": "Sign in · Northbridge University",
             "url": "https://timetable.northbridge.invalid/login?next=%2Fmy-timetable",
             "text": ("Northbridge University single sign-on\nSign in to view your personal timetable.\n"
                      "University username\nPassword\nSign in\nForgotten your password? · IT help"),
             "hasPassword": True}
LOGIN_TRUTH = {"fixture": SYNTHETIC, "id": "tt_login", "files": ["tt_login.html", "tt_login.preprocessed.json"],
               "tests": "AsterPreprocess.js output for a sign-in page: status needsSignIn, no read is sent",
               "expected": {"status": "needsSignIn", "statusLine": "Page needs sign-in · Share a screenshot",
                            "read_sent": False}}


def text_files() -> dict[str, str]:
    """Every file that needs no Pillow, by name -> exact text."""
    out = {f"{fid}.truth.json": json.dumps(fn(), indent=2, ensure_ascii=False) + "\n" for fid, fn in TRUTHS.items()}
    out["tt_v1.ics"] = make_ics()
    out["tt_v1.ics.truth.json"] = json.dumps(ics_truth(), indent=2, ensure_ascii=False) + "\n"
    out["tt_login.html"] = LOGIN_HTML
    out["tt_login.preprocessed.json"] = json.dumps(LOGIN_PRE, indent=2, ensure_ascii=False) + "\n"
    out["tt_login.truth.json"] = json.dumps(LOGIN_TRUTH, indent=2, ensure_ascii=False) + "\n"
    return out


# ---------------------------------------------------------------------------------------------------------------
# Rendering (Pillow imported lazily so the truth files need none)


def _font(size: int, bold: bool = False):
    from PIL import ImageFont
    return ImageFont.truetype(FONT_BOLD if bold else FONT, size)


def _wrap(draw, text: str, font, width: int) -> list[str]:
    words, lines, line = text.split(), [], ""
    for word in words:
        trial = (line + " " + word).strip()
        if draw.textlength(trial, font=font) <= width:
            line = trial
        else:
            if line:
                lines.append(line)
            line = word
    if line:
        lines.append(line)
    return lines


def render(entries: list[dict], issued: str, revision: str):
    """Revision 1 renderer (unchanged)."""
    from PIL import Image, ImageDraw
    W, H = 2000, 1414                          # A4 landscape at ~170 dpi
    img = Image.new("RGB", (W, H), "white")
    d = ImageDraw.Draw(img)
    d.text((60, 40), f"{META['institution']}  ·  Personal timetable", font=_font(40, True), fill=(20, 30, 60))
    d.text((60, 98), f"{META['student']}  ·  Student no. {META['student_number']}  ·  {META['programme']}",
           font=_font(24), fill=(60, 60, 60))
    d.text((60, 134), f"{META['term']}  ·  Week 1 begins Monday 28 September 2026  ·  Teaching weeks 1-11  ·  "
                      f"Week 6 is reading week (only classes listed for week 6 run)  ·  All times UK local time",
           font=_font(22), fill=(60, 60, 60))
    d.text((W - 60, 40), f"Issued {issued}  ·  {revision}", font=_font(22), fill=(110, 110, 110), anchor="ra")

    left, top, right, bottom = 160, 190, W - 50, H - 90
    col_w = (right - left) / len(DAYS)
    hours = LAST_HOUR - FIRST_HOUR
    row_h = (bottom - top - 50) / hours
    grid_top = top + 50
    d.rectangle([left, top, right, bottom], outline=(150, 150, 150), width=2)
    for i, day in enumerate(DAYS):
        x0 = left + i * col_w
        d.rectangle([x0, top, x0 + col_w, grid_top], fill=(35, 55, 95))
        d.text((x0 + col_w / 2, top + 25), day, font=_font(26, True), fill="white", anchor="mm")
        d.line([x0, top, x0, bottom], fill=(150, 150, 150), width=2)
    for h in range(hours + 1):
        y = grid_top + h * row_h
        d.line([left, y, right, y], fill=(205, 205, 205), width=1)
        d.text((left - 18, y), f"{FIRST_HOUR + h:02d}:00", font=_font(22), fill=(70, 70, 70), anchor="rm")

    def y_of(hhmm: str) -> float:
        hh, mm = map(int, hhmm.split(":"))
        return grid_top + (hh - FIRST_HOUR + mm / 60) * row_h

    for e in entries:
        x0 = left + (e["weekday"] - 1) * col_w + 6
        x1 = x0 + col_w - 12
        y0, y1 = y_of(e["start"]) + 4, y_of(e["end"]) - 4
        d.rounded_rectangle([x0, y0, x1, y1], radius=10, fill=PALETTE[e["type"]], outline=(120, 120, 120))
        y = y0 + 10
        for line in _wrap(d, e["title"], _font(22, True), int(x1 - x0 - 20)):
            d.text((x0 + 10, y), line, font=_font(22, True), fill=(20, 20, 20))
            y += 27
        for text in (f"{e['type']}  {e['start']}-{e['end']}", e["location"], f"Weeks {e['weeks']}"):
            if y + 22 > y1:
                break
            d.text((x0 + 10, y), text, font=_font(19), fill=(55, 55, 55))
            y += 24
    d.text((60, H - 60), "Key: Lecture · Tutorial · Lab · Seminar · Workshop.  Rooms can change: check the "
                         "student portal.  This is a synthetic test fixture.", font=_font(20), fill=(110, 110, 110))
    return img


def grid(entries: list[dict], *, header: list[str], days=DAYS, first_hour=9, last_hour=18, theme="light",
         time_text=lambda e: f"{e['start']}-{e['end']}", weeks_text=lambda e: f"Weeks {e['weeks']}" if e.get("weeks") else None,
         half_lines=False, size=(2000, 1414), footer="This is a synthetic test fixture."):
    """Days-as-columns weekly grid. time_text=None prints no times in the blocks (hour labels stay on the axis).
    Entries sharing a slot (groups) are drawn side by side inside the day column."""
    from PIL import Image, ImageDraw
    dark = theme == "dark"
    bg, ink, sub, line_c, head_bg = ((24, 26, 30), (236, 238, 242), (170, 176, 186), (70, 74, 82), (52, 62, 84)) if dark \
        else ((255, 255, 255), (20, 30, 60), (60, 60, 60), (205, 205, 205), (35, 55, 95))
    palette = DARK_PALETTE if dark else PALETTE
    block_ink = (240, 240, 240) if dark else (20, 20, 20)
    block_sub = (205, 208, 214) if dark else (55, 55, 55)
    W, H = size
    img = Image.new("RGB", (W, H), bg)
    d = ImageDraw.Draw(img)
    d.text((60, 40), header[0], font=_font(40, True), fill=ink)
    for i, text in enumerate(header[1:]):
        d.text((60, 98 + 36 * i), text, font=_font(24 if i == 0 else 22), fill=sub)
    left, top, right, bottom = 160, 98 + 36 * len(header[1:]) + 20, W - 50, H - 90
    col_w = (right - left) / len(days)
    hours = last_hour - first_hour
    grid_top = top + 50
    row_h = (bottom - grid_top) / hours
    d.rectangle([left, top, right, bottom], outline=line_c, width=2)
    for i, day in enumerate(days):
        x0 = left + i * col_w
        d.rectangle([x0, top, x0 + col_w, grid_top], fill=head_bg)
        d.text((x0 + col_w / 2, top + 25), day, font=_font(26, True), fill="white", anchor="mm")
        d.line([x0, top, x0, bottom], fill=line_c, width=2)
    for h in range(hours + 1):
        y = grid_top + h * row_h
        d.line([left, y, right, y], fill=line_c, width=1)
        d.text((left - 18, y), f"{first_hour + h:02d}:00", font=_font(22), fill=sub, anchor="rm")
        if half_lines and h < hours:
            yy = y + row_h / 2
            for x in range(int(left), int(right), 14):
                d.line([x, yy, x + 6, yy], fill=line_c, width=1)

    def y_of(hhmm: str) -> float:
        hh, mm = map(int, hhmm.split(":"))
        return grid_top + (hh - first_hour + mm / 60) * row_h

    slots: dict[tuple, list[dict]] = {}
    for e in entries:
        slots.setdefault((e["weekday"], e["start"], e["end"]), []).append(e)
    for (wd, s, f), group in slots.items():
        n = len(group)
        cx0 = left + (wd - 1) * col_w + 6
        sub_w = (col_w - 12) / n
        for k, e in enumerate(group):
            x0 = cx0 + k * sub_w + (3 if n > 1 else 0)
            x1 = x0 + sub_w - (6 if n > 1 else 0)
            y0, y1 = y_of(s) + 4, y_of(f) - 4
            d.rounded_rectangle([x0, y0, x1, y1], radius=10, fill=palette[e["type"]], outline=(120, 120, 120))
            big = 22 if n == 1 else 15
            small = 19 if n == 1 else 14
            y = y0 + 8
            for ln in _wrap(d, e["title"], _font(big, True), int(x1 - x0 - 16))[:3]:
                d.text((x0 + 8, y), ln, font=_font(big, True), fill=block_ink)
                y += big + 5
            tt = time_text(e) if time_text else None
            if n == 1:
                texts = [f"{e['type']}  {tt}" if tt else e["type"], e["location"], weeks_text(e)]
            else:                                      # narrow sub-block: what tells the groups apart first
                texts = [e.get("group"), e["location"], tt, weeks_text(e)]
            for text in texts:
                if not text:
                    continue
                for ln in _wrap(d, text, _font(small), int(x1 - x0 - 16)):
                    if y + small > y1:
                        break
                    d.text((x0 + 8, y), ln, font=_font(small), fill=block_sub)
                    y += small + 5
    d.text((60, H - 60), footer, font=_font(20), fill=sub)
    return img


def scientia_render():
    """Days as rows, hours across the top (09:00-18:00), entries as horizontal spans over merged cells."""
    from PIL import Image, ImageDraw
    W, H = 2200, 1300
    img = Image.new("RGB", (W, H), (250, 250, 247))
    d = ImageDraw.Draw(img)
    d.text((50, 36), "Northbridge University  ·  Student timetable (Semester 1, 2026/27)", font=_font(38, True),
           fill=(30, 40, 50))
    d.text((50, 92), "A. Student  ·  BSc Software Engineering, Year 3  ·  Academic weeks: Week 9 begins Monday "
                     "5 October 2026  ·  Wk 15 is a reading week", font=_font(22), fill=(70, 70, 70))
    d.text((50, 124), "Times are UK local time. Weeks show academic week numbers.", font=_font(20), fill=(90, 90, 90))
    left, top, right = 230, 190, W - 40
    first, last = 9, 18
    col_w = (right - left) / (last - first)
    row_h = 190
    d.rectangle([left, top, right, top + 50], fill=(70, 90, 120))
    for h in range(last - first):
        x = left + h * col_w
        d.text((x + 8, top + 25), f"{first + h:02d}:00", font=_font(22, True), fill="white", anchor="lm")
        d.line([x, top, x, top + 50 + row_h * 5], fill=(190, 190, 190), width=1)
    d.line([right, top, right, top + 50 + row_h * 5], fill=(190, 190, 190), width=1)
    for i, day in enumerate(DAYS):
        y = top + 50 + i * row_h
        d.rectangle([40, y, left, y + row_h], fill=(225, 230, 238), outline=(190, 190, 190))
        d.text((55, y + row_h / 2), day, font=_font(26, True), fill=(30, 40, 50), anchor="lm")
        d.line([left, y + row_h, right, y + row_h], fill=(190, 190, 190), width=1)
    for e in SCIENTIA:
        sh, sm = map(int, e["start"].split(":"))
        eh, em = map(int, e["end"].split(":"))
        x0 = left + (sh - first + sm / 60) * col_w + 3
        x1 = left + (eh - first + em / 60) * col_w - 3
        y0 = top + 50 + (e["weekday"] - 1) * row_h + 6
        y1 = y0 + row_h - 12
        d.rectangle([x0, y0, x1, y1], fill=PALETTE[e["type"]], outline=(110, 110, 110), width=2)
        y = y0 + 8
        for ln in _wrap(d, e["title"], _font(20, True), int(x1 - x0 - 14))[:2]:
            d.text((x0 + 7, y), ln, font=_font(20, True), fill=(20, 20, 20))
            y += 24
        for text in (f"{e['type']} · {e['start']} - {e['end']}", e["location"], e["weeks_text"]):
            for ln in _wrap(d, text, _font(17), int(x1 - x0 - 14)):
                if y + 18 > y1:
                    break
                d.text((x0 + 7, y), ln, font=_font(17), fill=(50, 50, 50))
                y += 21
    d.text((50, H - 50), "Generated from the timetabling system. This is a synthetic test fixture.", font=_font(19),
           fill=(110, 110, 110))
    return img


def table_page(title: str, subtitle: list[str], columns: list[tuple[str, int]], rows: list[list[str]],
               footer: str, size=(1754, 1240)):
    """A plain list/table page (A4 landscape ~150 dpi)."""
    from PIL import Image, ImageDraw
    W, H = size
    img = Image.new("RGB", (W, H), "white")
    d = ImageDraw.Draw(img)
    d.text((60, 40), title, font=_font(34, True), fill=(20, 30, 60))
    for i, text in enumerate(subtitle):
        d.text((60, 90 + 30 * i), text, font=_font(20), fill=(70, 70, 70))
    y = 90 + 30 * len(subtitle) + 20
    x = 60
    d.rectangle([60, y, W - 60, y + 40], fill=(35, 55, 95))
    for name, w in columns:
        d.text((x + 8, y + 20), name, font=_font(20, True), fill="white", anchor="lm")
        x += w
    y += 40
    row_h = min(44, (H - 120 - y) / max(1, len(rows)))
    for r, row in enumerate(rows):
        if r % 2:
            d.rectangle([60, y, W - 60, y + row_h], fill=(242, 245, 250))
        x = 60
        for (name, w), cell in zip(columns, row):
            d.text((x + 8, y + row_h / 2), cell, font=_font(19), fill=(25, 25, 25), anchor="lm")
            x += w
        d.line([60, y + row_h, W - 60, y + row_h], fill=(215, 215, 215), width=1)
        y += row_h
    d.text((60, H - 50), footer, font=_font(18), fill=(110, 110, 110))
    return img


def _fmt_date(day: dt.date) -> str:
    return f"{day.strftime('%a')} {day.day} {day.strftime('%b')}"


def weekly_pages():
    week1 = dt.date(2027, 1, 11)
    pages = []
    cols = [("Day", 260), ("Time", 200), ("Module", 560), ("Type", 200), ("Room", 414)]
    for w in range(1, 13):
        monday = week1 + dt.timedelta(weeks=w - 1)
        rows = []
        for e in sorted((e for e in WEEKLY if _week_in(w, e["weeks"])), key=lambda e: (e["weekday"], e["start"])):
            day = monday + dt.timedelta(days=e["weekday"] - 1)
            rows.append([_fmt_date(day) + f" {day.year}", f"{e['start']}-{e['end']}", e["title"], e["type"],
                         e["location"]])
        assert len(rows) == 15, (w, len(rows))
        pages.append(table_page(
            f"Northbridge University  ·  MBChB Year 1  ·  Week {w}",
            [f"Week {w}  ·  w/c {monday.day} {monday.strftime('%B')} {monday.year}  ·  Spring term 2027",
             "A. Student  ·  All times UK local time"],
            cols, rows, f"Page {w} of 12  ·  This is a synthetic test fixture."))
    return pages


def rota_pages():
    cols = [("Date", 330), ("Shift", 360), ("Start", 180), ("Finish", 180), ("Location", 584)]
    rows = []
    for e in ROTA:
        day = dt.date.fromisoformat(e["dates"][0])
        rows.append([_fmt_date(day) + f" {day.year}", e["title"], e["start"],
                     e["end"] + (" (next day)" if e["end"] < e["start"] else ""), e["location"]])
    sizes = [22, 22, 22, 22, 21, 21]
    pages, i = [], 0
    for p, n in enumerate(sizes):
        pages.append(table_page(
            "Northbridge Students' Union  ·  Café & Bar rota", [
                "A. Student  ·  Staff no. 7731  ·  Rota from 5 October 2026 to 4 April 2027",
                "Shifts ending after midnight finish the next day. All times UK local time."],
            cols, rows[i:i + n], f"Page {p + 1} of 6  ·  This is a synthetic test fixture."))
        i += n
    assert i == len(ROTA) == 130
    return pages


def weeks_dates_render():
    cols = [("Day", 190), ("Time", 180), ("Module", 480), ("Type", 160), ("Room", 300), ("Weeks", 324)]
    rows = [[DAYS[e["weekday"] - 1], f"{e['start']}-{e['end']}", e["title"], e["type"], e["location"],
             e["weeks_text"]] for e in WEEKS_DATES]
    img = table_page("Northbridge University  ·  Personal timetable (list view)",
                     ["A. Student  ·  BSc Business Management, Year 1  ·  Autumn term 2026 (28 Sep - 11 Dec 2026)",
                      "Weeks column: date ranges (day/month) during which the class runs. All times UK local time."],
                     cols, rows, "This is a synthetic test fixture.", size=(1754, 900))
    return img


def phone_render(days: list[str], entries: list[dict]):
    """A uni-app style phone screenshot (1179 x 2556, light)."""
    from PIL import Image, ImageDraw
    W, H = 1179, 2556
    img = Image.new("RGB", (W, H), (244, 245, 249))
    d = ImageDraw.Draw(img)
    d.text((70, 60), "9:41", font=_font(44, True), fill=(10, 10, 10))
    d.text((W - 70, 60), "100%", font=_font(36, True), fill=(10, 10, 10), anchor="ra")
    d.text((70, 190), "My Northbridge", font=_font(46, True), fill=(35, 55, 95))
    d.text((70, 260), "Timetable", font=_font(76, True), fill=(10, 10, 10))
    y = 390
    for iso in days:
        day = dt.date.fromisoformat(iso)
        d.text((70, y), f"{day.strftime('%A')} {day.day} {day.strftime('%B')}", font=_font(44, True), fill=(40, 40, 40))
        y += 80
        for e in (x for x in entries if x["dates"] == [iso]):
            d.rounded_rectangle([60, y, W - 60, y + 230], radius=34, fill="white")
            d.rectangle([60, y + 30, 72, y + 200], fill=PALETTE.get(e["type"], (200, 200, 220)))
            d.text((110, y + 34), f"{e['start']} – {e['end']}", font=_font(36, True), fill=(35, 55, 95))
            title = _wrap(d, e["title"], _font(42, True), W - 220)[0]
            d.text((110, y + 88), title, font=_font(42, True), fill=(10, 10, 10))
            d.text((110, y + 150), f"{e['type']} · {e['location']}", font=_font(32), fill=(90, 90, 90))
            y += 260
        y += 30
    d.text((W / 2, H - 120), "Synthetic test fixture", font=_font(28), fill=(150, 150, 150), anchor="mm")
    return img


def photo_variant(img, seed: int = 7):
    """A glasses-camera-like still: off-axis perspective, soft focus, uneven light, sensor noise, 1280 px."""
    import numpy as np
    from PIL import Image, ImageFilter
    rng = np.random.default_rng(seed)
    W, H = img.size
    canvas = Image.new("RGB", (int(W * 1.25), int(H * 1.3)), (92, 84, 76))     # desk
    canvas.paste(img, (int(W * 0.12), int(H * 0.14)))
    cw, ch = canvas.size
    src = [(cw * 0.06, ch * 0.10), (cw * 0.97, ch * 0.04), (cw * 0.93, ch * 0.97), (cw * 0.02, ch * 0.92)]
    dst = [(0, 0), (cw, 0), (cw, ch), (0, ch)]
    coeffs = _perspective_coeffs(dst, src)
    warped = canvas.transform((cw, ch), Image.PERSPECTIVE, coeffs, Image.BICUBIC)
    warped = warped.rotate(-2.5, resample=Image.BICUBIC, fillcolor=(92, 84, 76))
    warped = warped.filter(ImageFilter.GaussianBlur(1.6))
    arr = np.asarray(warped).astype(np.float32)
    yy, xx = np.mgrid[0:ch, 0:cw]
    light = 0.78 + 0.30 * (xx / cw) - 0.10 * (yy / ch)
    arr = arr * light[..., None] + rng.normal(0, 6.0, arr.shape)
    out = Image.fromarray(np.clip(arr, 0, 255).astype(np.uint8))
    out.thumbnail((1280, 1280))
    return out


def _perspective_coeffs(dst, src):
    import numpy as np
    matrix = []
    for (x, y), (u, v) in zip(dst, src):
        matrix.append([x, y, 1, 0, 0, 0, -u * x, -u * y])
        matrix.append([0, 0, 0, x, y, 1, -v * x, -v * y])
    a = np.array(matrix, dtype=np.float64)
    b = np.array([c for point in src for c in point], dtype=np.float64)
    return np.linalg.solve(a, b).tolist()


def write_pdf(path: Path, pages: list, rotate: int = 0, quality: int = 80) -> None:
    """Minimal deterministic PDF: one JPEG image per page, page size from the image at 150 dpi (or 170 for 2000 px),
    optional /Rotate on every page. No metadata, no dates."""
    objs: list[bytes] = []

    def add(body: bytes) -> int:
        objs.append(body)
        return len(objs)

    page_ids = []
    pages_id_placeholder = None
    images = []
    for img in pages:
        buf = io.BytesIO()
        img.convert("RGB").save(buf, "JPEG", quality=quality, optimize=True)
        images.append((img.size, buf.getvalue()))
    catalog_id = add(b"")          # filled later
    pages_id_placeholder = add(b"")
    for (w, h), jpeg in images:
        dpi = 150.0
        pw, ph = w * 72 / dpi, h * 72 / dpi
        img_id = add(b"<< /Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /DeviceRGB "
                     b"/BitsPerComponent 8 /Filter /DCTDecode /Length %d >>\nstream\n" % (w, h, len(jpeg))
                     + jpeg + b"\nendstream")
        content = b"q %.2f 0 0 %.2f 0 0 cm /Im0 Do Q" % (pw, ph)
        content_id = add(b"<< /Length %d >>\nstream\n" % len(content) + content + b"\nendstream")
        rot = b" /Rotate %d" % rotate if rotate else b""
        page_ids.append(add(b"<< /Type /Page /Parent %d 0 R /MediaBox [0 0 %.2f %.2f]%s /Resources << /XObject "
                            b"<< /Im0 %d 0 R >> >> /Contents %d 0 R >>" % (pages_id_placeholder, pw, ph, rot, img_id,
                                                                          content_id)))
    objs[catalog_id - 1] = b"<< /Type /Catalog /Pages %d 0 R >>" % pages_id_placeholder
    objs[pages_id_placeholder - 1] = (b"<< /Type /Pages /Count %d /Kids [%s] >>"
                                      % (len(page_ids), b" ".join(b"%d 0 R" % i for i in page_ids)))
    out = io.BytesIO()
    out.write(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for i, body in enumerate(objs, start=1):
        offsets.append(out.tell())
        out.write(b"%d 0 obj\n" % i + body + b"\nendobj\n")
    xref = out.tell()
    out.write(b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1))
    for off in offsets:
        out.write(b"%010d 00000 n \n" % off)
    out.write(b"trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, catalog_id, xref))
    path.write_bytes(out.getvalue())


def _v1_header(revision: str = "Version 1") -> list[str]:
    return [f"{META['institution']}  ·  Personal timetable",
            f"{META['student']}  ·  Student no. {META['student_number']}  ·  {META['programme']}",
            f"{META['term']}  ·  Week 1 begins Monday 28 September 2026  ·  Teaching weeks 1-11  ·  Week 6 is reading "
            f"week  ·  All times UK local time  ·  Issued 21 Sep 2026  ·  {revision}"]


def _autumn_header(programme: str, extra: str = "", kind: str = "Personal timetable") -> list[str]:
    return [f"{META['institution']}  ·  {kind}", f"A. Student  ·  {programme}",
            f"Autumn term 2026  ·  Week 1 begins Monday 28 September 2026  ·  Teaching weeks 1-11  ·  "
            f"All times UK local time{extra}"]


def render_images() -> dict[str, object]:
    """Fixture file name -> PIL image, or list of page images for PDFs (with a rotate marker)."""
    v1_dark = grid(V1, header=_v1_header(), theme="dark")
    split_a = grid([e for e in V1 if e["weekday"] <= 3], header=_v1_header(), days=DAYS[:3], size=(1400, 1414))
    split_b = grid([e for e in V1 if e["weekday"] >= 4], header=_v1_header(), days=DAYS[3:], size=(1100, 1414))
    week_a = grid([e for e in WEEK_AB if e["cycle_slot"] == 0],
                  header=["Northbridge University  ·  Law timetable  ·  WEEK A", "A. Student  ·  LLB Law, Year 1",
                          "Autumn term 2026  ·  Weeks alternate: Week A, Week B  ·  All times UK local time"],
                  first_hour=9, last_hour=17, weeks_text=lambda e: None, size=(2000, 1300),
                  footer="Week A")
    week_b = grid([e for e in WEEK_AB if e["cycle_slot"] == 1],
                  header=["WEEK B"], first_hour=9, last_hour=17, weeks_text=lambda e: None, size=(2000, 1150),
                  footer="Week B  ·  This is a synthetic test fixture.")
    from PIL import Image
    week_ab = Image.new("RGB", (2000, 2450), "white")
    week_ab.paste(week_a, (0, 0))
    week_ab.paste(week_b, (0, 1300))
    ampm_time = {id(e): t for e, t in AMPM}
    return {
        "tt_scientia_grid.png": scientia_render(),
        "tt_gridlines_only.png": grid(GRIDLINES, header=_autumn_header("BSc Chemistry, Year 2"), time_text=None,
                                      half_lines=True),
        "tt_offset_starts.png": grid(OFFSET, header=_autumn_header("BSc Mathematics, Year 1"), first_hour=9,
                                     last_hour=17),
        "tt_ampm.png": grid([e for e, _ in AMPM], header=_autumn_header("BSc Psychology, Year 1"),
                            time_text=lambda e: ampm_time[id(e)], first_hour=9, last_hour=18),
        "tt_week_ab.png": week_ab,
        "tt_programme_parallel.png": grid(PARALLEL, header=_autumn_header(
            "BEng Engineering, Year 1 (programme timetable: all lab groups)",
            "  ·  Attend your own lab group only", kind="Programme timetable"), first_hour=9, last_hour=17,
            size=(2400, 1900)),
        "tt_weekly_pages.pdf": weekly_pages(),
        "tt_app_day.png": phone_render(["2026-10-07"], APP_DAY),
        "tt_app_3day.png": phone_render(["2026-10-07", "2026-10-08", "2026-10-09"], APP_3DAY),
        "tt_dark.png": v1_dark,
        "tt_rotated.pdf": ("rotate", render(V1, "21 Sep 2026", "Version 1")),
        "tt_weeks_dates.png": weeks_dates_render(),
        "tt_large_rota.pdf": rota_pages(),
        "tt_split_a.png": split_a,
        "tt_split_b.png": split_b,
    }


def write_images() -> None:
    for name, img in render_images().items():
        path = HERE / name
        if isinstance(img, tuple):                     # stored rotated 90 deg CCW, displayed upright via /Rotate 90
            write_pdf(path, [img[1].rotate(90, expand=True)], rotate=90)
        elif isinstance(img, list):
            write_pdf(path, img)
        else:
            img.save(path, optimize=True)


def write_legacy() -> None:
    v1 = render(V1, "21 Sep 2026", "Version 1")
    v1.save(HERE / "timetable_v1.png", optimize=True)
    v1.save(HERE / "timetable_v1.pdf", "PDF", resolution=170.0)
    photo_variant(v1).save(HERE / "timetable_v1_photo.jpg", quality=82)
    v2 = render(V2, "14 Oct 2026", "Version 2 (revised: Friday lab and Ethics room)")
    v2.save(HERE / "timetable_v2.png", optimize=True)
    (HERE / "timetable_v1.truth.json").write_text(json.dumps(truth(V1, "2026-09-21"), indent=2) + "\n")
    (HERE / "timetable_v2.truth.json").write_text(json.dumps(truth(V2, "2026-10-14"), indent=2) + "\n")


def main(argv: list[str]) -> int:
    files = text_files()
    if "--check-truth" in argv:
        bad = [n for n, text in files.items() if not (HERE / n).exists() or (HERE / n).read_bytes() != text.encode()]
        for n in bad:
            print(f"differs: {n}", file=sys.stderr)
        return 1 if bad else 0
    for name, text in files.items():
        (HERE / name).write_bytes(text.encode())       # bytes: the .ics keeps its CRLF line ends
    if "--truth-only" not in argv:
        write_images()
    if "--legacy" in argv:
        write_legacy()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
