#!/usr/bin/env python3
"""Fast answers pipeline report: where a lookup's time goes, from any probe log (fast-answers design §1 and §12.4).

Usage:
    python3 tools/fastbench/pipeline_report.py                    # every probe-*.jsonl under the devicelogs folder
    python3 tools/fastbench/pipeline_report.py PATH [PATH ...]    # probe files, or folders searched for probe-*.jsonl
    options: --json (the same numbers as JSON)

It works on every build's log: a row whose events an older build did not write is simply left out of that row (its n
shows how many lookups it covers). Records are deduplicated by (run, seq), so overlapping pulls count once.

Rows (software events from the phone's probe log, not acoustics; S = the server's speech_stopped for the turn):
  He stops -> S                     turn_timing local_eos_ns -> speechStoppedNs (the server VAD's lag)
  S -> quick_search arguments       rt_server response.function_call_arguments.done for quick_search, minus the latest
                                    speech_stopped of the same boot (at most 30 s before it)
  Arguments -> search starts        quick_start of that call
  Quick search, phone round trip    quick_result.ms of the successful searches (failures are counted by code)
    of which the server race        quick_result.server_ms
    winning arm                     quick_arm with won true
  Result -> delivered               quick_delivered (the floor wait); a combined delivery covers its calls
  Delivered -> answer audio         the next output_audio_buffer.started after the delivery
  S -> card                         result_card with a frame for the call
  S -> spoken answer                that answer audio; "moved on" deliveries are counted apart, never here
  S -> transcript                   conversation.item.input_audio_transcription.completed for the same item, on every
                                    turn and on the lookup turns
Winners come from quick_result.provider. A null provider is "unknown" and never a fast-arm win: builds before the fast
arm map a provider they do not know to nil. fast_turn rows (FA0-2 builds) are summarised by path. There is one per
quick_search call whose search began (its quick_start): a call answered without a search (leave-now's phone answer, a
board refusal) counts in lookups but has no fast_turn row.

Prints numbers and enum codes only, never a query, a transcript or any other free text field. Standard library only.
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple

DEVICELOGS = Path.home() / "Library" / "Caches" / "aster-work" / "devicelogs"

SPEECH_STOPPED = "input_audio_buffer.speech_stopped"
TRANSCRIPT = "conversation.item.input_audio_transcription.completed"
ARGS_DONE = "response.function_call_arguments.done"
AUDIO_STARTED = "output_audio_buffer.started"

S_WINDOW_MS = 30_000.0         # a lookup's S is the boot's latest speech_stopped at most this long before its call
TRANSCRIPT_WINDOW_MS = 30_000.0
DELIVERY_WINDOW_MS = 60_000.0  # a combined delivery this soon after the result covers it
ANSWER_WINDOW_MS = 30_000.0    # the answer audio starts this soon after the delivery

ROWS: List[Tuple[str, str]] = [
    ("vad_lag", "He stops -> S (VAD lag)"),
    ("s_to_args", "S -> quick_search arguments"),
    ("args_to_start", "Arguments -> search starts"),
    ("quick_ms", "Quick search, phone round trip"),
    ("server_ms", "  of which the server race"),
    ("winning_arm_ms", "  winning arm"),
    ("result_to_delivered", "Result -> delivered (floor wait)"),
    ("delivered_to_answer", "Delivered -> answer audio"),
    ("s_to_card", "S -> card"),
    ("s_to_answer", "S -> spoken answer"),
    ("transcript_all", "S -> transcript (every turn)"),
    ("transcript_lookup", "S -> transcript (lookup turns)"),
]

TITLE = "Fast answers pipeline: where a lookup's time goes"
NOTE = "Software events from the phone's probe log, not acoustics. S = the server's speech_stopped for the turn."
COUNTS = "files {files} · records {records} · duplicates {duplicates} · boots {runs} · lookups {lookups}"
HEADER = "step                                   p50 s   p90 s      n"
NO_DATA = "NO DATA"
WINNERS = "winners: {winners}   (unknown = no provider logged; never counted as the fast arm)"
RESULTS = "unsure: {unsure} of {results} results · failures: {failures} · moved on: {moved_on} (not in S -> spoken answer)"
FAST_TURN = "fast_turn paths: {paths} · providers: {providers}"
NONE_TEXT = "none"

# Every word the report itself prints (the codes it prints come from the log's enum fields, filtered by CODE).
PRINTED_WORDS = frozenset(re.findall(r"[A-Za-z_][A-Za-z_'-]*", " ".join(
    [TITLE, NOTE, COUNTS, HEADER, NO_DATA, WINNERS, RESULTS, FAST_TURN, NONE_TEXT] + [label for _, label in ROWS])))
# An enum code from the log (a provider, an error code, a path). Anything else prints as "other", never as text.
CODE = re.compile(r"^[a-z0-9][a-z0-9_.:-]{0,39}$")


def code(value: Any, missing: str = "unknown") -> str:
    if value is None or value == "":
        return missing
    text = str(value)
    return text if CODE.match(text) else "other"


# --------------------------------------------------------------------------------------------------------- loading

def probe_files(paths: Iterable[Path]) -> List[Path]:
    out: List[Path] = []
    for path in paths:
        path = Path(path).expanduser()
        if path.is_dir():
            out += sorted(p for p in path.rglob("probe-*.jsonl") if p.is_file())
        elif path.is_file():
            out.append(path)
    return out


def number(value: Any) -> Optional[float]:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        return None
    return float(value)


def record_ms(rec: Dict[str, Any]) -> float:
    """The event's time in ms on the boot's monotonic clock (a server event's arrival, else its log time)."""
    data = rec["data"]
    if rec["ev"] == "rt_server":
        rx = number(data.get("rx_ns"))
        if rx and rx > 0:
            return rx / 1e6
    return (number(rec.get("mono_ns")) or 0.0) / 1e6


def load(paths: Iterable[Path]) -> Tuple[Dict[str, List[Dict[str, Any]]], Dict[str, int]]:
    """Records grouped by run (one boot), each sorted by time; and the file / record / duplicate counts."""
    runs: Dict[str, List[Dict[str, Any]]] = defaultdict(list)
    seen = set()
    stats = {"files": 0, "records": 0, "duplicates": 0, "unreadable": 0}
    for path in probe_files(paths):
        stats["files"] += 1
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    stats["unreadable"] += 1
                    continue
                if not isinstance(obj, dict) or not isinstance(obj.get("ev"), str):
                    stats["unreadable"] += 1
                    continue
                data = obj.get("data")
                obj["data"] = data if isinstance(data, dict) else {}
                key = (str(obj.get("run", "none")), obj.get("seq"))
                if key in seen:
                    stats["duplicates"] += 1
                    continue
                seen.add(key)
                stats["records"] += 1
                obj["_ms"] = record_ms(obj)
                runs[key[0]].append(obj)
    for recs in runs.values():
        recs.sort(key=lambda r: (r["_ms"], number(r.get("seq")) or 0))
    return dict(runs), stats


# ------------------------------------------------------------------------------------------------------- statistics

def percentile(values: Sequence[float], p: float) -> Optional[float]:
    """Linear-interpolated percentile (numpy's default; tools/analyze_probe.py uses the same)."""
    if not values:
        return None
    xs = sorted(values)
    k = (len(xs) - 1) * (p / 100.0)
    lo, hi = math.floor(k), math.ceil(k)
    if lo == hi:
        return xs[int(k)]
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def summary(values: Sequence[float]) -> Dict[str, Any]:
    def r(v: Optional[float]) -> Optional[float]:
        return None if v is None else round(v, 1)
    return {"n": len(values), "p50_ms": r(percentile(values, 50)), "p90_ms": r(percentile(values, 90))}


# --------------------------------------------------------------------------------------------------------- analysis

def turn_ns(data: Dict[str, Any], *names: str) -> Optional[float]:
    for name in names:
        v = number(data.get(name))
        if v and v > 0:
            return v
    return None


def analyse_run(recs: List[Dict[str, Any]], acc: Dict[str, Any]) -> None:
    samples = acc["samples"]
    stops: List[Tuple[float, Optional[str]]] = []
    transcripts: List[Tuple[float, Optional[str]]] = []
    calls: List[Tuple[float, str]] = []
    audio: List[float] = []
    starts: Dict[str, float] = {}
    results: Dict[str, Tuple[float, Dict[str, Any]]] = {}
    arms: Dict[str, List[Dict[str, Any]]] = defaultdict(list)
    deliveries: List[Tuple[float, Dict[str, Any]]] = []
    cards: Dict[str, List[Tuple[float, Any]]] = defaultdict(list)

    for rec in recs:
        ev, d, t = rec["ev"], rec["data"], rec["_ms"]
        call_id = d.get("call_id") if isinstance(d.get("call_id"), str) else None
        if ev == "rt_server":
            typ = d.get("type")
            item = d.get("item_id") if isinstance(d.get("item_id"), str) else None
            if typ == SPEECH_STOPPED:
                stops.append((t, item))
            elif typ == TRANSCRIPT:
                transcripts.append((t, item))
            elif typ == ARGS_DONE and d.get("name") == "quick_search" and call_id:
                calls.append((t, call_id))
            elif typ == AUDIO_STARTED:
                audio.append(t)
        elif ev == "quick_start" and call_id:
            starts.setdefault(call_id, t)
        elif ev == "quick_result" and call_id:
            results.setdefault(call_id, (t, d))
        elif ev == "quick_arm" and call_id:
            arms[call_id].append(d)
        elif ev == "quick_delivered":
            deliveries.append((t, d))
        elif ev == "result_card" and call_id:
            cards[call_id].append((t, d.get("frame_id")))
        elif ev == "turn_timing":
            eos = turn_ns(d, "local_eos_ns", "localEosNs")
            stop = turn_ns(d, "speechStoppedNs", "speech_stopped_ns")
            if eos and stop and stop >= eos:
                samples["vad_lag"].append((stop - eos) / 1e6)
        elif ev == "fast_turn":
            path = code(d.get("path"))
            acc["fast_paths"][path] += 1
            acc["fast_providers"][code(d.get("provider"))] += 1
            for key in ("s_to_card_ms", "s_to_answer_ms", "transcript_ms", "first_delta_lead_ms"):
                v = number(d.get(key))
                if v is not None:
                    acc["fast_by_path"][path][key].append(v)

    # S -> transcript on every turn: each transcript against the latest speech_stopped of its item.
    transcript_of: Dict[Tuple[float, Optional[str]], float] = {}
    for t_c, item in transcripts:
        if item is None:
            continue
        stop = next((s for s in reversed(stops) if s[1] == item and s[0] <= t_c), None)
        if stop is not None and t_c - stop[0] <= TRANSCRIPT_WINDOW_MS:
            samples["transcript_all"].append(t_c - stop[0])
            transcript_of.setdefault(stop, t_c - stop[0])

    for t_args, call_id in calls:
        acc["lookups"] += 1
        stop = next((s for s in reversed(stops) if s[0] <= t_args), None)
        if stop is not None and t_args - stop[0] > S_WINDOW_MS:
            stop = None
        s_ms = stop[0] if stop else None
        if stop is not None:
            samples["s_to_args"].append(t_args - s_ms)
            if stop in transcript_of:
                samples["transcript_lookup"].append(transcript_of[stop])
        if call_id in starts and starts[call_id] >= t_args:
            samples["args_to_start"].append(starts[call_id] - t_args)
        card = next((t for t, frame in cards.get(call_id, []) if frame not in (None, "")), None)
        if card is not None and s_ms is not None:
            samples["s_to_card"].append(card - s_ms)
        if call_id not in results:
            continue
        t_res, res = results[call_id]
        if res.get("ok") is not True:
            acc["failures"][code(res.get("error"))] += 1
            continue
        acc["results"] += 1
        if res.get("unsure") is True:
            acc["unsure"] += 1
        provider = code(res.get("provider"))
        acc["winners"][provider] += 1
        for key, field in (("quick_ms", "ms"), ("server_ms", "server_ms")):
            v = number(res.get(field))
            if v is not None:
                samples[key].append(v)
        won = next((a for a in arms.get(call_id, []) if a.get("won") is True), None)
        if won is not None and number(won.get("ms")) is not None:
            samples["winning_arm_ms"].append(number(won.get("ms")))
        delivered = next(((t, d) for t, d in deliveries if d.get("call_id") == call_id and d.get("error") is None
                          and t >= t_res), None)
        if delivered is None:
            delivered = next(((t, d) for t, d in deliveries if "combined" in d and d.get("error") is None
                              and t_res <= t <= t_res + DELIVERY_WINDOW_MS), None)
        if delivered is None:
            continue
        t_del, d_del = delivered
        samples["result_to_delivered"].append(t_del - t_res)
        if d_del.get("moved_on") is True:
            acc["moved_on"] += 1
            continue
        answer = next((t for t in audio if t_del <= t <= t_del + ANSWER_WINDOW_MS), None)
        if answer is None:
            continue
        samples["delivered_to_answer"].append(answer - t_del)
        if s_ms is not None:
            samples["s_to_answer"].append(answer - s_ms)


def report(paths: Iterable[Path]) -> Dict[str, Any]:
    runs, stats = load(paths)
    acc: Dict[str, Any] = {
        "samples": {key: [] for key, _ in ROWS}, "lookups": 0, "results": 0, "unsure": 0, "moved_on": 0,
        "winners": Counter(), "failures": Counter(), "fast_paths": Counter(), "fast_providers": Counter(),
        "fast_by_path": defaultdict(lambda: defaultdict(list)),
    }
    for run_id in sorted(runs):
        analyse_run(runs[run_id], acc)
    return {
        "files": stats["files"], "records": stats["records"], "duplicates": stats["duplicates"],
        "unreadable": stats["unreadable"], "runs": len(runs), "lookups": acc["lookups"],
        "rows": {key: summary(acc["samples"][key]) for key, _ in ROWS},
        "winners": dict(sorted(acc["winners"].items(), key=lambda kv: (-kv[1], kv[0]))),
        "unsure": {"unsure": acc["unsure"], "results": acc["results"]},
        "failures": dict(sorted(acc["failures"].items(), key=lambda kv: (-kv[1], kv[0]))),
        "moved_on": acc["moved_on"],
        "fast_turn": {
            "paths": dict(sorted(acc["fast_paths"].items())),
            "providers": dict(sorted(acc["fast_providers"].items())),
            "by_path": {path: {key: summary(values) for key, values in sorted(rows.items())}
                        for path, rows in sorted(acc["fast_by_path"].items())},
        },
    }


# ---------------------------------------------------------------------------------------------------------- output

def seconds(ms: Optional[float]) -> str:
    return "" if ms is None else f"{ms / 1000:.2f}"


def counts(mapping: Dict[str, int]) -> str:
    return " · ".join(f"{k} {v}" for k, v in mapping.items()) or NONE_TEXT


def render(rep: Dict[str, Any]) -> str:
    lines = [TITLE, NOTE, COUNTS.format(**rep), "", HEADER]
    for key, label in ROWS:
        row = rep["rows"][key]
        if row["n"] == 0:
            lines.append(f"{label:<36} {NO_DATA:>15} {0:>6}")
        else:
            lines.append(f"{label:<36} {seconds(row['p50_ms']):>7} {seconds(row['p90_ms']):>7} {row['n']:>6}")
    lines += ["", WINNERS.format(winners=counts(rep["winners"])),
              RESULTS.format(unsure=rep["unsure"]["unsure"], results=rep["unsure"]["results"],
                             failures=counts(rep["failures"]), moved_on=rep["moved_on"])]
    if rep["fast_turn"]["paths"]:
        lines.append(FAST_TURN.format(paths=counts(rep["fast_turn"]["paths"]),
                                      providers=counts(rep["fast_turn"]["providers"])))
    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("paths", nargs="*", help="probe-*.jsonl files or folders (default: the devicelogs folder)")
    ap.add_argument("--json", action="store_true", help="print the numbers as JSON instead of the table")
    args = ap.parse_args(argv)
    paths = [Path(p) for p in args.paths] or [DEVICELOGS]
    rep = report(paths)
    print(json.dumps(rep, indent=2, sort_keys=True) if args.json else render(rep))
    return 0


if __name__ == "__main__":
    sys.exit(main())
