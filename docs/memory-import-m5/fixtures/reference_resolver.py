#!/usr/bin/env python3
"""Reference schedule resolver for Memory import M5 (SPEC.md rev 2 section 5.1, 5.3, 5.5, 5.6).

The Swift `ScheduleResolver`, `ScheduleQueryParser`, `ScheduleNoteLink` and the dashboard part of `UpcomingSource`
(pure, Memory/Logic) must give this file's answers on scenarios.json, the way MemoryRanker matches
docs/memory/prototype/retrieval.py. Standard library only (zoneinfo). Every fixture is synthetic.

    python3 reference_resolver.py            # rewrites scenarios.json from the truth files and SCENARIOS
    python3 reference_resolver.py --check    # exits 1 if scenarios.json differs

INPUT SHAPE. scenarios.json is {"version": 2, "set_library", "scenarios", "parser", "times", "note_values"}.
"set_library" maps a name to the phone-side schedule (what P5 stores after acceptance), in the Swift field names of
Shared/ImportTypes.swift, so the Swift test can decode it with JSONDecoder (dates ISO 8601):
    {"set": ScheduleSet, "entries": [ScheduleEntry]}                  weeks as [[lo, hi], ...] (ClosedRange<Int>)
A scenario names its sets ("sets": ["v1", ...]) and carries:
    "notes": [{"id", "text", "createdAt", "source"}]                   auto-learned notes for the latest-note link
    "calendar": [{"title", "start", "end", "location", "allDay"?}]     EventKit events (ISO 8601 with offset)
The truth files (reader-side, snake_case) are converted by `phone_set`.

RULES THAT A PORT MUST COPY EXACTLY (each is a deliberate choice, recorded in M5 P6 notes):
  * Week numbers use floor division: week = floor((day - week1Monday).days / 7) + 1. Cycle slots use a
    non-negative modulo: ((anchorSlot + weeksSinceAnchor) mod length + length) mod length. Swift `/` and `%`
    truncate toward zero, so a port needs explicit floor / positive-mod helpers for days before the anchor.
  * Occurrence sort key: (all-day first, start instant, source rank, title, location). Source rank on weekdays
    (Mon-Fri of the occurrence's local start): timetable 0, booking 0, calendar 1; at weekends calendar 0, others 1
    (the M5-pre behaviour). Swift's sort is not stable, so the whole key is needed.
  * Hedge reason precedence: the entry's own checkReason (or "single" when check is set without a reason), then
    "note" (a linked newer note), then "weeks" (unanchored set with week numbers), then "cycle" (unanchored cycle).
  * Latest-note link (section 5.6): note subject tokens S (letters only, minus NOTE_STOP) against the entry's title,
    shortTitle and kind tokens T; score = |S & T| / |S| >= 0.6 (literal Jaccard cannot link the SPEC's own T17
    example "seminar moved to 1.12" to "Discrete Mathematics Seminar"). The note must be auto-learned, newer than
    the set's updatedAt and carry a room or time token. Only the best-scoring title wins; two different titles tied
    at the best score link nothing. The newest matching note wins per entry.
  * Dashboard (section 5.3): "Now" only while now < start + 10 min; the merged list is today's remaining
    occurrences, capped at 6 after the merge; on weekdays timetable/booking occurrences are kept before calendar
    events when capping, then the kept list is shown in sort-key order.
  * Query parser (section 5.5): see `parse_time` and `parse_day`.
"""
from __future__ import annotations

import datetime as dt
import json
import re
import sys
import uuid
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
NS = uuid.UUID("6f1c2b0e-5a4d-4e8b-9a71-3c2d5e6f7a80")      # fixed namespace for fixture ids (uuid5)

OPEN_ENDED_WEEKS = 16           # ScheduleSet.openEndedWeeks
NO_END_DATE_NOTICE_WEEK = 12    # ScheduleSet.noEndDateNoticeWeek
NOW_WINDOW_MIN = 10             # "Now" only during the first 10 minutes (SPEC 5.3)
LENS_EVENT_CAP = 6              # UpcomingSource.maxEvents
TOOL_ITEM_CAP = 8               # schedule tool result items (SPEC 5.5)
FIND_DAYS = 14
CAL_MATCH_SECONDS = 300         # calendar duplicate: +-5 min
CAL_MATCH_JACCARD = 0.6
NOTE_MATCH = 0.6
FREE_GAP_MIN = 60               # first-dashboard "Free 11:00-14:00" row

# --- weeks -------------------------------------------------------------------------------------------------------


def parse_weeks(text: str | None) -> list[list[int]] | None:
    """Normalised weeks text "1-5, 7-11" -> [[1, 5], [7, 11]]; None/"" -> None (every week)."""
    if not text:
        return None
    out = []
    for part in text.replace(" ", "").split(","):
        if not part:
            continue
        a, _, b = part.partition("-")
        out.append([int(a), int(b or a)])
    return out


def _in_ranges(n: int, ranges: list[list[int]]) -> bool:
    return any(lo <= n <= hi for lo, hi in ranges)


def _d(text: str | None) -> dt.date | None:
    return dt.date.fromisoformat(text) if text else None


def _instant(text: str) -> dt.datetime:
    return dt.datetime.fromisoformat(text.replace("Z", "+00:00"))


def _monday(day: dt.date) -> dt.date:
    return day - dt.timedelta(days=day.isoweekday() - 1)


# --- latest-note link (SPEC 5.6) ---------------------------------------------------------------------------------

NOTE_STOP = frozenset("""a am an and are at be been change changed changes class day end ends for from has have i in
into instead is it its lecture moved moving move my new next now of on our pm room s start starts that the this to
today tomorrow until was week will""".split())
_ROOM = re.compile(r"(?<![\w.:])([A-Za-z]{1,2}-?\d{1,2}\.\d{1,3}|\d{1,2}\.\d{1,3})(?![\w.:])")
_TIME = re.compile(r"(?<![\w.:])(\d{1,2}):(\d{2})(?!\d)|(?<![\w.:])(\d{1,2})(?:[.:](\d{2}))?\s?(am|pm)\b", re.I)


def _words(text: str | None, pattern: str = r"[a-z0-9]+") -> set[str]:
    return set(re.findall(pattern, (text or "").lower()))


def note_value(text: str) -> dict:
    """Room and time tokens of a note: {"room": "1.12" | None, "time": "13:00" | None}. Times first, so an "am/pm"
    or colon token is never read as a room."""
    time = None
    m = _TIME.search(text)
    rest = text
    if m:
        if m.group(1) is not None:
            h, mi = int(m.group(1)), int(m.group(2))
        else:
            h, mi = int(m.group(3)), int(m.group(4) or 0)
            suffix = m.group(5).lower()
            h = (0 if h == 12 else h) if suffix == "am" else (h if h == 12 else h + 12)
        if h <= 23 and mi <= 59:
            time = f"{h:02d}:{mi:02d}"
        rest = text[:m.start()] + " " + text[m.end():]
    r = _ROOM.search(rest)
    return {"room": r.group(1) if r else None, "time": time}


def link_notes(item: dict, notes: list[dict] | None) -> dict[str, dict]:
    """Entry id -> {"id", "room", "time"} for the newest matching note (SPEC 5.6)."""
    st = item["set"]
    set_time = _instant(st["updatedAt"])
    links: dict[str, tuple[dt.datetime, dict]] = {}
    for note in notes or []:
        if note.get("source") != "autoLearned" or _instant(note["createdAt"]) <= set_time:
            continue
        value = note_value(note["text"])
        if value["room"] is None and value["time"] is None:
            continue
        subject = _words(note["text"], r"[a-z]+") - NOTE_STOP
        if not subject:
            continue
        scored = []
        for e in item["entries"]:
            tokens = _words(e["title"]) | _words(e.get("shortTitle")) | _words(e.get("kind"))
            score = len(subject & tokens) / len(subject)
            if score >= NOTE_MATCH:
                scored.append((score, e))
        if not scored:
            continue
        best = max(s for s, _ in scored)
        winners = [e for s, e in scored if s == best]
        if len({e["title"].strip().lower() for e in winners}) != 1:
            continue                                   # ambiguous: two different titles tie
        created = _instant(note["createdAt"])
        for e in winners:
            if e["id"] not in links or created > links[e["id"]][0]:
                links[e["id"]] = (created, {"id": note["id"], "room": value["room"], "time": value["time"]})
    return {k: v for k, (_, v) in links.items()}


# --- expansion (SPEC 5.1) ----------------------------------------------------------------------------------------


def _source(st: dict) -> str:
    return "booking" if st["kind"] == "other" else "timetable"


def _is_override(st: dict) -> bool:
    """Week-only override set (SPEC 4.6 rule 6): validity of at most 7 days."""
    vf, vt = _d(st.get("validFrom")), _d(st.get("validTo"))
    return vf is not None and vt is not None and (vt - vf).days <= 6


def _valid(st: dict, day: dt.date) -> bool:
    vf, vt = _d(st.get("validFrom")), _d(st.get("validTo"))
    return (vf is None or day >= vf) and (vt is None or day <= vt) and day.isoformat() not in (st.get("exceptDates") or [])


def _norm_title(text: str) -> str:
    return " ".join(re.findall(r"[a-z0-9]+", text.lower()))


def entry_on(e: dict, st: dict, day: dt.date) -> tuple[bool, str | None]:
    """Whether entry e occurs on local date `day`, and the derived hedge reason ("weeks" / "cycle") if any."""
    if e.get("group") and e["group"] in (st.get("hiddenGroups") or []):
        return False, None
    if e.get("dates"):
        return day.isoformat() in e["dates"], None
    if e.get("weekday") != day.isoweekday():
        return False, None
    if e.get("dateRanges") and not any(_d(r["from"]) <= day <= _d(r["to"]) for r in e["dateRanges"]):
        return False, None
    derived = None
    if e.get("weeks"):
        week1 = _d(st.get("week1Monday")) if st.get("anchored") else None
        if week1 is not None:
            if not _in_ranges((day - week1).days // 7 + 1, e["weeks"]):
                return False, None
        else:
            derived = "weeks"
    cycle = st.get("cycle")
    if cycle and e.get("cycleSlot") is not None:
        anchor = _d(cycle.get("anchorMonday"))
        if anchor is not None:
            since = (_monday(day) - anchor).days // 7
            slot = ((cycle.get("anchorSlot") or 0) + since) % cycle["length"]
            if slot != e["cycleSlot"]:
                return False, None
        else:
            derived = derived or "cycle"
    return True, derived


def _overridden(e: dict, day: dt.date, overrides: list[dict]) -> bool:
    title = _norm_title(e["title"])
    for item in overrides:
        if not _valid(item["set"], day):
            continue
        for o in item["entries"]:
            weekday = o.get("weekday") or (dt.date.fromisoformat(o["dates"][0]).isoweekday() if o.get("dates") else None)
            if weekday == day.isoweekday() and _norm_title(o["title"]) == title:
                return True
    return False


def occurrences(sets: list[dict], start: dt.datetime, end: dt.datetime, calendar: list[dict] | None = None,
                notes: list[dict] | None = None) -> list[dict]:
    """Every occurrence overlapping [start, end): active sets expanded in their own zone, merged with calendar
    events (a calendar copy of a timetable occurrence within +-5 min and title Jaccard >= 0.6 is dropped and the
    timetable copy marked in_calendar)."""
    active = [i for i in sets if i["set"].get("status", "active") == "active"]
    overrides = [i for i in active if _is_override(i["set"])]
    out = []
    for item in active:
        st = item["set"]
        tz = ZoneInfo(st["timezone"])
        is_override = _is_override(st)
        links = link_notes(item, notes)
        day = start.astimezone(tz).date() - dt.timedelta(days=1)
        last = end.astimezone(tz).date()
        while day <= last:
            if _valid(st, day):
                for e in item["entries"]:
                    ok, derived = entry_on(e, st, day)
                    if not ok or (not is_override and _overridden(e, day, overrides)):
                        continue
                    s = dt.datetime.combine(day, dt.time.fromisoformat(e["start"]), tz)
                    f = dt.datetime.combine(day, dt.time.fromisoformat(e["end"]), tz)
                    if f <= s:                         # overnight shift (kind work)
                        f = dt.datetime.combine(day + dt.timedelta(days=1), dt.time.fromisoformat(e["end"]), tz)
                    if not (f > start and s < end):
                        continue
                    note = links.get(e["id"])
                    if e.get("check"):
                        reason = e.get("checkReason") or "single"
                    elif note:
                        reason = "note"
                    else:
                        reason = derived
                    out.append({"start": s, "end": f, "title": e["title"], "short_title": e.get("shortTitle"),
                                "location": e.get("location"), "source": _source(st), "hedged": reason is not None,
                                "reason": reason, "note": note, "in_calendar": False, "all_day": False,
                                "group": e.get("group"), "kind": e.get("kind")})
            day += dt.timedelta(days=1)
    timed = list(out)
    for c in calendar or []:
        s, f = _instant(c["start"]), _instant(c["end"])
        if not (f > start and s < end):
            continue
        all_day = bool(c.get("allDay"))
        dup = None if all_day else next((o for o in timed if abs((o["start"] - s).total_seconds()) <= CAL_MATCH_SECONDS
                                         and _similar(o["title"], c["title"])), None)
        if dup is not None:
            dup["in_calendar"] = True
            continue
        out.append({"start": s, "end": f, "title": c["title"], "short_title": None, "location": c.get("location"),
                    "source": "calendar", "hedged": False, "reason": None, "note": None, "in_calendar": False,
                    "all_day": all_day, "group": None, "kind": None})
    return sorted(out, key=lambda o: _rank(o, start.tzinfo))


def _rank(o: dict, tz) -> tuple:
    weekday = o["start"].astimezone(tz).isoweekday() <= 5
    source = (1 if o["source"] == "calendar" else 0) if weekday else (0 if o["source"] == "calendar" else 1)
    return (0 if o["all_day"] else 1, o["start"], source, o["title"], o["location"] or "")


def _similar(a: str, b: str) -> bool:
    ta, tb = set(a.lower().split()), set(b.lower().split())
    return bool(ta and tb) and len(ta & tb) / len(ta | tb) >= CAL_MATCH_JACCARD


# --- questions ---------------------------------------------------------------------------------------------------

QUERY_STOP = frozenset("a an class classes event my next the when where is".split())


def matches(query: str | None, o: dict) -> bool:
    """Every query word (minus QUERY_STOP) equals a word of the title, short title or kind, ignoring a plural s."""
    words = {w.rstrip("s") for w in _words(query) - QUERY_STOP}
    if not words:
        return True
    tokens = {w.rstrip("s") for w in _words(o["title"]) | _words(o.get("short_title")) | _words(o.get("kind"))}
    return words <= tokens


def _zone(sets: list[dict], question: dict) -> ZoneInfo:
    active = [i for i in sets if i["set"].get("status", "active") == "active"]
    return ZoneInfo(question.get("timezone") or (active[0]["set"]["timezone"] if active else "Europe/London"))


def _term_over(sets: list[dict], today: dt.date) -> bool:
    ends = [_d(i["set"].get("validTo")) for i in sets if i["set"].get("status", "active") == "active"
            and not _is_override(i["set"])]
    return bool(ends) and all(e is not None for e in ends) and today > max(ends)


def _no_end_date(sets: list[dict], today: dt.date) -> bool:
    for i in sets:
        st = i["set"]
        if st.get("status", "active") != "active" or st.get("validToSource") != "cap":
            continue
        created = _instant(st["createdAt"]).astimezone(ZoneInfo(st["timezone"])).date()
        if (today - created).days // 7 + 1 > NO_END_DATE_NOTICE_WEEK:
            return True
    return False


def resolve(sets: list[dict], question: dict, calendar: list[dict] | None = None,
            notes: list[dict] | None = None) -> dict:
    tz = _zone(sets, question)
    kind = question["kind"]
    if kind == "tool":
        return schedule_tool(sets, question["args"], _instant(question["now"]).astimezone(tz), calendar, notes, tz)
    now = _instant(question.get("now") or question["start"]).astimezone(tz)
    extra = {"no_end_date": _no_end_date(sets, now.date())}
    if kind in ("next", "now"):
        occ = occurrences(sets, now - dt.timedelta(hours=12), now + dt.timedelta(days=14), calendar, notes)
        current = [o for o in occ if not o["all_day"] and o["start"] <= now < o["end"]]
        upcoming = [o for o in occ if not o["all_day"] and o["start"] > now]
        if kind == "now":
            return {"now": [_fmt(o) for o in current], "next": _fmt(upcoming[0]) if upcoming else None} | extra
        if question.get("filter") == "class":
            upcoming = [o for o in upcoming if o["source"] == "timetable"]
        if question.get("query"):
            upcoming = [o for o in upcoming if matches(question["query"], o)]
        return {"next": _fmt(upcoming[0]) if upcoming else None,
                "term_over": not upcoming and _term_over(sets, now.date())} | extra
    if kind == "day":
        day = dt.date.fromisoformat(question["date"])
        s = dt.datetime.combine(day, dt.time(0), tz)
        occ = occurrences(sets, s, s + dt.timedelta(days=1), calendar, notes)
        return {"date": question["date"], "items": [_fmt(o) for o in occ]} | extra
    if kind == "week":
        monday = _monday(dt.date.fromisoformat(question["date"]))
        s = dt.datetime.combine(monday, dt.time(0), tz)
        occ = occurrences(sets, s, dt.datetime.combine(monday + dt.timedelta(days=7), dt.time(0), tz), calendar, notes)
        return {"week_of": monday.isoformat(), "items": [_fmt(o) for o in occ]} | extra
    if kind == "find":
        occ = occurrences(sets, now, now + dt.timedelta(days=FIND_DAYS), calendar, notes)
        return {"items": [_fmt(o) for o in occ if not o["all_day"] and o["end"] > now
                          and matches(question.get("query"), o)]} | extra
    if kind == "free":
        s = _instant(question["start"]).astimezone(tz)
        f = s + dt.timedelta(minutes=question.get("minutes", 60))
        occ = [o for o in occurrences(sets, s - dt.timedelta(hours=12), s + dt.timedelta(hours=24), calendar, notes)
               if not o["all_day"]]
        clash = [o for o in occ if o["start"] < f and o["end"] > s]
        before = [o for o in occ if o["end"] <= s]
        after = [o for o in occ if o["start"] >= f]
        latest_end = max((o["end"] for o in before), default=None)
        return {"free": not clash, "conflicts": [_fmt(o) for o in clash],
                "free_from": latest_end.astimezone(tz).strftime("%H:%M") if latest_end and not clash else None,
                "free_until": after[0]["start"].astimezone(tz).strftime("%H:%M") if after and not clash else None} | extra
    if kind == "dashboard":
        return dashboard(sets, now, calendar, notes, tz)
    raise ValueError(kind)


def dashboard(sets: list[dict], now: dt.datetime, calendar, notes, tz) -> dict:
    """Lens dashboard inputs (SPEC 5.2, 5.3): today's remaining merged occurrences capped at 6, the hero with the
    10-minute Now rule, the running row, and the first-dashboard day summary (computed; showing it once per day is
    the composer's state)."""
    day0 = dt.datetime.combine(now.date(), dt.time(0), tz)
    today = occurrences(sets, day0, day0 + dt.timedelta(days=1), calendar, notes)
    remaining = [o for o in today if o["all_day"] or o["end"] > now]
    if now.isoweekday() <= 5:
        keep = [o for o in remaining if o["source"] != "calendar"] + [o for o in remaining if o["source"] == "calendar"]
    else:
        keep = remaining
    keep = keep[:LENS_EVENT_CAP]
    events = [o for o in remaining if any(o is k for k in keep)]
    running = [o for o in events if not o["all_day"] and o["start"] <= now < o["end"]]
    upcoming = [o for o in events if not o["all_day"] and o["start"] > now]
    hero, label, running_row = None, None, None
    if running and now < running[0]["start"] + dt.timedelta(minutes=NOW_WINDOW_MIN):
        hero, label = running[0], "Now"
    else:
        if upcoming:
            hero, label = upcoming[0], "Next"
        if running:
            running_row = {"title": running[0]["title"], "until": running[0]["end"].astimezone(tz).strftime("%H:%M")}
    timed = [o for o in today if not o["all_day"]]
    summary = None
    if timed:
        gap = None
        cursor = timed[0]["end"]
        for o in timed[1:]:
            if (o["start"] - cursor).total_seconds() >= FREE_GAP_MIN * 60:
                gap = [cursor.astimezone(tz).strftime("%H:%M"), o["start"].astimezone(tz).strftime("%H:%M")]
                break
            cursor = max(cursor, o["end"])
        summary = {"count": len(timed), "ends": max(o["end"] for o in timed).astimezone(tz).strftime("%H:%M"),
                   "free": gap}
    return {"label": label, "hero": _fmt(hero) if hero else None, "running": running_row,
            "events": [_fmt(o) for o in events], "day_summary": summary}


# --- schedule tool and its query parser (SPEC 5.5) ---------------------------------------------------------------

WEEKDAYS = {"mon": 1, "monday": 1, "tue": 2, "tues": 2, "tuesday": 2, "wed": 3, "weds": 3, "wednesday": 3,
            "thu": 4, "thur": 4, "thurs": 4, "thursday": 4, "fri": 5, "friday": 5, "sat": 6, "saturday": 6,
            "sun": 7, "sunday": 7}
NUMBER_WORDS = {"one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
                "ten": 10, "eleven": 11, "twelve": 12}


def _hour_word(text: str) -> int | None:
    if text.isdigit():
        return int(text)
    return NUMBER_WORDS.get(text)


def _pm_rule(h: int) -> int:
    """A bare hour from 1 to 6 (no am/pm, not zero-padded) is afternoon: "half four" 16:30, "2" 14:00."""
    return h + 12 if 1 <= h <= 6 else h


def parse_time(text: str | None) -> tuple[int, int] | None:
    """HH:MM (zero-padded hours are 24 h as written), "2pm", "1.30pm", "9am", "2", "half four", "quarter past
    three", "quarter to five", "noon", "midday", "midnight". None when unparseable."""
    if text is None:
        return None
    t = re.sub(r"\s+", " ", text.strip().lower().replace("o'clock", "").replace("at ", "")).strip()
    if t in ("noon", "midday"):
        return 12, 0
    if t == "midnight":
        return 0, 0
    m = re.fullmatch(r"half (?:past )?(\w+)", t)
    if m and _hour_word(m.group(1)) is not None:
        h = _hour_word(m.group(1))
        return (_pm_rule(h), 30) if 1 <= h <= 12 else None
    m = re.fullmatch(r"quarter (past|to) (\w+)", t)
    if m and _hour_word(m.group(2)) is not None:
        h = _hour_word(m.group(2))
        if not 1 <= h <= 12:
            return None
        return (_pm_rule(h), 15) if m.group(1) == "past" else (_pm_rule(h - 1 if h > 1 else 12), 45)
    m = re.fullmatch(r"(\d{1,2})(?:[:.](\d{2}))? ?(am|pm)?", t)
    if m:
        h, mi, suffix = int(m.group(1)), int(m.group(2) or 0), m.group(3)
        if mi > 59:
            return None
        if suffix:
            if not 1 <= h <= 12:
                return None
            h = (0 if h == 12 else h) if suffix == "am" else (12 if h == 12 else h + 12)
        elif not m.group(1).startswith("0"):
            h = _pm_rule(h)
        return (h, mi) if h <= 23 else None
    if t in NUMBER_WORDS:
        return _pm_rule(NUMBER_WORDS[t]), 0
    return None


def parse_day(text: str | None) -> tuple[str, object] | None:
    """("none", None) | ("date", date-or-offset) | ("weekday", 1..7); None when unparseable."""
    if text is None or not text.strip():
        return "none", None
    raw = text.strip().lower()
    is_next = raw.startswith("next ")
    t = re.sub(r"^(on|this|next) ", "", raw)
    if t in ("today", "tonight"):
        return "offset", 0
    if t == "tomorrow":
        return "offset", 1
    if t in WEEKDAYS:
        # Review fix (Patch M5): "next Monday" asked on a Monday is a week ahead, never today.
        return ("next_weekday" if is_next else "weekday"), WEEKDAYS[t]
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", t):
        try:
            return "date", dt.date.fromisoformat(t)
        except ValueError:
            return None
    return None


def _fmt_day(day: dt.date) -> str:
    return f"{day.strftime('%a')} {day.day} {day.strftime('%b')}"


CLASS_WORDS = {"class", "lecture", "lab", "seminar", "tutorial", "practical", "workshop"}


def resolve_args(args: dict, now: dt.datetime) -> dict:
    """The tool's day/time words -> a concrete question (SPEC 5.5 phone resolution). A weekday means the next such
    day; today counts only when the time is still ahead (for `day`/`week`, when the day itself has not ended, i.e.
    always). No day with a time: today if the time is ahead, else tomorrow. Unparseable -> {"error": "which_day"}."""
    ask = args.get("ask")
    day_spec = parse_day(args.get("day"))
    time = parse_time(args.get("time")) if args.get("time") else None
    if day_spec is None or (args.get("time") and time is None):
        return {"error": "which_day"}
    today = now.date()
    if ask in ("next", "now", "find"):
        q = {"kind": ask, "now": now.isoformat()}
        if args.get("query"):
            q["query"] = args["query"]
            # Review fix (Patch M5): "next class / lecture / lab ..." answers from the timetable only.
            if ask == "next" and any(w.rstrip("s") in CLASS_WORDS for w in re.findall(r"[a-z0-9]+", args["query"].lower())):
                q["filter"] = "class"
        return q | {"resolved": f"{_fmt_day(today)} {now.strftime('%H:%M')}"}
    if ask in ("day", "week"):
        kind_, value = day_spec
        if kind_ == "none":
            day = today
        elif kind_ == "offset":
            day = today + dt.timedelta(days=value)
        elif kind_ == "date":
            day = value
        else:
            ahead = (value - today.isoweekday()) % 7
            day = today + dt.timedelta(days=7 if kind_ == "next_weekday" and ahead == 0 else ahead)
        if ask == "week":
            return {"kind": "week", "date": day.isoformat(), "now": now.isoformat(),
                    "resolved": f"week of {_fmt_day(_monday(day))}"}
        return {"kind": "day", "date": day.isoformat(), "now": now.isoformat(), "resolved": _fmt_day(day)}
    if ask == "free":
        minutes = max(5, min(600, int(args.get("minutes") or 60)))
        kind_, value = day_spec
        if time is None:
            if kind_ != "none":
                return {"error": "which_day"}
            start = now
        else:
            tz = now.tzinfo
            at = dt.time(*time)
            if kind_ == "none":
                start = dt.datetime.combine(today, at, tz)
                if start <= now:
                    start = dt.datetime.combine(today + dt.timedelta(days=1), at, tz)
            elif kind_ == "offset":
                start = dt.datetime.combine(today + dt.timedelta(days=value), at, tz)
            elif kind_ == "date":
                start = dt.datetime.combine(value, at, tz)
            else:
                ahead = (value - today.isoweekday()) % 7
                if kind_ == "next_weekday" and ahead == 0:
                    ahead = 7
                start = dt.datetime.combine(today + dt.timedelta(days=ahead), at, tz)
                if start <= now:
                    start = dt.datetime.combine(today + dt.timedelta(days=ahead + 7), at, tz)
        return {"kind": "free", "start": start.isoformat(), "minutes": minutes, "now": now.isoformat(),
                "resolved": f"{_fmt_day(start.date())} {start.strftime('%H:%M')}"}
    return {"error": "which_day"}


def schedule_tool(sets, args, now, calendar, notes, tz) -> dict:
    """The phone's `schedule` executor result (before masking): {resolved, items <= 8, free?, free_from?,
    free_until?, term_over, no_end_date, none_reason}."""
    q = resolve_args(args, now)
    if "error" in q:
        return q
    resolved = q.pop("resolved")
    r = resolve(sets, q, calendar, notes)
    out = {"resolved": resolved}
    if q["kind"] == "next":
        items = [r["next"]] if r["next"] else []
    elif q["kind"] == "now":
        items = r["now"] or ([r["next"]] if r["next"] else [])
    elif q["kind"] == "free":
        items = r["conflicts"]
        out |= {"free": r["free"], "free_from": r["free_from"], "free_until": r["free_until"]}
    else:
        items = r["items"]
    has_sets = any(i["set"].get("status", "active") == "active" for i in sets)
    term_over = not items and _term_over(sets, now.date())
    out |= {"items": [_tool_item(o) for o in items[:TOOL_ITEM_CAP]], "term_over": term_over,
            "no_end_date": r["no_end_date"]}
    if not items and q["kind"] != "free":
        out["none_reason"] = "term_over" if term_over else ("no_schedule" if not has_sets and not calendar
                                                            else "nothing_found")
    else:
        out["none_reason"] = None
    return out


def _tool_item(o: dict) -> dict:
    return {k: o[k] for k in ("start", "end", "title", "location", "source", "hedged", "note")}


def _fmt(o: dict) -> dict:
    return {"start": o["start"].isoformat(), "end": o["end"].isoformat(), "title": o["title"],
            "short_title": o["short_title"], "location": o["location"], "source": o["source"],
            "hedged": o["hedged"], "reason": o["reason"], "note": o["note"], "in_calendar": o["in_calendar"],
            "all_day": o["all_day"]}


# --- truth file -> phone-side set --------------------------------------------------------------------------------


def _uid(*parts) -> str:
    return str(uuid.uuid5(NS, ":".join(str(p) for p in parts)))


def phone_set(name: str, schedule: dict, issued: str, set_patch: dict | None = None,
              entry_patch: dict | None = None) -> dict:
    """A truth `schedule` (reader-side, snake_case) as the phone stores it after acceptance (ScheduleSet +
    ScheduleEntry field names). Entries whose time is not printed are `check: notPrinted` (SPEC 4.5)."""
    stamp = f"{issued}T12:00:00Z"
    entries = []
    for i, e in enumerate(schedule["entries"]):
        printed = e.get("time_printed", True)
        entry = {
            "id": _uid("entry", name, i), "weekday": e.get("weekday"), "start": e["start"], "end": e["end"],
            "title": e["title"], "shortTitle": e.get("short_title"), "kind": e.get("kind"),
            "location": e.get("location"), "notes": None, "group": e.get("group"),
            "weeks": parse_weeks(e.get("weeks")), "weeksText": e.get("weeks_text", e.get("weeks")),
            "cycleSlot": e.get("cycle_slot"), "dateRanges": e.get("date_ranges"), "dates": e.get("dates"),
            "timePrinted": printed, "check": not printed, "checkReason": None if printed else "notPrinted",
            "latestNoteId": None, "edited": False, "agreement": "both"}
        entry |= (entry_patch or {}).get(i, {})
        entries.append(entry)
    cycle = schedule.get("cycle")
    st = {
        "id": _uid("set", name), "label": schedule.get("label") or " ".join(schedule.get("label_contains", [])),
        "kind": schedule.get("kind", "classes"), "timezone": schedule["timezone"],
        "validFrom": schedule.get("valid_from"), "validTo": schedule.get("valid_to"),
        "validToSource": "printed" if schedule.get("valid_to") else "cap",
        "week1Monday": schedule.get("week1_monday"), "anchored": bool(schedule.get("week1_monday")),
        "cycle": {"length": cycle["length"], "labels": cycle["labels"], "anchorMonday": cycle.get("anchor_monday"),
                  "anchorSlot": cycle.get("anchor_slot")} if cycle else None,
        "exceptDates": schedule.get("except_dates", []), "hasParallel": schedule.get("has_parallel", False),
        "hiddenGroups": [], "documentIds": [_uid("doc", name)], "importOrigin": "share", "status": "active",
        "replacedBy": None, "replacedAt": None,
        "weekdayCoverage": sorted({e["weekday"] for e in entries if e["weekday"]}),
        "truncated": schedule.get("truncated", False), "createdAt": stamp, "updatedAt": stamp, "version": 1}
    st |= set_patch or {}
    return {"set": st, "entries": entries}


def _truth(name: str) -> dict:
    path = HERE / (f"timetable_{name}.truth.json" if name in ("v1", "v2") else f"{name}.truth.json")
    return json.loads(path.read_text())


def make_sets(spec: list[dict]) -> list[dict]:
    out = []
    for s in spec:
        t = _truth(s["truth"])
        name = s.get("name", s["truth"])
        patch = {int(k): v for k, v in (s.get("entries") or {}).items()}
        if s.get("drop_weeks"):                        # an open-ended copy with no week numbers (cap scenarios)
            patch = {i: {"weeks": None, "weeksText": None} | patch.get(i, {}) for i in range(len(t["schedule"]["entries"]))}
        out.append(phone_set(name, t["schedule"], t["issued"], s.get("set"), patch))
    return out


# --- scenarios ---------------------------------------------------------------------------------------------------

DENTIST = [{"title": "Dentist", "start": "2026-10-08T16:30:00+01:00", "end": "2026-10-08T17:00:00+01:00",
            "location": "Hill Street Dental"}]
# Same-time calendar copy of a class: merges into one occurrence (the timetable copy, which carries the room, is kept).
CAL_DUP = [{"title": "Discrete Mathematics Seminar", "start": "2026-10-08T12:00:00+01:00",
            "end": "2026-10-08T13:00:00+01:00", "location": "Mercer Hall 2.40"}]
# Wednesday 7 Oct: two calendar events at the same start as classes, one at 08:00, an all-day event and four more.
BUSY_WED = [
    {"title": "Gym", "start": "2026-10-07T08:00:00+01:00", "end": "2026-10-07T08:45:00+01:00", "location": None},
    {"title": "Coffee with Sam", "start": "2026-10-07T09:00:00+01:00", "end": "2026-10-07T09:30:00+01:00",
     "location": "Union Café"},
    {"title": "Society call", "start": "2026-10-07T11:00:00+01:00", "end": "2026-10-07T11:30:00+01:00",
     "location": None},
    {"title": "Library slot", "start": "2026-10-07T14:00:00+01:00", "end": "2026-10-07T15:00:00+01:00",
     "location": "Main Library"},
    {"title": "Dinner", "start": "2026-10-07T18:30:00+01:00", "end": "2026-10-07T20:00:00+01:00", "location": None},
    {"title": "Five-a-side", "start": "2026-10-07T20:30:00+01:00", "end": "2026-10-07T21:30:00+01:00",
     "location": None},
    {"title": "Open day volunteering", "start": "2026-10-07T00:00:00+01:00", "end": "2026-10-08T00:00:00+01:00",
     "location": None, "allDay": True},
]
CALENDARS = {"DENTIST": DENTIST, "CAL_DUP": CAL_DUP, "BUSY_WED": BUSY_WED}

SEMINAR_NOTES = [
    {"id": _uid("note", "older"), "text": "Machine learning lab is in 6.01", "createdAt": "2026-09-20T09:00:00Z",
     "source": "autoLearned"},
    {"id": _uid("note", "seminar"), "text": "My seminar moved to 1.12", "createdAt": "2026-10-05T10:00:00Z",
     "source": "autoLearned"},
    {"id": _uid("note", "typed"), "text": "Computer Systems Lab now in K0.18", "createdAt": "2026-10-05T11:00:00Z",
     "source": "phoneTyped"},
]
NOTES = {"SEMINAR": SEMINAR_NOTES}

V1 = [{"truth": "v1"}]
# v1 as an open-ended set: no week numbers, no printed end, so validTo = import + 16 weeks (validToSource cap).
CAPPED = [{"truth": "v1", "name": "v1_capped", "drop_weeks": True,
           "set": {"validTo": "2027-01-11", "validToSource": "cap", "week1Monday": None, "anchored": False,
                   "createdAt": "2026-09-21T12:00:00Z", "updatedAt": "2026-09-21T12:00:00Z"}}]
SCENARIOS = [
    {"id": "S1-next-thu", "sets": V1, "q": {"kind": "next", "now": "2026-10-08T11:20:00+01:00"},
     "say": "what's my next class"},
    {"id": "S2-free-thu-2pm", "sets": V1, "q": {"kind": "free", "start": "2026-10-08T14:00:00+01:00"},
     "say": "am I free Thursday 2pm"},
    {"id": "S3-tomorrow-fri-wk2", "sets": V1, "q": {"kind": "day", "date": "2026-10-09",
                                                    "now": "2026-10-08T20:00:00+01:00"},
     "say": "what's on tomorrow"},
    {"id": "S4-reading-week-mon", "sets": V1, "q": {"kind": "next", "now": "2026-11-02T08:00:00+00:00"},
     "say": "what's my next class"},
    {"id": "S5-dst-monday", "sets": V1, "q": {"kind": "day", "date": "2026-10-26", "now": "2026-10-26T07:00:00+00:00"},
     "say": "what's on today"},
    {"id": "S6-after-term", "sets": V1, "q": {"kind": "next", "now": "2026-12-14T09:00:00+00:00", "filter": "class"},
     "say": "what's my next class"},
    {"id": "S7-calendar-clash", "sets": V1, "calendar": "DENTIST",
     "q": {"kind": "free", "start": "2026-10-08T16:30:00+01:00", "minutes": 30},
     "say": "am I free Thursday half four"},
    {"id": "S8-now-during-class", "sets": V1, "q": {"kind": "now", "now": "2026-10-07T11:40:00+01:00"},
     "say": "what am I in right now"},
    {"id": "S9-replaced-friday", "sets": [{"truth": "v2"}], "q": {"kind": "next", "now": "2026-10-16T09:00:00+01:00"},
     "say": "what's my next class (after the v2 import)"},
    {"id": "S10-calendar-duplicate-merges", "sets": V1, "calendar": "CAL_DUP",
     "q": {"kind": "day", "date": "2026-10-08", "now": "2026-10-08T08:00:00+01:00"},
     "say": "what's on today"},
    # --- revision 2 rules ---
    {"id": "S11-week-ab-anchored", "say": "what's my week (week of 12 Oct; Week A anchored on 28 Sep)",
     "sets": [{"truth": "tt_week_ab", "name": "tt_week_ab_anchored",
               "set": {"cycle": {"length": 2, "labels": ["A", "B"], "anchorMonday": "2026-09-28", "anchorSlot": 0}}}],
     "q": {"kind": "week", "date": "2026-10-13", "now": "2026-10-12T08:00:00+01:00"}},
    {"id": "S12-week-ab-unanchored", "say": "what's on Tuesday (no anchor: both slots, hedged)",
     "sets": [{"truth": "tt_week_ab"}], "q": {"kind": "day", "date": "2026-10-13", "now": "2026-10-13T08:00:00+01:00"}},
    {"id": "S13-date-range-outside", "say": "what's on Tuesday 3 Nov (between the two printed date ranges)",
     "sets": [{"truth": "tt_weeks_dates"}], "q": {"kind": "day", "date": "2026-11-03",
                                                  "now": "2026-11-03T08:00:00+00:00"}},
    {"id": "S14-unanchored-weeks", "say": "what's my next class (week numbers printed, week 1 unknown)",
     "sets": [{"truth": "tt_scientia_grid", "name": "tt_scientia_unanchored",
               "set": {"week1Monday": None, "anchored": False}}],
     "q": {"kind": "next", "now": "2026-10-06T08:00:00+01:00"}},
    {"id": "S15-cap-no-end-date", "say": "what's my next class (week 13 of an open-ended set)",
     "sets": CAPPED,
     "q": {"kind": "next", "now": "2026-12-15T09:00:00+00:00"}},
    {"id": "S16-hidden-group", "say": "what's on Tuesday (Lab Groups B and C hidden)",
     "sets": [{"truth": "tt_programme_parallel", "set": {"hiddenGroups": ["Lab Group B", "Lab Group C"]}}],
     "q": {"kind": "day", "date": "2026-10-06", "now": "2026-10-06T08:00:00+01:00"}},
    {"id": "S17-hedged-not-printed", "say": "what's my next class (gridlines only, no printed times)",
     "sets": [{"truth": "tt_gridlines_only"}], "q": {"kind": "next", "now": "2026-10-05T08:00:00+01:00"}},
    {"id": "S18-latest-note", "say": "what's my next class (said the seminar moved to 1.12)",
     "sets": V1, "notes": "SEMINAR", "q": {"kind": "next", "now": "2026-10-08T11:20:00+01:00"}},
    {"id": "S19-thursday-2pm-asked-thursday-3pm", "say": "am I free Thursday 2pm (asked Thursday 15:00)",
     "sets": V1, "q": {"kind": "tool", "now": "2026-10-08T15:00:00+01:00",
                       "args": {"ask": "free", "day": "thursday", "time": "2pm"}}},
    {"id": "S20-now-at-9-min", "say": "lens dashboard 9 minutes into Algorithms and Data Structures",
     "sets": V1, "q": {"kind": "dashboard", "now": "2026-10-05T09:09:00+01:00"}},
    {"id": "S20b-next-at-11-min", "say": "lens dashboard 11 minutes into Algorithms and Data Structures",
     "sets": V1, "q": {"kind": "dashboard", "now": "2026-10-05T09:11:00+01:00"}},
    {"id": "S20c-merged-cap-ranking", "say": "lens dashboard on a busy Wednesday morning",
     "sets": V1, "calendar": "BUSY_WED", "q": {"kind": "dashboard", "now": "2026-10-07T07:30:00+01:00"}},
    # --- extra coverage for the port (tool and parser rules, overrides, except dates) ---
    {"id": "S21-tool-half-four", "say": "am I free half four", "sets": V1,
     "q": {"kind": "tool", "now": "2026-10-08T10:00:00+01:00", "args": {"ask": "free", "time": "half four",
                                                                        "minutes": 30}}},
    {"id": "S22-tool-tomorrow", "say": "what's on tomorrow", "sets": V1,
     "q": {"kind": "tool", "now": "2026-10-08T20:00:00+01:00", "args": {"ask": "day", "day": "tomorrow"}}},
    {"id": "S23-tool-garbage-day", "say": "what's on blursday", "sets": V1,
     "q": {"kind": "tool", "now": "2026-10-08T20:00:00+01:00", "args": {"ask": "day", "day": "blursday"}}},
    {"id": "S24-tool-next-lab", "say": "when is my next lab", "sets": V1,
     "q": {"kind": "tool", "now": "2026-10-08T11:20:00+01:00", "args": {"ask": "next", "query": "lab"}}},
    {"id": "S25-tool-find-ethics", "say": "when is ethics", "sets": V1,
     "q": {"kind": "tool", "now": "2026-10-05T08:00:00+01:00", "args": {"ask": "find", "query": "ethics"}}},
    {"id": "S26-tool-week", "say": "what's my week", "sets": V1,
     "q": {"kind": "tool", "now": "2026-10-28T09:00:00+00:00", "args": {"ask": "week"}}},
    {"id": "S27-week-override", "say": "what's on Friday of week 3 (week-3 changes sheet)",
     "sets": [{"truth": "v1"}, {"truth": "v2", "name": "v1_week3_override",
                                "set": {"validFrom": "2026-10-12", "validTo": "2026-10-16", "label": "Week 3 changes"}}],
     "q": {"kind": "day", "date": "2026-10-16", "now": "2026-10-16T08:00:00+01:00"}},
    {"id": "S28-except-date", "say": "what's on Monday 5 Oct (cancelled day)",
     "sets": [{"truth": "v1", "name": "v1_except", "set": {"exceptDates": ["2026-10-05"]}}],
     "q": {"kind": "day", "date": "2026-10-05", "now": "2026-10-05T08:00:00+01:00"}},
    {"id": "S15b-cap-week-12", "say": "what's my next class (week 12 of an open-ended set: no notice yet)",
     "sets": CAPPED, "q": {"kind": "next", "now": "2026-12-07T09:00:00+00:00"}},
    {"id": "S29-tool-free-now", "say": "am I free now", "sets": V1,
     "q": {"kind": "tool", "now": "2026-10-07T11:40:00+01:00", "args": {"ask": "free"}}},
    {"id": "S30-tool-day-weekday-today", "say": "what's on Thursday (asked Thursday 15:00)", "sets": V1,
     "q": {"kind": "tool", "now": "2026-10-08T15:00:00+01:00", "args": {"ask": "day", "day": "thu"}}},
    {"id": "S31-cap-term-over", "say": "what's my next class (after the 16-week cap)",
     "sets": CAPPED,
     "q": {"kind": "tool", "now": "2027-01-12T09:00:00+00:00", "args": {"ask": "next"}}},
]

# Query-parser cases (T15). Each is (args time/day words, now) -> the resolved question.
PARSER_CASES = [
    {"args": {"ask": "free", "day": "thursday", "time": "2pm"}, "now": "2026-10-08T15:00:00+01:00"},
    {"args": {"ask": "free", "day": "thursday", "time": "2pm"}, "now": "2026-10-08T13:00:00+01:00"},
    {"args": {"ask": "free", "time": "half four"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "free", "time": "2"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "free", "time": "06:30"}, "now": "2026-10-08T05:00:00+01:00"},
    {"args": {"ask": "free", "time": "6:30"}, "now": "2026-10-08T05:00:00+01:00"},
    {"args": {"ask": "free", "time": "7"}, "now": "2026-10-08T05:00:00+01:00"},
    {"args": {"ask": "free", "time": "9am", "day": "tomorrow"}, "now": "2026-10-08T22:00:00+01:00"},
    {"args": {"ask": "free", "time": "1.30pm", "day": "fri"}, "now": "2026-10-08T22:00:00+01:00"},
    {"args": {"ask": "free", "time": "noon", "day": "2026-10-20"}, "now": "2026-10-08T22:00:00+01:00"},
    {"args": {"ask": "free", "time": "quarter to five"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "free", "time": "quarter past three"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "free", "time": "12am"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "free", "time": "13:00", "day": "today"}, "now": "2026-10-08T15:00:00+01:00"},
    {"args": {"ask": "free", "time": "25:00"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "free", "time": "teatime"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "free", "day": "friday"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "day", "day": "next monday"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "day", "day": "2026-02-30"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "day"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "week", "day": "monday"}, "now": "2026-10-08T10:00:00+01:00"},
    {"args": {"ask": "free", "time": "half four", "minutes": 900}, "now": "2026-10-08T10:00:00+01:00"},
]


def build() -> dict:
    scenarios, library = [], {}
    for s in SCENARIOS:
        sets = make_sets(s["sets"])
        names = [spec.get("name", spec["truth"]) for spec in s["sets"]]
        for name, item in zip(names, sets):
            assert library.setdefault(name, item) == item, name
        cal = CALENDARS.get(s.get("calendar"))
        notes = NOTES.get(s.get("notes"))
        scenarios.append({"id": s["id"], "say": s["say"], "sets": names, "calendar": cal, "notes": notes,
                          "question": s["q"], "expected": resolve(sets, s["q"], cal, notes)})
    london = ZoneInfo("Europe/London")
    parser = [{"args": c["args"], "now": c["now"],
               "expected": resolve_args(c["args"], _instant(c["now"]).astimezone(london))} for c in PARSER_CASES]
    times = ["2pm", "2", "half four", "half past 4", "06:30", "6:30", "12pm", "12am", "noon", "midnight", "9.15am",
             "quarter to one", "eleven", "21:45", "13pm", "9:75", "", "soon"]
    notes = ["My seminar moved to 1.12", "ML lab now at 2pm", "Room changed to S-2.18 at 13:30", "seminar moved",
             "Lab is 3.02 from now", "the 9.30 lecture"]
    return {"version": 2, "set_library": library, "scenarios": scenarios, "parser": parser,
            "times": [{"text": t, "expected": list(parse_time(t)) if parse_time(t) else None} for t in times],
            "note_values": [{"text": n, "expected": note_value(n)} for n in notes]}


if __name__ == "__main__":
    text = json.dumps(build(), indent=2, ensure_ascii=False) + "\n"
    target = HERE / "scenarios.json"
    if "--check" in sys.argv:
        sys.exit(0 if target.exists() and target.read_text() == text else 1)
    target.write_text(text)
