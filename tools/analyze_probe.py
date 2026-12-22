#!/usr/bin/env python3
"""Analyze Aster Pocket ProbeLog JSONL files (PLAN.md section 3).

Usage:
    python3 tools/analyze_probe.py probe-*.jsonl [--acoustic labels.csv] [--json]
           [--level-threshold 0.02] [--seen-window-s 10] [--visuals]
    python3 tools/analyze_probe.py --visuals-quick quick.json   (Patch M4, SPEC test 16)

For every run it prints the 8 proof items (PLAN.md section 3b) with a status and
the evidence behind it, then latency tables (median / p90 / n) grouped by
audio config x VAD preset.

A lifecycle report (FIX_PLAN section 6) runs for every run, automatic boot logs included:
DAT session creates per 10 min, end-to-create gaps, creates inside the HFP window, display
starts without `.started`, DWA fault to recovery, stop kinds by app state and voice/call
upstream timing.

It also reads the lens-experience script (LENS_EXPERIENCE.md section 13; the app's
Probe/HardwareProbe.swift): hardware tests H0-H15 (MEASURED / INCOMPLETE / NOT RUN,
plus the device facts each one proves or refutes) and release gates G1-G10
(PASS / FAIL / INCONCLUSIVE / NOT RUN). Run-wide metrics: card_only_response rate,
card arrival vs first audio, earcon-triggered self-interruptions, side-talk lens
changes (G10) and lens self-test "sent" vs "confirmed" (G5). A gate that has not
collected its trials yet is INCONCLUSIVE, never FAIL.

Statuses use three-plus states, never two:
    PASS          every required check had data and held
    FAIL          at least one required check had data and did not hold
    INCONCLUSIVE  the item ran but some required evidence is missing
    NOT RUN       no records were logged for the item

IMPORTANT: software timings are not end-to-end. `speech_stopped` arrives
roughly `silence_duration_ms` after the speaker actually stopped, the first
output-audio event is not the moment sound leaves the glasses, and Bluetooth
adds output latency. Only the acoustic ground truth (an external recording,
labelled and passed with --acoustic) measures end-of-speech to audible reply.
A PASS here means the phone software logged the expected events and the
operator marked the expected verdicts; it is not proof by itself.

Attribution rules (log contract with the Swift app):
    - `turn_timing` records are attributed to `data.probe_item` / `data.probe_step`
      (the step current when the turn BEGAN) when present, not to the stamp of
      the moment they were written.
    - `verdict` records with `data.target_step` are attributed to that step.
    - Item 7: records stamped 7w0 / 7c0 after the lock event
      (`app_lifecycle` protected_data_unavailable) are re-bucketed to the nearest
      time mark (0/1/5/10 min) by CLOCK_MONOTONIC_RAW minutes since the lock.
    - App policy (idle auto-pause, idle close, session limit) is reported as
      `app_policy:*`, apart from lock / transport failures.

Acoustic label CSV (header row required): kind,t_s[,label]
    kind = chirp | eos | reply ; t_s = seconds into the recording.
Each `eos` (true end of the user's utterance) is paired with the next `reply`
(first audible reply sound). `chirp` rows are optional marker onsets.

Standard library only (Python 3.9+).
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import os
import sys
from collections import defaultdict
from dataclasses import dataclass, field
from typing import Any, Dict, Iterable, List, Optional, Tuple

NS_PER_MS = 1_000_000

# AVAudioSession.Port raw values.
PORT_HFP = "BluetoothHFP"
PORT_A2DP = "BluetoothA2DPOutput"
PORT_BLE = "BluetoothLEOutput"
PORT_BUILTIN_MIC = "MicrophoneBuiltIn"
PORT_SPEAKER = "Speaker"
PORT_RECEIVER = "Receiver"

GLASSES_NAME_HINTS = ("ray-ban", "rayban", "meta", "oakley", "glasses")

# Realtime server event types (OpenAI Realtime, GA names).
RT_SPEECH_STARTED = "input_audio_buffer.speech_started"
RT_SPEECH_STOPPED = "input_audio_buffer.speech_stopped"
RT_TRANSCRIPT_DONE = "conversation.item.input_audio_transcription.completed"
RT_RESPONSE_CREATED = "response.created"
RT_RESPONSE_DONE = "response.done"
RT_OUT_STARTED = "output_audio_buffer.started"
RT_OUT_STOPPED = "output_audio_buffer.stopped"
RT_OUT_CLEARED = "output_audio_buffer.cleared"

ITEM_TITLES = {
    1: "Glasses mic in",
    2: "Spoken reply out",
    3: "Lens card",
    4: "Follow-up (same session)",
    5: "Interruption and pause",
    6: "Voice + display together",
    7: "Locked phone",
    8: "End-of-speech to first response",
}

END_TO_END_NOTE = (
    "Software latencies are NOT end-to-end: speech_stopped arrives about "
    "silence_duration_ms after real silence, and Bluetooth output latency is "
    "not included. Only the acoustic ground truth (--acoustic) is end-to-end."
)


# ---------------------------------------------------------------------------
# Loading


@dataclass
class Record:
    seq: int
    run: str
    cfg: str
    item: Optional[int]
    step: Optional[str]
    ev: str
    mono_ns: int
    mono_raw_ns: int
    wall: str
    data: Dict[str, Any]

    @property
    def rt_type(self) -> Optional[str]:
        return self.data.get("type") if self.ev == "rt_server" else None

    @property
    def t(self) -> int:
        """Best monotonic time (CLOCK_UPTIME_RAW ns) for the event."""
        if self.ev == "rt_server":
            rx = self.data.get("rx_ns")
            if isinstance(rx, (int, float)) and rx > 0:
                return int(rx)
        return self.mono_ns


@dataclass
class Run:
    run_id: str
    records: List[Record] = field(default_factory=list)
    header: Dict[str, Any] = field(default_factory=dict)
    source: str = ""
    bad_lines: int = 0

    @property
    def is_auto(self) -> bool:
        return bool(self.header.get("auto"))

    @property
    def vad(self) -> str:
        return str(self.header.get("vad") or "?")

    @property
    def model(self) -> str:
        return str(self.header.get("model") or "?")

    def item_records(self, item: int) -> List[Record]:
        return [r for r in self.records if r.item == item]

    def step_records(self, step: str) -> List[Record]:
        return [r for r in self.records if r.step == step]


def item_of_step(step: str) -> Optional[int]:
    """Probe step id -> item number ("5a" -> 5, "7w10" -> 7, "0" -> 0, "H4" -> 104, "G3v" -> 203)."""
    if step[:1] in ("H", "G") and step[1:2].isdigit():
        n = item_of_step(step[1:])
        return None if n is None else (100 if step[0] == "H" else 200) + n
    digits = ""
    for ch in step:
        if not ch.isdigit():
            break
        digits += ch
    return int(digits) if digits else None


def attribute(rec: "Record") -> "Record":
    """Applies the attribution rules in the module docstring to one record."""
    if rec.ev == "turn_timing" and ("probe_item" in rec.data or "probe_step" in rec.data):
        item = rec.data.get("probe_item")
        step = rec.data.get("probe_step")
        rec.item = item if isinstance(item, int) and not isinstance(item, bool) else None
        rec.step = step if isinstance(step, str) else None
    elif rec.ev == "verdict":
        target = rec.data.get("target_step")
        if isinstance(target, str) and target and target != "-":
            rec.step = target
            rec.item = item_of_step(target)
    return rec


def parse_line(line: str) -> Optional[Record]:
    try:
        obj = json.loads(line)
    except json.JSONDecodeError:
        return None
    if not isinstance(obj, dict) or "ev" not in obj:
        return None
    data = obj.get("data") or {}
    if not isinstance(data, dict):
        data = {"value": data}
    try:
        return attribute(Record(
            seq=int(obj.get("seq", 0)),
            run=str(obj.get("run", "none")),
            cfg=str(obj.get("cfg", "-")),
            item=obj.get("item") if isinstance(obj.get("item"), int) else None,
            step=obj.get("step") if isinstance(obj.get("step"), str) else None,
            ev=str(obj["ev"]),
            mono_ns=int(obj.get("mono_ns", 0)),
            mono_raw_ns=int(obj.get("mono_raw_ns", 0)),
            wall=str(obj.get("wall", "")),
            data=data,
        ))
    except (TypeError, ValueError):
        return None


def load_runs(paths: Iterable[str]) -> List[Run]:
    runs: Dict[str, Run] = {}
    order: List[str] = []
    for path in paths:
        with open(path, "r", encoding="utf-8") as handle:
            for raw in handle:
                raw = raw.strip()
                if not raw:
                    continue
                rec = parse_line(raw)
                if rec is None:
                    # Attribute unparseable lines to the most recent run in this file.
                    if order:
                        runs[order[-1]].bad_lines += 1
                    continue
                run = runs.get(rec.run)
                if run is None:
                    run = Run(run_id=rec.run, source=path)
                    runs[rec.run] = run
                    order.append(rec.run)
                run.records.append(rec)
                if rec.ev == "header":
                    header = rec.data.get("header")
                    if isinstance(header, dict):
                        run.header = header
    for run in runs.values():
        run.records.sort(key=lambda r: r.seq)
    return [runs[k] for k in order]


# ---------------------------------------------------------------------------
# Statistics


def percentile(values: List[float], p: float) -> Optional[float]:
    """Linear-interpolated percentile (same as numpy's default)."""
    if not values:
        return None
    xs = sorted(values)
    if len(xs) == 1:
        return xs[0]
    k = (len(xs) - 1) * (p / 100.0)
    lo = math.floor(k)
    hi = math.ceil(k)
    if lo == hi:
        return xs[int(k)]
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def summarize(values: List[float]) -> Dict[str, Any]:
    return {
        "n": len(values),
        "median_ms": percentile(values, 50),
        "p90_ms": percentile(values, 90),
        "min_ms": min(values) if values else None,
        "max_ms": max(values) if values else None,
    }


# ---------------------------------------------------------------------------
# Evidence helpers


def ms(a_ns: int, b_ns: int) -> float:
    return (b_ns - a_ns) / NS_PER_MS


def looks_like_glasses(name: str) -> bool:
    lowered = (name or "").lower()
    return any(h in lowered for h in GLASSES_NAME_HINTS)


def route_of(rec: Record) -> Optional[Dict[str, Any]]:
    for key in ("route", "snapshot"):
        value = rec.data.get(key)
        if isinstance(value, dict) and ("inputs" in value or "outputs" in value):
            return value
    return None


def routes(records: Iterable[Record]) -> List[Tuple[Record, Dict[str, Any]]]:
    out = []
    for rec in records:
        r = route_of(rec)
        if r is not None:
            out.append((rec, r))
    return out


def ports(route: Dict[str, Any], side: str) -> List[Dict[str, Any]]:
    value = route.get(side) or []
    return [p for p in value if isinstance(p, dict)]


def input_matches(route: Dict[str, Any], cfg: str) -> Optional[bool]:
    ins = ports(route, "inputs")
    if not ins:
        return False
    if cfg == "C1":
        return any(p.get("portType") == PORT_HFP and looks_like_glasses(p.get("portName", "")) for p in ins)
    if cfg == "C4":
        return any(p.get("portType") == PORT_BUILTIN_MIC for p in ins)
    if cfg == "C5":
        return any(p.get("portType") == PORT_HFP and not looks_like_glasses(p.get("portName", "")) for p in ins)
    return None  # C2: the mic is DAT Speech, not an AVAudioSession input


def output_matches(route: Dict[str, Any], cfg: str) -> Optional[bool]:
    outs = ports(route, "outputs")
    if not outs:
        return False
    if cfg == "C1":
        return any(p.get("portType") == PORT_HFP and looks_like_glasses(p.get("portName", "")) for p in outs)
    if cfg in ("C2", "C4"):
        return any(p.get("portType") in (PORT_A2DP, PORT_BLE, PORT_HFP) and looks_like_glasses(p.get("portName", ""))
                   for p in outs)
    if cfg == "C5":
        return any(p.get("portType") in (PORT_HFP, PORT_A2DP, PORT_BLE) and not looks_like_glasses(p.get("portName", ""))
                   for p in outs)
    return None


def route_summary(route: Dict[str, Any]) -> str:
    def fmt(side: str) -> str:
        return ",".join(f"{p.get('portType')}:{p.get('portName')}" for p in ports(route, side)) or "-"
    return f"in[{fmt('inputs')}] out[{fmt('outputs')}]"


def last_route_before(run: Run, t_seq: int) -> Optional[Dict[str, Any]]:
    found = None
    for rec, r in routes(run.records):
        if rec.seq <= t_seq:
            found = r
    return found


def rt(records: Iterable[Record], *types: str) -> List[Record]:
    return [r for r in records if r.ev == "rt_server" and r.data.get("type") in types]


def evs(records: Iterable[Record], *names: str) -> List[Record]:
    return [r for r in records if r.ev in names]


def last_verdict(records: Iterable[Record], verdict: str) -> Optional[bool]:
    value = None
    for r in records:
        if r.ev == "verdict" and r.data.get("verdict") == verdict and isinstance(r.data.get("value"), bool):
            value = r.data["value"]
    return value


# The Swift app (RealtimeClient.publish) logs audio_levels as {"in", "out",
# "in_energy", "out_energy", ...}; older fixtures used {"input", "output"}.
LEVEL_KEYS = {
    "input": ("in", "input", "in_rms", "input_rms"),
    "output": ("out", "output", "out_rms", "output_rms"),
}


def level_of(rec: Record, side: str) -> Optional[float]:
    for key in LEVEL_KEYS.get(side, (side, side + "_rms")):
        v = rec.data.get(key)
        if isinstance(v, (int, float)) and not isinstance(v, bool):
            return float(v)
    return None


def run_cfg(run: Run, records: List[Record]) -> str:
    for r in records:
        if r.cfg and r.cfg != "-":
            return r.cfg
    return str(run.header.get("audioConfig") or "?")


# ---------------------------------------------------------------------------
# Checks


@dataclass
class Check:
    name: str
    ok: Optional[bool]  # None = no data
    detail: str = ""
    required: bool = True


@dataclass
class ItemResult:
    item: int
    status: str
    checks: List[Check]
    metrics: Dict[str, Any] = field(default_factory=dict)
    flags: List[str] = field(default_factory=list)

    def to_json(self) -> Dict[str, Any]:
        return {
            "item": self.item,
            "title": ITEM_TITLES.get(self.item, "?"),
            "status": self.status,
            "checks": [{"name": c.name, "ok": c.ok, "required": c.required, "detail": c.detail} for c in self.checks],
            "metrics": self.metrics,
            "flags": self.flags,
        }


def decide(item: int, ran: bool, checks: List[Check], **kw: Any) -> ItemResult:
    if not ran:
        return ItemResult(item, "NOT RUN", checks, **kw)
    req = [c for c in checks if c.required]
    if any(c.ok is False for c in req):
        status = "FAIL"
    elif req and all(c.ok is True for c in req):
        status = "PASS"
    else:
        status = "INCONCLUSIVE"
    return ItemResult(item, status, checks, **kw)


def verdict_check(records: List[Record], verdict: str, expected: bool, required: bool = True) -> Check:
    value = last_verdict(records, verdict)
    if value is None:
        return Check(f"operator {verdict}={'Y' if expected else 'N'}", None, "not recorded", required)
    return Check(f"operator {verdict}={'Y' if expected else 'N'}", value == expected,
                 f"recorded {'Y' if value else 'N'}", required)


def output_active_windows(records: List[Record]) -> List[Tuple[int, int]]:
    """[start, end) windows between output_audio_buffer.started and stopped/cleared."""
    windows = []
    start = None
    for r in records:
        typ = r.rt_type
        if typ == RT_OUT_STARTED and start is None:
            start = r.t
        elif typ in (RT_OUT_STOPPED, RT_OUT_CLEARED) and start is not None:
            windows.append((start, r.t))
            start = None
    if start is not None:
        windows.append((start, 1 << 62))
    return windows


def check_item1(run: Run, opts: argparse.Namespace) -> ItemResult:
    recs = run.item_records(1)
    cfg = run_cfg(run, recs)
    checks: List[Check] = []
    if cfg == "C2":
        finals = evs(recs, "speech_final")
        checks.append(Check("DAT Speech final transcript", bool(finals) if recs else None, f"{len(finals)} speech_final"))
    else:
        first_seq = recs[0].seq if recs else 0
        candidates = [r for rec, r in routes(run.records) if rec.item == 1] or (
            [last_route_before(run, first_seq)] if last_route_before(run, first_seq) else [])
        if candidates:
            matches = [input_matches(r, cfg) for r in candidates]
            ok = any(m is True for m in matches)
            checks.append(Check(f"route input fits {cfg}", ok, route_summary(candidates[-1])))
        else:
            checks.append(Check(f"route input fits {cfg}", None, "no route snapshot"))
        started = rt(recs, RT_SPEECH_STARTED)
        stopped = rt(recs, RT_SPEECH_STOPPED)
        checks.append(Check("speech_started + speech_stopped", bool(started and stopped),
                            f"{len(started)} started, {len(stopped)} stopped"))
        transcripts = rt(recs, RT_TRANSCRIPT_DONE)
        checks.append(Check("input transcription completed", bool(transcripts) if (started or stopped) else None,
                            f"{len(transcripts)} completed", required=False))
        levels = [level_of(r, "input") for r in evs(recs, "audio_levels")]
        levels = [v for v in levels if v is not None]
        if levels:
            checks.append(Check(f"input level rose above {opts.level_threshold}", max(levels) > opts.level_threshold,
                                f"max input {max(levels):.4f}", required=False))
        else:
            checks.append(Check("input level rose", None, "no audio_levels", required=False))
        rec_1b = run.step_records("1b")
        if rec_1b:
            checks.append(verdict_check(rec_1b, "phone_mic_covered", True))
            checks.append(Check("1b: speech detected with phone mic covered",
                                bool(rt(rec_1b, RT_SPEECH_STOPPED)), f"{len(rt(rec_1b, RT_SPEECH_STOPPED))} speech_stopped"))
        else:
            checks.append(Check("1b (phone mic covered) run", None, "step 1b not logged"))
    return decide(1, bool(recs), checks)


def check_item2(run: Run, opts: argparse.Namespace) -> ItemResult:
    recs = run.item_records(2)
    cfg = run_cfg(run, recs)
    checks: List[Check] = []
    out = rt(recs, RT_OUT_STARTED)
    levels = [v for v in (level_of(r, "output") for r in evs(recs, "audio_levels")) if v is not None]
    timings = evs(recs, "turn_timing")
    first_audio = bool(out) or any(turn_field(t, "firstAudioNs") for t in timings)
    checks.append(Check("first output audio logged", first_audio,
                        f"{len(out)} output_audio_buffer.started, {len(timings)} turn_timing"))
    if levels:
        checks.append(Check(f"output level above {opts.level_threshold}", max(levels) > opts.level_threshold,
                            f"max output {max(levels):.4f}", required=False))
    first_seq = recs[-1].seq if recs else 0
    candidates = [r for rec, r in routes(run.records) if rec.item == 2] or (
        [last_route_before(run, first_seq)] if last_route_before(run, first_seq) else [])
    if candidates:
        checks.append(Check(f"route output fits {cfg}", output_matches(candidates[-1], cfg), route_summary(candidates[-1])))
    else:
        checks.append(Check(f"route output fits {cfg}", None, "no route snapshot"))
    if cfg != "C5":
        checks.append(verdict_check(recs, "heard_in_glasses", True))
    checks.append(verdict_check(recs, "heard_from_phone_speaker", False))
    return decide(2, bool(recs), checks)


def is_model_card_click(r: Record) -> bool:
    """A frame click on a model card (frame ids `c_…`). Model cards carry no `I see it`
    button; any pinch that lands on one of their buttons is still a click on that send."""
    fid = r.data.get("frame_id")
    return r.ev == "lens_click" and isinstance(fid, str) and fid.startswith("c_")


def card_seen_pairs(run: Run, records: List[Record], window_s: float,
                    card_clicks: bool = False) -> Tuple[Dict[str, Record], Dict[str, Record], List[float]]:
    """Returns (sent_ok_by_nonce, seen_by_nonce, send->seen ms within window).
    With `card_clicks`, a `lens_click` on a model card (e.g. Done) also counts as seen."""
    sent: Dict[str, Record] = {}
    sent_ok: Dict[str, Record] = {}
    for r in evs(records, "card_sent"):
        n = r.data.get("nonce")
        if isinstance(n, str):
            sent[n] = r
    for r in evs(records, "card_send_ok"):
        n = r.data.get("nonce")
        if isinstance(n, str):
            sent_ok[n] = r
    for r in evs(records, "probe_card_result"):
        n = r.data.get("nonce")
        if isinstance(n, str) and r.data.get("ok") is True and n not in sent_ok:
            sent_ok[n] = r
    seen: Dict[str, Record] = {}
    deltas: List[float] = []
    # Seen clicks may land after the step changed; search the whole run.
    clicks = evs(run.records, "card_seen_click")
    if card_clicks:
        clicks = sorted(clicks + [r for r in evs(run.records, "lens_click") if is_model_card_click(r)],
                        key=lambda r: r.seq)
    for r in clicks:
        n = r.data.get("nonce")
        if not isinstance(n, str) or n not in sent_ok or n in seen:
            continue
        since = r.data.get("since_send_ms")
        if isinstance(since, (int, float)):
            delta = float(since)
        else:
            base = sent.get(n) or sent_ok[n]
            delta = ms(base.mono_ns, r.mono_ns)
        if delta <= window_s * 1000:
            seen[n] = r
            deltas.append(delta)
    return sent_ok, seen, deltas


def check_item3(run: Run, opts: argparse.Namespace) -> ItemResult:
    recs = run.item_records(3)
    checks: List[Check] = []
    calls = [r for r in evs(recs, "tool_call") if r.data.get("name") == "show_card"]
    checks.append(Check("show_card tool call", bool(calls), f"{len(calls)} show_card calls"))
    sent_ok, seen, deltas = card_seen_pairs(run, recs, opts.seen_window_s, card_clicks=True)
    checks.append(Check("card_send_ok", bool(sent_ok), f"{len(sent_ok)} ok sends"))
    checks.append(Check(f"card click within {opts.seen_window_s:g} s", bool(seen) if sent_ok else None,
                        f"{len(seen)}/{len(sent_ok)} seen"))
    checks.append(verdict_check(recs, "card_visible", True))
    metrics = {"send_to_seen_ms": summarize(deltas)}
    return decide(3, bool(recs), checks, metrics=metrics)


def call_ids(records: Iterable[Record]) -> List[str]:
    ids = []
    for r in evs(records, "rt_answer", "rt_connected", "voice_call"):
        cid = r.data.get("call_id") or r.data.get("callId")
        if isinstance(cid, str) and cid:
            ids.append(cid)
    return ids


def check_item4(run: Run, opts: argparse.Namespace) -> ItemResult:
    recs = run.item_records(4)
    checks: List[Check] = []
    stopped = rt(recs, RT_SPEECH_STOPPED) + evs(recs, "speech_final")
    replies = rt(recs, RT_OUT_STARTED, RT_RESPONSE_DONE)
    checks.append(Check("follow-up turn heard and answered", bool(stopped and replies),
                        f"{len(stopped)} end-of-speech, {len(replies)} reply events"))
    # Same session: no reconnect between the start of item 3 (or 4) and the end of item 4.
    scope_start = (run.item_records(3) or recs or [None])[0]
    if recs and scope_start is not None:
        scope = [r for r in run.records if scope_start.seq <= r.seq <= recs[-1].seq]
        reconnects = evs(scope, "rt_connect_begin")
        ids = set(call_ids(scope))
        checks.append(Check("same session (no reconnect since item 3)", not reconnects and len(ids) <= 1,
                            f"{len(reconnects)} rt_connect_begin, call ids {sorted(ids) or '-'}"))
    else:
        checks.append(Check("same session", None, "no records"))
    metrics: Dict[str, Any] = {}
    if recs:
        before = [r for r in rt(run.records, RT_RESPONSE_DONE, RT_OUT_STOPPED) if r.seq < recs[0].seq]
        first_start = (rt(recs, RT_SPEECH_STARTED) or evs(recs, "speech_partial", "speech_final") or [None])[0]
        if before and first_start is not None:
            metrics["inter_turn_gap_ms"] = round(ms(before[-1].t, first_start.t), 1)
    checks.append(Check("answer used context from item 3", None,
                        "judged by the operator (see notes); transcripts are not logged", required=False))
    return decide(4, bool(recs), checks, metrics=metrics)


def bargein_deltas(records: List[Record]) -> Tuple[List[float], int]:
    """speech_started while output active -> cleared/stopped (or cancelled response.done)."""
    windows = output_active_windows(records)
    deltas = []
    events = 0
    ends = [r for r in records if r.rt_type in (RT_OUT_CLEARED, RT_OUT_STOPPED)
            or (r.rt_type == RT_RESPONSE_DONE and r.data.get("status") == "cancelled")]
    for s in rt(records, RT_SPEECH_STARTED):
        if any(a <= s.t < b for a, b in windows):
            events += 1
            after = [e for e in ends if e.t >= s.t]
            if after:
                deltas.append(ms(s.t, after[0].t))
    return deltas, events


def stop_click_deltas(records: List[Record], level_threshold: float, horizon_s: float = 5.0) -> Dict[str, List[float]]:
    out: Dict[str, List[float]] = {"click_to_cancel_sent_ms": [], "click_to_output_cleared_ms": [],
                                   "click_to_output_level_silent_ms": []}
    # Legacy LensCard clicks carry "button"; frame-model clicks carry "action".
    clicks = [r for r in evs(records, "lens_click") if (r.data.get("button") or r.data.get("action")) == "stop"]
    for c in clicks:
        horizon = c.mono_ns + int(horizon_s * 1000 * NS_PER_MS)
        sends = [r for r in evs(records, "rt_send") if r.data.get("type") in ("response.cancel", "output_audio_buffer.clear")
                 and c.mono_ns <= r.mono_ns <= horizon]
        if sends:
            out["click_to_cancel_sent_ms"].append(ms(c.mono_ns, sends[0].mono_ns))
        cleared = [r for r in rt(records, RT_OUT_CLEARED, RT_OUT_STOPPED) if c.mono_ns <= r.t <= horizon]
        if cleared:
            out["click_to_output_cleared_ms"].append(ms(c.mono_ns, cleared[0].t))
        quiet = [r for r in evs(records, "audio_levels")
                 if c.mono_ns <= r.mono_ns <= horizon and (level_of(r, "output") or 0.0) < level_threshold
                 and level_of(r, "output") is not None]
        if quiet:
            out["click_to_output_level_silent_ms"].append(ms(c.mono_ns, quiet[0].mono_ns))
    return out


def paused_windows(records: List[Record]) -> List[Tuple[int, int]]:
    windows = []
    start = None
    for r in evs(records, "rt_paused"):
        if r.data.get("paused") is True and start is None:
            start = r.mono_ns
        elif r.data.get("paused") is False and start is not None:
            windows.append((start, r.mono_ns))
            start = None
    if start is not None:
        windows.append((start, 1 << 62))
    return windows


def check_item5(run: Run, opts: argparse.Namespace) -> ItemResult:
    recs = run.item_records(5)
    checks: List[Check] = []
    metrics: Dict[str, Any] = {}
    # 5a voice barge-in
    a = run.step_records("5a")
    if a:
        deltas, events = bargein_deltas(a)
        if not rt(a, RT_OUT_STARTED, RT_OUT_STOPPED, RT_OUT_CLEARED):
            # Output windows come only from output_audio_buffer.* (unverified on this
            # transport): missing evidence, not a failed barge-in.
            checks.append(Check("5a: speech_started during reply", None,
                                "no output_audio_buffer events logged: output windows unknown"))
            checks.append(Check("5a: reply cleared/stopped after barge-in", None, "output windows unknown"))
        else:
            checks.append(Check("5a: speech_started during reply", events > 0, f"{events} barge-in starts"))
            checks.append(Check("5a: reply cleared/stopped after barge-in", bool(deltas) if events else None,
                                f"{len(deltas)} of {events} followed by cleared/stopped"))
        checks.append(verdict_check(a, "reply_stopped", True))
        metrics["5a_bargein_to_output_end_ms"] = summarize(deltas)
    else:
        checks.append(Check("5a run", None, "step 5a not logged"))
    # 5b lens Stop
    b = run.step_records("5b")
    if b:
        d = stop_click_deltas(b, opts.level_threshold)
        clicks = [r for r in evs(b, "lens_click") if (r.data.get("button") or r.data.get("action")) == "stop"]
        checks.append(Check("5b: Stop click received", bool(clicks), f"{len(clicks)} stop clicks"))
        checks.append(Check("5b: response.cancel/output_audio_buffer.clear sent", bool(d["click_to_cancel_sent_ms"]) if clicks else None,
                            f"{len(d['click_to_cancel_sent_ms'])} sends"))
        silent = bool(d["click_to_output_cleared_ms"] or d["click_to_output_level_silent_ms"])
        checks.append(Check("5b: output went silent", silent if clicks else None,
                            f"{len(d['click_to_output_cleared_ms'])} cleared events, "
                            f"{len(d['click_to_output_level_silent_ms'])} level drops"))
        checks.append(verdict_check(b, "reply_stopped", True))
        for key, values in d.items():
            metrics["5b_" + key] = summarize(values)
    else:
        checks.append(Check("5b run", None, "step 5b not logged"))
    # 5c pause / resume
    c = run.step_records("5c")
    if c:
        windows = paused_windows(c)
        checks.append(Check("5c: paused then resumed", bool(windows) and windows[-1][1] < (1 << 62),
                            f"{len(windows)} pause windows"))
        leaked = [r for r in rt(c, RT_RESPONSE_CREATED) if any(a0 <= r.t < b0 for a0, b0 in windows)]
        checks.append(Check("5c: no response.created while paused", not leaked if windows else None,
                            f"{len(leaked)} responses while paused"))
        checks.append(verdict_check(c, "replied_while_paused", False))
    else:
        checks.append(Check("5c run", None, "step 5c not logged"))
    return decide(5, bool(recs), checks, metrics=metrics)


def check_item6(run: Run, opts: argparse.Namespace) -> ItemResult:
    recs = run.item_records(6)
    cfg = run_cfg(run, recs)
    checks: List[Check] = []
    flags: List[str] = []
    burst = evs(recs, "probe_card_result")
    checks.append(Check("card burst ran", bool(burst), f"{len(burst)} probe cards"))
    sent_ok, seen, deltas = card_seen_pairs(run, recs, opts.seen_window_s)
    probe_nonces = {r.data.get("nonce") for r in burst if r.data.get("ok") is True}
    # A burst card replaced by an APP card (not the next burst card) within the
    # Seen window could not be seen: exclude it instead of counting it as unseen.
    replaced_by_app = set()
    for r in evs(run.records, "card_replaced"):
        old, by = r.data.get("nonce"), r.data.get("by")
        if old in probe_nonces and by not in probe_nonces and old not in seen:
            on_screen = r.data.get("on_screen_ms")
            if not isinstance(on_screen, (int, float)) or on_screen <= opts.seen_window_s * 1000:
                replaced_by_app.add(old)
    considered = probe_nonces - replaced_by_app
    probe_seen = [n for n in considered if n in seen]
    checks.append(Check("every ok card got card_seen_click", (len(probe_seen) == len(considered)) if considered else None,
                        f"{len(probe_seen)}/{len(considered)} seen"
                        + (f" ({len(replaced_by_app)} replaced by app cards, excluded)" if replaced_by_app else "")))
    if replaced_by_app:
        flags.append("burst_cards_replaced_by_app")
    mic_open = bool(rt(recs, RT_SPEECH_STARTED, RT_OUT_STARTED)) or bool(evs(recs, "speech_final", "speech_partial"))
    checks.append(Check("voice activity during the burst", mic_open,
                        "speech/output events seen" if mic_open else "no speech or output events", required=False))
    call_screen = last_verdict(recs, "call_screen_visible")
    checks.append(verdict_check(recs, "call_screen_visible", False))
    route = None
    for rec, r in routes(run.records):
        if rec.seq <= (recs[-1].seq if recs else 0):
            route = r
    hfp_in = bool(route) and any(p.get("portType") == PORT_HFP for p in ports(route, "inputs"))
    if considered and len(probe_seen) < len(considered) and call_screen is True and hfp_in:
        flags.append("hud_blanked_by_hfp")
    metrics = {"send_to_seen_ms": summarize(deltas), "cfg": cfg,
               "route": route_summary(route) if route else None}
    return decide(6, bool(recs), checks, metrics=metrics, flags=flags)


# Session ends caused by the app's own limits, not by the lock or the transport.
APP_POLICY_END_REASONS = ("session_limit", "idle_close")


def is_app_policy(failure: Optional[str]) -> bool:
    return bool(failure) and failure.startswith("app_policy:")


FAILURE_EVENTS = {
    "rt_pc_state": ("failed", "disconnected", "closed"),
    "rt_ice": ("failed", "disconnected", "closed"),
}


def first_failure(records: List[Record], heartbeat_gap_factor: float = 3.0) -> Optional[str]:
    hb = evs(records, "probe_heartbeat")
    gap_at = None
    for prev, cur in zip(hb, hb[1:]):
        interval = float(prev.data.get("interval_s") or 5.0)
        if ms(prev.mono_raw_ns, cur.mono_raw_ns) > interval * 1000 * heartbeat_gap_factor:
            gap_at = (cur.seq, f"heartbeat gap {ms(prev.mono_raw_ns, cur.mono_raw_ns) / 1000:.1f} s "
                               f"(uptime advanced {ms(prev.mono_ns, cur.mono_ns) / 1000:.1f} s): app suspended or asleep")
            break
    candidates = []
    if gap_at:
        candidates.append(gap_at)
    for r in records:
        state = str(r.data.get("state") or "").lower()
        if r.ev in FAILURE_EVENTS and state in FAILURE_EVENTS[r.ev]:
            candidates.append((r.seq, f"{r.ev}={state}"))
        elif r.ev in ("rt_dc_closed", "rt_closed", "audio_interruption", "audio_media_reset", "dat_error",
                      "card_send_err", "speech_error"):
            candidates.append((r.seq, r.ev))
        elif r.ev == "dat_state" and state in ("stopped", "paused"):
            candidates.append((r.seq, f"dat_state={state}"))
        elif r.ev == "audio_route_change":
            reason = str(r.data.get("reason") or "")
            # Only route changes that lose or replace the device count as failures;
            # category/config changes are logged but benign.
            if any(k in reason.lower() for k in ("olddevice", "nosuitable", "override")):
                candidates.append((r.seq, f"audio_route_change({reason})"))
        elif r.ev == "rt_server" and r.data.get("type") == "error":
            candidates.append((r.seq, "realtime error"))
        elif r.ev == "conv_pause" and r.data.get("paused") is True:
            reason = str(r.data.get("reason") or "")
            if reason == "idle":
                candidates.append((r.seq, "app_policy:idle_pause"))
            elif reason == "route_lost":
                candidates.append((r.seq, "conv_pause(route_lost)"))
        elif r.ev == "conv_session_end" and r.data.get("reason") in APP_POLICY_END_REASONS:
            candidates.append((r.seq, f"app_policy:{r.data.get('reason')}"))
    if not candidates:
        return None
    return min(candidates)[1]


ITEM7_STEPS = ("7w0", "7w1", "7w5", "7w10", "7c0", "7c1", "7c5", "7c10")
ITEM7_MARKS = (0, 1, 5, 10)


def item7_step_records(run: Run) -> Dict[str, List[Record]]:
    """Item-7 records grouped by effective step (see attribution rules)."""
    recs = run.item_records(7)
    effective: Dict[int, str] = {}
    for series in ("7w", "7c"):
        base = [r for r in recs if r.step == series + "0"]
        lock = next((r for r in base if r.ev == "app_lifecycle"
                     and r.data.get("event") == "protected_data_unavailable"), None)
        if lock is None:
            continue
        for r in base:
            if r.seq <= lock.seq or r.ev in ("verdict", "probe_step"):
                continue
            minutes = (r.mono_raw_ns - lock.mono_raw_ns) / (60 * 1000 * NS_PER_MS)
            mark = min(ITEM7_MARKS, key=lambda m: abs(m - minutes))
            if mark:
                effective[r.seq] = f"{series}{mark}"
    grouped: Dict[str, List[Record]] = {}
    for r in recs:
        step = effective.get(r.seq, r.step)
        if step:
            grouped.setdefault(step, []).append(r)
    return grouped


def check_item7(run: Run, opts: argparse.Namespace) -> ItemResult:
    recs = run.item_records(7)
    checks: List[Check] = []
    metrics: Dict[str, Any] = {}
    by_step = item7_step_records(run)
    steps = list(by_step)  # first-appearance order
    locked_seen = any(r.ev == "app_lifecycle" and r.data.get("event") == "protected_data_unavailable" for r in recs) or \
        any(r.data.get("protected_data") is False for r in evs(recs, "probe_heartbeat", "app_lifecycle"))
    bg_seen = any(r.data.get("app_state") == "background" for r in evs(recs, "probe_heartbeat", "app_lifecycle"))
    checks.append(Check("phone was locked (protected data unavailable)", locked_seen if recs else None,
                        "lock observed" if locked_seen else "no lock event (no passcode, or not locked)", required=False))
    checks.append(Check("app was in background", bg_seen if recs else None, "", required=False))
    per_step = {}
    for step in steps:
        s = by_step[step]
        replies = rt(s, RT_OUT_STARTED, RT_RESPONSE_DONE)
        heard = rt(s, RT_SPEECH_STOPPED) + evs(s, "speech_final")
        _, seen, _ = card_seen_pairs(run, s, opts.seen_window_s)
        fail = first_failure(s)
        app_caused = is_app_policy(fail)
        ok: Optional[bool] = bool(replies and heard and seen) and fail is None
        if app_caused:
            # The app's own policy (idle pause / limit) stopped the turn: this is
            # not evidence about the lock or the transport either way.
            ok = None
        per_step[step] = {"turns": len(heard), "replies": len(replies), "cards_seen": len(seen),
                          "first_failure": fail, "app_caused": app_caused}
        detail = f"{len(heard)} turns, {len(replies)} reply events, {len(seen)} seen"
        if app_caused:
            detail += f"; app policy, NOT a lock/transport failure: {fail}"
        elif fail:
            detail += f"; first failure: {fail}"
        checks.append(Check(f"{step}: turn answered + card seen, no failure", ok, detail))
    if recs:
        missing = [s for s in ITEM7_STEPS if s not in steps]
        checks.append(Check("all timed steps run (Wi-Fi + cellular at 0/1/5/10 min)", True if not missing else None,
                            "all run" if not missing else f"missing {', '.join(missing)}"))
    metrics["steps"] = per_step
    first = first_failure(recs)
    if first:
        metrics["first_failure"] = first
        metrics["first_failure_is_app_policy"] = is_app_policy(first)
    return decide(7, bool(recs), checks, metrics=metrics)


# ---------------------------------------------------------------------------
# Turn latency


def turn_payload(rec: Record) -> Dict[str, Any]:
    for key in ("timing", "turn"):
        v = rec.data.get(key)
        if isinstance(v, dict):
            return v
    return rec.data


def turn_field(rec: Record, name: str) -> Optional[int]:
    payload = turn_payload(rec)
    snake = "".join("_" + c.lower() if c.isupper() else c for c in name)
    for key in (name, snake):
        v = payload.get(key)
        if isinstance(v, (int, float)) and v > 0:
            return int(v)
    return None


def eos_to_audio_from_turns(records: List[Record]) -> List[float]:
    out = []
    for r in evs(records, "turn_timing"):
        payload = turn_payload(r)
        explicit = None
        for key in ("eos_to_first_audio_ms", "endOfSpeechToFirstAudioMs", "end_of_speech_to_first_audio_ms"):
            if isinstance(payload.get(key), (int, float)) and not isinstance(payload.get(key), bool):
                explicit = payload[key]
                break
        if isinstance(explicit, (int, float)):
            out.append(float(explicit))
            continue
        end = turn_field(r, "speechStoppedNs") or turn_field(r, "finalTranscriptNs")
        first = turn_field(r, "firstAudioNs")
        if end and first and first >= end:
            out.append(ms(end, first))
    return out


def eos_to_audio_from_events(records: List[Record]) -> List[float]:
    """Pairs each speech_stopped (or C2 speech_final) with the next output start,
    if no new speech_started intervenes."""
    out = []
    pending: Optional[int] = None
    for r in records:
        typ = r.rt_type
        if typ == RT_SPEECH_STOPPED or r.ev == "speech_final":
            pending = r.t
        elif typ == RT_SPEECH_STARTED:
            pending = None
        elif typ == RT_OUT_STARTED and pending is not None:
            out.append(ms(pending, r.t))
            pending = None
    return out


def eos_to_response_created(records: List[Record]) -> List[float]:
    out = []
    pending: Optional[int] = None
    for r in records:
        typ = r.rt_type
        if typ == RT_SPEECH_STOPPED:
            pending = r.t
        elif typ == RT_SPEECH_STARTED:
            pending = None
        elif typ == RT_RESPONSE_CREATED and pending is not None:
            out.append(ms(pending, r.t))
            pending = None
    return out


def latency_metrics(run: Run, records: List[Record], opts: argparse.Namespace) -> Dict[str, List[float]]:
    turns = eos_to_audio_from_turns(records)
    source = "turn_timing" if turns else "events"
    eos = turns if turns else eos_to_audio_from_events(records)
    stop = stop_click_deltas(records, opts.level_threshold)
    _, _, seen = card_seen_pairs(run, records, opts.seen_window_s)
    barge, _ = bargein_deltas(records)
    return {
        f"eos_to_first_output_audio_ms[{source}]": eos,
        "eos_to_response_created_ms": eos_to_response_created(records),
        "stop_click_to_output_cleared_ms": stop["click_to_output_cleared_ms"],
        "stop_click_to_output_level_silent_ms": stop["click_to_output_level_silent_ms"],
        "bargein_to_output_end_ms": barge,
        "card_send_to_seen_ms": seen,
    }


def check_item8(run: Run, opts: argparse.Namespace) -> ItemResult:
    recs = run.item_records(8)
    m = latency_metrics(run, recs, opts)
    key = next(k for k in m if k.startswith("eos_to_first_output_audio_ms"))
    n = len(m[key])
    checks = [
        Check("turns with software latency", n > 0 if recs else None, f"{n} turns (target 20)"),
        Check("20 turns for this VAD setting", n >= 20 if recs else None, f"{n}/20", required=False),
        Check("acoustic ground truth", None, "pass --acoustic labels.csv (only end-to-end measure)", required=False),
    ]
    markers = evs(run.records, "marker_chirp")
    checks.append(Check("marker chirp played", any(r.data.get("play_ok") is True for r in markers) if recs else None,
                        f"{len(markers)} marker_chirp", required=False))
    return decide(8, bool(recs), checks, metrics={k: summarize(v) for k, v in m.items()})


CHECKERS = [check_item1, check_item2, check_item3, check_item4, check_item5, check_item6, check_item7, check_item8]


# ---------------------------------------------------------------------------
# Lens experience: hardware tests H0-H15 and release gates G1-G10
# (LENS_EXPERIENCE.md section 13; the app's Probe/HardwareProbe.swift script).
#
# Step ids are "H<n>[suffix]" (ProbeLog item 100 + n) and "G<n>[suffix]" (item 200 + n).
# A test (H) is MEASURED when its evidence is complete, INCOMPLETE when it ran without
# all of it, NOT RUN otherwise; its `facts` are what the run says about the device and
# feed the device-facts ledger (True = proven, False = refuted, None = not shown).
# A gate (G) is PASS / FAIL / INCONCLUSIVE / NOT RUN, like the PLAN items.
# None of this is proof by itself: it combines operator verdicts with software events.

HW_TITLES = {
    "H0": "Glasses mic + lens coexist (10 min x 3)", "H1": "Type, anchoring, rail width",
    "H2": "Tallest cards", "H3": "Focus and swipe", "H4": "Dim, sleep and wake",
    "H5": "Send-to-visible and card vs first audio", "H6": "Echo on each route",
    "H7": "Earcon audibility and onsets", "H8": "Temple tap and system pauses", "H9": "Bitmap colour",
    "H10": "Locked walk and cold start", "H11": "Back gesture", "H12": "Idle started display",
    "H13": "Glasses battery", "H14": "Mic light", "H15": "Hey Meta, start Aster",
    "G1": "H0 coexistence or automatic fallback", "G2": "Pause honesty", "G3": "Stop",
    "G4": "30-min locked walk", "G5": "Lens self-test 8/8", "G6": "Echo", "G7": "Memory consent",
    "G8": "1-second glance", "G9": "Don and brief doff", "G10": "Side talk and daily use",
}
HW_TESTS = [f"H{n}" for n in range(16)]
HW_GATES = [f"G{n}" for n in range(1, 11)]

# G3 targets (section 9.4 / 13.2), on software clocks: the acoustic recording is the
# end-to-end measure.
STOP_PINCH_TARGET_MS = 150.0
STOP_VOICE_TARGET_MS = 200.0
G3_TRIALS = 20
G8_PER_KIND = 10
G8_KIND_PASS = 8
G8_RAIL_PASS = 9
CARD_ONLY_TARGET = 0.05          # section 8.4: < 5 % of carded turns
CARD_AFTER_AUDIO_LIMIT_MS = 1500.0  # section 8.4 item 5 contingency [HW H5]
EARCON_TRIGGER_WINDOW_MS = 1500.0
G8_RAIL_KINDS = ("g8_rail_listening", "g8_rail_mic_off")


def hw_item(test_id: str) -> int:
    n = int(test_id[1:])
    return (200 if test_id.startswith("G") else 100) + n


@dataclass
class HwResult:
    test: str
    status: str
    checks: List[Check]
    facts: Dict[str, Optional[bool]] = field(default_factory=dict)
    metrics: Dict[str, Any] = field(default_factory=dict)

    def to_json(self) -> Dict[str, Any]:
        return {"test": self.test, "title": HW_TITLES.get(self.test, "?"), "status": self.status,
                "checks": [{"name": c.name, "ok": c.ok, "required": c.required, "detail": c.detail} for c in self.checks],
                "facts": self.facts, "metrics": self.metrics}


def measured(test: str, ran: bool, checks: List[Check], **kw: Any) -> HwResult:
    """H tests: every required piece of evidence present (MEASURED) or not (INCOMPLETE).
    The checks here are about evidence, not outcome: a refuted fact is still MEASURED."""
    if not ran:
        return HwResult(test, "NOT RUN", checks, **kw)
    req = [c for c in checks if c.required]
    return HwResult(test, "MEASURED" if req and all(c.ok is True for c in req) else "INCOMPLETE", checks, **kw)


def enough(count: float, need: float, ran: bool = True) -> Optional[bool]:
    """A gate that has not collected its trials yet is INCONCLUSIVE, not FAIL."""
    if not ran:
        return None
    return True if count >= need else None


def gate(test: str, ran: bool, checks: List[Check], **kw: Any) -> HwResult:
    result = decide(0, ran, checks)
    return HwResult(test, result.status, checks, **kw)


def hw_records(run: Run, test: str) -> List[Record]:
    return run.item_records(hw_item(test))


def verdict_fact(records: List[Record], verdict: str) -> Optional[bool]:
    return last_verdict(records, verdict)


def evidence(name: str, value: Optional[bool], detail: str = "", required: bool = True) -> Check:
    return Check(name, value, detail, required)


def verdict_recorded(records: List[Record], verdict: str, required: bool = True) -> Check:
    value = last_verdict(records, verdict)
    return Check(f"operator {verdict}", None if value is None else True,
                 "not recorded" if value is None else f"recorded {'Y' if value else 'N'}", required)


def frames_sent(records: List[Record], set_name: str) -> Tuple[set, int]:
    ok = {r.data.get("name") for r in evs(records, "probe_frame") if r.data.get("set") == set_name and r.data.get("ok") is True}
    unsupported = sum(1 for r in evs(records, "probe_frame") if r.data.get("unsupported") is True)
    return ok, unsupported


def frame_check(records: List[Record], set_name: str, expected: int) -> Check:
    ok, unsupported = frames_sent(records, set_name)
    if unsupported and not ok:
        return Check(f"{set_name} frames sent", None, "this build could not send frames from the probe")
    return Check(f"{set_name} frames sent (sent is not seen)", len(ok) >= expected if records else None,
                 f"{len(ok)}/{expected} distinct frames sent ok")


def marks(records: List[Record], label: Optional[str] = None) -> List[Record]:
    return [r for r in evs(records, "probe_mark") if label is None or r.data.get("label") == label]


def action_of(rec: Record) -> Optional[str]:
    value = rec.data.get("action") or rec.data.get("button")
    return value if isinstance(value, str) else None


def response_windows(records: List[Record]) -> List[Tuple[int, int]]:
    """[response.created, response.done) windows."""
    out = []
    start = None
    for r in records:
        if r.rt_type == RT_RESPONSE_CREATED:
            if start is not None:
                out.append((start, r.t))
            start = r.t
        elif r.rt_type == RT_RESPONSE_DONE and start is not None:
            out.append((start, r.t))
            start = None
    if start is not None:
        out.append((start, 1 << 62))
    return out


def first_audio_events(records: List[Record]) -> List[Record]:
    return evs(records, "conv_first_audio") + rt(records, RT_OUT_STARTED)


def is_app_card(rec: Record) -> bool:
    """A model/app card send, not a state frame or a probe frame."""
    if rec.ev != "card_sent":
        return False
    fid = str(rec.data.get("frame_id") or "")
    if fid.startswith(("state:", "probe:", "nonce:")):
        return False
    cls = rec.data.get("cls")
    return cls in (None, "content") and bool(fid)


def card_vs_first_audio(records: List[Record]) -> List[float]:
    """Per response: first app card send minus first audio (ms; > 0 = card after audio)."""
    deltas = []
    audio = sorted(first_audio_events(records), key=lambda r: r.t)
    cards = sorted([r for r in records if is_app_card(r)], key=lambda r: r.mono_ns)
    for a, b in response_windows(records):
        first_audio = next((r for r in audio if a <= r.t < b), None)
        first_card = next((r for r in cards if a <= r.mono_ns < b), None)
        if first_audio is not None and first_card is not None:
            deltas.append(ms(first_audio.t, first_card.mono_ns))
    return deltas


def card_only_rate(records: List[Record]) -> Tuple[Optional[float], int, int]:
    carded = len([r for r in evs(records, "tool_call") if r.data.get("name") == "show_card"])
    only = len(evs(records, "card_only_response"))
    return (only / carded if carded else None), only, carded


def played_earcons(records: List[Record], name: Optional[str] = None) -> List[Record]:
    out = [r for r in evs(records, "earcon") if r.data.get("played") is True]
    out += [r for r in evs(records, "probe_earcon") if r.data.get("ok") is True]
    return [r for r in out if name is None or r.data.get("name") == name]


def earcon_self_interruptions(records: List[Record]) -> int:
    """speech_started within EARCON_TRIGGER_WINDOW_MS after an earcon actually played."""
    plays = [r.mono_ns for r in played_earcons(records)]
    count = 0
    for s in rt(records, RT_SPEECH_STARTED):
        if any(0 <= s.t - p <= EARCON_TRIGGER_WINDOW_MS * NS_PER_MS for p in plays):
            count += 1
    return count


def playout_windows(records: List[Record]) -> List[Tuple[int, int]]:
    """Aster audible: output_audio_buffer windows, else conv_state speaking windows."""
    windows = output_active_windows(records)
    if windows:
        return windows
    out, start = [], None
    for r in evs(records, "conv_state"):
        to = str(r.data.get("to") or "")
        if to.startswith("speaking") and start is None:
            start = r.mono_ns
        elif start is not None and not to.startswith("speaking"):
            out.append((start, r.mono_ns))
            start = None
    if start is not None:
        out.append((start, 1 << 62))
    return out


def self_triggers(records: List[Record]) -> Optional[int]:
    """speech_started while Aster was audible and the wearer says they were silent; None = windows unknown."""
    windows = playout_windows(records)
    barge = evs(records, "conv_barge_in")
    if not windows and not barge:
        return None
    during = [s for s in rt(records, RT_SPEECH_STARTED) if any(a <= s.t < b for a, b in windows)]
    return max(len(during), len(barge))


def mic_closed_windows(records: List[Record]) -> List[Tuple[int, int]]:
    """Windows with the mic gate closed by a pause: rt_paused / conv_pause / mic_gate."""
    out, start = [], None
    for r in records:
        closed = None
        if r.ev in ("rt_paused", "conv_pause") and isinstance(r.data.get("paused"), bool):
            closed = r.data["paused"]
        elif r.ev == "mic_gate" and isinstance(r.data.get("open"), bool):
            closed = not r.data["open"]
        if closed is True and start is None:
            start = r.mono_ns
        elif closed is False and start is not None:
            out.append((start, r.mono_ns))
            start = None
    if start is not None:
        out.append((start, 1 << 62))
    return out


def stop_clicks(records: List[Record]) -> List[Record]:
    return [r for r in evs(records, "lens_click") if action_of(r) == "stop"]


def cards_dropped_after(records: List[Record], clicks: List[Record], horizon_ms: float = 2000.0) -> int:
    """Stop must not clear the card: a state frame sent within `horizon_ms` replaced it."""
    dropped = 0
    for c in clicks:
        nxt = [r for r in evs(records, "card_sent", "display_clear") if c.mono_ns < r.mono_ns <= c.mono_ns + horizon_ms * NS_PER_MS]
        if any(r.ev == "display_clear" or str(r.data.get("frame_id") or "").startswith("state:") for r in nxt):
            dropped += 1
    return dropped


def dat_states_after(records: List[Record], t: int, horizon_ms: float) -> List[str]:
    return [str(r.data.get("state")) for r in evs(records, "dat_state", "display_state")
            if t <= r.mono_ns <= t + horizon_ms * NS_PER_MS]


def pause_duration_after(records: List[Record], mark: Record, horizon_ms: float = 5000.0) -> Optional[float]:
    paused = next((r for r in evs(records, "dat_state") if r.data.get("state") == "paused"
                   and mark.mono_ns <= r.mono_ns <= mark.mono_ns + horizon_ms * NS_PER_MS), None)
    if paused is None:
        return None
    resumed = next((r for r in evs(records, "dat_state") if r.data.get("state") == "started" and r.mono_ns > paused.mono_ns), None)
    return ms(paused.mono_ns, resumed.mono_ns) if resumed else None


# --- H tests --------------------------------------------------------------


def check_h0(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H0")
    steps = sorted({r.step for r in recs if r.step})
    checks: List[Check] = []
    per: Dict[str, Any] = {}
    call_screen_any: Optional[bool] = None
    seen_all = True
    for step in steps:
        s = [r for r in recs if r.step == step]
        ends = evs(s, "probe_card_burst_end")
        begins = evs(s, "probe_card_burst_begin")
        planned = next((int(r.data.get("planned") or 0) for r in begins), 0)
        duration = next((float(r.data.get("duration_s") or 0) for r in begins), 0.0)
        sent = sum(int(r.data.get("ok") or 0) for r in ends)
        sent_ok, seen, _ = card_seen_pairs(run, s, opts.seen_window_s)
        screen = last_verdict(s, "call_screen_visible")
        if screen is True:
            call_screen_any = True
        elif screen is False and call_screen_any is None:
            call_screen_any = False
        if not seen:
            seen_all = False
        per[step] = {"planned": planned, "sent_ok": sent, "seen": len(seen), "call_screen": screen,
                     "burst_s": duration}
        checks.append(Check(f"{step}: 10-min burst ran", (duration >= 600 and planned > 0 and sent >= 0.9 * planned)
                            if begins else None, f"{sent}/{planned} sent ok over {duration:.0f} s"))
        checks.append(Check(f"{step}: cards confirmed by Seen", bool(seen) if sent_ok else None,
                            f"{len(seen)}/{len(sent_ok)} seen"))
        checks.append(verdict_recorded(s, "call_screen_visible"))
    checks.append(Check("3 session restarts", len(steps) >= 3 if recs else None, f"{len(steps)} sessions"))
    hfp = [r for _, r in routes(recs) if input_matches(r, "C1")]
    checks.append(Check("glasses HFP mic was the input", bool(hfp) if routes(recs) else None,
                        f"{len(hfp)} glasses-HFP route snapshots", required=False))
    coexist: Optional[bool] = None
    if call_screen_any is True:
        coexist = False
    elif call_screen_any is False and len(steps) >= 3 and seen_all:
        coexist = True
    return measured("H0", bool(recs), checks, facts={"glasses_mic_and_lens_coexist": coexist},
                    metrics={"sessions": per})


def check_h1(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H1")
    checks = [frame_check(recs, "h1Calibration", 8)]
    names = ("root_bottom_anchored", "ruler_fits_one_line", "plate_visible", "rail_fits_one_row", "nothing_in_upper_zone")
    checks += [verdict_recorded(recs, v) for v in names]
    facts = {"root_bottom_anchors": verdict_fact(recs, "root_bottom_anchored"),
             "v0_chars_per_line_fit": verdict_fact(recs, "ruler_fits_one_line"),
             "card_plate_visible": verdict_fact(recs, "plate_visible"),
             "two_button_rail_fits": verdict_fact(recs, "rail_fits_one_row"),
             "upper_zone_black": verdict_fact(recs, "nothing_in_upper_zone")}
    return measured("H1", bool(recs), checks, facts=facts)


def check_h2(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H2")
    checks = [frame_check(recs, "h2Tall", 5), verdict_recorded(recs, "all_rows_visible"),
              verdict_recorded(recs, "nothing_in_upper_zone")]
    rows, upper = verdict_fact(recs, "all_rows_visible"), verdict_fact(recs, "nothing_in_upper_zone")
    fit = None if rows is None or upper is None else (rows and upper)
    return measured("H2", bool(recs), checks, facts={"tall_cards_fit_estimator": fit})


def check_h3(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H3")
    clicks = [action_of(r) for r in evs(recs, "lens_click") if action_of(r)]
    checks = [frame_check(recs, "h3Focus", 2), verdict_recorded(recs, "focus_on_primary_at_render"),
              verdict_recorded(recs, "swipe_moves_focus"), verdict_recorded(recs, "focus_ring_visible"),
              verdict_recorded(recs, "focus_reset_after_send"),
              verdict_recorded(recs, "double_tap_selects", required=False),
              Check("lens clicks came back", bool(clicks) if recs else None, f"{len(clicks)} clicks", required=False)]
    facts = {"primary_focused_on_render": verdict_fact(recs, "focus_on_primary_at_render"),
             "swipe_moves_focus": verdict_fact(recs, "swipe_moves_focus"),
             "focus_ring_visible_daylight": verdict_fact(recs, "focus_ring_visible"),
             "focus_resets_after_send": verdict_fact(recs, "focus_reset_after_send"),
             "touchpad_double_tap_selects": verdict_fact(recs, "double_tap_selects")}
    counts: Dict[str, int] = defaultdict(int)
    for a in clicks:
        counts[a] += 1
    return measured("H3", bool(recs), checks, facts=facts, metrics={"clicks_by_action": dict(counts)})


def check_h4(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H4")
    dims = evs(recs, "probe_dim")
    once = any(r.data.get("phase") == "end" and r.data.get("keep_alive") is False for r in dims)
    kept = any(r.data.get("phase") == "end" and r.data.get("keep_alive") is True for r in dims)
    resends = len([r for r in dims if r.data.get("phase") == "resend"])
    checks = [Check("send-once timing ran", once if recs else None, ""),
              Check("keep-alive (15 s x 2 min) ran", kept if recs else None, f"{resends} resends"),
              verdict_recorded(recs, "dimmed_by_25s"), verdict_recorded(recs, "resend_kept_lit"),
              verdict_recorded(recs, "pinch_woke_and_hit")]
    facts = {"lens_dims_by_25s": verdict_fact(recs, "dimmed_by_25s"),
             "send_resets_dim_timer": verdict_fact(recs, "resend_kept_lit"),
             "pinch_wakes_and_hits_button": verdict_fact(recs, "pinch_woke_and_hit")}
    return measured("H4", bool(recs), checks, facts=facts)


def check_h5(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H5")
    send_ms = [float(r.data["send_ms"]) for r in evs(recs, "probe_frame")
               if r.data.get("set") == "h5Latency" and isinstance(r.data.get("send_ms"), (int, float))]
    deltas = card_vs_first_audio(run.records)
    rate, only, carded = card_only_rate(run.records)
    p50 = percentile(deltas, 50)
    checks = [Check("latency cards sent", len(send_ms) >= 10 if recs else None, f"{len(send_ms)} send timings"),
              Check("card arrival vs first audio measured", bool(deltas) if recs else None, f"{len(deltas)} carded responses"),
              Check("send-to-visible from the video", None, "frame-count the recording (not in the log)", required=False),
              verdict_recorded(recs, "card_visible", required=False)]
    contingency: Optional[bool] = None
    if p50 is not None or rate is not None:
        contingency = (p50 is not None and p50 > CARD_AFTER_AUDIO_LIMIT_MS) or (rate is not None and rate > CARD_ONLY_TARGET)
    metrics = {"send_ms": summarize(send_ms), "card_after_first_audio_ms": summarize(deltas),
               "card_only_response": {"rate": rate, "count": only, "carded_turns": carded}}
    return measured("H5", bool(recs), checks, facts={"transcript_card_contingency_needed": contingency}, metrics=metrics)


def check_h6(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H6")
    replies = len(first_audio_events(recs))
    triggers = self_triggers(recs)
    silent = last_verdict(recs, "wearer_silent")
    checks = [Check("20 long replies", replies >= 20 if recs else None, f"{replies} replies"),
              Check("Aster's audible windows known", None if triggers is None else True,
                    "no output windows or barge-in events" if triggers is None else f"{triggers} self-triggers"),
              verdict_recorded(recs, "wearer_silent"), verdict_recorded(recs, "aster_self_interrupted"),
              Check("earcons played alongside speech", bool(played_earcons(recs)) if recs else None,
                    f"{len(played_earcons(recs))} played", required=False)]
    full_duplex: Optional[bool] = None
    if silent is True and triggers is not None:
        full_duplex = triggers == 0 and last_verdict(recs, "aster_self_interrupted") is not True
    return measured("H6", bool(recs), checks,
                    facts={f"full_duplex_on_{run_cfg(run, recs)}": full_duplex},
                    metrics={"self_triggers": triggers, "earcon_self_interruptions": earcon_self_interruptions(recs),
                             "replies": replies})


def check_h7(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H7")
    played = played_earcons(recs)
    names = {r.data.get("name") for r in played}
    checks = [Check("all 5 earcons played", len(names) >= 5 if recs else None, f"{sorted(n for n in names if n)}"),
              verdict_recorded(recs, "earcons_audible"), verdict_recorded(recs, "earcon_onset_clipped")]
    cfg = run_cfg(run, recs)
    return measured("H7", bool(recs), checks,
                    facts={f"earcons_audible_on_{cfg}": verdict_fact(recs, "earcons_audible"),
                           f"earcon_onsets_clipped_on_{cfg}": verdict_fact(recs, "earcon_onset_clipped")})


def check_h8(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H8")
    durations: Dict[str, List[Optional[float]]] = defaultdict(list)
    for m in marks(recs):
        durations[str(m.data.get("label"))].append(pause_duration_after(run.records, m))
    checks = [Check(f"marked {label}", bool(marks(recs, label)) if recs else None, f"{len(marks(recs, label))} marks")
              for label in ("temple_tap", "notification", "hey_meta")]
    checks += [verdict_recorded(recs, v) for v in ("tap_paused_session", "notification_paused_session",
                                                   "hey_meta_paused_session")]
    facts = {"temple_tap_pauses_session": verdict_fact(recs, "tap_paused_session"),
             "notification_pauses_session": verdict_fact(recs, "notification_paused_session"),
             "hey_meta_pauses_session": verdict_fact(recs, "hey_meta_paused_session")}
    return measured("H8", bool(recs), checks, facts=facts, metrics={"paused_ms_after_mark": dict(durations)})


def check_h9(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H9")
    checks = [verdict_recorded(recs, "star_colour_visible"),
              Check("bitmap path in this build", None, "flag asterBitmapHero path not built", required=False)]
    return measured("H9", bool(recs), checks, facts={"bitmap_colour_survives": verdict_fact(recs, "star_colour_visible")})


def check_h10(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H10")
    failure = first_failure(recs)
    locked = any(r.ev == "app_lifecycle" and r.data.get("event") == "protected_data_unavailable" for r in recs)
    replies = rt(recs, RT_OUT_STARTED, RT_RESPONSE_DONE) + evs(recs, "conv_first_audio")
    cold = marks(recs, "cold_intent")
    talks = [r for r in evs(recs, "conv_talk") if r.data.get("source") in ("actionButton", "siri", "shortcut")]
    cold_ok = None
    if cold:
        cold_ok = any(any(t.mono_ns >= m.mono_ns for t in talks) for m in cold)
    checks = [Check("phone locked during the walk", locked if recs else None, ""),
              Check("turns answered while locked", bool(replies) if recs else None, f"{len(replies)} reply events"),
              Check("cold intent start marked", bool(cold) if recs else None, f"{len(cold)} marks"),
              verdict_recorded(recs, "intent_started_locked")]
    survived: Optional[bool] = None
    if recs and replies:
        survived = None if is_app_policy(failure) else failure is None
    facts = {"locked_session_survives": survived,
             "cold_intent_starts_locked": verdict_fact(recs, "intent_started_locked") if cold_ok is not False else False}
    return measured("H10", bool(recs), checks, facts=facts, metrics={"first_failure": failure, "intent_talks": len(talks)})


def check_h11(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H11")
    seqs = {str(m.data.get("label")): dat_states_after(run.records, m.mono_ns, 5000) for m in marks(recs)}
    back = marks(recs, "back_two_finger")
    display_only: Optional[bool] = None
    if back:
        after = dat_states_after(run.records, back[0].mono_ns, 5000)
        display_stopped = any(r.ev == "display_state" and r.data.get("state") == "stopped"
                              and back[0].mono_ns <= r.mono_ns <= back[0].mono_ns + 5000 * NS_PER_MS for r in run.records)
        session_stopped = any(r.ev == "dat_state" and r.data.get("state") == "stopped"
                              and back[0].mono_ns <= r.mono_ns <= back[0].mono_ns + 5000 * NS_PER_MS for r in run.records)
        display_only = display_stopped and not session_stopped if after else None
    checks = [Check("Back marked", bool(back) if recs else None, f"{len(back)} marks"),
              Check("state sequence logged after Back", bool(seqs.get("back_two_finger")) if back else None,
                    f"{seqs.get('back_two_finger')}"),
              verdict_recorded(recs, "back_cleared_lens"), verdict_recorded(recs, "start_line_replayed")]
    facts = {"back_ends_display_only": display_only,
             "back_clears_lens": verdict_fact(recs, "back_cleared_lens"),
             "restart_replays_start_line": verdict_fact(recs, "start_line_replayed")}
    return measured("H11", bool(recs), checks, facts=facts, metrics={"states_after_mark": seqs})


def check_h12(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H12")
    idle = evs(recs, "probe_display_idle")
    begin = next((r for r in idle if r.data.get("phase") == "begin" and r.data.get("ok") is True), None)
    end = next((r for r in idle if r.data.get("phase") == "end" and begin is not None and r.mono_ns > begin.mono_ns), None)
    minutes = ms(begin.mono_ns, end.mono_ns) / 60000 if begin and end else None
    sends = [r for r in evs(recs, "card_sent") if begin and end and begin.mono_ns <= r.mono_ns <= end.mono_ns]
    checks = [Check("idle display held 10 min", (minutes or 0) >= 10 if begin else None,
                    f"{minutes:.1f} min" if minutes is not None else "no completed idle window"),
              Check("nothing sent while idle", not sends if begin and end else None, f"{len(sends)} sends"),
              verdict_recorded(recs, "system_ui_reached_display"), verdict_recorded(recs, "start_line_replayed")]
    reached = verdict_fact(recs, "system_ui_reached_display")
    facts = {"idle_started_display_blocks_system_ui": None if reached is None else not reached,
             "display_start_line_heard": verdict_fact(recs, "start_line_replayed")}
    return measured("H12", bool(recs), checks, facts=facts)


def battery_drop_per_hour(records: List[Record]) -> Optional[float]:
    points = [(r.mono_raw_ns, float(r.data["percent"])) for r in evs(records, "probe_glasses_battery")
              if isinstance(r.data.get("percent"), (int, float))]
    points += [(r.mono_raw_ns, float(r.data["battery"])) for r in evs(records, "dat_device_state")
               if isinstance(r.data.get("battery"), (int, float))]
    points.sort()
    if len(points) < 2:
        return None
    hours = (points[-1][0] - points[0][0]) / (3600 * 1000 * NS_PER_MS)
    return (points[0][1] - points[-1][1]) / hours if hours > 0.25 else None


def check_h13(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H13")
    drop = battery_drop_per_hour(recs)
    readings = len(evs(recs, "probe_glasses_battery"))
    thermal = [str(r.data.get("thermal")) for r in evs(recs, "dat_device_state") if r.data.get("thermal")]
    checks = [Check("battery recorded at start and end (>= 15 min apart)", drop is not None if recs else None,
                    f"{readings} readings"),
              Check("keep-alive setting noted", None, "say On or Off in an operator note", required=False)]
    return measured("H13", bool(recs), checks, metrics={"battery_drop_pct_per_hour": drop, "thermal_seen": sorted(set(thermal))})


def check_h14(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H14")
    return measured("H14", bool(recs), [verdict_recorded(recs, "led_on_during_mic")],
                    facts={"glasses_led_lights_with_mic": verdict_fact(recs, "led_on_during_mic")})


def check_h15(run: Run, opts: argparse.Namespace) -> HwResult:
    recs = hw_records(run, "H15")
    said = marks(recs, "said_hey_meta")
    talks = [r for r in evs(run.records, "conv_talk") if r.data.get("source") == "voiceInvocation"]
    lat = []
    for m in said:
        nxt = next((t for t in talks if t.mono_ns >= m.mono_ns), None)
        if nxt is not None and ms(m.mono_ns, nxt.mono_ns) <= 30000:
            lat.append(ms(m.mono_ns, nxt.mono_ns))
    checks = [Check("phrase marked", bool(said) if recs else None, f"{len(said)} marks"),
              Check("LaunchApp reached Aster", bool(lat) if said else None, f"{len(lat)} voiceInvocation talks"),
              verdict_recorded(recs, "meta_ai_hand_off_heard"), verdict_recorded(recs, "mic_opened_after_launch")]
    facts = {"voice_invocation_launches_aster": (bool(lat) if said else None),
             "mic_free_after_launch": verdict_fact(recs, "mic_opened_after_launch")}
    return measured("H15", bool(recs), checks, facts=facts, metrics={"phrase_to_launch_ms": summarize(lat)})


H_CHECKERS = [check_h0, check_h1, check_h2, check_h3, check_h4, check_h5, check_h6, check_h7, check_h8, check_h9,
              check_h10, check_h11, check_h12, check_h13, check_h14, check_h15]


# --- Gates ---------------------------------------------------------------------


def check_g1(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    h0 = tests["H0"]
    recs = hw_records(run, "H0")
    coexist = h0.facts.get("glasses_mic_and_lens_coexist")
    fallback = [r for r in evs(recs, "audio_route_change", "conv_route_check")
                if PORT_BUILTIN_MIC in json.dumps(r.data)]
    noted = [r for r in evs(recs, "card_sent") if str(r.data.get("note") or "").lower() == "phone mic"]
    if coexist is True:
        ok: Optional[bool] = True
        detail = "no call screen in 3 sessions; cards confirmed"
    elif coexist is False:
        ok = True if (fallback and noted) else False
        detail = f"call screen seen; fallback route {len(fallback)}, Phone mic note {len(noted)}"
    else:
        ok = None
        detail = f"H0 {h0.status}"
    return gate("G1", bool(recs), [Check("H0 coexist, or automatic fallback labelled", ok, detail)])


def check_g2(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    recs = hw_records(run, "G2")
    labels = ("pause_pinch", "pause_voice", "pause_phone", "pause_live_activity", "pause_temple_tap", "pause_call")
    missing = [label for label in labels if not marks(recs, label)]
    windows = mic_closed_windows(recs)
    leaked = [r for r in rt(recs, RT_RESPONSE_CREATED) if any(a <= r.t < b for a, b in windows)]
    closes = played_earcons(recs, "micClose")
    heard = [w for w in windows if any(w[0] - 200 * NS_PER_MS <= c.mono_ns <= w[0] + 1000 * NS_PER_MS for c in closes)]
    checks = [Check("all six pause paths marked", (True if not missing else None) if recs else None,
                    "all marked" if not missing else f"missing {', '.join(missing)}"),
              Check("mic closed windows logged", bool(windows) if recs else None, f"{len(windows)} windows"),
              Check("no response.created while paused", not leaked if windows else None, f"{len(leaked)} responses"),
              Check("mic-close earcon played at every pause", len(heard) == len(windows) if windows else None,
                    f"{len(heard)}/{len(windows)}"),
              verdict_check(recs, "replied_while_paused", False), verdict_check(recs, "mic_close_heard", True),
              verdict_check(recs, "resumed_into_paused", True), verdict_check(recs, "indicators_agree", True)]
    return gate("G2", bool(recs), checks, metrics={"paused_windows": len(windows)})


def check_g3(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    recs = hw_records(run, "G3")
    voice = [r for r in recs if r.step == "G3v"]
    pinch = [r for r in recs if r.step == "G3p"]
    v_deltas, v_events = bargein_deltas(voice)
    clicks = stop_clicks(pinch)
    p = stop_click_deltas(pinch, opts.level_threshold)
    p_deltas = p["click_to_output_cleared_ms"] or p["click_to_output_level_silent_ms"]
    dropped = cards_dropped_after(recs, clicks + [r for r in rt(voice, RT_SPEECH_STARTED)])
    checks = [Check(f"voice: {G3_TRIALS} barge-ins", enough(v_events, G3_TRIALS, bool(voice)), f"{v_events} trials"),
              Check(f"voice: silence <= {STOP_VOICE_TARGET_MS:.0f} ms every trial (software clock)",
                    (max(v_deltas) <= STOP_VOICE_TARGET_MS) if v_deltas else None,
                    f"max {fmt_ms(max(v_deltas) if v_deltas else None)} ms"),
              Check(f"pinch: {G3_TRIALS} Stop clicks", enough(len(clicks), G3_TRIALS, bool(pinch)), f"{len(clicks)} clicks"),
              Check(f"pinch: silence <= {STOP_PINCH_TARGET_MS:.0f} ms every trial (software clock)",
                    (max(p_deltas) <= STOP_PINCH_TARGET_MS) if p_deltas else None,
                    f"max {fmt_ms(max(p_deltas) if p_deltas else None)} ms"),
              Check("the card survived every stop", dropped == 0 if (clicks or v_events) else None, f"{dropped} cleared"),
              verdict_check(recs, "reply_stopped", True), verdict_check(recs, "card_survived", True),
              Check("acoustic ground truth", None, "pass --acoustic for end-to-end silence", required=False)]
    return gate("G3", bool(recs), checks, metrics={"voice_ms": summarize(v_deltas), "pinch_ms": summarize(p_deltas)})


def check_g4(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    h10 = tests["H10"]
    recs = hw_records(run, "H10")
    survived = h10.facts.get("locked_session_survives")
    minutes = 0.0
    if recs:
        minutes = ms(recs[0].mono_raw_ns, recs[-1].mono_raw_ns) / 60000
    checks = [Check("30-min locked walk", enough(minutes, 30, bool(recs)), f"{minutes:.1f} min"),
              Check("no stuck state; every action reached a terminal state", survived,
                    f"first failure: {h10.metrics.get('first_failure')}")]
    return gate("G4", bool(recs), checks)


def check_g5(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    recs = hw_records(run, "G5")
    cards = evs(recs, "probe_selftest_card")
    sent = [r for r in cards if r.data.get("ok") is True]
    codes = {str(r.data.get("frame_id")): r for r in sent}
    nonces = {str(r.data.get("nonce")): r for r in sent if r.data.get("nonce")}
    confirmed = set()
    for click in evs(run.records, "card_seen_click"):
        fid, nonce = str(click.data.get("frame_id") or ""), str(click.data.get("nonce") or "")
        if fid in codes:
            confirmed.add(fid)
        elif nonce in nonces:
            confirmed.add(str(nonces[nonce].data.get("frame_id")))
    unsupported = any(r.data.get("unsupported") for r in cards)
    checks = [Check("8 nonce cards sent", enough(len(sent), 8, bool(cards) and not unsupported),
                    "probe could not send frames" if unsupported else f"{len(sent)} sent ok"),
              Check("8 of 8 confirmed by the I-see-it click", (len(confirmed) >= 8) if len(sent) >= 8 else None,
                    f"sent {len(sent)} · confirmed {len(confirmed)}")]
    return gate("G5", bool(recs), checks, metrics={"sent": len(sent), "confirmed": len(confirmed)})


def check_g6(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    h6 = tests["H6"]
    recs = hw_records(run, "H6")
    triggers = h6.metrics.get("self_triggers")
    replies = h6.metrics.get("replies") or 0
    silent = last_verdict(recs, "wearer_silent")
    labelled = last_verdict(recs, "half_duplex_labelled")
    if triggers is None or silent is None or replies < 20:
        ok: Optional[bool] = None
    elif triggers == 0 and last_verdict(recs, "aster_self_interrupted") is not True:
        ok = True
    else:
        ok = labelled is True
    return gate("G6", bool(recs), [Check("0 self-triggers, or half-duplex engaged and labelled", ok,
                                         f"{triggers} self-triggers over {replies} replies; half-duplex labelled {labelled}")],
                metrics={"earcon_self_interruptions": h6.metrics.get("earcon_self_interruptions")})


def check_g7(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    recs = hw_records(run, "G7")
    stray = marks(recs, "stray_pinch_on_offer")
    saves = []
    for m in stray:
        saves += [r for r in evs(recs, "lens_click") if action_of(r) == "save"
                  and m.mono_ns <= r.mono_ns <= m.mono_ns + 15000 * NS_PER_MS]
    checks = [Check("stray pinch did not hit Save", not saves if stray else None, f"{len(saves)} Save clicks after the mark"),
              verdict_check(recs, "stored_text_matches_lens", True), verdict_check(recs, "stray_pinch_saved_nothing", True),
              verdict_check(recs, "ambiguous_forget_asked", True), verdict_check(recs, "memory_off_removed_tools", True)]
    return gate("G7", bool(recs), checks)


def glance_tallies(records: List[Record]) -> Dict[str, Dict[str, int]]:
    out: Dict[str, Dict[str, int]] = {}
    for r in evs(records, "probe_glance"):
        kind = str(r.data.get("kind"))
        t = out.setdefault(kind, {"asked": 0, "correct": 0})
        t["asked"] += 1
        if r.data.get("correct") is True:
            t["correct"] += 1
    return out


def check_g8(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    recs = hw_records(run, "G8")
    tallies = glance_tallies(recs)
    checks: List[Check] = []
    for kind in sorted(tallies):
        t = tallies[kind]
        need = G8_RAIL_PASS if kind in G8_RAIL_KINDS else G8_KIND_PASS
        if t["asked"] < G8_PER_KIND:
            ok: Optional[bool] = None if t["correct"] + (G8_PER_KIND - t["asked"]) >= need else False
        else:
            ok = t["correct"] * G8_PER_KIND >= need * t["asked"]
        checks.append(Check(f"{kind}: >= {need}/{G8_PER_KIND}", ok, f"{t['correct']}/{t['asked']}"))
    for kind in G8_RAIL_KINDS:
        if kind not in tallies:
            checks.append(Check(f"{kind}: >= {G8_RAIL_PASS}/{G8_PER_KIND}", None, "not asked"))
    if not tallies:
        checks.append(Check("glance answers recorded", None, "none"))
    checks.append(Check(">= 3 prescription-lens wearers", None, "record in an operator note", required=False))
    return gate("G8", bool(recs), checks, metrics={"tallies": tallies})


def check_g9(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    recs = hw_records(run, "G9")
    dons, doffs = marks(recs, "don"), marks(recs, "doff")
    first_doff = doffs[0].mono_ns if doffs else (1 << 62)
    don_phase = [r for r in recs if r.mono_ns < first_doff]
    lit = [r for r in evs(don_phase, "card_sent")]
    opened = [r for r in played_earcons(don_phase, "micOpen")] + evs(don_phase, "conv_talk") + \
        [r for r in evs(don_phase, "mic_gate") if r.data.get("open") is True]
    directives = [str(r.data.get("directive")) for r in evs(recs, "wear_directive")]
    paused = [m for m in doffs if any(r.ev == "wear_directive" and "doff" in str(r.data.get("directive")).lower()
                                      and "end" not in str(r.data.get("directive")).lower()
                                      and m.mono_ns - 3000 * NS_PER_MS <= r.mono_ns <= m.mono_ns + 5000 * NS_PER_MS
                                      for r in recs)]
    ended = [d for d in directives if "endConversation" in d or "end_conversation" in d]
    checks = [Check("10 dons marked", enough(len(dons), 10, bool(recs)), f"{len(dons)}"),
              Check("nothing sent and no mic opened on don", (not lit and not opened) if dons else None,
                    f"{len(lit)} sends, {len(opened)} mic opens"),
              Check("5 brief doffs marked", enough(len(doffs), 5, bool(recs)), f"{len(doffs)}"),
              Check("each brief doff paused", len(paused) == len(doffs) if doffs else None, f"{len(paused)}/{len(doffs)}"),
              Check("no doff ended the conversation", not ended if doffs else None, f"{len(ended)} end directives"),
              verdict_check(recs, "lens_stayed_black", True), verdict_check(recs, "doff_paused_not_ended", True)]
    return gate("G9", bool(recs), checks)


def check_g10(run: Run, opts: argparse.Namespace, tests: Dict[str, HwResult]) -> HwResult:
    recs = hw_records(run, "G10")
    begin, end = marks(recs, "side_talk_begin"), marks(recs, "side_talk_end")
    a = begin[0].mono_ns if begin else None
    b = next((m.mono_ns for m in end if a is not None and m.mono_ns > a), None)
    inside = [r for r in recs if a is not None and b is not None and a <= r.mono_ns <= b]
    lens_changes = [r for r in evs(inside, "card_sent")
                    if str(r.data.get("frame_id") or "") in ("state:hearing", "state:thinking") or r.data.get("cls") == "cosmetic"]
    acks = played_earcons(inside, "ack")
    spoke = first_audio_events(inside)
    minutes = ms(a, b) / 60000 if a is not None and b is not None else None
    h13 = tests["H13"].metrics.get("battery_drop_pct_per_hour")
    checks = [Check("10-min side conversation marked", enough(minutes or 0, 10, bool(begin)),
                    f"{minutes:.1f} min" if minutes is not None else "no begin/end marks"),
              Check("no lens change during side talk", not lens_changes if inside else None, f"{len(lens_changes)} changes"),
              Check("no ack earcon during side talk", not acks if inside else None, f"{len(acks)} acks"),
              Check("Aster spoke unprompted 0 times", not spoke if inside else None, f"{len(spoke)} replies"),
              verdict_check(recs, "aster_spoke_unprompted", False),
              verdict_check(recs, "lens_changed_during_side_talk", False),
              Check("keep-alive battery within the H13 budget", None,
                    f"H13 drop {h13:.1f} %/h" if isinstance(h13, float) else "H13 not measured", required=False)]
    return gate("G10", bool(recs), checks, metrics={"side_talk_lens_changes": len(lens_changes)})


G_CHECKERS = [check_g1, check_g2, check_g3, check_g4, check_g5, check_g6, check_g7, check_g8, check_g9, check_g10]


def experience_metrics(run: Run) -> Dict[str, Any]:
    """Section 8.4 / 11.6 metrics over the whole run (any step)."""
    rate, only, carded = card_only_rate(run.records)
    sent_frames = [r for r in evs(run.records, "probe_selftest_card") if r.data.get("ok") is True]
    return {
        "card_only_response": {"rate": rate, "count": only, "carded_turns": carded, "target_below": CARD_ONLY_TARGET},
        "card_after_first_audio_ms": summarize(card_vs_first_audio(run.records)),
        "earcon_self_interruptions": earcon_self_interruptions(run.records),
        "card_read_aloud": len(evs(run.records, "card_read_aloud")),
        "cards_sent": len([r for r in evs(run.records, "card_sent") if is_app_card(r)]),
        "selftest_sent": len(sent_frames),
    }


def analyze_hardware(run: Run, opts: argparse.Namespace) -> Dict[str, Any]:
    tests = {fn.__name__[len("check_"):].upper(): fn(run, opts) for fn in H_CHECKERS}
    gates = {fn.__name__[len("check_"):].upper(): fn(run, opts, tests) for fn in G_CHECKERS}
    ledger = {}
    for t in tests.values():
        for name, value in t.facts.items():
            ledger[name] = {"test": t.test, "status": "not_run" if value is None else ("proven" if value else "refuted")}
    return {"tests": [t.to_json() for t in tests.values()], "gates": [g.to_json() for g in gates.values()],
            "device_facts": ledger, "experience_metrics": experience_metrics(run)}


# ---------------------------------------------------------------------------
# Acoustic labels


def load_acoustic(path: str) -> Dict[str, Any]:
    rows = []
    with open(path, newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            kind = (row.get("kind") or "").strip().lower()
            try:
                t = float(row.get("t_s") or "")
            except ValueError:
                continue
            rows.append((t, kind))
    rows.sort()
    latencies = []
    pending = None
    for t, kind in rows:
        if kind == "eos":
            pending = t
        elif kind == "reply" and pending is not None:
            latencies.append((t - pending) * 1000)
            pending = None
    return {"chirps": [t for t, k in rows if k == "chirp"], "eos_to_audible_reply_ms": summarize(latencies),
            "values_ms": latencies}


# ---------------------------------------------------------------------------
# Report


# ---------------------------------------------------------------------------
# Lifecycle report (docs/lens-fix/FIX_PLAN.md section 6; big round, owner R)
#
# DAT session creates, ends and display starts, HFP windows, DWA faults and voice-call timing.
# Works on logs from before the big round (inferring HFP from audio_configure_end /
# audio_deactivated and classifying stops from dat_error) and after it (audio_hfp,
# dat_stop_classified, dwa_unreachable, voice_call_timing). Software events only: it says what
# the phone logged, not what the glasses did.

LIFECYCLE_MIN_GAP_S = 10.0
LIFECYCLE_HFP_QUIET_S = 3.0
LIFECYCLE_WINDOW_S = 600.0
LIFECYCLE_NO_STARTED_S = 1.5


def hfp_changes(records: List[Record]) -> List[Tuple[int, bool]]:
    """(t_ns, active) flips. Prefers `audio_hfp`; otherwise inferred from the audio session."""
    direct = [(r.t, bool(r.data.get("active"))) for r in evs(records, "audio_hfp")]
    if direct:
        return direct
    out: List[Tuple[int, bool]] = []
    state = False
    for r in records:
        new: Optional[bool] = None
        if r.ev == "audio_configure_end" and r.data.get("ok") is True and r.data.get("config") in ("C1", "C5"):
            new = True
        elif r.ev == "audio_reclaim" and r.data.get("ok") is True:
            new = True
        elif r.ev in ("audio_deactivated",) or (r.ev == "audio_yield" and r.data.get("ok") is True):
            new = False
        elif r.ev == "audio_interruption" and r.data.get("phase") == "began":
            new = False
        if new is not None and new != state:
            state = new
            out.append((r.t, new))
    return out


def hfp_state_at(changes: List[Tuple[int, bool]], t: int) -> Tuple[bool, Optional[float]]:
    """(active, seconds since the last flip) at time t."""
    active = False
    last: Optional[int] = None
    for ct, a in changes:
        if ct > t:
            break
        active, last = a, ct
    return active, (None if last is None else (t - last) / 1e9)


def app_state_at(records: List[Record], t: int) -> str:
    state = "unknown"
    for r in records:
        if r.t > t:
            break
        if r.ev == "app_lifecycle" and r.data.get("app_state"):
            state = str(r.data["app_state"])
    return state


def legacy_stop_kind(records: List[Record], end: Record) -> str:
    """Pre-big-round logs: a dat_error within 200 ms of the end = glassesEnded, else stoppedNoReason."""
    for r in records:
        if r.ev == "dat_error" and abs(r.t - end.t) <= 200 * 1_000_000:
            return "glassesEnded"
    return "stoppedNoReason"


def lifecycle_report(run: Run) -> Dict[str, Any]:
    recs = sorted(run.records, key=lambda r: r.t)
    starts = evs(recs, "dat_session_started")
    ends = [r for r in evs(recs, "dat_session_end")]
    changes = hfp_changes(recs)
    creates_per_window = 0
    for s in starts:
        n = sum(1 for o in starts if s.t <= o.t < s.t + int(LIFECYCLE_WINDOW_S * 1e9))
        creates_per_window = max(creates_per_window, n)
    gaps: List[float] = []
    in_hfp: List[Dict[str, Any]] = []
    for s in starts:
        prev_ends = [e for e in ends if e.t <= s.t]
        prev_starts = [o for o in starts if o.t < s.t]
        if prev_ends and (not prev_starts or prev_ends[-1].t >= prev_starts[-1].t):
            gaps.append((s.t - prev_ends[-1].t) / 1e9)
        active, since = hfp_state_at(changes, s.t)
        if active or (since is not None and since < LIFECYCLE_HFP_QUIET_S):
            in_hfp.append({"t_s": round((s.t - recs[0].t) / 1e9, 2) if recs else None, "hfp_active": active,
                           "since_change_s": None if since is None else round(since, 2)})
    display = evs(recs, "display_start")
    no_started = [r for r in display if r.data.get("ok") is False]
    slow = [r for r in no_started if float(r.data.get("ms") or 0) > LIFECYCLE_NO_STARTED_S * 1000]
    # DWA faults -> the next display start that reached .started.
    faults = evs(recs, "dwa_unreachable") or [r for r in evs(recs, "dat_error") if r.data.get("case") == "dwaUnavailable"]
    recoveries: List[Optional[float]] = []
    for f in faults:
        ok = next((d for d in display if d.t > f.t and d.data.get("ok") is True), None)
        recoveries.append(None if ok is None else (ok.t - f.t) / 1e9)
    # Stop kinds by app state.
    kinds: Dict[str, Dict[str, int]] = defaultdict(lambda: defaultdict(int))
    classified = evs(recs, "dat_stop_classified")
    if classified:
        for r in classified:
            kinds[str(r.data.get("kind"))][str(r.data.get("app_state") or "unknown")] += 1
    else:
        for e in ends:
            if e.data.get("reason") != "device":
                continue
            kinds[legacy_stop_kind(recs, e)][app_state_at(recs, e.t)] += 1
    upstream = [float(r.data["upstream_ms"]) for r in evs(recs, "voice_call_timing")
                if isinstance(r.data.get("upstream_ms"), (int, float))]
    voice_totals = [float(r.data["ms"]) for r in evs(recs, "api_response")
                    if r.data.get("route") == "/api/device/voice/call" and isinstance(r.data.get("ms"), (int, float))]
    decisions: Dict[str, int] = defaultdict(int)
    for r in evs(recs, "dat_create_decision"):
        decisions[f"{r.data.get('decision')}:{r.data.get('reason') or '-'}"] += 1
    return {
        "creates": len(starts),
        "max_creates_per_10_min": creates_per_window,
        "min_end_to_create_gap_s": None if not gaps else round(min(gaps), 2),
        "end_to_create_gaps_s": [round(g, 2) for g in gaps],
        "creates_within_min_gap": sum(1 for g in gaps if g < LIFECYCLE_MIN_GAP_S),
        "creates_in_hfp_window": len(in_hfp),
        "creates_in_hfp_window_detail": in_hfp,
        "display_starts": len(display),
        "display_starts_no_started": len(no_started),
        "display_starts_no_started_over_1_5_s": len(slow),
        "dwa_faults": len(faults),
        "dwa_fault_to_recovery_s": [None if v is None else round(v, 2) for v in recoveries],
        "stop_kinds_by_app_state": {k: dict(v) for k, v in kinds.items()},
        "voice_call_upstream_ms": summarize(upstream),
        "voice_call_total_ms": summarize(voice_totals),
        "create_decisions": dict(decisions),
        "founder_marks": [str(r.data.get("what")) for r in evs(recs, "founder_mark")],
    }


def render_lifecycle(lc: Dict[str, Any]) -> List[str]:
    out = ["  --- lifecycle (FIX_PLAN section 6; software events only)"]
    out.append(f"      creates {lc['creates']}, max per 10 min {lc['max_creates_per_10_min']} (policy <= 3 automatic), "
               f"min end->create gap {lc['min_end_to_create_gap_s']} s (policy >= 10), "
               f"within 10 s {lc['creates_within_min_gap']}, in HFP window {lc['creates_in_hfp_window']} (policy 0)")
    out.append(f"      display starts {lc['display_starts']}, no .started {lc['display_starts_no_started']} "
               f"(> 1.5 s: {lc['display_starts_no_started_over_1_5_s']}); DWA faults {lc['dwa_faults']}, "
               f"fault -> recovery s {lc['dwa_fault_to_recovery_s']}")
    out.append(f"      stop kinds by app state {json.dumps(lc['stop_kinds_by_app_state'], sort_keys=True)}")
    up = lc["voice_call_upstream_ms"]
    tot = lc["voice_call_total_ms"]
    out.append(f"      voice/call upstream median {fmt_ms(up['median_ms'])} p90 {fmt_ms(up['p90_ms'])} n={up['n']}; "
               f"total median {fmt_ms(tot['median_ms'])} p90 {fmt_ms(tot['p90_ms'])} n={tot['n']}")
    if lc["create_decisions"]:
        out.append(f"      create decisions {json.dumps(lc['create_decisions'], sort_keys=True)}")
    if lc["founder_marks"]:
        out.append(f"      marks {', '.join(lc['founder_marks'])}")
    return out


# ---------------------------------------------------------------------------
# Build A measurement rows (docs/audit/BACKLOG.md A16; docs/BUILD_A_PLAN.md §5 package C).
# Software events only. A row whose input event/field is absent from the log says "not logged"
# (older builds), never a guessed number.

NOT_LOGGED = "not logged"
RESULT_CREATE_REASONS = ("quick_result", "search_result", "research_result")


def _results(records: List[Record]) -> List[Record]:
    """Finished results: successful quick results and research results (phase research)."""
    out = []
    for r in records:
        if r.ev == "quick_result" and r.data.get("ok") is True:
            out.append(r)
        elif r.ev == "tool_result" and r.data.get("phase") == "research" and r.data.get("ok") is True:
            out.append(r)
    return out


def _result_has_card(records: List[Record], res: Record) -> Optional[bool]:
    call = res.data.get("call_id")
    rc = [r for r in evs(records, "result_card") if r.data.get("call_id") == call]
    if rc:
        return any(r.data.get("frame_id") not in (None, "") for r in rc)
    if res.ev == "quick_result":
        qd = [r for r in evs(records, "quick_delivered") if r.data.get("call_id") == call and "card" in r.data]
        if qd:
            return any(r.data.get("card") is True for r in qd)
    return None


def _result_heard(records: List[Record], res: Record) -> bool:
    """Audio started for the response that delivered this result (first phone create after it)."""
    create = next((r for r in records if r.ev == "tool_create_sent" and r.t >= res.t
                   and (r.data.get("reason") in RESULT_CREATE_REASONS or r.data.get("origin") in RESULT_CREATE_REASONS)), None)
    if create is None:
        return False
    created = next((r for r in rt(records, RT_RESPONSE_CREATED) if r.t >= create.t), None)
    if created is None or not created.data.get("response_id"):
        return False
    rid = created.data.get("response_id")
    return any(r.data.get("response_id") == rid for r in rt(records, RT_OUT_STARTED))


def build_a_metrics(run: Run) -> Dict[str, Any]:
    recs = sorted(run.records, key=lambda r: r.t)
    results = _results(recs)
    cards = [_result_has_card(recs, r) for r in results]
    known = [c for c in cards if c is not None]
    lost = 0
    for res, card in zip(results, cards):
        if card is not True and not _result_heard(recs, res):
            lost += 1
    # Incomplete replies and their reasons (A3).
    done = rt(recs, RT_RESPONSE_DONE)
    incomplete = [r for r in done if r.data.get("status") == "incomplete"]
    reasons: Dict[str, int] = defaultdict(int)
    reason_logged = any("reason" in r.data for r in done) or bool(evs(recs, "conv_response_done"))
    for r in incomplete:
        reasons[str(r.data.get("reason") or "unknown")] += 1
    # Status lag (A5): result arrival (its api_response) -> the status line's outcome.
    lags: List[float] = []
    for res in results:
        api = [r for r in evs(recs, "api_response") if r.t <= res.t and
               any(k in str(r.data.get("route") or "") for k in ("search", "ask"))]
        start = api[-1].t if api else res.t
        status = next((r for r in evs(recs, "task_status") if r.t >= start and r.data.get("phase") != "running"), None)
        if status is not None:
            lags.append((status.t - start) / NS_PER_MS)
    # Fragments per 10 turns (A16 barge_kind / vad_split).
    turns = len(evs(recs, "turn_timing"))
    barges = evs(recs, "conv_barge_in")
    kinds_logged = any("barge_kind" in r.data for r in barges)
    kinds: Dict[str, int] = defaultdict(int)
    for r in barges:
        if "barge_kind" in r.data:
            kinds[str(r.data["barge_kind"])] += 1
    splits = len(evs(recs, "vad_split"))
    fragments: Any = NOT_LOGGED
    if kinds_logged or splits:
        fragments = None if not turns else round(10.0 * (kinds.get("fragment", 0) + splits) / turns, 2)
    # G14 from the phone's own end of speech (A16 local_eos_ns).
    local = [float(r.data["local_eos_to_first_audio_ms"]) for r in evs(recs, "turn_timing")
             if isinstance(r.data.get("local_eos_to_first_audio_ms"), (int, float))]
    local_logged = any("local_eos_ns" in r.data or "localEosNs" in r.data for r in evs(recs, "turn_timing"))
    sessions = evs(recs, "conv_session")
    tools_logged = any("tools" in r.data for r in sessions)
    sha = sorted({str(r.data.get("instructions_sha")) for r in evs(recs, "conv_session", "conv_connected")
                  if r.data.get("instructions_sha")})
    cached = [float(r.data["cached_tokens"]) for r in rt(recs, RT_RESPONSE_DONE) if isinstance(r.data.get("cached_tokens"), (int, float))]
    holds = evs(recs, "speaking_hold")
    hold_ends: Dict[str, int] = defaultdict(int)
    for r in holds:
        if r.data.get("phase") == "end":
            hold_ends[str(r.data.get("cause"))] += 1
    return {
        "results": len(results),
        "lost_results": lost,
        "cards_per_result": (None if not results else round(sum(1 for c in cards if c) / len(results), 2))
        if known or evs(recs, "result_card") else NOT_LOGGED,
        "results_card_unknown": sum(1 for c in cards if c is None),
        "incomplete_replies": len(incomplete),
        "incomplete_reasons": dict(reasons) if reason_logged else NOT_LOGGED,
        "status_lag_ms": summarize(lags) if evs(recs, "task_status") else NOT_LOGGED,
        "fragments_per_10_turns": fragments,
        "barge_kinds": dict(kinds) if kinds_logged else NOT_LOGGED,
        "vad_splits": splits if (kinds_logged or splits) else NOT_LOGGED,
        "g14_local_eos_to_first_audio_ms": summarize(local) if local_logged else NOT_LOGGED,
        "conv_session_tools": [r.data.get("tools") for r in sessions if "tools" in r.data] if tools_logged else NOT_LOGGED,
        "instructions_sha": sha if sha else NOT_LOGGED,
        "cached_tokens": summarize(cached) if cached else NOT_LOGGED,
        "speaking_hold_bridges": sum(1 for r in holds if r.data.get("phase") == "bridge") if holds else NOT_LOGGED,
        "speaking_hold_end_causes": dict(hold_ends) if holds else NOT_LOGGED,
        "card_fallbacks_built": sum(1 for r in evs(recs, "card_fallback") if r.data.get("built") is True)
        if evs(recs, "card_fallback") else NOT_LOGGED,
        "cards_missing": len(evs(recs, "card_missing")) if evs(recs, "card_fallback") else NOT_LOGGED,
        "remainder_cards": len([r for r in evs(recs, "reply_remainder_card") if r.data.get("sent") is True])
        if evs(recs, "conv_response_done") else NOT_LOGGED,
        "talk_session_wait_ms": summarize([float(r.data["ms"]) for r in evs(recs, "conv_talk_session_wait")
                                           if isinstance(r.data.get("ms"), (int, float))]),
    }


def render_build_a(m: Dict[str, Any]) -> List[str]:
    def val(v: Any) -> str:
        if isinstance(v, dict) and "n" in v:
            return "n=0" if not v["n"] else f"median {fmt_ms(v['median_ms'])} ms, p90 {fmt_ms(v['p90_ms'])} ms, n={v['n']}"
        if isinstance(v, (dict, list)):
            return json.dumps(v, sort_keys=True, default=str)
        return "-" if v is None else str(v)
    out = ["  --- Build A rows (BACKLOG A16; software events only)"]
    for key in ("results", "lost_results", "cards_per_result", "results_card_unknown", "incomplete_replies",
                "incomplete_reasons", "status_lag_ms", "fragments_per_10_turns", "barge_kinds", "vad_splits",
                "g14_local_eos_to_first_audio_ms", "conv_session_tools", "instructions_sha", "cached_tokens",
                "speaking_hold_bridges", "speaking_hold_end_causes", "card_fallbacks_built", "cards_missing",
                "remainder_cards", "talk_session_wait_ms"):
        out.append(f"      {key}: {val(m.get(key))}")
    return out


def renewal_metrics(run: Run) -> Dict[str, Any]:
    """Build B package R: seamless 15-minute renewals (`conv_renew`; docs/BUILD_B_PLAN.md §5 R).

    `audible_gap_estimate_ms` is the largest per-swap gap the phone can see: 0 for a make-before-break
    swap (the mic track and data channel move in one step; the old call keeps playing until it is
    retired), the close-to-connected time for a close-then-open rotation. It is a software estimate,
    not an acoustic measurement; `swaps_mid_speech` counts swaps made while Aster was audible."""
    recs = sorted(run.records, key=lambda r: r.t)
    renew = evs(recs, "conv_renew")
    if not renew:
        return {"renewals": 0, "logged": False}
    swaps = [r for r in renew if r.data.get("phase") == "swap"]
    modes: Dict[str, int] = defaultdict(int)
    for r in swaps:
        modes[str(r.data.get("mode") or "?")] += 1
    fallbacks: Dict[str, int] = defaultdict(int)
    for r in renew:
        if r.data.get("phase") == "fallback":
            fallbacks[str(r.data.get("why") or "?")] += 1
    gaps = [float(r.data["gap_ms"]) for r in swaps if isinstance(r.data.get("gap_ms"), (int, float))]
    windows = playout_windows(recs)
    mid_speech = sum(1 for r in swaps if r.data.get("mode") == "handover"
                     and any(a <= r.mono_ns <= b for a, b in windows))
    too_soon = [r for r in evs(recs, "conv_start_error", "api_response")
                if str(r.data.get("code") or "") == "voice_too_soon"]
    limit_ends = [r for r in evs(recs, "conv_session_end") if r.data.get("reason") == "sessionLimit"]
    return {
        "logged": True,
        "renewals": len(swaps),
        "modes": dict(modes),
        "forced_swaps": sum(1 for r in swaps if r.data.get("forced") is True),
        "preopens": sum(1 for r in renew if r.data.get("phase") == "preopen"),
        "preopen_failures": sum(1 for r in renew if r.data.get("phase") == "preopen_failed"),
        "fallbacks": dict(fallbacks),
        "floor_wait_ms": summarize([float(r.data["floor_wait_ms"]) for r in swaps
                                    if isinstance(r.data.get("floor_wait_ms"), (int, float))]),
        "overlap_ms": summarize([float(r.data["overlap_ms"]) for r in renew
                                 if r.data.get("phase") == "close" and isinstance(r.data.get("overlap_ms"), (int, float))]),
        "rotation_gap_ms": summarize([float(r.data["gap_ms"]) for r in swaps if r.data.get("mode") == "rotation"
                                      and isinstance(r.data.get("gap_ms"), (int, float))]),
        "audible_gap_estimate_ms": max(gaps) if gaps else None,
        "swaps_mid_speech": mid_speech,
        "voice_too_soon": len(too_soon),
        "session_limit_ends": len(limit_ends),
    }


def render_renewal(m: Dict[str, Any]) -> List[str]:
    out = ["  --- Build B renewals (conv_renew; software events only, the gap is an estimate)"]
    for key in ("renewals", "modes", "forced_swaps", "preopens", "preopen_failures", "fallbacks", "floor_wait_ms",
                "overlap_ms", "rotation_gap_ms", "audible_gap_estimate_ms", "swaps_mid_speech", "voice_too_soon",
                "session_limit_ends"):
        v = m.get(key)
        if isinstance(v, dict) and "n" in v:
            text = "n=0" if not v["n"] else f"median {fmt_ms(v['median_ms'])} ms, p90 {fmt_ms(v['p90_ms'])} ms, n={v['n']}"
        elif isinstance(v, dict):
            text = json.dumps(v, sort_keys=True)
        else:
            text = "-" if v is None else str(v)
        out.append(f"      {key}: {text}")
    return out


# --- Patch M2 rows (docs/audit-hw/FIX_PLAN.md M2-G; PATCH_M2_PLAN.md §5 "Log names") ---------------------

# Every new M2 event name, by package. K and C own their events; this analyser only counts them, grouped by the
# first of these fields that the event carries (codes and counts only; no event carries text).
M2_EVENTS = {
    "C": ("voice_cmd", "location_state", "scripted_tool_call", "camera_perm_flow", "profile_saved", "lens_honesty"),
    "K": ("dat_selector_rebuilt", "dat_flapping", "mic_capture_check", "dat_device_fallback", "dat_deliberate_reconnect",
          "mic_input_policy", "conv_background_task", "conv_call_hedge", "conv_reconnect_line_skipped",
          "earcon_collapsed"),
    "V": ("wiki_contract", "picture_wiki", "picture_page", "picture_image", "lens_text_cut", "lens_card_kept",
          "lens_show_kept", "lens_picture", "lens_show_unavailable"),
}
M2_GROUP_KEYS = ("command", "phase", "stage", "error", "action", "origin", "mode", "reason", "ok", "granted", "auth")
M2_CARD_SENT_FIELDS = ("v2_screen", "v2_groups", "captions_n", "photo", "text_hash")


def _group_key(r: Record) -> str:
    for k in M2_GROUP_KEYS:
        if k in r.data:
            v = r.data.get(k)
            return f"{k}={str(v).lower() if isinstance(v, bool) else v}"
    return "all"


def m2_metrics(run: Run) -> Dict[str, Any]:
    """Patch M2 rows: counts of every new M2 event (K, C, V) and the V lens / picture breakdowns. A field the log
    does not carry says `not logged` (an older build), never 0."""
    recs = sorted(run.records, key=lambda r: r.t)
    events: Dict[str, Dict[str, int]] = {}
    for names in M2_EVENTS.values():
        for name in names:
            rows = evs(recs, name)
            if not rows:
                continue
            groups: Dict[str, int] = defaultdict(int)
            for r in rows:
                groups[_group_key(r)] += 1
            events[name] = dict(groups)
    sent = [r for r in evs(recs, "card_sent") if r.data.get("ok") is True]
    v2 = [r for r in sent if "v2_screen" in r.data]
    screens: Dict[str, int] = defaultdict(int)
    for r in v2:
        screens[str(r.data.get("v2_screen"))] += 1
    same_text = 0
    for a, b in zip(v2, v2[1:]):
        if a.data.get("text_hash") and a.data.get("text_hash") == b.data.get("text_hash"):
            same_text += 1
    wiki = evs(recs, "wiki_contract")
    pictures = evs(recs, "picture_image")
    pages = evs(recs, "picture_page")
    page_errors: Dict[str, int] = defaultdict(int)
    for r in pages:
        if r.data.get("ok") is False:
            page_errors[str(r.data.get("error") or "?")] += 1
    logo_rules: Dict[str, int] = defaultdict(int)
    for r in pictures:
        if r.data.get("error") == "logo_suspect":
            logo_rules[str(r.data.get("rule") or "?")] += 1
    return {
        "logged": bool(events) or bool(v2),
        "events": events,
        "v2_screens": dict(screens) if v2 else NOT_LOGGED,
        "v2_photo_frames": sum(1 for r in v2 if r.data.get("photo") == "ready") if v2 else NOT_LOGGED,
        "v2_caption_frames": sum(1 for r in v2 if (r.data.get("captions_n") or 0) > 0) if v2 else NOT_LOGGED,
        "v2_same_text_resends": same_text if v2 else NOT_LOGGED,
        "v2_text_cuts": sum(1 for r in evs(recs, "lens_text_cut") if r.data.get("v2") is True),
        "wiki_contract": [{"host": r.data.get("host"), "ok": r.data.get("ok")} for r in wiki] if wiki else NOT_LOGGED,
        "pictures_shown": sum(1 for r in pictures if r.data.get("ok") is True) if pictures else NOT_LOGGED,
        "picture_logo_refusals": dict(logo_rules) if pictures else NOT_LOGGED,
        "picture_page_errors": dict(page_errors) if pages else NOT_LOGGED,
        "cards_kept": len(evs(recs, "lens_card_kept")),
    }


def render_m2(m: Dict[str, Any]) -> List[str]:
    out = ["  --- Patch M2 rows (software events only; nothing here is proof on the glasses)"]
    for key in ("events", "v2_screens", "v2_photo_frames", "v2_caption_frames", "v2_same_text_resends", "v2_text_cuts",
                "wiki_contract", "pictures_shown", "picture_logo_refusals", "picture_page_errors", "cards_kept"):
        v = m.get(key)
        text = json.dumps(v, sort_keys=True, default=str) if isinstance(v, (dict, list)) else ("-" if v is None else str(v))
        out.append(f"      {key}: {text}")
    return out


# ---------------------------------------------------------------------------
# Patch M4 "visuals, not captions" (docs/visuals-m4/SPEC.md §9 tests 15-16; BUILD_PLAN Step 6 item 2)
#
# `--visuals` adds two blocks per run:
#   recorded   what the log says the lens did (any build): speech-derived frames, picture views and their image
#              sends, sibling quick checks refused, chat turns and what was on the lens, plus every M4 event.
#   m4_replay  the recorded tool results and decisions put through the M4 RULES (a pre-M4 log): spoken cards off,
#              rail frozen on picture views, the double-next guard, sibling admission, the 60 s staleness rule.
#              It replays DECISIONS, not the model: what `show_card points` a chat turn would get is a fixture (the
#              log has no text), so a chat turn is "points_or_dashboard" when the card on the lens is older than
#              60 s, and "keep" when it is fresh. Nothing here is proof on the glasses.
# `--visuals-quick FIXTURE` re-runs quick results through the backend's `derive_quick_visual` (SPEC test 16).

M4_CARD_FRESH_S = 60.0
M4_GROUP_MAX_CALLS = 3
M4_GROUP_WINDOW_S = 1.0
M4_MAX_IMAGE_SENDS_PER_VIEW = 2
# Sends a frozen picture rail no longer makes (mic word, rail, quiet tag, cosmetic redraws; SPEC §4.2).
M4_FROZEN_RAIL_WHYS = ("rail", "stop_entry", "mic", "ambient", "cosmetic", "phase")
M4_EVENTS = ("picture_view", "lens_stale", "picture_cmd_dedup", "phone_intent_card", "quick_group_card",
             "entity_prefetch", "entity_picture", "picture_entity", "picture_size_probe", "picture_downsized")
# Content kinds that are answers (a state / working / problem frame is not "a card on the lens").
M4_ANSWER_KINDS = ("fact", "answer", "compare", "picture", "list", "step", "points", "place", "chart", "memory",
                   "picture_full", "picture_zoom2", "picture_zoom3")


def _secs(a: Record, b: Record) -> float:
    return (b.t - a.t) / 1e9


def _turn_starts(recs: List[Record]) -> List[int]:
    return [r.t for r in recs if r.rt_type == RT_SPEECH_STARTED]


def _turn_of(starts: List[int], t: int) -> int:
    """Index of the wearer turn `t` falls in (the last speech start at or before it; -1 before the first)."""
    n = -1
    for i, s in enumerate(starts):
        if s <= t:
            n = i
        else:
            break
    return n


def _content_sends(recs: List[Record]) -> List[Record]:
    return [r for r in recs if r.ev == "card_sent" and r.data.get("ok") is not False]


def _speech_frames(recs: List[Record]) -> List[Dict[str, Any]]:
    """Frames built from Aster's speech: spoken cards (S1), remainder cards (S7), spoken-number cards (S8)."""
    out: List[Dict[str, Any]] = []
    sends = _content_sends(recs)
    for r in recs:
        kind = None
        if r.ev == "spoken_card" and r.data.get("sent") is True:
            kind = "spoken_card"
        elif r.ev == "reply_remainder_card" and r.data.get("sent") is True:
            kind = "remainder_card"
        elif r.ev == "card_fallback" and r.data.get("built") is True and r.data.get("source") == "spokenNumber":
            kind = "spoken_number"
        if kind is None:
            continue
        # The frame that went up for it: the last content send at or just before the event (same task).
        frame = None
        for s in reversed(sends):
            if s.t <= r.t + 50 * NS_PER_MS and r.t - s.t <= 1000 * NS_PER_MS and s.data.get("why") == "content":
                frame = s.data.get("frame_id")
                break
        out.append({"kind": kind, "wall": r.wall, "t": r.t, "frame_id": frame})
    return out


def _picture_views(recs: List[Record]) -> List[Dict[str, Any]]:
    """Picture views from `card_sent` (photo != none): a new view per new (frame, text) content send; the other
    sends of that frame are counted against the view on the lens."""
    views: List[Dict[str, Any]] = []
    current: Dict[str, Dict[str, Any]] = {}
    for r in _content_sends(recs):
        photo = r.data.get("photo")
        if photo in (None, "none"):
            continue
        fid, why, h = r.data.get("frame_id"), r.data.get("why"), r.data.get("text_hash")
        view = current.get(fid)
        if view is None or (why == "content" and h != view["text_hash"]):
            view = {"frame_id": fid, "text_hash": h, "t": r.t, "wall": r.wall, "sends": 0, "whys": []}
            views.append(view)
            current[fid] = view
        view["sends"] += 1
        view["whys"].append(why)
    return views


def _m4_picture_views(recs: List[Record]) -> Dict[str, Any]:
    """M4 logs: P1's `picture_view` (with `image_sends`) per (frame, level, index); the max count per view."""
    by: Dict[Tuple[Any, Any, Any], int] = {}
    for r in evs(recs, "picture_view"):
        if "image_sends" not in r.data:
            continue
        key = (r.data.get("frame_id"), r.data.get("level"), r.data.get("index"))
        by[key] = max(by.get(key, 0), int(r.data.get("image_sends") or 0))
    ms = [float(r.data["ms"]) for r in evs(recs, "picture_view")
          if "image_sends" in r.data and isinstance(r.data.get("ms"), (int, float))]
    return {"views": len(by), "max_image_sends": max(by.values()) if by else None,
            "over_limit": sum(1 for v in by.values() if v > M4_MAX_IMAGE_SENDS_PER_VIEW),
            "send_ms": summarize(ms)} if by else {}


def _pictures_replay(recs: List[Record], starts: List[int]) -> Dict[str, Any]:
    """Recorded picture order vs the M4 double-next guard (SPEC §4.5): a model `show_image next/again` in the same
    wearer turn as a phone "next" / "back" is dropped; the phone's page stays."""
    phone_turns: Dict[int, Record] = {}
    for r in evs(recs, "conv_voice_command"):
        if r.data.get("command") in ("next", "back", "prev"):
            phone_turns[_turn_of(starts, r.t)] = r
    recorded: List[Dict[str, Any]] = []
    m4: List[Dict[str, Any]] = []
    dropped = 0
    dropped_t: List[int] = []
    for r in evs(recs, "picture_tool"):
        if r.data.get("ok") is not True:
            continue
        action, index, of = r.data.get("action"), r.data.get("index"), r.data.get("of")
        turn = _turn_of(starts, r.t)
        phone = phone_turns.get(turn)
        if phone is not None and phone.t < r.t and action in ("next", "again"):
            # The phone paged first (recorded as a content send of the shown card); M4 keeps that page.
            recorded.append({"by": "phone", "wall": phone.wall, "index": (m4[-1]["index"] + 1) if m4 else None})
            recorded.append({"by": "model", "wall": r.wall, "index": index, "of": of})
            if m4:
                m4.append({"by": "phone", "wall": phone.wall, "index": min(m4[-1]["index"] + 1, of or 99), "of": of})
            dropped += 1
            dropped_t.append(r.t)
            continue
        recorded.append({"by": "model", "wall": r.wall, "index": index, "of": of})
        m4.append({"by": "model", "wall": r.wall, "index": index, "of": of})
    return {"recorded": recorded, "m4": m4, "model_moves_dropped": dropped,
            "m4_indices": [p["index"] for p in m4], "dropped_t": dropped_t}


def _sibling_replay(recs: List[Record]) -> List[Dict[str, Any]]:
    """Quick checks one response started together (`quick_start.group` 1, 2, 3 within 1 s): recorded refusals
    (`quick_too_soon`) vs the M4 sibling admission (<= 3 calls sharing one `group_key` within 1 s)."""
    refused = {r.data.get("call_id") for r in evs(recs, "quick_result") if r.data.get("error") == "quick_too_soon"}
    groups: List[Dict[str, Any]] = []
    for r in evs(recs, "quick_start"):
        g = r.data.get("group")
        if g == 1 or not groups or not isinstance(g, int):
            groups.append({"lead": r, "members": [r]})
        else:
            groups[-1]["members"].append(r)
    out: List[Dict[str, Any]] = []
    for grp in groups:
        members = grp["members"]
        if len(members) < 2:
            continue
        lead = grp["lead"]
        admitted = [m for i, m in enumerate(members)
                    if i < M4_GROUP_MAX_CALLS and _secs(lead, m) <= M4_GROUP_WINDOW_S]
        recorded_ok = [m for m in members if m.data.get("call_id") not in refused]
        out.append({"wall": lead.wall, "calls": len(members), "recorded_refused": len(members) - len(recorded_ok),
                    "m4_admitted": len(admitted),
                    # Every admitted sibling's row, IF each one answers (the replay cannot know a refused call's result).
                    "m4_comparison_rows_if_answered": len(admitted)})
    return out


def _chat_turn_replay(recs: List[Record], speech: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Each recorded spoken card is a chat answer with no tool card of its own. Under M4 it is never drawn; the lens
    shows the turn's `points` card (if the model sends one) or the card already up while it is fresh (< 60 s),
    else the dashboard. Never an older card."""
    speech_ids = {s["frame_id"] for s in speech if s["frame_id"]}
    answers = [r for r in _content_sends(recs)
               if r.data.get("why") == "content" and r.data.get("frame_id") not in speech_ids
               and str(r.data.get("kind") or r.data.get("card") or "") in M4_ANSWER_KINDS]
    out: List[Dict[str, Any]] = []
    for s in speech:
        if s["kind"] != "spoken_card":
            continue
        before = [a for a in answers if a.t <= s["t"]]
        last = before[-1] if before else None
        age = (s["t"] - last.t) / 1e9 if last else None
        decision = "keep" if age is not None and age < M4_CARD_FRESH_S else "points_or_dashboard"
        out.append({"wall": s["wall"], "last_tool_card_age_s": None if age is None else round(age, 1),
                    "last_tool_card_kind": (last.data.get("kind") if last else None), "m4": decision})
    return out


def visuals_metrics(run: Run) -> Dict[str, Any]:
    recs = sorted(run.records, key=lambda r: r.t)
    starts = _turn_starts(recs)
    speech = _speech_frames(recs)
    views = _picture_views(recs)
    events: Dict[str, int] = {}
    for name in M4_EVENTS:
        n = len(evs(recs, name))
        if n:
            events[name] = n
    screens: Dict[str, int] = defaultdict(int)
    for r in _content_sends(recs):
        if r.data.get("why") == "content" and r.data.get("v2_screen"):
            screens[str(r.data["v2_screen"])] += 1
    recorded = {
        "speech_frames": len(speech),
        "speech_frame_kinds": dict(sorted({k: sum(1 for s in speech if s["kind"] == k)
                                           for k in {s["kind"] for s in speech}}.items())),
        "picture_views": [{"wall": v["wall"], "frame_id": v["frame_id"], "image_sends": v["sends"], "whys": v["whys"]}
                          for v in views],
        "quick_too_soon": sum(1 for r in evs(recs, "quick_result") if r.data.get("error") == "quick_too_soon"),
        "content_screens": dict(sorted(screens.items())),
        "m4_events": events,
        "m4_picture_views": _m4_picture_views(recs),
    }
    pictures = _pictures_replay(recs, starts)
    m4_views = []
    dropped_t = pictures.pop("dropped_t")
    for v in views:
        # A view the dropped model move put up (sent within 0.5 s of it) never exists under M4.
        if any(abs(v["t"] - t) / 1e9 < 0.5 for t in dropped_t):
            continue
        kept = [w for w in v["whys"] if w not in M4_FROZEN_RAIL_WHYS]
        m4_views.append({"wall": v["wall"], "recorded_sends": v["sends"], "m4_image_sends": max(1, len(kept))})
    chat = _chat_turn_replay(recs, speech)
    replay = {
        "speech_frames": {"recorded": len(speech), "m4_default_flags": 0,
                          "rule": "flagSpokenCards off: spoken card, remainder and spoken-number cards are not built"},
        "pictures": pictures,
        "picture_views": m4_views,
        "siblings": _sibling_replay(recs),
        "chat_turns": chat,
    }
    checks = {
        "no_speech_frames": True,
        "pictures_in_order": pictures["m4_indices"] == sorted(pictures["m4_indices"])
                             and len(set(pictures["m4_indices"])) == len(pictures["m4_indices"]) if pictures["m4"] else None,
        "image_sends_per_view_le_2": all(v["m4_image_sends"] <= M4_MAX_IMAGE_SENDS_PER_VIEW for v in m4_views)
                                     if m4_views else None,
        "siblings_compared": all(g["m4_comparison_rows_if_answered"] >= 2 for g in replay["siblings"])
                             if replay["siblings"] else None,
        "no_stale_card_kept": all(not (c["m4"] == "keep" and (c["last_tool_card_age_s"] or 0) >= M4_CARD_FRESH_S)
                                  for c in chat) if chat else None,
    }
    logged = bool(speech or views or events or replay["siblings"] or pictures["m4"])
    return {"logged": logged, "recorded": recorded, "m4_replay": replay, "checks": checks}


def render_visuals(m: Dict[str, Any]) -> List[str]:
    out = ["  --- Patch M4 visuals (recorded events + M4 decision replay; decisions, not the model; not glasses proof)"]
    rec = m["recorded"]
    out.append(f"      recorded speech-derived frames: {rec['speech_frames']} {json.dumps(rec['speech_frame_kinds'])}")
    out.append(f"      recorded picture views: " + json.dumps([(v['wall'][11:19], v['image_sends']) for v in rec['picture_views']]))
    out.append(f"      recorded quick_too_soon: {rec['quick_too_soon']}; content screens: {json.dumps(rec['content_screens'])}")
    if rec["m4_events"]:
        out.append(f"      M4 events: {json.dumps(rec['m4_events'], sort_keys=True)}")
    if rec["m4_picture_views"]:
        out.append(f"      M4 picture views: {json.dumps(rec['m4_picture_views'], sort_keys=True, default=str)}")
    rp = m["m4_replay"]
    out.append(f"      replay speech frames: {rp['speech_frames']['recorded']} -> {rp['speech_frames']['m4_default_flags']}")
    out.append(f"      replay pictures (index order): {rp['pictures']['m4_indices']}"
               f" (model moves dropped: {rp['pictures']['model_moves_dropped']})")
    out.append("      replay picture views (recorded -> M4 image sends): "
               + json.dumps([(v['wall'][11:19], v['recorded_sends'], v['m4_image_sends']) for v in rp['picture_views']]))
    out.append("      replay siblings (calls, refused -> admitted): "
               + json.dumps([(g['wall'][11:19], g['calls'], g['recorded_refused'], g['m4_admitted']) for g in rp['siblings']]))
    out.append("      replay chat turns (age of the tool card on the lens -> M4): "
               + json.dumps([(c['wall'][11:19], c['last_tool_card_age_s'], c['m4']) for c in rp['chat_turns']]))
    for k, v in m["checks"].items():
        out.append(f"      {({True: 'ok ', False: 'NO ', None: '-- '})[v]} {k}")
    return out


def load_quick_visual_backend(backend_dir: Optional[str] = None):
    """Imports `derive_quick_visual` from the backend next to this tool (standard library only, no network)."""
    here = os.path.dirname(os.path.abspath(__file__))
    path = backend_dir or os.path.join(os.path.dirname(here), "backend")
    if path not in sys.path:
        sys.path.insert(0, path)
    import ai_backend  # noqa: E402  (the backend's own module)
    return ai_backend.derive_quick_visual


def quick_visuals_report(fixture_path: str, derive=None) -> Dict[str, Any]:
    """SPEC test 16: each fixture row's quick result through the server derivation vs the listed M4 type. Rows
    marked `side: phone` (picture, phone weather, camera) are not quick derivations; they are listed, not run."""
    with open(fixture_path, encoding="utf-8") as handle:
        fixture = json.load(handle)
    derive = derive or load_quick_visual_backend()
    rows = []
    for row in fixture["rows"]:
        if row.get("side") == "phone":
            rows.append({"at": row["at"], "expected": row["expected"], "got": None, "ran": False,
                         "ok": None, "note": row.get("note", "phone side")})
            continue
        visual = derive(row["result"])
        got = (visual or {}).get("kind")
        rows.append({"at": row["at"], "expected": row["expected"], "got": got, "ran": True, "ok": got == row["expected"]})
    matched = sum(1 for r in rows if r["ok"])
    return {"source": fixture.get("source"), "note": fixture.get("note"), "rows": rows, "matched": matched,
            "derivation_rows": sum(1 for r in rows if r["ran"]), "total_rows": len(rows),
            "need": fixture.get("need", 10), "pass": matched >= fixture.get("need", 10)}


def render_quick_visuals(q: Dict[str, Any]) -> str:
    out = [f"=== M4 quick derivation (SPEC test 16): {q['matched']} of {q['total_rows']} rows get the listed type"
           f" ({q['derivation_rows']} derivation rows run; need >= {q['need']}): {'PASS' if q['pass'] else 'FAIL'}"]
    if q.get("note"):
        out.append(f"    {q['note']}")
    for r in q["rows"]:
        mark = {True: "ok ", False: "NO ", None: "-- "}[r["ok"]]
        out.append(f"    {mark} {r['at']}  expected {r['expected']:<10} got {r['got'] if r['ran'] else '(' + r['note'] + ')'}")
    return "\n".join(out)


def analyze(runs: List[Run], opts: argparse.Namespace) -> Dict[str, Any]:
    report: Dict[str, Any] = {"runs": [], "latency_by_cfg_vad": {}, "note": END_TO_END_NOTE}
    pooled: Dict[Tuple[str, str], Dict[str, List[float]]] = defaultdict(lambda: defaultdict(list))
    for run in runs:
        items = [checker(run, opts) for checker in CHECKERS]
        verdicts = [{"step": r.step, "verdict": r.data.get("verdict"), "value": r.data.get("value")}
                    for r in evs(run.records, "verdict")]
        notes = [{"step": r.step, "text": r.data.get("text")} for r in evs(run.records, "operator_note")]
        report["runs"].append({
            "run": run.run_id, "source": run.source, "auto": run.is_auto, "records": len(run.records),
            "bad_lines": run.bad_lines, "header": run.header,
            "items": [i.to_json() for i in items], "verdicts": verdicts, "notes": notes,
            "hardware": analyze_hardware(run, opts),
            "lifecycle": lifecycle_report(run),
            "build_a": build_a_metrics(run),
            "renewal": renewal_metrics(run),
            "m2": m2_metrics(run),
        })
        if getattr(opts, "visuals", False):
            report["runs"][-1]["visuals"] = visuals_metrics(run)
        # Latency pooled per (cfg, vad); split records by their stamped cfg.
        by_cfg: Dict[str, List[Record]] = defaultdict(list)
        for r in run.records:
            by_cfg[r.cfg if r.cfg not in ("-", "") else str(run.header.get("audioConfig") or "?")].append(r)
        for cfg, recs in by_cfg.items():
            for k, v in latency_metrics(run, recs, opts).items():
                pooled[(cfg, run.vad)][k].extend(v)
    for (cfg, vad), metrics in sorted(pooled.items()):
        report["latency_by_cfg_vad"][f"{cfg} x {vad}"] = {k: summarize(v) for k, v in metrics.items()}
    if opts.acoustic:
        report["acoustic"] = load_acoustic(opts.acoustic)
    return report


def fmt_ms(v: Optional[float]) -> str:
    return "-" if v is None else f"{v:.0f}"


def render_text(report: Dict[str, Any]) -> str:
    out: List[str] = []
    for run in report["runs"]:
        h = run["header"]
        kind = " (automatic boot log)" if run["auto"] else ""
        out.append(f"=== run {run['run']}{kind} [{run['source']}] records={run['records']} bad_lines={run['bad_lines']}")
        out.append(f"    phone={h.get('phoneModel', '?')} os={h.get('osVersion', '?')} app={h.get('appVersion', '?')}"
                   f"({h.get('appBuild', '?')}) dat={h.get('datSdkVersion', '?')} webrtc={h.get('webrtcVersion', '?')}")
        out.append(f"    cfg={h.get('audioConfig', '?')} model={h.get('model', '?')} vad={h.get('vad', '?')}"
                   f" vpio={h.get('voiceProcessing', '?')} metaAI={h.get('metaAIAppVersion') or '?'}"
                   f" firmware={h.get('glassesFirmware') or '?'} glassesDAT={h.get('datGlassesAppVersion') or '?'}")
        if run.get("lifecycle", {}).get("creates") or run.get("lifecycle", {}).get("display_starts"):
            out.extend(render_lifecycle(run["lifecycle"]))
        if run.get("build_a", {}).get("results") or (not run["auto"] and run.get("records", 0) > 1):
            out.extend(render_build_a(run["build_a"]))
        if run.get("renewal", {}).get("logged"):
            out.extend(render_renewal(run["renewal"]))
        if run.get("m2", {}).get("logged"):
            out.extend(render_m2(run["m2"]))
        if run.get("visuals", {}).get("logged"):
            out.extend(render_visuals(run["visuals"]))
        if run["auto"]:
            continue
        for item in run["items"]:
            out.append(f"  [{item['status']:<12}] item {item['item']}: {item['title']}"
                       + (f"  FLAGS: {', '.join(item['flags'])}" if item["flags"] else ""))
            if item["status"] == "NOT RUN":
                continue
            for c in item["checks"]:
                mark = {True: "ok ", False: "NO ", None: "?? "}[c["ok"]]
                req = "" if c["required"] else " (info)"
                out.append(f"      {mark} {c['name']}{req}: {c['detail']}")
            for k, v in item["metrics"].items():
                if isinstance(v, dict) and "n" in v:
                    if v["n"]:
                        out.append(f"      {k}: median {fmt_ms(v['median_ms'])} ms, p90 {fmt_ms(v['p90_ms'])} ms, n={v['n']}")
                elif v is not None and v != {}:
                    out.append(f"      {k}: {json.dumps(v, sort_keys=True)}")
        out.extend(render_hardware(run["hardware"]))
        if run["notes"]:
            out.append("  operator notes:")
            for n in run["notes"]:
                out.append(f"      [{n['step']}] {n['text']}")
    out.append("")
    out.append("=== latency by cfg x vad (software clocks; ms)")
    for group, metrics in report["latency_by_cfg_vad"].items():
        rows = [(k, v) for k, v in metrics.items() if v["n"]]
        if not rows:
            continue
        out.append(f"  {group}")
        for k, v in rows:
            out.append(f"      {k:<50} median {fmt_ms(v['median_ms']):>6}  p90 {fmt_ms(v['p90_ms']):>6}  n={v['n']}")
    if "acoustic" in report:
        a = report["acoustic"]["eos_to_audible_reply_ms"]
        out.append("")
        out.append("=== acoustic ground truth (end-to-end; from the external recording)")
        out.append(f"      eos_to_audible_reply_ms  median {fmt_ms(a['median_ms'])}  p90 {fmt_ms(a['p90_ms'])}  n={a['n']}"
                   f"  chirps={len(report['acoustic']['chirps'])}")
    out.append("")
    out.append("NOTE: " + END_TO_END_NOTE)
    out.append("NOTE: PASS = expected software events + operator verdicts were logged. It is evidence, not proof.")
    return "\n".join(out)


def render_hardware(hw: Dict[str, Any]) -> List[str]:
    """Lens-experience tests and gates that ran; NOT RUN ones are listed on one line."""
    out: List[str] = []
    ran = [t for t in hw["tests"] + hw["gates"] if t["status"] != "NOT RUN"]
    if not ran:
        return out
    out.append("  --- lens experience (LENS_EXPERIENCE.md section 13; nothing here is proof by itself)")
    for t in ran:
        out.append(f"  [{t['status']:<12}] {t['test']}: {t['title']}")
        for c in t["checks"]:
            mark = {True: "ok ", False: "NO ", None: "?? "}[c["ok"]]
            out.append(f"      {mark} {c['name']}{'' if c['required'] else ' (info)'}: {c['detail']}")
        for k, v in t["facts"].items():
            out.append(f"      fact {k}: {'not shown' if v is None else ('proven' if v else 'refuted')}")
        for k, v in t["metrics"].items():
            if isinstance(v, dict) and "n" in v:
                if v["n"]:
                    out.append(f"      {k}: median {fmt_ms(v['median_ms'])} ms, p90 {fmt_ms(v['p90_ms'])} ms, n={v['n']}")
            elif v not in (None, {}, []):
                out.append(f"      {k}: {json.dumps(v, sort_keys=True, default=str)}")
    not_run = [t["test"] for t in hw["tests"] + hw["gates"] if t["status"] == "NOT RUN"]
    if not_run:
        out.append(f"  not run: {', '.join(not_run)}")
    m = hw["experience_metrics"]
    rate = m["card_only_response"]["rate"]
    out.append(f"  metrics: card_only_response {('-' if rate is None else f'{rate:.0%}')} "
               f"({m['card_only_response']['count']}/{m['card_only_response']['carded_turns']} carded turns, target < 5%); "
               f"card after first audio p50 {fmt_ms(m['card_after_first_audio_ms']['median_ms'])} ms; "
               f"earcon self-interruptions {m['earcon_self_interruptions']}; card_read_aloud {m['card_read_aloud']}")
    return out


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("files", nargs="*", help="ProbeLog JSONL files")
    parser.add_argument("--acoustic", help="CSV of acoustic labels (kind,t_s)")
    parser.add_argument("--json", action="store_true", help="emit JSON instead of text")
    parser.add_argument("--level-threshold", type=float, default=0.02,
                        help="RMS (0..1) above which audio counts as present (default 0.02)")
    parser.add_argument("--seen-window-s", type=float, default=10.0,
                        help="max seconds from card send to Seen click (default 10)")
    parser.add_argument("--visuals", action="store_true",
                        help="Patch M4: speech-derived frames, picture views, siblings and chat turns, recorded and "
                             "replayed through the M4 decisions (SPEC test 15)")
    parser.add_argument("--visuals-quick", metavar="FIXTURE",
                        help="Patch M4: quick results of FIXTURE through the backend derivation (SPEC test 16)")
    opts = parser.parse_args(argv)
    if opts.visuals_quick:
        q = quick_visuals_report(opts.visuals_quick)
        if opts.json:
            json.dump(q, sys.stdout, indent=2, sort_keys=True, default=str)
            print()
        else:
            print(render_quick_visuals(q))
        if not opts.files:
            return 0 if q["pass"] else 2
    if not opts.files:
        parser.error("no ProbeLog files given")
    runs = load_runs(opts.files)
    if not runs:
        print("no records found", file=sys.stderr)
        return 1
    report = analyze(runs, opts)
    if opts.json:
        json.dump(report, sys.stdout, indent=2, sort_keys=True, default=str)
        print()
    else:
        print(render_text(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
