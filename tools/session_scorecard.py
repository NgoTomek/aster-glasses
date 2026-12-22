#!/usr/bin/env python3
"""Session scorecard: one plain-language reliability card per real Aster session on the phone.

Usage:
    python3 tools/session_scorecard.py                 # pull from the phone if connected, else score saved pulls
    python3 tools/session_scorecard.py --no-pull       # score what is already in the devicelogs folder
    python3 tools/session_scorecard.py --last 5 --json # also print the JSON
    python3 tools/session_scorecard.py --files a.jsonl b.jsonl --crash x.ips --no-history

What it does:
  1. Pull (optional). `xcrun devicectl device copy from` copies the app container's Documents
     (ProbeLog boot files in Documents/probe) and every AsterPocket*.ips crash report (domain
     systemCrashLogs) into ~/Library/Caches/aster-work/devicelogs/<stamp>/. If the phone is not
     connected it says so and scores the folders that are already there.
  2. Score. Every ProbeLog file (one per app launch; `boot-xxxxxxxx`) found under the devicelogs
     folder is read once (the newest/largest copy wins when several pulls hold the same file). A
     "session" is one app launch with at least --min-talk-s seconds of conversation.
  3. Report. A compact table + per-session details, optional JSON, and one line per newly scored
     session appended to ~/Library/Caches/aster-work/scorecards/history.jsonl keyed by app build.

Definitions (all from the phone's own log; software events, not proof of what the glasses did):
  conversation time  time (mono_ns, pauses while the phone sleeps) with conv_state in a live state
                     (connecting, reconnecting, listening, hearing, thinking, speaking, working, looking).
                     paused / standby / off / ended / offline / recording are not conversation time.
  lens up            lens_availability state `available` or `cardsOff` (the display is up).
  lens loss          lens goes from up to lost(...) (or to anything during live talk); cause = nearest
                     lens_loss_cause (else lens_lost.cause, else the state) within +-3 s; recovery = talk time
                     until the lens is up again (paused time is not counted); a loss still open when the conversation ends (pause keeps it
                     open) is "never came back". "lens down during talk" splits all not-up talk time by the
                     loss cause in effect (or the lens state), so a lens that never came up is visible too.
  unexpected mic close  mic_gate open:false whose reason is NOT the wearer's own pause/stop
                     (userPause, voicePause, or `ended` by a wearer end: userPhone/userVoice/folded/...).
                     doff, interruption, systemPause, windowExpired, micLost and app-side ends count.
  crash              an AsterPocket .ips report; matched to the boot whose first record is within
                     [procLaunch - 15 s, captureTime]; top Aster frame = first faulting-thread frame in
                     an AsterPocket image (symbol from the report, else atos on a matching binary).
  first audio        conv_first_audio.eos_to_first_audio_ms (end of the wearer's speech as the server
                     saw it -> first output audio event; not acoustic end-to-end).
  quick search       quick_result.ms (phone round trip); failures = ok:false by error code.
  history (s1023)    session starts (conv_connected) against recent_context_item (RECENT CONVERSATION at every new
                     Realtime session): items sent, renewals whose item carried this conversation (current_turns > 0),
                     cold starts that carried an earlier conversation (conversations >= 1), refreshes after a delete /
                     forget, and recall tool_result ok. Reported only; not a target. An s1023 or later build logs an
                     item at every session start, so a launch that shows it is such a build (an S1023_EVENTS event;
                     journal_state is logged at every launch) and has session starts but no item is reported as a
                     REGRESSION, not as "a build before s1023".
  lens held          (s1023 L2) talk time while the app held a lens create (dat_create_held held -> released /
                     cleared) or a display start (lens_display_start_held -> lens_display_gate open / cleared)
                     because Aster was in the background on an unlocked phone. It is lens-down time (labelled
                     `phone_in_use`), so a minute of phone use fails the 95 % target by design. "held while locked"
                     is held time more than 5 s after a lock notice (app_lifecycle protected_data_unavailable, not yet
                     followed by protected_data_available): the gate should have let it go, so it should be 0.
  leave (wave 2)     leave-now's cards and phone alerts (docs/wave2/leave-now-design.md section 9), counted from its
                     own leave_card and leave_notice events (codes and counts only). Cards: those that went up, by
                     path (conversation, asked; idle once L14 adds the resting card) and kind; at a proactive send,
                     whether he was clearly engaged and whether the phone alert was kept (critique A1: the lens card
                     replaces the alert only when he is engaged); cards not sent, by reason; the asked card's in-place
                     update; waits, by why; cards left to the phone; how cards left the lens (a "done" that counted is
                     his dismiss). Alerts: scheduled, updated, posted at once, cancelled, taken out of Notification
                     Center and failed, how many of those set were silent, and the notification permission. These are
                     what the app asked for, not what he saw: an alert fires on the phone's own clock. Reported only,
                     never a target. Nothing is printed for a launch with no leave event.
  build              version(build)-uuid8@MMDDTHHMM: the header's buildUUID (else a matched crash's slice_uuid) and
                     its buildDate. A Debug build's UUID is its debug-dylib stub's (the same for every Debug build),
                     so the date tells builds apart (a heuristic: the stub's mtime).

Targets (PASS / FAIL, or NO DATA when the session has nothing to judge):
  0 crashes · lens up >= 95 % of conversation time · 0 unexpected mic closes · first audio p50 <= 1.5 s

Never prints private text: only event names, enum-like codes, counts and timings.
Standard library only (Python 3.9+).
"""

from __future__ import annotations

import argparse
import datetime as _dt
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Sequence, Tuple

WORK = Path.home() / "Library" / "Caches" / "aster-work"
DEVICELOGS = WORK / "devicelogs"
HISTORY = WORK / "scorecards" / "history.jsonl"
DEVICE_ID = "B7C5D82A-3D60-525E-A15D-B4C869C2A893"
BUNDLE_ID = "app.aster.pocket"
DEFAULT_SYMBOL_PATHS = [WORK / "release-patch-m5-ka" / "AsterPocket.app"]

NOT_LIVE_STATES = {"off", "ended", "offline", "standby", "paused", "recording", "idle", ""}
LENS_UP_STATES = {"available", "cardsOff"}
EXPECTED_MIC_REASONS = {"userPause", "voicePause"}
WEARER_END_REASONS = {"userPhone", "userVoice", "glassesTapHold", "glassesStopped", "folded", "doffLong",
                      "userPinch", "userLens", "userBand"}
NEAR_S = 3.0
# s1023 CR-6 / CR-9: the app asks a held lens again 4 s after the lock notice; held time later than this after a
# pending lock notice is a wrong hold.
LOCKED_HOLD_GRACE_S = 5.0
# s1023 history (review finding tests-tools#0): events only s1023 and later builds log. `journal_state` is logged once at
# every launch (AppModel.init -> wireJournal, journal on or off), so it marks an s1023 build even when the session-start
# wiring is lost. The build key cannot: every build is "0.1.0 (1)", a Debug build's UUID is its stub's, and buildDate (the
# stub's mtime) is a heuristic that a fresh build of older code would pass too.
S1023_EVENTS = frozenset({"journal_state", "recent_context_item", "recent_ask"})

TARGET_LENS_PCT = 95.0
TARGET_FIRST_AUDIO_P50_S = 1.5


# ----------------------------------------------------------------------------- small helpers

def percentile(values: Sequence[float], q: float) -> Optional[float]:
    """Linear-interpolated percentile (q in 0..100); None for no values."""
    xs = sorted(v for v in values if v is not None)
    if not xs:
        return None
    if len(xs) == 1:
        return float(xs[0])
    pos = (len(xs) - 1) * q / 100.0
    lo = int(pos)
    hi = min(lo + 1, len(xs) - 1)
    return float(xs[lo] + (xs[hi] - xs[lo]) * (pos - lo))


def parse_time(text: Optional[str]) -> Optional[_dt.datetime]:
    """ProbeLog `wall` (2026-10-02T13:48:32.157Z) or .ips time (2026-10-02 14:50:48.9202 +0100) -> aware UTC."""
    if not text:
        return None
    s = text.strip()
    m = re.match(r"^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})(?:\.(\d+))?\s*(Z|[+-]\d{2}:?\d{2})?$", s)
    if not m:
        return None
    date, clock, frac, tz = m.groups()
    micro = int((frac or "0")[:6].ljust(6, "0"))
    base = _dt.datetime.strptime(f"{date} {clock}", "%Y-%m-%d %H:%M:%S").replace(microsecond=micro)
    if tz in (None, "Z"):
        offset = _dt.timedelta(0)
    else:
        sign = 1 if tz[0] == "+" else -1
        digits = tz[1:].replace(":", "")
        offset = sign * _dt.timedelta(hours=int(digits[:2]), minutes=int(digits[2:]))
    return (base - offset).replace(tzinfo=_dt.timezone.utc)


def state_base(state: Any) -> str:
    return str(state or "").split("(", 1)[0]


def fmt_s(value: Optional[float], digits: int = 2) -> str:
    return "-" if value is None else f"{value:.{digits}f}s"


def fmt_dur(seconds: float) -> str:
    seconds = int(round(seconds))
    if seconds < 60:
        return f"{seconds}s"
    if seconds < 3600:
        return f"{seconds // 60}m{seconds % 60:02d}s"
    return f"{seconds // 3600}h{(seconds % 3600) // 60:02d}m"


def top(counter: Dict[str, int], n: int = 4) -> str:
    items = sorted(counter.items(), key=lambda kv: (-kv[1], kv[0]))[:n]
    return ", ".join(f"{k} {v}" for k, v in items) if items else "none"


# ----------------------------------------------------------------------------- reading logs

def read_jsonl(path: Path) -> Tuple[List[Dict[str, Any]], int]:
    rows: List[Dict[str, Any]] = []
    bad = 0
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except ValueError:
                bad += 1  # a boot file cut mid-write by a crash ends with a partial line
                continue
            if isinstance(row, dict) and "ev" in row and "mono_ns" in row:
                rows.append(row)
            else:
                bad += 1
    return rows, bad


def discover_logs(roots: Iterable[Path]) -> List[Path]:
    """Every ProbeLog file under the roots, one per basename (the largest copy wins)."""
    best: Dict[str, Path] = {}
    for root in roots:
        if root.is_file() and root.suffix == ".jsonl":
            candidates = [root]
        elif root.is_dir():
            candidates = [p for p in root.rglob("probe-*.jsonl") if p.is_file()]
        else:
            continue
        for p in candidates:
            prev = best.get(p.name)
            if prev is None or p.stat().st_size > prev.stat().st_size:
                best[p.name] = p
    return [best[k] for k in sorted(best)]


def discover_crashes(roots: Iterable[Path]) -> List[Path]:
    best: Dict[str, Path] = {}
    for root in roots:
        if root.is_file() and root.suffix == ".ips":
            candidates = [root]
        elif root.is_dir():
            candidates = [p for p in root.rglob("AsterPocket*.ips") if p.is_file()]
        else:
            continue
        for p in candidates:
            best.setdefault(p.name, p)
    return [best[k] for k in sorted(best)]


# ----------------------------------------------------------------------------- crashes

class Symbolicator:
    """Best effort: atos against a local AsterPocket binary / dSYM whose LC_UUID matches the report."""

    def __init__(self, paths: Sequence[Path], runner: Callable[..., Any] = subprocess.run):
        self.paths = [Path(p) for p in paths]
        self.runner = runner
        self._by_uuid: Optional[Dict[str, Path]] = None

    def _index(self) -> Dict[str, Path]:
        if self._by_uuid is not None:
            return self._by_uuid
        found: Dict[str, Path] = {}
        if shutil.which("dwarfdump"):
            for base in self.paths:
                if not base.exists():
                    continue
                files = [base] if base.is_file() else [p for p in base.rglob("*")
                                                       if p.is_file() and p.name.startswith("AsterPocket")
                                                       and p.suffix in ("", ".dylib")]
                for f in files:
                    try:
                        out = self.runner(["dwarfdump", "--uuid", str(f)], capture_output=True, text=True, timeout=20)
                    except Exception:
                        continue
                    for m in re.finditer(r"UUID: ([0-9A-Fa-f-]{36}) \(arm64\)", out.stdout or ""):
                        found[m.group(1).lower()] = f
        self._by_uuid = found
        return found

    def symbol(self, image: Dict[str, Any], offset: int) -> Optional[str]:
        uuid = str(image.get("uuid", "")).lower()
        binary = self._index().get(uuid)
        if not binary or not shutil.which("atos"):
            return None
        base = int(image.get("base", 0))
        try:
            out = self.runner(["atos", "-o", str(binary), "-arch", "arm64", "-l", hex(base), hex(base + offset)],
                              capture_output=True, text=True, timeout=20)
        except Exception:
            return None
        text = (out.stdout or "").strip()
        return text if text and not text.startswith("0x") else None


def read_crash(path: Path, symbolicator: Optional[Symbolicator] = None) -> Optional[Dict[str, Any]]:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
        head, _, body = text.partition("\n")
        meta = json.loads(head)
        report = json.loads(body)
    except (OSError, ValueError):
        return None
    images = report.get("usedImages") or []
    threads = report.get("threads") or []
    fault_index = report.get("faultingThread", 0)
    frames = threads[fault_index].get("frames", []) if 0 <= fault_index < len(threads) else []
    top_frame = None
    for depth, frame in enumerate(frames):
        idx = frame.get("imageIndex", -1)
        image = images[idx] if 0 <= idx < len(images) else {}
        name = str(image.get("name", ""))
        if not name.startswith("AsterPocket"):
            continue
        symbol = frame.get("symbol")
        if symbol is None and symbolicator is not None:
            symbol = symbolicator.symbol(image, int(frame.get("imageOffset", 0)))
        if symbol is None:
            symbol = f"{name}+0x{int(frame.get('imageOffset', 0)):x} (unsymbolicated)"
        elif frame.get("symbolLocation") is not None and " + " not in symbol and "(in " not in symbol:
            symbol = f"{symbol} + {frame['symbolLocation']}"
        top_frame = {"symbol": symbol, "image": name, "depth": depth}
        break
    exc = report.get("exception") or {}
    term = report.get("termination") or {}
    launch = parse_time(report.get("procLaunch"))
    capture = parse_time(report.get("captureTime")) or parse_time(meta.get("timestamp"))
    return {
        "file": path.name,
        "incident": meta.get("incident_id") or report.get("incident"),
        "slice_uuid": str(meta.get("slice_uuid") or "").lower() or None,
        "app_version": meta.get("app_version"),
        "build_version": meta.get("build_version"),
        "proc_launch": launch.isoformat() if launch else None,
        "capture_time": capture.isoformat() if capture else None,
        "exception": " ".join(x for x in [exc.get("type"), exc.get("signal")] if x) or None,
        "termination": term.get("indicator"),
        "top_aster_frame": top_frame,
        "_launch": launch,
        "_capture": capture,
    }


# ----------------------------------------------------------------------------- one boot

def load_boots(paths: Sequence[Path]) -> List[Dict[str, Any]]:
    """Reads each file; a file whose header says `rotated: true` continues the previous launch."""
    boots: List[Dict[str, Any]] = []
    for path in sorted(paths, key=lambda p: p.name):
        rows, bad = read_jsonl(path)
        if not rows:
            continue
        header_row = rows[0] if rows[0].get("ev") == "header" else None
        hdata = (header_row or {}).get("data") or {}
        if hdata.get("rotated") and boots:
            boots[-1]["rows"].extend(rows[1:])
            boots[-1]["files"].append(path.name)
            boots[-1]["bad_lines"] += bad
            continue
        boots.append({"run": rows[0].get("run") or path.stem, "files": [path.name], "path": str(path),
                      "header": hdata.get("header") if isinstance(hdata.get("header"), dict) else {},
                      "rows": rows, "bad_lines": bad})
    return boots


def _nearest(events: List[Tuple[int, str]], t: int, window_ns: int) -> Optional[str]:
    best = None
    best_d = None
    for et, value in events:
        d = abs(et - t)
        if d <= window_ns and (best_d is None or d < best_d):
            best, best_d = value, d
    return best


def build_stamp(build_date: Any) -> Optional[str]:
    """Header buildDate (2026-10-03T11:26:15Z) -> "1003T1126" (UTC), or None."""
    t = parse_time(str(build_date)) if build_date else None
    return t.strftime("%m%dT%H%M") if t else None


def _card_send_kind(error: Any) -> str:
    e = str(error or "")
    if "Timed out" in e:
        return "display_timeout"
    if "Channel disconnected" in e:
        return "channel_disconnected"
    m = re.match(r"^([a-z_]+(?::[a-z_]+)?)$", e)
    return m.group(1) if m else "other"


def score_boot(boot: Dict[str, Any], crashes: Sequence[Dict[str, Any]] = ()) -> Dict[str, Any]:
    rows = boot["rows"]
    header = boot.get("header") or {}
    t_first = rows[0]["mono_ns"]
    t_last = rows[-1]["mono_ns"]
    wall_first = parse_time(rows[0].get("wall"))
    wall_last = parse_time(rows[-1].get("wall"))

    conv_live = False
    conv_base = "off"
    paused = False
    lens_up = False
    lens_state = "not_started"
    current_cause: Optional[str] = None
    down_ns: Counter = Counter()
    last_t = t_first
    conv_ns = 0
    lens_ns = 0
    paused_ns = 0
    sessions = 0
    losses: List[Dict[str, Any]] = []
    open_loss: Optional[Dict[str, Any]] = None
    cause_events: List[Tuple[int, str]] = []
    lost_events: List[Tuple[int, str]] = []
    end_events: List[Tuple[int, str]] = []
    mic_closes: List[Tuple[int, str]] = []
    first_audio: List[float] = []
    quick_ms: List[float] = []
    quick_fail: Counter = Counter()
    quick_total = 0
    errors: Counter = Counter()
    card_fallback: Counter = Counter()
    launches = 0
    # s1023 history: RECENT CONVERSATION per session start.
    starts: Counter = Counter()
    recent: Dict[str, Any] = {"items": 0, "sent": 0, "renewals": 0, "renewals_with_current": 0, "colds": 0,
                              "colds_with_earlier": 0, "refreshes": 0, "asks": 0, "recall_ok": 0, "recall_not_ok": 0}
    s1023 = False
    # s1023 L2: lens creates / display starts the foreground gate held, and the phone's last pending lock notice.
    create_held = False
    display_held = False
    holds = 0
    held_ns = 0
    held_locked_ns = 0
    lock_notice_t: Optional[int] = None

    for row in rows:
        t = int(row["mono_ns"])
        dt = max(0, t - last_t)
        if conv_live:
            conv_ns += dt
            if open_loss is not None:
                open_loss["live_ns"] += dt
            if lens_up:
                lens_ns += dt
            elif create_held or display_held:
                down_ns["phone_in_use"] += dt
                held_ns += dt
                if lock_notice_t is not None:
                    held_locked_ns += max(0, t - max(last_t, lock_notice_t + int(LOCKED_HOLD_GRACE_S * 1e9)))
            else:
                down_ns[current_cause or lens_state] += dt
        elif paused:
            paused_ns += dt
        last_t = t
        ev = row.get("ev")
        d = row.get("data") or {}
        if ev in S1023_EVENTS:
            s1023 = True
        if ev == "conv_state":
            conv_base = state_base(d.get("to"))
            conv_live = conv_base not in NOT_LIVE_STATES
            paused = conv_base == "paused"
            if open_loss is not None and not conv_live and not paused:
                open_loss["ended_lost"] = True  # the conversation ended before the lens came back
                open_loss = None
            if not conv_live and not paused:
                create_held = display_held = False
        elif ev == "dat_create_held":
            if d.get("phase") == "held":
                create_held = True
                holds += 1
            elif d.get("phase") in ("released", "cleared"):
                create_held = False
        elif ev == "lens_display_start_held":
            display_held = True
            holds += 1
        elif ev == "lens_display_gate" and d.get("phase") in ("open", "cleared"):
            display_held = False
        elif ev == "app_lifecycle" and d.get("event") == "protected_data_unavailable":
            lock_notice_t = t
        elif ev == "app_lifecycle" and d.get("event") == "protected_data_available":
            lock_notice_t = None
        elif ev == "conv_session_start":
            sessions += 1
        elif ev == "lens_availability":
            state = str(d.get("state") or "")
            up = state in LENS_UP_STATES
            if lens_up and not up and (state.startswith("lost") or conv_live):
                open_loss = {"t": t, "state": state, "during": conv_base, "recovered_s": None, "live_ns": 0}
                losses.append(open_loss)
            elif up and not lens_up and open_loss is not None:
                open_loss["recovered_s"] = open_loss["live_ns"] / 1e9
                open_loss["recovered_clock_s"] = (t - open_loss["t"]) / 1e9
                open_loss = None
            if up:
                create_held = display_held = False
            lens_up = up
            lens_state = state or "unknown"
        elif ev == "lens_loss_cause":
            current_cause = str(d["cause"]) if d.get("cause") else None
            if d.get("cause"):
                cause_events.append((t, str(d["cause"])))
        elif ev == "lens_lost":
            if d.get("cause"):
                lost_events.append((t, str(d["cause"])))
        elif ev == "conv_session_end":
            end_events.append((t, str(d.get("reason") or "unknown")))
        elif ev == "mic_gate":
            if d.get("open") is False:
                mic_closes.append((t, str(d.get("reason") or "unknown")))
        elif ev == "conv_first_audio":
            v = d.get("eos_to_first_audio_ms")
            if isinstance(v, (int, float)):
                first_audio.append(v / 1000.0)
        elif ev == "quick_result":
            quick_total += 1
            if d.get("ok"):
                if isinstance(d.get("ms"), (int, float)):
                    quick_ms.append(d["ms"] / 1000.0)
            else:
                quick_fail[str(d.get("error") or "unknown")] += 1
        elif ev == "card_fallback":
            card_fallback[str(d.get("reason") or "none")] += 1
        elif ev == "conv_connected":
            starts[str(d.get("kind") or "unknown")] += 1
        elif ev == "recent_context_item":
            kind = str(d.get("kind") or "unknown")
            if kind == "refresh":
                recent["refreshes"] += 1
            else:
                recent["items"] += 1
                recent["sent"] += 1 if d.get("sent") else 0
                if kind == "renewal":
                    recent["renewals"] += 1
                    recent["renewals_with_current"] += 1 if (d.get("current_turns") or 0) > 0 else 0
                elif kind == "cold":
                    recent["colds"] += 1
                    recent["colds_with_earlier"] += 1 if (d.get("conversations") or 0) >= 1 else 0
        elif ev == "recent_ask":
            recent["asks"] += 1
        elif ev == "tool_result" and d.get("name") == "recall" and d.get("phase") == "reply":
            recent["recall_ok" if d.get("ok") else "recall_not_ok"] += 1
        elif ev == "app_launch":
            launches += 1
        # Error counts by code.
        if ev == "conv_start_error":
            errors[f"start:{d.get('code') or 'unknown'}"] += 1
        elif ev == "conv_rt_error":
            errors[f"realtime:{d.get('code') or 'unknown'}"] += 1
        elif ev == "rt_connect_error" and not d.get("superseded"):
            errors["rt_connect"] += 1
        elif ev == "conv_transport_lost":
            reason = str(d.get("reason") or "unknown")
            errors[f"transport_lost:{reason.split(':', 1)[0]}"] += 1
        elif ev == "conv_turn_timeout":
            errors["turn_timeout"] += 1
        elif ev == "api_response":
            status = d.get("status")
            if not (isinstance(status, int) and 200 <= status < 300):
                errors[f"api:{d.get('route') or '?'}:{status}"] += 1
        elif ev == "dat_error":
            errors[f"dat:{d.get('case') or 'unknown'}"] += 1
        elif ev == "card_send_err":
            errors[f"card_send:{_card_send_kind(d.get('error'))}"] += 1
        elif ev == "quick_result" and not d.get("ok"):
            errors[f"quick:{d.get('error') or 'unknown'}"] += 1
        elif ev == "longer_result" and not d.get("ok"):
            errors[f"longer:{d.get('error') or 'unknown'}"] += 1
        elif ev == "tool_dropped":
            errors[f"tool_dropped:{d.get('reason') or 'unknown'}"] += 1

    window = int(NEAR_S * 1e9)
    by_cause: Dict[str, Dict[str, Any]] = {}
    for loss in losses:
        cause = _nearest(cause_events, loss["t"], window) or _nearest(lost_events, loss["t"], window) or loss["state"]
        loss["cause"] = cause
        slot = by_cause.setdefault(cause, {"count": 0, "recovered": 0, "recovery_s": [], "clock_s": []})
        slot["count"] += 1
        if loss["recovered_s"] is not None:
            slot["recovered"] += 1
            slot["recovery_s"].append(loss["recovered_s"])
            slot["clock_s"].append(loss["recovered_clock_s"])
    lens_losses = {
        cause: {"count": s["count"], "recovered": s["recovered"],
                "recovery_p50_s": _r(percentile(s["recovery_s"], 50)),
                "recovery_max_s": _r(max(s["recovery_s"])) if s["recovery_s"] else None,
                "recovery_clock_p50_s": _r(percentile(s["clock_s"], 50))}
        for cause, s in sorted(by_cause.items())
    }

    unexpected: Counter = Counter()
    expected: Counter = Counter()
    for t, reason in mic_closes:
        if reason in EXPECTED_MIC_REASONS:
            expected[reason] += 1
        elif reason == "ended":
            end = _nearest(end_events, t, window) or "unknown"
            (expected if end in WEARER_END_REASONS else unexpected)[f"ended:{end}"] += 1
        else:
            unexpected[reason] += 1

    # Build identity: header fields (buildUUID since 2 Oct evening), else a matched crash's slice_uuid.
    matched = [c for c in crashes if _crash_matches(c, wall_first, wall_last)]
    uuid = str(header.get("buildUUID") or "").lower() or None
    uuid_source = "header" if uuid and uuid != "?" else None
    if not uuid_source:
        uuid = next((c["slice_uuid"] for c in matched if c.get("slice_uuid")), None)
        uuid_source = "crash" if uuid else None
    version = header.get("appVersion") or "?"
    build_no = header.get("appBuild") or "?"
    # s1023: a Debug build's UUID is its stub's (every Debug build shares it); the header's build date tells them apart.
    stamp = build_stamp(header.get("buildDate"))
    build_key = f"{version}({build_no})" + (f"-{uuid[:8]}" if uuid else "") + (f"@{stamp}" if stamp else "")

    conv_s = conv_ns / 1e9
    lens_pct = (100.0 * lens_ns / conv_ns) if conv_ns > 0 else None
    fa50 = percentile(first_audio, 50)
    card = {
        "run": boot["run"],
        "files": boot["files"],
        "started_utc": wall_first.isoformat() if wall_first else None,
        "ended_utc": wall_last.isoformat() if wall_last else None,
        "log_span_s": round((t_last - t_first) / 1e9, 1),
        "records": len(rows),
        "bad_lines": boot.get("bad_lines", 0),
        "build": {"key": build_key, "version": version, "build": build_no, "uuid": uuid, "uuid_source": uuid_source,
                  "build_date": header.get("buildDate"), "os": header.get("osVersion"), "phone": header.get("phoneModel")},
        "conversations": sessions,
        "conversation_s": round(conv_s, 1),
        "paused_s": round(paused_ns / 1e9, 1),
        "turns": len(first_audio),
        "lens_up_pct": None if lens_pct is None else round(lens_pct, 1),
        "lens_losses": lens_losses,
        "lens_down_s_by_cause": {k: round(v / 1e9, 1) for k, v in sorted(down_ns.items()) if v >= 500_000_000},
        "lens_held_s": round(held_ns / 1e9, 1),
        "lens_holds": holds,
        "lens_held_locked_s": round(held_locked_ns / 1e9, 1),
        "lens_loss_count": len(losses),
        "lens_unrecovered": sum(1 for l in losses if l["recovered_s"] is None),
        "mic_closes_unexpected": dict(unexpected),
        "mic_closes_unexpected_count": sum(unexpected.values()),
        "mic_closes_expected": dict(expected),
        "crashes": [{k: v for k, v in c.items() if not k.startswith("_")} for c in matched],
        "first_audio_s": {"n": len(first_audio), "p50": _r(fa50), "p90": _r(percentile(first_audio, 90))},
        "quick_search_s": {"n": quick_total, "ok": len(quick_ms), "p50": _r(percentile(quick_ms, 50)),
                           "p90": _r(percentile(quick_ms, 90)), "failures": dict(quick_fail)},
        "errors": dict(sorted(errors.items())),
        "card_fallback": dict(sorted(card_fallback.items())),
        "leave": score_leave(rows),  # wave 2 leave-now (L18): reported only, never a target
        # An s1023 build logs an item at every session start (flag off and off the record included), so on one every
        # session start without an item is missing; a build before s1023 logs none (missing None).
        "recent_context": dict(recent, session_starts=sum(starts.values()),
                               logged=recent["items"] + recent["refreshes"] > 0, s1023_build=s1023,
                               missing=max(0, sum(starts.values()) - recent["items"]) if s1023 else None),
    }
    card["targets"] = judge(card)
    return card


def _r(v: Optional[float]) -> Optional[float]:
    return None if v is None else round(v, 3)


def _crash_matches(crash: Dict[str, Any], wall_first: Optional[_dt.datetime], wall_last: Optional[_dt.datetime]) -> bool:
    launch, capture = crash.get("_launch"), crash.get("_capture")
    if wall_first is None or capture is None:
        return False
    lo = (launch or capture) - _dt.timedelta(seconds=15)
    if not (lo <= wall_first <= capture):
        return False
    return wall_last is None or wall_last <= capture + _dt.timedelta(seconds=30)


def judge(card: Dict[str, Any]) -> Dict[str, str]:
    live = card["conversation_s"] > 0
    lens = card["lens_up_pct"]
    fa = card["first_audio_s"]["p50"]
    return {
        "crashes": "PASS" if not card["crashes"] else "FAIL",
        "lens_up": "NO DATA" if not live or lens is None else ("PASS" if lens >= TARGET_LENS_PCT else "FAIL"),
        "mic_closes": "NO DATA" if not live else ("PASS" if card["mic_closes_unexpected_count"] == 0 else "FAIL"),
        "first_audio": "NO DATA" if fa is None else ("PASS" if fa <= TARGET_FIRST_AUDIO_P50_S else "FAIL"),
    }


def assign_crashes(cards: List[Dict[str, Any]], crashes: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Crashes no scored boot claimed (e.g. the app died before its log opened)."""
    claimed = {c["file"] for card in cards for c in card["crashes"]}
    return [{k: v for k, v in c.items() if not k.startswith("_")} for c in crashes if c["file"] not in claimed]


# ----------------------------------------------------------------------------- pull

def pull(dest_root: Path, device: str, runner: Callable[..., Any] = subprocess.run,
         stamp: Optional[str] = None) -> Tuple[Optional[Path], str]:
    """Copies Documents + AsterPocket crash reports from the phone. Returns (folder or None, message)."""
    if not shutil.which("xcrun") and runner is subprocess.run:
        return None, "xcrun not found; scoring saved pulls only"
    stamp = stamp or _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    dest = dest_root / stamp
    tmp = Path(tempfile.mkdtemp(prefix="scorecard-"))
    try:
        listing = tmp / "crashes.json"
        res = runner(["xcrun", "devicectl", "device", "info", "files", "--device", device,
                      "--domain-type", "systemCrashLogs", "--json-output", str(listing), "--quiet"],
                     capture_output=True, text=True, timeout=60)
        if getattr(res, "returncode", 1) != 0:
            return None, "phone not reachable (devicectl info files failed); scoring saved pulls only"
        (dest / "Documents").mkdir(parents=True, exist_ok=True)
        res = runner(["xcrun", "devicectl", "device", "copy", "from", "--device", device,
                      "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE_ID,
                      "--source", "Documents", "--destination", str(dest / "Documents"), "--quiet"],
                     capture_output=True, text=True, timeout=600)
        if getattr(res, "returncode", 1) != 0:
            return None, "copying the app's Documents failed; scoring saved pulls only"
        names = _crash_names(listing)
        (dest / "crash").mkdir(exist_ok=True)
        copied = 0
        for name in names:
            r = runner(["xcrun", "devicectl", "device", "copy", "from", "--device", device,
                        "--domain-type", "systemCrashLogs", "--source", name,
                        "--destination", str(dest / "crash" / Path(name).name), "--quiet"],
                       capture_output=True, text=True, timeout=120)
            copied += 1 if getattr(r, "returncode", 1) == 0 else 0
        return dest, f"pulled into {dest} ({copied} of {len(names)} AsterPocket crash reports)"
    except Exception as exc:  # devicectl missing, timeout, …
        return None, f"pull failed ({type(exc).__name__}); scoring saved pulls only"
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _crash_names(listing: Path) -> List[str]:
    try:
        data = json.loads(listing.read_text())
    except (OSError, ValueError):
        return []
    names: List[str] = []

    def walk(node: Any) -> None:
        if isinstance(node, dict):
            for key in ("relativePath", "path", "name"):
                v = node.get(key)
                if isinstance(v, str) and Path(v).name.startswith("AsterPocket") and v.endswith(".ips"):
                    names.append(v)
                    break
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node:
                walk(v)
    walk(data)
    return sorted(set(names))


# ----------------------------------------------------------------------------- leave-now (wave 2)
# Wave 2 leave-now (L18; docs/wave2/leave-now-design.md section 9): the session's leave cards and phone alerts, for the
# hardware report. Reported only, never a target. The feature's probe events carry codes, counts, flags and seconds
# only (never a title, place, coordinate, station or line), and a code field that does not look like a code counts as
# "other", so no text is ever printed.
# - leave_card is one of: a send and what it did (`sent`, with `reason` when it did not go up; a proactive send also
#   says `engaged`, `alert_kept` and `day_used`); the asked card's in-place update (`update: true`); a card leaving the
#   lens (`cleared`, with `dismissed` when his Done counted); else a decision logged without a send (`decision` hold,
#   with `why`, or phone, the card left to the phone alert).
# - leave_notice `op`: schedule, update and post set an alert (each says `sound` and `kind`); cancel, remove_delivered
#   (taken out of Notification Center once the lens showed the card) and add_failed do not. `auth` is the notification
#   permission the notifier saw.
# - leave_state `on` (Time to leave and its kill switch) tells "on, nothing due" from a build without leave-now.

LEAVE_EVENTS = frozenset({"leave_state", "leave_card", "leave_notice"})
# Alert ops that set an alert, and those that end one (or never start it), with their words in the report.
LEAVE_SET_OPS = (("schedule", "scheduled"), ("update", "updated"), ("post", "posted at once"))
LEAVE_END_OPS = (("cancel", "cancelled"), ("remove_delivered", "taken out of Notification Center"),
                 ("add_failed", "failed"))
_LEAVE_CODE = re.compile(r"[a-z][a-z0-9_]{0,39}")


def _leave_code(value: Any) -> Optional[str]:
    """A code as logged, "other" for any value that does not look like one (so no text is printed), None when absent."""
    if value is None:
        return None
    return value if isinstance(value, str) and _LEAVE_CODE.fullmatch(value) else "other"


def score_leave(rows: Sequence[Dict[str, Any]]) -> Dict[str, Any]:
    """The leave block of one launch (see the section comment). Every value is a count, a flag or a code."""
    on: Optional[bool] = None
    events = 0
    sent: Counter = Counter()        # cards that went up, by path (the asked card's update apart)
    kinds: Counter = Counter()       # the same cards, by kind
    not_sent: Counter = Counter()    # by reason
    held: Counter = Counter()        # waits, by why
    decisions: Counter = Counter()   # decisions logged without a send, by decision
    cleared: Counter = Counter()     # how cards left the lens, by reason
    engaged = alert_kept = updates = updates_not_sent = dismissed = 0
    day_used: Optional[int] = None
    ops: Counter = Counter()
    alert_kinds: Counter = Counter()
    silent = 0
    auth: Optional[str] = None
    set_ops = {op for op, _ in LEAVE_SET_OPS}
    for row in rows:
        ev = row.get("ev")
        if ev not in LEAVE_EVENTS:
            continue
        events += 1
        d = row.get("data") or {}
        if ev == "leave_state":
            if isinstance(d.get("on"), bool):
                on = d["on"]
        elif ev == "leave_notice":
            op = _leave_code(d.get("op")) or "unknown"
            ops[op] += 1
            if op in set_ops:
                alert_kinds[_leave_code(d.get("kind")) or "unknown"] += 1
                silent += 1 if d.get("sound") is False else 0
            if d.get("auth") is not None:
                auth = _leave_code(d.get("auth"))
        elif "cleared" in d:
            cleared[_leave_code(d.get("cleared")) or "unknown"] += 1
            dismissed += 1 if d.get("dismissed") is True else 0
        elif "sent" in d:
            if d.get("update") is True:
                if d.get("sent") is True:
                    updates += 1
                else:
                    updates_not_sent += 1
            elif d.get("sent") is True:
                sent[_leave_code(d.get("path")) or "unknown"] += 1
                kinds[_leave_code(d.get("kind")) or "unknown"] += 1
                engaged += 1 if d.get("engaged") is True else 0
                alert_kept += 1 if d.get("alert_kept") is True else 0
            else:
                not_sent[_leave_code(d.get("reason")) or "unknown"] += 1
            used = d.get("day_used")
            if isinstance(used, int) and not isinstance(used, bool) and 0 <= used < 10**6:
                day_used = used if day_used is None else max(day_used, used)
        else:
            decision = _leave_code(d.get("decision")) or "unknown"
            decisions[decision] += 1
            if decision == "hold":
                held[_leave_code(d.get("why")) or "unknown"] += 1
    return {"logged": events > 0, "on": on,
            "cards": {"sent": dict(sent), "kinds": dict(kinds), "engaged": engaged, "alert_kept": alert_kept,
                      "not_sent": dict(not_sent), "updates": updates, "updates_not_sent": updates_not_sent,
                      "held": dict(held), "decisions": dict(decisions), "cleared": dict(cleared),
                      "dismissed": dismissed, "day_used_max": day_used},
            "alerts": {"ops": dict(ops), "set": sum(ops[op] for op in set_ops), "silent": silent,
                       "kinds": dict(alert_kinds), "auth": auth}}


def render_leave(card: Dict[str, Any]) -> List[str]:
    """The session's leave lines: none at all when the launch logged no leave event, so older reports are unchanged."""
    lv = card.get("leave") or {}
    if not lv.get("logged"):
        return []
    c, a = lv["cards"], lv["alerts"]
    if not (c["sent"] or c["not_sent"] or c["updates"] or c["updates_not_sent"] or c["decisions"] or c["cleared"]
            or a["ops"]):
        switch = {True: " (Time to leave on)", False: " (Time to leave off)"}.get(lv.get("on"), "")
        return [f"  leave cards and alerts: none{switch}"]
    cards: List[str] = []
    if c["sent"]:
        # "sent", never "on the lens" or "shown": a sent card is not a seen card (critique A1, PM 2).
        cards.append(f"{sum(c['sent'].values())} sent to the lens ({top(c['sent'], 4)})")
        cards.append("kinds " + top(c["kinds"], 6))
    if c["engaged"] or c["alert_kept"]:
        cards.append(f"engaged {c['engaged']}, alert kept {c['alert_kept']}")
    if c["not_sent"]:
        cards.append("not sent: " + top(c["not_sent"], 6))
    if c["updates"] or c["updates_not_sent"]:
        cards.append(f"asked card updates {c['updates']}"
                     + (f" ({c['updates_not_sent']} not sent)" if c["updates_not_sent"] else ""))
    if c["held"]:
        cards.append("waited: " + top(c["held"], 6))
    if c["decisions"].get("phone"):
        cards.append(f"to the phone {c['decisions']['phone']}")
    other = {k: v for k, v in c["decisions"].items() if k not in ("hold", "phone")}
    if other:
        cards.append("other decisions: " + top(other, 4))
    if c["cleared"]:
        cards.append("off the lens: " + top(c["cleared"], 6)
                     + (f" ({c['dismissed']} by his Done)" if c["dismissed"] else ""))
    if c["day_used_max"] is not None:
        cards.append(f"day count up to {c['day_used_max']}")
    alerts: List[str] = []
    ops = a["ops"]
    set_parts = [f"{label} {ops[op]}" for op, label in LEAVE_SET_OPS if ops.get(op)]
    if set_parts:
        alerts.append(", ".join(set_parts) + f" ({a['silent']} of {a['set']} silent)")
    alerts.extend(f"{label} {ops[op]}" for op, label in LEAVE_END_OPS if ops.get(op))
    known = {op for op, _ in LEAVE_SET_OPS + LEAVE_END_OPS}
    unknown = {k: v for k, v in ops.items() if k not in known}
    if unknown:
        alerts.append("other " + top(unknown, 4))
    if a["kinds"]:
        alerts.append("kinds " + top(a["kinds"], 6))
    if a["auth"]:
        alerts.append(f"permission {a['auth']}")
    return ["  leave cards: " + (" · ".join(cards) or "none"), "  leave alerts: " + (" · ".join(alerts) or "none")]


# ----------------------------------------------------------------------------- history + output

def append_history(cards: Sequence[Dict[str, Any]], path: Path, now: Optional[str] = None) -> int:
    """One line per session, keyed by build; a session already recorded with the same record count is skipped."""
    seen = set()
    if path.exists():
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            try:
                row = json.loads(line)
            except ValueError:
                continue
            seen.add((row.get("run"), row.get("records")))
    path.parent.mkdir(parents=True, exist_ok=True)
    now = now or _dt.datetime.now(_dt.timezone.utc).isoformat(timespec="seconds")
    added = 0
    with open(path, "a", encoding="utf-8") as fh:
        for card in cards:
            if (card["run"], card["records"]) in seen:
                continue
            row = {"build": card["build"]["key"], "run": card["run"], "records": card["records"], "scored_utc": now,
                   "started_utc": card["started_utc"], "conversation_s": card["conversation_s"],
                   "lens_up_pct": card["lens_up_pct"], "lens_loss_count": card["lens_loss_count"],
                   "mic_closes_unexpected_count": card["mic_closes_unexpected_count"],
                   "crashes": len(card["crashes"]), "first_audio_p50_s": card["first_audio_s"]["p50"],
                   "first_audio_p90_s": card["first_audio_s"]["p90"], "quick_p50_s": card["quick_search_s"]["p50"],
                   "quick_failures": sum(card["quick_search_s"]["failures"].values()), "targets": card["targets"],
                   "card": card}
            fh.write(json.dumps(row, sort_keys=True) + "\n")
            added += 1
    return added


def _when(card: Dict[str, Any]) -> str:
    t = parse_time(card.get("started_utc") or "")
    return t.strftime("%d %b %H:%M") if t else "?"


def render(cards: Sequence[Dict[str, Any]], unmatched: Sequence[Dict[str, Any]] = ()) -> str:
    out: List[str] = []
    hdr = f"{'Session (UTC)':<14} {'build':<28} {'talk':>6} {'lens up':>8} {'losses':>6} {'mic cuts':>8} {'crash':>5} {'1st audio p50/p90':>17} {'search p50/p90 fail':>20}  verdict"
    out.append(hdr)
    out.append("-" * len(hdr))
    for c in cards:
        fa, q = c["first_audio_s"], c["quick_search_s"]
        lens = "-" if c["lens_up_pct"] is None else f"{c['lens_up_pct']:.0f}%"
        fails = sum(q["failures"].values())
        search = f"{fmt_s(q['p50'], 1)} / {fmt_s(q['p90'], 1)} {fails}/{q['n']}"
        bad = [k for k, v in c["targets"].items() if v == "FAIL"]
        verdict = "PASS" if not bad else "FAIL: " + ", ".join(bad)
        out.append(f"{_when(c):<14} {c['build']['key'][:28]:<28} {fmt_dur(c['conversation_s']):>6} {lens:>8} "
                   f"{c['lens_loss_count']:>6} {c['mic_closes_unexpected_count']:>8} {len(c['crashes']):>5} "
                   f"{fmt_s(fa['p50']) + ' / ' + fmt_s(fa['p90']):>17} "
                   f"{search:>20}  {verdict}")
    out.append("")
    out.append(f"Targets: 0 crashes · lens up >= {TARGET_LENS_PCT:.0f}% of talk time · 0 unexpected mic cuts · "
               f"first audio p50 <= {TARGET_FIRST_AUDIO_P50_S}s. Software timings from the phone log, not acoustic.")
    for c in cards:
        out.append("")
        b = c["build"]
        out.append(f"{_when(c)}  {c['run']}  build {b['version']} ({b['build']})"
                   + (f" uuid {b['uuid']} [{b['uuid_source']}]" if b["uuid"] else " uuid not in log (build before 2 Oct header change)")
                   + (f" built {b['build_date']}" if b.get("build_date") else "")
                   + f"  · {c['conversations']} conversation(s), {c['turns']} replies, talk {fmt_dur(c['conversation_s'])},"
                   f" paused {fmt_dur(c['paused_s'])}")
        t = c["targets"]
        out.append(f"  targets: crashes {t['crashes']} · lens {t['lens_up']} · mic {t['mic_closes']} · first audio {t['first_audio']}")
        if c["lens_losses"]:
            parts = []
            for cause, s in c["lens_losses"].items():
                rec = (f"back after {fmt_s(s['recovery_p50_s'], 1)} of talk, {fmt_dur(s['recovery_clock_p50_s'])} on the clock (median)"
                       if s["recovered"] else "never came back")
                if s["recovered"] and s["recovered"] < s["count"]:
                    rec += f", {s['count'] - s['recovered']} never came back"
                parts.append(f"{cause} x{s['count']} ({rec})")
            out.append("  lens losses: " + "; ".join(parts))
        else:
            out.append("  lens losses: none")
        if c["lens_down_s_by_cause"]:
            down = sorted(c["lens_down_s_by_cause"].items(), key=lambda kv: -kv[1])
            out.append("  lens down during talk: " + ", ".join(f"{k} {fmt_dur(v)}" for k, v in down[:5]))
        if c.get("lens_holds"):
            line = (f"  lens held while the phone was in use: {fmt_dur(c['lens_held_s'])} of talk, {c['lens_holds']} hold(s)"
                    " (counts as lens down)")
            if c.get("lens_held_locked_s"):
                line += f"; held while locked {fmt_dur(c['lens_held_locked_s'])} (a wrong hold)"
            out.append(line)
        out.append("  mic cut unexpectedly: " + top(c["mic_closes_unexpected"], 6)
                   + "   (wearer's own: " + top(c["mic_closes_expected"], 4) + ")")
        for cr in c["crashes"]:
            f = cr.get("top_aster_frame") or {}
            out.append(f"  CRASH {cr.get('capture_time', '?')[:19]}Z {cr.get('exception') or ''}: {f.get('symbol', 'no Aster frame')}")
        if c["quick_search_s"]["failures"]:
            out.append("  search failures: " + top(c["quick_search_s"]["failures"]))
        out.append("  errors: " + top(c["errors"], 6))
        out.append("  card fallback: " + top(c["card_fallback"], 5))
        rc = c.get("recent_context") or {}
        if rc.get("logged"):
            out.append(f"  history: {rc['session_starts']} session start(s), {rc['items']} RECENT CONVERSATION item(s) "
                       f"({rc['sent']} sent, {rc['missing']} missing) · renewals carrying this conversation "
                       f"{rc['renewals_with_current']}/{rc['renewals']} · cold starts with earlier talk "
                       f"{rc['colds_with_earlier']}/{rc['colds']} · refreshes {rc['refreshes']} · lookups archived "
                       f"{rc['asks']} · recall ok {rc['recall_ok']}/{rc['recall_ok'] + rc['recall_not_ok']}")
        elif rc.get("s1023_build") and rc.get("session_starts"):
            out.append(f"  history: REGRESSION: {rc['session_starts']} session start(s) and no RECENT CONVERSATION item "
                       f"({rc['missing']} missing); an s1023 or later build logs one at every session start, so Aster "
                       f"probably started without the recent conversation")
        elif rc.get("s1023_build"):
            out.append("  history: no session start in this launch")
        else:
            out.append("  history: not logged (a build before s1023)")
        out.extend(render_leave(c))  # wave 2 leave-now (L18)
        if c["bad_lines"]:
            out.append(f"  ({c['bad_lines']} unreadable line(s), usually the last line of a crashed launch)")
    if unmatched:
        out.append("")
        out.append(f"Crash reports not tied to a scored session ({len(unmatched)}):")
        for cr in unmatched:
            f = cr.get("top_aster_frame") or {}
            out.append(f"  {cr.get('capture_time', '?')[:19]}Z {cr.get('exception') or ''}: {f.get('symbol', 'no Aster frame')}")
    return "\n".join(out)


# ----------------------------------------------------------------------------- main

def build_cards(log_paths: Sequence[Path], crash_paths: Sequence[Path], min_talk_s: float,
                symbolicator: Optional[Symbolicator] = None) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]], int]:
    crashes = [c for c in (read_crash(p, symbolicator) for p in crash_paths) if c]
    boots = load_boots(log_paths)
    all_cards = [score_boot(b, crashes) for b in boots]
    cards = [c for c in all_cards if c["conversation_s"] >= min_talk_s or c["crashes"]]
    # A crash a non-session boot claimed still counts as "tied" (it is shown on no card, so list it).
    unmatched = assign_crashes(cards, crashes)
    return cards, unmatched, len(all_cards)


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", type=Path, default=DEVICELOGS, help="devicelogs folder (pull target and search root)")
    ap.add_argument("--device", default=DEVICE_ID)
    ap.add_argument("--no-pull", action="store_true", help="do not contact the phone")
    ap.add_argument("--files", nargs="*", type=Path, help="score only these ProbeLog files / folders")
    ap.add_argument("--crash", nargs="*", type=Path, default=None, help="crash reports / folders (default: under --root)")
    ap.add_argument("--symbols", nargs="*", type=Path, default=DEFAULT_SYMBOL_PATHS,
                    help="AsterPocket.app / .dSYM folders for atos when a report is unsymbolicated")
    ap.add_argument("--last", type=int, default=5, help="show the last N sessions (0 = all)")
    ap.add_argument("--min-talk-s", type=float, default=10.0, help="a launch counts as a session from this much talk")
    ap.add_argument("--json", action="store_true", help="also print the cards as JSON")
    ap.add_argument("--json-only", action="store_true")
    ap.add_argument("--history", type=Path, default=HISTORY)
    ap.add_argument("--no-history", action="store_true")
    args = ap.parse_args(argv)

    notes: List[str] = []
    if not args.no_pull and not args.files:
        folder, msg = pull(args.root, args.device)
        notes.append(msg)
    roots = list(args.files) if args.files else [args.root]
    crash_roots = list(args.crash) if args.crash is not None else ([args.root] if not args.files else roots)
    logs = discover_logs(roots)
    crash_files = discover_crashes(crash_roots)
    cards, unmatched, launches = build_cards(logs, crash_files, args.min_talk_s, Symbolicator(args.symbols))
    shown = cards[-args.last:] if args.last else cards
    notes.append(f"{len(logs)} log file(s), {launches} app launch(es), {len(cards)} session(s) with >= "
                 f"{args.min_talk_s:g}s talk, {len(crash_files)} crash report(s)")
    if not args.no_history:
        added = append_history(cards, args.history)
        notes.append(f"history: {added} new line(s) -> {args.history}")
    if not args.json_only:
        for n in notes:
            print(n)
        print()
        print(render(shown, unmatched))
    if args.json or args.json_only:
        if not args.json_only:
            print()
        print(json.dumps({"sessions": shown, "unmatched_crashes": unmatched, "notes": notes}, indent=1, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
