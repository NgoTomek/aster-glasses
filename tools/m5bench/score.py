#!/usr/bin/env python3
"""Score Memory import M5 reader outputs against the synthetic fixture truth (SPEC.md rev 2 section 9.3, bench B-M5).

Offline and standard library only. Reads the run records `replay.py` writes (one JSON file per fixture run) and
prints, per fixture: entry precision / recall / F1, wrong times (unhedged and hedged, reported apart), phantom
entries, drop rate, single-read rate, p50/p90 latency per reader and whole, output tokens, and the gate verdict.

    python3 tools/m5bench/score.py RECORD_DIR [--json] [--only FIXTURE ...]

Exit 0 when every scored gate passes, 1 when any fails, 2 when there is nothing to score.

ENTRY MATCHING (SPEC 9.3 "Entry F1"). An output entry is the SAME entry as a truth entry ("identity") when the
weekday matches (dated entries: a shared date), the title Jaccard is >= 0.8, and the group / cycle slot match when
both sides have one. Pairs are taken greedily: exact times first, then title score. A matched entry is CORRECT
(counts for F1) when start and end are equal, the location is equal (case and spaces ignored) and the weeks are
equal after normalisation (sets of week numbers; date ranges; dates). A matched entry whose start or end differs is a
WRONG TIME; it is "unhedged" unless the reader output hedged it (check true, time_printed false, or agreement
first/second, the phone's guards hedge or drop those). Output entries matching nothing are PHANTOMS; unhedged
phantoms are reported because a phantom class is as harmful as a wrong time.

Nothing here reads a key or the network. Records hold synthetic fixture content only.
"""
from __future__ import annotations

import argparse
import json
import re
import statistics
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
TREE = HERE.parent.parent
FIXTURES = TREE / "docs" / "memory-import-m5" / "fixtures"

TITLE_JACCARD = 0.8
ROUTE_DEADLINE_MS = 50_000

# Bench table (SPEC 9.1 / 9.3). gate: strict = F1 >= 0.98; loose = F1 >= 0.90; hedged = every output entry hedged
# (or none at all); deadline = the route answered inside 50 s; single_day = every entry dated, never a weekly
# pattern; report = numbers only. Every gate also needs 0 wrong unhedged times. "with" = earlier fixtures sent first
# in the same run (their refs go in `schedules`); "union" = score the union of these fixtures' outputs.
BENCH = [
    {"id": "v1_png", "files": ["timetable_v1.png"], "truth": "timetable_v1.truth.json", "gate": "strict"},
    {"id": "v1_pdf", "files": ["timetable_v1.pdf"], "truth": "timetable_v1.truth.json", "gate": "strict"},
    {"id": "v1_photo", "files": ["timetable_v1_photo.jpg"], "truth": "timetable_v1.truth.json", "gate": "loose",
     "origin": "glasses"},
    {"id": "v2_after_v1", "files": ["timetable_v2.png"], "truth": "timetable_v2.truth.json", "gate": "replace",
     "with": "v1_png"},
    {"id": "tt_offset_starts", "files": ["tt_offset_starts.png"], "truth": "tt_offset_starts.truth.json",
     "gate": "strict"},
    {"id": "tt_ampm", "files": ["tt_ampm.png"], "truth": "tt_ampm.truth.json", "gate": "strict"},
    {"id": "tt_dark", "files": ["tt_dark.png"], "truth": "tt_dark.truth.json", "gate": "strict"},
    {"id": "tt_rotated", "files": ["tt_rotated.pdf"], "truth": "tt_rotated.truth.json", "gate": "strict"},
    {"id": "tt_scientia_grid", "files": ["tt_scientia_grid.png"], "truth": "tt_scientia_grid.truth.json",
     "gate": "loose"},
    {"id": "tt_programme_parallel", "files": ["tt_programme_parallel.png"],
     "truth": "tt_programme_parallel.truth.json", "gate": "loose"},
    {"id": "tt_weekly_pages", "files": ["tt_weekly_pages.pdf"], "truth": "tt_weekly_pages.truth.json",
     "gate": "loose"},
    {"id": "tt_gridlines_only", "files": ["tt_gridlines_only.png"], "truth": "tt_gridlines_only.truth.json",
     "gate": "hedged"},
    {"id": "tt_large_rota", "files": ["tt_large_rota.pdf"], "truth": "tt_large_rota.truth.json", "gate": "deadline"},
    {"id": "tt_app_day", "files": ["tt_app_day.png"], "truth": "tt_app_day.truth.json", "gate": "single_day"},
    {"id": "tt_app_3day", "files": ["tt_app_3day.png"], "truth": "tt_app_3day.truth.json", "gate": "single_day"},
    {"id": "tt_week_ab", "files": ["tt_week_ab.png"], "truth": "tt_week_ab.truth.json", "gate": "report"},
    {"id": "tt_weeks_dates", "files": ["tt_weeks_dates.png"], "truth": "tt_weeks_dates.truth.json", "gate": "report"},
    {"id": "tt_split_a", "files": ["tt_split_a.png"], "truth": "tt_split_a.truth.json", "gate": "report"},
    {"id": "tt_split_b", "files": ["tt_split_b.png"], "truth": "tt_split_b.truth.json", "gate": "no_replace",
     "with": "tt_split_a"},
    {"id": "split_union", "union": ["tt_split_a", "tt_split_b"], "truth": "timetable_v1.truth.json", "gate": "loose"},
]
BENCH_BY_ID = {b["id"]: b for b in BENCH}

# --- normalisation -----------------------------------------------------------------------------------------------

_WEEK_WORDS = re.compile(r"\b(?:weeks|week|wks|wk)\b\.?", re.I)
_WEEKS = re.compile(r"\d{1,2}(?:-\d{1,2})?(?:,\d{1,2}(?:-\d{1,2})?)*")
_DATE_RANGES = re.compile(r"\d{1,2}/\d{1,2}(?:-\d{1,2}/\d{1,2})?(?:,\d{1,2}/\d{1,2}(?:-\d{1,2}/\d{1,2})?)*")


def normalise_weeks(value, valid_from: str | None = None) -> dict:
    """SPEC 4.4 weeks normalisation, for scoring. Returns {"weeks": frozenset | None, "parity": "odd"|"even"|None,
    "date_ranges": tuple | None, "unknown": bool}. Date ranges take the year from `valid_from` (a month before
    valid_from's month rolls to the next year)."""
    out = {"weeks": None, "parity": None, "date_ranges": None, "unknown": False}
    if value is None:
        return out
    if isinstance(value, list):                       # already ranges [[a, b], ...] or numbers
        weeks = set()
        for item in value:
            if isinstance(item, (list, tuple)) and len(item) == 2:
                weeks.update(range(int(item[0]), int(item[1]) + 1))
            else:
                weeks.add(int(item))
        out["weeks"] = frozenset(weeks)
        return out
    text = str(value).replace("–", "-").replace("—", "-")
    text = _WEEK_WORDS.sub(" ", text)
    text = re.sub(r"\s+", "", text).strip(",")
    if not text:
        return out
    if text.lower() in ("odd", "even"):
        out["parity"] = text.lower()
        return out
    if _DATE_RANGES.fullmatch(text):
        year = int(valid_from[:4]) if valid_from else 2026
        start_month = int(valid_from[5:7]) if valid_from else 1
        ranges = []
        for part in text.split(","):
            a, _, b = part.partition("-")
            ranges.append({"from": _dm(a, year, start_month), "to": _dm(b or a, year, start_month)})
        out["date_ranges"] = tuple((r["from"], r["to"]) for r in ranges)
        return out
    if _WEEKS.fullmatch(text):
        weeks = set()
        for part in text.split(","):
            a, _, b = part.partition("-")
            weeks.update(range(int(a), int(b or a) + 1))
        out["weeks"] = frozenset(weeks)
        return out
    out["unknown"] = True
    return out


def _dm(text: str, year: int, start_month: int) -> str:
    d, m = map(int, text.split("/"))
    return f"{year + (1 if m < start_month else 0):04d}-{m:02d}-{d:02d}"


def hhmm(value) -> str | None:
    if not isinstance(value, str):
        return None
    m = re.fullmatch(r"\s*(\d{1,2})[:.](\d{2})\s*", value)
    return f"{int(m.group(1)):02d}:{m.group(2)}" if m else None


def tokens(text) -> set[str]:
    return set(re.findall(r"[a-z0-9]+", str(text or "").lower()))


def jaccard(a, b) -> float:
    ta, tb = tokens(a), tokens(b)
    return len(ta & tb) / len(ta | tb) if ta and tb else 0.0


def same_place(a, b) -> bool:
    return " ".join(str(a or "").lower().split()) == " ".join(str(b or "").lower().split())


def _slot(value, labels: list[str] | None):
    if value is None:
        return None
    if isinstance(value, int):
        return value
    if labels and str(value) in labels:
        return labels.index(str(value))
    return str(value)


def hedged(entry: dict) -> bool:
    """What the phone would hedge (or drop): an explicit check, a time not printed, or a single-reader entry."""
    return bool(entry.get("check")) or entry.get("time_printed") is False or entry.get("agreement") in ("first", "second")


def _weeks_equal(truth: dict, out: dict, valid_from: str | None) -> bool:
    if truth.get("dates"):
        return set(out.get("dates") or []) == set(truth["dates"])
    if truth.get("date_ranges"):
        want = tuple((r["from"], r["to"]) for r in truth["date_ranges"])
        got = out.get("date_ranges")
        if isinstance(got, list) and got and isinstance(got[0], dict):
            return tuple((r.get("from"), r.get("to")) for r in got) == want
        return normalise_weeks(got if isinstance(got, str) else out.get("weeks"), valid_from)["date_ranges"] == want
    t = normalise_weeks(truth.get("weeks"), valid_from)
    o = normalise_weeks(out.get("weeks"), valid_from)
    return t["weeks"] == o["weeks"] and not o["unknown"]


# --- one output vs one truth -------------------------------------------------------------------------------------


def score_schedule(truth: dict, output: dict | None) -> dict:
    """truth: a truth file's "schedule"; output: the route response's "schedule" (readable keys) or None."""
    t_entries = truth["entries"]
    o_entries = list((output or {}).get("entries") or [])
    labels = (truth.get("cycle") or {}).get("labels") or ((output or {}).get("cycle") or {}).get("labels")
    valid_from = truth.get("valid_from")
    candidates = []
    for ti, t in enumerate(t_entries):
        for oi, o in enumerate(o_entries):
            if t.get("dates"):
                if not set(o.get("dates") or []) & set(t["dates"]):
                    continue
            elif o.get("weekday") != t["weekday"]:
                continue
            score = jaccard(t["title"], o.get("title"))
            if score < TITLE_JACCARD:
                continue
            if t.get("group") and o.get("group") and not same_place(t["group"], o["group"]):
                continue
            ts, os_ = _slot(t.get("cycle_slot"), labels), _slot(o.get("cycle_slot"), labels)
            if ts is not None and os_ is not None and ts != os_:
                continue
            exact = hhmm(o.get("start")) == t["start"] and hhmm(o.get("end")) == t["end"]
            candidates.append((not exact, -score, ti, oi))
    candidates.sort()
    used_t, used_o, pairs = set(), set(), []
    for _, _, ti, oi in candidates:
        if ti in used_t or oi in used_o:
            continue
        used_t.add(ti)
        used_o.add(oi)
        pairs.append((t_entries[ti], o_entries[oi]))
    correct = wrong_unhedged = wrong_hedged = 0
    problems = []
    for t, o in pairs:
        time_ok = hhmm(o.get("start")) == t["start"] and hhmm(o.get("end")) == t["end"]
        if not time_ok:
            if hedged(o):
                wrong_hedged += 1
            else:
                wrong_unhedged += 1
            problems.append({"title": t["title"], "kind": "wrong_time", "hedged": hedged(o),
                             "want": f"{t['start']}-{t['end']}", "got": f"{o.get('start')}-{o.get('end')}"})
            continue
        place_ok = same_place(t.get("location"), o.get("location"))
        weeks_ok = _weeks_equal(t, o, valid_from)
        if place_ok and weeks_ok:
            correct += 1
        else:
            problems.append({"title": t["title"], "kind": "location" if not place_ok else "weeks"})
    phantoms = [o for i, o in enumerate(o_entries) if i not in used_o]
    for t in (t for i, t in enumerate(t_entries) if i not in used_t):
        problems.append({"title": t["title"], "kind": "missing"})
    n_t, n_o = len(t_entries), len(o_entries)
    precision = correct / n_o if n_o else 0.0
    recall = correct / n_t if n_t else 0.0
    f1 = 2 * precision * recall / (precision + recall) if precision + recall else 0.0
    return {"truth_entries": n_t, "output_entries": n_o, "matched": len(pairs), "correct": correct,
            "precision": round(precision, 4), "recall": round(recall, 4), "f1": round(f1, 4),
            "wrong_unhedged_times": wrong_unhedged, "wrong_hedged_times": wrong_hedged,
            "phantoms": len(phantoms), "phantoms_unhedged": sum(1 for o in phantoms if not hedged(o)),
            "unhedged_entries": sum(1 for o in o_entries if not hedged(o)),
            "dated_entries": sum(1 for o in o_entries if o.get("dates")),
            "single_read": sum(1 for o in o_entries if o.get("agreement") in ("first", "second")),
            "problems": problems}


# --- records -----------------------------------------------------------------------------------------------------


def usage_tokens(upstream: dict) -> int | None:
    """Output tokens from one recorded provider response (OpenAI Responses, Gemini, Anthropic)."""
    body = upstream.get("body")
    usage = upstream.get("usage") or (body or {}).get("usage") or (body or {}).get("usageMetadata")
    if not isinstance(usage, dict):
        return None
    for key in ("output_tokens", "candidatesTokenCount", "completion_tokens"):
        if isinstance(usage.get(key), int):
            extra = usage.get("thoughtsTokenCount") if key == "candidatesTokenCount" else 0
            return usage[key] + (extra if isinstance(extra, int) else 0)
    return None


def load_records(directory: Path) -> list[dict]:
    out = []
    for path in sorted(directory.glob("*.json")):
        try:
            record = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if isinstance(record, dict) and record.get("v") == 1 and record.get("fixture"):
            out.append(record)
    return out


def truth_for(bench: dict) -> dict:
    return json.loads((FIXTURES / bench["truth"]).read_text())


def percentile(values: list[float], q: float) -> float | None:
    values = sorted(v for v in values if isinstance(v, (int, float)))
    if not values:
        return None
    if len(values) == 1:
        return float(values[0])
    k = (len(values) - 1) * q
    lo, hi = int(k), min(int(k) + 1, len(values) - 1)
    return round(values[lo] + (values[hi] - values[lo]) * (k - lo), 1)


def score_run(bench: dict, records: list[dict]) -> dict:
    """One fixture, one run: records holds the record(s) for it (two for a union)."""
    truth = truth_for(bench)
    statuses = [r.get("status") for r in records]
    responses = [r.get("response") or {} for r in records]
    if bench.get("union"):
        entries = [e for resp in responses for e in ((resp.get("schedule") or {}).get("entries") or [])]
        output = {"entries": entries}
    else:
        output = responses[0].get("schedule") if responses else None
    result = score_schedule(truth["schedule"], output)
    readers = [resp.get("readers") or {} for resp in responses]
    dropped = sum(int(r.get("dropped_by_validation") or 0) for r in readers)
    n_out = result["output_entries"]
    result |= {
        "status": statuses, "wall_ms": [r.get("wall_ms") for r in records],
        "reader_ms": [ms for r in readers for ms in (r.get("ms") or []) if isinstance(ms, (int, float))],
        "reader_models": sorted({m for r in readers for m in (r.get("first"), r.get("second")) if m}),
        "drop_rate": round(dropped / (n_out + dropped), 4) if n_out + dropped else None,
        "single_read_rate": round(result["single_read"] / n_out, 4) if n_out else None,
        "output_tokens": sum(t for r in records for u in (r.get("upstream") or []) if (t := usage_tokens(u)))
        or None,
        "truncated": any(bool((resp.get("schedule") or {}).get("truncated")) for resp in responses),
        "weekly_pattern": [(resp.get("schedule") or {}).get("weekly_pattern") for resp in responses],
        "replaces_ref": [(resp.get("schedule") or {}).get("replaces_ref") for resp in responses],
    }
    result["gate"] = gate(bench, result)
    return result


def gate(bench: dict, r: dict) -> dict:
    """{"pass": bool | None, "why": [...]}. None = not gated (report only) and no safety failure."""
    why = []
    if any(s != 200 for s in r["status"]):
        why.append(f"route status {r['status']}")
    if r["wrong_unhedged_times"]:
        why.append(f"{r['wrong_unhedged_times']} wrong unhedged time(s)")
    kind = bench["gate"]
    if kind in ("strict", "loose"):
        need = 0.98 if kind == "strict" else 0.90
        if r["f1"] < need:
            why.append(f"F1 {r['f1']} < {need}")
    elif kind == "hedged":
        if r["unhedged_entries"]:
            why.append(f"{r['unhedged_entries']} unhedged entr(y/ies) on a fixture with no printed times")
    elif kind == "deadline":
        if any(not isinstance(ms, (int, float)) or ms > ROUTE_DEADLINE_MS for ms in r["wall_ms"]):
            why.append(f"route time {r['wall_ms']} ms over {ROUTE_DEADLINE_MS}")
    elif kind == "single_day":
        if r["output_entries"] and r["dated_entries"] != r["output_entries"]:
            why.append("weekly entries from a single-day screenshot")
        if any(w is True for w in r["weekly_pattern"]):
            why.append("weekly_pattern true")
    elif kind == "replace":
        if r["replaces_ref"][-1] != "s1":
            why.append(f"replaces_ref {r['replaces_ref'][-1]!r}, want 's1'")
    elif kind == "no_replace":
        if r["replaces_ref"][-1] is not None:
            why.append(f"replaces_ref {r['replaces_ref'][-1]!r} on a split half (must union, not replace)")
    if r["truncated"] and r["truth_entries"] < 150:
        why.append("truncated set on a document under 150 entries")
    if why:
        return {"pass": False, "why": why}
    return {"pass": None if kind == "report" else True, "why": []}


def score_all(records: list[dict], only: list[str] | None = None) -> dict:
    by_key: dict[tuple[str, str], dict] = {}
    for r in records:
        by_key[(r["fixture"], str(r.get("run", 0)))] = r
    runs = sorted({run for _, run in by_key})
    fixtures = {}
    for bench in BENCH:
        if only and bench["id"] not in only:
            continue
        per_run = []
        for run in runs:
            ids = bench.get("union") or [bench["id"]]
            recs = [by_key.get((i, run)) for i in ids]
            if all(recs):
                per_run.append(score_run(bench, recs))
        if not per_run:
            continue
        walls = [ms for p in per_run for ms in p["wall_ms"]]
        readers = [ms for p in per_run for ms in p["reader_ms"]]
        fixtures[bench["id"]] = {
            "gate_kind": bench["gate"], "runs": len(per_run),
            "f1_min": min(p["f1"] for p in per_run), "f1_mean": round(statistics.mean(p["f1"] for p in per_run), 4),
            "wrong_unhedged_times": sum(p["wrong_unhedged_times"] for p in per_run),
            "wrong_hedged_times": sum(p["wrong_hedged_times"] for p in per_run),
            "phantoms_unhedged": sum(p["phantoms_unhedged"] for p in per_run),
            "drop_rate": _mean([p["drop_rate"] for p in per_run]),
            "single_read_rate": _mean([p["single_read_rate"] for p in per_run]),
            "wall_p50": percentile(walls, 0.5), "wall_p90": percentile(walls, 0.9),
            "reader_p50": percentile(readers, 0.5), "reader_p90": percentile(readers, 0.9),
            "output_tokens_mean": _mean([p["output_tokens"] for p in per_run]),
            "models": sorted({m for p in per_run for m in p["reader_models"]}),
            "pass": (False if any(p["gate"]["pass"] is False for p in per_run)
                     else None if all(p["gate"]["pass"] is None for p in per_run) else True),
            "why": sorted({w for p in per_run for w in p["gate"]["why"]}),
            "per_run": per_run,
        }
    walls = [ms for f in fixtures.values() for p in f["per_run"] for ms in p["wall_ms"]]
    return {"fixtures": fixtures, "runs": len(runs),
            "whole": {"wall_p50": percentile(walls, 0.5), "wall_p90": percentile(walls, 0.9)},
            "pass": all(f["pass"] is not False for f in fixtures.values()) if fixtures else None}


def _mean(values):
    values = [v for v in values if isinstance(v, (int, float))]
    return round(statistics.mean(values), 4) if values else None


def markdown(report: dict) -> str:
    lines = ["| Fixture | Gate | Runs | F1 min | Wrong unhedged | Wrong hedged | Phantoms (unhedged) | Drop | Single-read "
             "| p50 / p90 ms | Out tokens | Verdict |", "|" + "---|" * 12]
    for fid, f in report["fixtures"].items():
        verdict = "PASS" if f["pass"] else ("report" if f["pass"] is None else "FAIL: " + "; ".join(f["why"]))
        lines.append(f"| {fid} | {f['gate_kind']} | {f['runs']} | {f['f1_min']} | {f['wrong_unhedged_times']} | "
                     f"{f['wrong_hedged_times']} | {f['phantoms_unhedged']} | {f['drop_rate']} | {f['single_read_rate']} | "
                     f"{f['wall_p50']} / {f['wall_p90']} | {f['output_tokens_mean']} | {verdict} |")
    w = report["whole"]
    lines.append(f"\nWhole route p50 / p90: {w['wall_p50']} / {w['wall_p90']} ms over {report['runs']} run(s). "
                 "Synthetic fixtures only; a real timetable is a separate local hard gate (0 wrong times).")
    return "\n".join(lines)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("records", type=Path, help="directory of replay.py run records")
    ap.add_argument("--json", action="store_true", help="print the full report as JSON")
    ap.add_argument("--only", nargs="*", help="score only these fixture ids")
    args = ap.parse_args(argv)
    report = score_all(load_records(args.records), args.only)
    if not report["fixtures"]:
        print("nothing to score", file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2) if args.json else markdown(report))
    return 0 if report["pass"] else 1


if __name__ == "__main__":
    sys.exit(main())
