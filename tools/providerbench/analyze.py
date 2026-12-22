#!/usr/bin/env python3
"""Summarise providerbench rows: latency, deadline survival, gate, auto checks, human grades, cost, simulated races.

python3 tools/providerbench/analyze.py results/rows-quick-main.jsonl [more.jsonl ...] [--grades results/grades.json]
Offline; reads JSONL only. Simulated races combine independent single-adapter rows for the same question (legs are
independent calls, so the race outcome is min over legs that pass the gate); live races are summarised separately.
"""
from __future__ import annotations

import argparse
import itertools
import json
import statistics
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bench  # noqa: E402

THRESHOLDS = (8, 12, 20)


def pct(values, q):
    if not values:
        return None
    values = sorted(values)
    k = (len(values) - 1) * q
    lo, hi = int(k), min(int(k) + 1, len(values) - 1)
    return round(values[lo] + (values[hi] - values[lo]) * (k - lo))


def load(paths):
    rows = []
    for path in paths:
        for line in Path(path).read_text().splitlines():
            if line.strip():
                rows.append(json.loads(line))
    return rows


def usable(row, limit_s=None):
    """Answered and passed the race gate (inside limit_s when given)."""
    ok = row.get("ok") and (row.get("gate") or [False])[0]
    return bool(ok and (limit_s is None or row["ms"] <= limit_s * 1000))


def grade_value(grades, adapter, qid):
    g = grades.get(f"{adapter}|{qid}")
    return g.get("v") if isinstance(g, dict) else g


def adapter_table(rows, questions, grades):
    out = []
    by = {}
    for row in rows:
        if row.get("adapter", "").startswith("race:") or row.get("tier") != "quick":
            continue
        by.setdefault(row["adapter"], []).append(row)
    for name, rs in by.items():
        ms_ok = [r["ms"] for r in rs if r.get("ok")]
        ms_all = [r["ms"] for r in rs]
        ttfb = [r["ttfb_ms"] for r in rs if r.get("ttfb_ms") is not None and r.get("ok")]
        first = [r["first_text_ms"] for r in rs if r.get("first_text_ms") is not None and r.get("ok")]
        auto = [bench.grade_row(r, questions[r["qid"]])["auto_pass"] for r in rs if r.get("ok") and r["qid"] in questions]
        auto = [a for a in auto if a is not None]
        graded = [grade_value(grades, name, r["qid"]) for r in rs]
        graded = [g for g in graded if g]
        n = len(rs)
        out.append({
            "adapter": name, "model": rs[0].get("model"), "n": n,
            "ok": sum(1 for r in rs if r.get("ok")),
            "errors": dict(sorted({e: sum(1 for r in rs if r.get("error") == e) for e in {r.get("error") for r in rs if not r.get("ok")}}.items())),
            "median_ms": pct(ms_all, .5), "p90_ms": pct(ms_all, .9), "max_ms": max(ms_all) if ms_all else None,
            "median_ok_ms": pct(ms_ok, .5),
            "ttfb_median_ms": pct(ttfb, .5), "first_text_median_ms": pct(first, .5), "first_text_p90_ms": pct(first, .9),
            **{f"miss_{t}s": round(1 - sum(1 for r in rs if r.get("ok") and r["ms"] <= t * 1000) / n, 3) for t in THRESHOLDS},
            "gate_pass": round(sum(1 for r in rs if usable(r)) / n, 3),
            "useful_by_12s": round(sum(1 for r in rs if usable(r, 12)) / n, 3),
            "unsure": sum(1 for r in rs if r.get("ok") and (r.get("result") or {}).get("unsure")),
            "auto_pass": f"{sum(auto)}/{len(auto)}",
            "graded": {k: graded.count(k) for k in ("correct", "partial", "wrong", "unsure", "missing")} if graded else None,
            "correct_rate": round(graded.count("correct") / n, 3) if graded else None,
            "mean_usd": round(statistics.mean(r.get("est_usd", 0) for r in rs), 4),
            "mean_chars": round(statistics.mean(len((r.get("result") or {}).get("answer") or "") for r in rs if r.get("ok"))) if ms_ok else None,
            "mean_sources": round(statistics.mean(len((r.get("result") or {}).get("sources") or []) for r in rs if r.get("ok")), 1) if ms_ok else None,
            "searches_mean": round(statistics.mean((r.get("meta") or {}).get("searches") or 0 for r in rs if r.get("ok")), 2) if ms_ok else None,
        })
    return sorted(out, key=lambda x: (x["median_ms"] or 1e9))


def simulate_races(rows, combos, grades, limit_s=20):
    """Race from independent rows: for each question, the earliest gate-passing leg within limit_s wins."""
    per = {}
    for row in rows:
        if row.get("tier") == "quick" and not row.get("adapter", "").startswith("race:"):
            per.setdefault((row["adapter"], row["qid"]), row)
    qids = sorted({q for (_, q) in per})
    out = []
    for combo in combos:
        times, wins, cost, correct, useful = [], {}, 0.0, 0, {t: 0 for t in THRESHOLDS}
        n = 0
        for qid in qids:
            legs = [per.get((a, qid)) for a in combo]
            if any(leg is None for leg in legs):
                continue
            n += 1
            cost += sum(leg.get("est_usd", 0) for leg in legs)
            passing = sorted((leg for leg in legs if usable(leg, limit_s)), key=lambda r: r["ms"])
            if passing:
                win = passing[0]
                times.append(win["ms"])
                wins[win["adapter"]] = wins.get(win["adapter"], 0) + 1
                for t in THRESHOLDS:
                    useful[t] += win["ms"] <= t * 1000
                if grade_value(grades, win["adapter"], qid) == "correct":
                    correct += 1
            else:
                times.append(limit_s * 1000)
        if n:
            out.append({"combo": "+".join(combo), "n": n, "median_ms": pct(times, .5), "p90_ms": pct(times, .9),
                        "max_ms": max(times), **{f"useful_by_{t}s": round(useful[t] / n, 3) for t in THRESHOLDS},
                        "winner_correct": round(correct / n, 3) if grades else None,
                        "wins": wins, "mean_usd": round(cost / n, 4)})
    return out


def live_races(rows, grades):
    by = {}
    for row in rows:
        if row.get("adapter", "").startswith("race:"):
            by.setdefault(row["adapter"], []).append(row)
    out = []
    for name, rs in by.items():
        ms = [r["ms"] for r in rs]
        wins = {}
        for r in rs:
            if r.get("won_by_gate"):
                wins[r["winner"]] = wins.get(r["winner"], 0) + 1
        correct = sum(1 for r in rs if r.get("won_by_gate") and grade_value(grades, "race", f"{name}|{r['qid']}") == "correct")
        out.append({"race": name, "n": len(rs), "median_ms": pct(ms, .5), "p90_ms": pct(ms, .9), "max_ms": max(ms),
                    "won_by_gate": sum(1 for r in rs if r.get("won_by_gate")),
                    **{f"useful_by_{t}s": round(sum(1 for r in rs if r.get("won_by_gate") and r["ms"] <= t * 1000) / len(rs), 3)
                       for t in THRESHOLDS},
                    "wins": wins, "mean_usd": round(statistics.mean(r.get("est_usd", 0) for r in rs), 4)})
    return out


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("rows", nargs="+")
    parser.add_argument("--grades")
    parser.add_argument("--combos", default="")
    args = parser.parse_args()
    rows = load(args.rows)
    qs = bench.load_questions()
    questions = {q["id"]: q for q in qs["quick"] + qs["deep"]}
    grades = json.loads(Path(args.grades).read_text()) if args.grades and Path(args.grades).exists() else {}
    report = {"adapters": adapter_table(rows, questions, grades), "live_races": live_races(rows, grades)}
    names = sorted({r["adapter"] for r in rows if r.get("tier") == "quick" and not r["adapter"].startswith("race:")})
    combos = [c.split("+") for c in args.combos.split(";") if c] or \
        [list(c) for k in (2, 3) for c in itertools.combinations(names, k)]
    report["simulated_races"] = sorted(simulate_races(rows, combos, grades), key=lambda x: x["median_ms"])
    print(json.dumps(report, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
