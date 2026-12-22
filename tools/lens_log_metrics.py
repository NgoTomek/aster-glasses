#!/usr/bin/env python3
"""Lens send metrics from an Aster ProbeLog (docs/lens-fix/STABILITY_SPEC.md section 6).

Usage:
    python3 tools/lens_log_metrics.py probe.jsonl [--from S] [--to S] [--json]
    python3 tools/lens_log_metrics.py --rails
    python3 tools/lens_log_metrics.py probe.jsonl --extract-fixture out.json [--from S] [--to S]

Prints the section 6.2 metrics for the whole log (or a window in seconds of the
monotonic clock). New logs carry `card_sent.why`; for older logs (before Build A)
`why` is derived from the frame class (micTruth -> mic, cosmetic -> cosmetic,
content -> content), so the numbers are a baseline, not an exact replay.

Definitions (shared with LensMetricsAccumulator.swift):
    sends                every successful card_sent
    sends_per_min        sends / window minutes
    min_on_screen_ms     shortest on-screen time of a replaced frame, excluding frames
                         replaced by a mic / stop_entry / entry (A13 Thinking) send; *_all
                         includes them
    short_frames         replaced frames on screen < 700 ms (same exclusion); short_frames_all
                         without the exclusion (old logs class most frames micTruth)
    speaking_flaps       a Speaking rail frame, then a non-Speaking frame shown for
                         <= 2 s, then Speaking again (rail word from `state:<word>` ids,
                         or `rail_word` when logged)
    banner_gaps          the work banner, then a non-card frame shown <= 2 s, then a card
    identical_resends    the same frame id sent twice in a row (old logs: a re-send of an
                         unchanged card; new logs should show 0)
    cards_shown          distinct card ids sent (a_, c_, m_, p_, s_, w_ prefixes)

Patch M2 (docs/audit-hw/FIX_PLAN.md M2-G; logged by M2 builds only, `-` before):
    v2_screens           card_sent v2_screen counts ("answer", "captions", "progress" ...)
    same_text_resends    consecutive card_sent with the same text_hash (a repaint the wearer cannot see)
    photo_frames         card_sent with photo "ready" (a picture drawn, not its text twin)
    caption_frames       card_sent with captions_n > 0
    v2_text_cuts         lens_text_cut with v2 true
    mode_sends           card_sent why "mode" (Moving <-> Still repaints)
    cards_kept           lens_card_kept (an unseen card demoted to the Kept row instead of wiped)
    pictures_shown       picture_image ok; picture_misses: lens_picture not_found

`--rails` prints the conservative width table (STABILITY_SPEC section 4.4) for every
catalogued rail: one-row width with the 25 % margin, and the stacked button row.
`--extract-fixture` writes the replay inputs (Run3ReplayTests): timestamps of state
changes, speech start / stop, playout audible / drained, server output_audio_buffer
events, response.done, quick start / result. Never transcript or answer text.

Standard library only. Logs carry counts, ids and ms only; this tool prints the same.
"""
import argparse
import json
import math
import sys

CARD_PREFIXES = ("a_", "c_", "m_", "p_", "s_", "w_")
BANNER_ID = "state:working_card"
SHORT_MS = 700.0
FLAP_WINDOW_S = 2.0
WHY_FROM_CLS = {"micTruth": "mic", "cosmetic": "cosmetic", "content": "content"}


def load(path):
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    return rows


def t_of(row):
    return row.get("mono_ns", 0) / 1e9


def in_window(row, start, end):
    t = t_of(row)
    return (start is None or t >= start) and (end is None or t <= end)


def rail_word(frame_id, data):
    if data.get("rail_word"):
        return data["rail_word"]
    if frame_id.startswith("state:") and frame_id != BANNER_ID:
        return frame_id.split(":", 1)[1]
    return None


def is_card(frame_id):
    return frame_id.startswith(CARD_PREFIXES)


def percentile(values, p):
    if not values:
        return None
    s = sorted(values)
    k = min(len(s) - 1, int(math.floor((len(s) - 1) * p)))
    return s[k]


def metrics(rows, start=None, end=None):
    sends = []          # (t, frame_id, why, word)
    skipped = {"identical": 0, "cosmetic_short": 0, "coalesced": 0}
    on_screen = []      # on-screen ms of replaced frames, excluding mic / stop_entry replacements
    on_screen_all = []
    fallbacks = missing = cuts = bridges = 0
    v2_cuts = kept = pictures = misses = 0
    v2_rows = []        # (screen, text_hash, photo, captions_n) of successful v2 sends
    pending_replaced = None
    window = [r for r in rows if in_window(r, start, end)]
    for r in window:
        ev = r.get("ev")
        d = r.get("data") or {}
        if ev == "card_replaced":
            pending_replaced = d.get("on_screen_ms")
        elif ev == "card_sent":
            if not d.get("ok", False):
                continue
            fid = d.get("frame_id", "")
            why = d.get("why") or WHY_FROM_CLS.get(d.get("cls", ""), "content")
            sends.append((t_of(r), fid, why, rail_word(fid, d)))
            if "v2_screen" in d:
                v2_rows.append((d.get("v2_screen"), d.get("text_hash"), d.get("photo"), d.get("captions_n") or 0))
            if pending_replaced is not None:
                ms = float(pending_replaced)
                on_screen_all.append(ms)
                if why not in ("mic", "stop_entry", "entry"):
                    on_screen.append(ms)
                pending_replaced = None
        elif ev == "lens_send_skipped":
            why = d.get("why", "")
            if why.startswith("identical"):
                skipped["identical"] += 1
            elif why == "cosmetic_short":
                skipped["cosmetic_short"] += 1
            else:
                skipped["coalesced"] += 1
        elif ev == "card_fallback" and d.get("built"):
            fallbacks += 1
        elif ev == "card_missing":
            missing += 1
        elif ev == "lens_text_cut":
            cuts += 1
            if d.get("v2") is True:
                v2_cuts += 1
        elif ev == "lens_card_kept":
            kept += 1
        elif ev == "picture_image" and d.get("ok") is True:
            pictures += 1
        elif ev == "lens_picture" and d.get("phase") == "not_found":
            misses += 1
        elif ev == "speaking_hold" and d.get("phase") == "bridge":
            bridges += 1

    flaps = 0
    gaps = 0
    resends = 0
    for i in range(1, len(sends)):
        if sends[i][1] == sends[i - 1][1]:
            resends += 1
    for i in range(2, len(sends)):
        a, b, c = sends[i - 2], sends[i - 1], sends[i]
        if a[3] == "speaking" and b[3] != "speaking" and c[3] == "speaking" and c[0] - b[0] <= FLAP_WINDOW_S:
            flaps += 1
        if a[1] == BANNER_ID and not is_card(b[1]) and b[1] != BANNER_ID and is_card(c[1]) and c[0] - b[0] <= FLAP_WINDOW_S:
            gaps += 1

    if window:
        t0 = start if start is not None else t_of(window[0])
        t1 = end if end is not None else t_of(window[-1])
    else:
        t0 = t1 = 0.0
    span = max(0.0, t1 - t0)
    by_why = {}
    for s in sends:
        by_why[s[2]] = by_why.get(s[2], 0) + 1
    return {
        "window_s": round(span, 1),
        "sends": len(sends),
        "sends_per_min": round(len(sends) / span * 60, 1) if span > 0 else None,
        "content_sends": by_why.get("content", 0) + by_why.get("ruler", 0),
        "mic_sends": by_why.get("mic", 0),
        "stop_entry_sends": by_why.get("stop_entry", 0),
        "rail_sends": by_why.get("rail", 0),
        "cosmetic_sends": by_why.get("cosmetic", 0) + by_why.get("entry", 0),
        "resend_sends": by_why.get("resend", 0),
        "skipped_identical": skipped["identical"],
        "skipped_cosmetic_short": skipped["cosmetic_short"],
        "coalesced": skipped["coalesced"],
        "min_on_screen_ms": round(min(on_screen), 1) if on_screen else None,
        "p10_on_screen_ms": round(percentile(on_screen, 0.1), 1) if on_screen else None,
        "min_on_screen_ms_all": round(min(on_screen_all), 1) if on_screen_all else None,
        "short_frames": sum(1 for ms in on_screen if ms < SHORT_MS),
        # Old logs mark most frames micTruth, so the exclusion hides their short frames: also all.
        "short_frames_all": sum(1 for ms in on_screen_all if ms < SHORT_MS),
        "speaking_flaps": flaps,
        "speaking_bridges": bridges,
        "banner_gaps": gaps,
        "identical_resends": resends,
        "cards_shown": len({s[1] for s in sends if is_card(s[1])}),
        "card_fallbacks": fallbacks,
        "cards_missing": missing,
        "text_cuts": cuts,
        # Patch M2 (None = the log has no v2 card_sent fields: an older build).
        "v2_screens": _count(v[0] for v in v2_rows) if v2_rows else None,
        "same_text_resends": sum(1 for a, b in zip(v2_rows, v2_rows[1:]) if a[1] and a[1] == b[1]) if v2_rows else None,
        "photo_frames": sum(1 for v in v2_rows if v[2] == "ready") if v2_rows else None,
        "caption_frames": sum(1 for v in v2_rows if v[3] > 0) if v2_rows else None,
        "v2_text_cuts": v2_cuts,
        "mode_sends": by_why.get("mode", 0),
        "cards_kept": kept,
        "pictures_shown": pictures,
        "picture_misses": misses,
    }


def _count(values):
    out = {}
    for v in values:
        out[str(v)] = out.get(str(v), 0) + 1
    return out


# --- Width table (mirror of ios/AsterPocket/Lens/LensWidth.swift, conservative v1) -------------

CONSERVATIVE = {
    "heading": 25.6, "body": 19.7, "meta": 15.1, "button": 19.7, "narrow": 0.5, "glyph": 32.0,
    "quiet_glyph": 40.0, "chrome": 48.0, "icon": 32.0, "gap": 8.0, "margin": 1.25,
}
GAP_INLINE = 8.0
GAP_RAIL = 12.0
RAIL_MAX = 552.0
NARROW = set("·.,:;'!|’")

# label, has_icon (LensCopy / LensAction.glyph after Build A)
BUTTONS = {
    "pause": ("Pause", True), "stop": ("Stop", False), "done": ("Done", True), "talk": ("Talk", False),
    "quiet": ("Quiet", False), "speak": ("Speak", False), "sources": ("Sources", True), "hide": ("Hide", False),
    "cancel": ("Cancel", True), "retry": ("Retry", True), "notnow": ("Not now", False), "save": ("Save", True),
    "update": ("Update", True), "again": ("Again", False), "record": ("Record", False), "more": ("More", True),
    "next": ("Next", True), "gotit": ("Got it", True), "end": ("End", True), "undo": ("Undo", True),
    "forget": ("Forget", False),
}
CATALOGUE = [
    ("Listening", ["pause"], False), ("Listening", ["pause", "quiet"], False), ("Listening", ["pause"], True),
    ("Listening", ["pause", "again"], False), ("Hearing", ["pause"], False), ("Thinking", ["stop"], False),
    ("Speaking", ["stop"], False), ("Mic off", ["talk"], False), ("Mic off", ["stop"], False),
    ("Mic off", ["talk", "record"], False), ("Mic off", ["hide", "cancel"], False), ("Starting", ["pause"], False),
    ("Retrying", ["cancel"], False), ("Offline", ["retry", "done"], False), ("Working", ["hide", "cancel"], False),
    ("Listening", ["done", "sources"], False), ("Listening", ["notnow", "save"], False),
    ("Listening", ["notnow", "update"], False), ("Listening", ["done", "undo"], False),
    ("Listening", ["gotit", "end"], False), ("Listening", ["next", "done"], False), ("Recording", ["stop"], False),
    ("Looking", ["cancel"], False),
]


def text_width(text, px, narrow=CONSERVATIVE["narrow"]):
    return sum(px * narrow if ch in NARROW else px for ch in text)


def rail_widths(word, buttons, quiet, t=CONSERVATIVE):
    cluster = t["glyph"] + GAP_INLINE + text_width(word, t["body"]) + (t["quiet_glyph"] if quiet else 0)
    row = 0.0
    for i, key in enumerate(buttons):
        label, icon = BUTTONS[key]
        row += (t["gap"] if i else 0) + t["chrome"] + (t["icon"] if icon else 0) + text_width(label, t["button"])
    one_row = (cluster + GAP_RAIL + row) * t["margin"]
    return one_row, row * t["margin"]


def print_rails(out=sys.stdout):
    out.write("Conservative width table (25 %% margin), rail max %.0f px\n" % RAIL_MAX)
    out.write("%-40s %8s %10s %s\n" % ("rail", "one_row", "buttons", "layout"))
    for word, buttons, quiet in CATALOGUE:
        one, row = rail_widths(word, buttons, quiet)
        name = word + (" (quiet icon)" if quiet else "") + " · " + " · ".join(BUTTONS[b][0] for b in buttons)
        layout = "one row" if one <= RAIL_MAX else ("stack" if row <= RAIL_MAX else "STACK, BUTTONS TOO WIDE")
        out.write("%-40s %8.0f %10.0f %s\n" % (name, one, row, layout))


# --- Replay fixture --------------------------------------------------------------------------------

FIXTURE_SERVER = {
    "input_audio_buffer.speech_started": "speech_started",
    "input_audio_buffer.speech_stopped": "speech_stopped",
    "output_audio_buffer.started": "buffer_started",
    "output_audio_buffer.stopped": "buffer_stopped",
    "output_audio_buffer.cleared": "buffer_cleared",
    "response.created": "response_created",
    "response.done": "response_done",
}


def extract_fixture(rows, start=None, end=None):
    events = []
    t0 = None
    for r in rows:
        if not in_window(r, start, end):
            continue
        ev = r.get("ev")
        d = r.get("data") or {}
        item = None
        if ev == "conv_state":
            item = {"kind": "state", "to": d.get("to", "")}
        elif ev == "rt_server" and d.get("type") in FIXTURE_SERVER:
            item = {"kind": FIXTURE_SERVER[d["type"]]}
        elif ev == "playout_audible":
            item = {"kind": "audible"}
        elif ev == "playout_drained":
            item = {"kind": "drained"}
            if d.get("drained_ns"):
                item["drained_s"] = d["drained_ns"] / 1e9
        elif ev == "quick_start":
            item = {"kind": "quick_start"}
        elif ev == "quick_result":
            item = {"kind": "quick_result", "fact": bool(d.get("fact", True)), "facts": d.get("facts", 0),
                    "sources": d.get("sources", 0), "image": bool(d.get("image", False))}
        elif ev == "lens_card_installed":
            item = {"kind": "card_installed", "card_kind": d.get("kind", "")}
        elif ev == "card_sent" and d.get("ok"):
            item = {"kind": "old_send", "frame_id": d.get("frame_id", "")}
        if item is None:
            continue
        t = t_of(r)
        if t0 is None:
            t0 = t
        item["t"] = round(t - t0, 3)
        if "drained_s" in item:
            item["drained_s"] = round(item["drained_s"] - t0, 3)
        events.append(item)
    return {"source": "run3 probe log (tools/lens_log_metrics.py --extract-fixture)", "events": events}


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("log", nargs="?")
    p.add_argument("--from", dest="start", type=float)
    p.add_argument("--to", dest="end", type=float)
    p.add_argument("--json", action="store_true")
    p.add_argument("--rails", action="store_true")
    p.add_argument("--extract-fixture")
    a = p.parse_args(argv)
    if a.rails:
        print_rails()
        if not a.log:
            return 0
    if not a.log:
        p.error("a probe log is required")
    rows = load(a.log)
    if a.extract_fixture:
        with open(a.extract_fixture, "w", encoding="utf-8") as f:
            json.dump(extract_fixture(rows, a.start, a.end), f, indent=1)
            f.write("\n")
        return 0
    m = metrics(rows, a.start, a.end)
    if a.json:
        print(json.dumps(m, indent=1))
    else:
        for k, v in m.items():
            print("%-24s %s" % (k, "-" if v is None else v))
    return 0


if __name__ == "__main__":
    sys.exit(main())
