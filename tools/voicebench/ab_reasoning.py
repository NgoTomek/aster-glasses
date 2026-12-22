#!/usr/bin/env python3
"""Reasoning-effort A/B table from voicebench JSONL rows (bench only).

WHAT THIS IS: a summary of Mac-to-OpenAI voicebench calls (aiortc client, macOS `say` speech),
grouped by the reasoning effort and max_output_tokens the SERVER echoed in session.created /
session.updated, not by what the bench asked for. It is not glasses, iPhone or HFP evidence.

It refuses to produce a table that only looks complete: it exits 2 (and prints why) when
- an arm is missing any planned scenario (voicebench skips a scenario when its session-time
  ledger cap is reached, so a capped run leaves gaps), or
- a row has no server echo, or the echo differs from what was requested (the call ran with
  settings other than the ones it would be grouped under), or
- a row ended with an error.
`--partial` prints the table anyway, headed PARTIAL, and still exits 2.

Usage: python3 ab_reasoning.py RESULTS.jsonl [--scenarios A,B,C,D,E,F,G] [--partial] [-v]
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys

DEFAULT_SCENARIOS = "A,B,C,D,E,F,G"


def server_session_echo(events) -> dict | None:
    """The session the server last echoed (session.updated, else session.created), or None.

    Accepts both shapes voicebench uses: live events ({"type", "ev": {...}}) and saved rows
    (the same, with "t_ms" instead of "t")."""
    echo = None
    for e in events or []:
        if e.get("dir", "in") != "in" or e.get("type") not in ("session.created", "session.updated"):
            continue
        session = (e.get("ev") or {}).get("session")
        if isinstance(session, dict):
            echo = session
    return echo


def applied_fields(events) -> tuple[dict | None, object, bool]:
    """(server reasoning, server max_output_tokens, echo seen)."""
    echo = server_session_echo(events)
    if echo is None:
        return None, None, False
    return echo.get("reasoning"), echo.get("max_output_tokens"), True


def effort(reasoning) -> str:
    """The effort name of a session's reasoning field ("none" when the field is absent)."""
    if reasoning is None:
        return "none"
    if isinstance(reasoning, dict):
        return str(reasoning.get("effort", "none"))
    return str(reasoning)


def arm_of(call: dict) -> tuple[str, object]:
    """The arm a call ran under: the server's applied values when known."""
    if "server_reasoning" in call or "server_max_output_tokens" in call:
        return effort(call.get("server_reasoning")), call.get("server_max_output_tokens")
    reasoning, max_out, seen = applied_fields(call.get("events"))
    if seen:
        return effort(reasoning), max_out
    return effort(call.get("reasoning")), call.get("max_output_tokens")


def problems(calls: list[dict], scenarios: list[str]) -> list[str]:
    """Every reason the table would mislead; empty when every arm is complete and verified."""
    out = []
    arms: dict[tuple, set] = {}
    for c in calls:
        scn = c.get("scenario", "?")
        if "server_reasoning" in c or "server_max_output_tokens" in c:
            s_reason, s_max, seen = c.get("server_reasoning"), c.get("server_max_output_tokens"), True
        else:
            s_reason, s_max, seen = applied_fields(c.get("events"))
        if not seen:
            out.append(f"{scn}: no session.created/updated echo, so the applied effort is unknown")
        else:
            if effort(s_reason) != effort(c.get("reasoning")) or s_max != c.get("max_output_tokens"):
                out.append(f"{scn}: requested effort {effort(c.get('reasoning'))}/{c.get('max_output_tokens')} "
                           f"but the server applied {effort(s_reason)}/{s_max}")
        if c.get("error"):
            out.append(f"{scn}: the call ended with an error ({str(c['error'])[:80]})")
        arms.setdefault(arm_of(c), set()).add(scn)
    if not arms:
        out.append("no rows")
    for arm, seen_scn in sorted(arms.items(), key=lambda kv: (str(kv[0][0]), str(kv[0][1]))):
        missing = [s for s in scenarios if s not in seen_scn]
        if missing:
            out.append(f"arm {arm[0]}/{arm[1]}: missing scenario(s) {','.join(missing)} (skipped by the cap, or not run)")
    return out


# pct and words are voicebench's own definitions (voicebench imports them from here).
def pct(vals, q):
    vals = sorted(vals)
    if not vals:
        return None
    k = (len(vals) - 1) * q
    lo, hi = math.floor(k), math.ceil(k)
    return round(vals[lo] + (vals[hi] - vals[lo]) * (k - lo), 1)


def words(s: str) -> int:
    return len(re.findall(r"[\w'£$%.-]+", s or ""))


def table(calls: list[dict]) -> list[str]:
    groups: dict[tuple, list] = {}
    for c in calls:
        groups.setdefault(arm_of(c), []).append(c)
    lines = ["| effort (applied) | max_out (applied) | calls | session s | est $ | first audible median / p90 (n) | "
             "A-only median | words/reply median (max) | reasoning tok median / max (n resp) | "
             "truncated (max_output_tokens) | pass |",
             "|---|---|---|---|---|---|---|---|---|---|---|"]
    for (eff, mx), cs in sorted(groups.items(), key=lambda kv: (str(kv[0][0]), str(kv[0][1]))):
        fa, fa_a, wd, rt, trunc, passes = [], [], [], [], [], []
        for c in cs:
            passes.append(f"{c['scenario']}{'+' if (c.get('pass') or {}).get('pass') else '-'}")
            for t in c.get("turns", []):
                side = c["scenario"] == "F" and t["step"] == 1
                if not t.get("barge") and not side and t.get("first_audible_ms") is not None:
                    fa.append(t["first_audible_ms"])
                    if c["scenario"] == "A":
                        fa_a.append(t["first_audible_ms"])
                if t.get("assistant_transcript") and not side:
                    wd.append(words(t["assistant_transcript"]))
                for r in t.get("responses", []):
                    od = ((r.get("usage") or {}).get("output_token_details") or {})
                    if r.get("status") in ("completed", "incomplete"):
                        rt.append(od.get("reasoning_tokens", 0) or 0)
                    sd = r.get("status_details") or {}
                    if r.get("status") == "incomplete" and sd.get("reason") == "max_output_tokens":
                        trunc.append(f"{c['scenario']}{t['step']}(r{od.get('reasoning_tokens')}/a{od.get('audio_tokens')})")
        ss = round(sum(c.get("session_seconds") or 0 for c in cs), 1)
        cost = round(sum(c.get("est_cost_usd") or 0 for c in cs), 4)
        lines.append(f"| {eff} | {mx} | {len(cs)} | {ss} | {cost} | {pct(fa, .5)} / {pct(fa, .9)} ({len(fa)}) | "
                     f"{pct(fa_a, .5)} | {pct(wd, .5)} ({max(wd) if wd else None}) | "
                     f"{pct(rt, .5)} / {max(rt) if rt else None} ({len(rt)}) | {len(trunc)} {' '.join(trunc)} | "
                     f"{' '.join(passes)} |")
    return lines


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("path")
    ap.add_argument("--scenarios", default=DEFAULT_SCENARIOS, help="scenarios every arm must have")
    ap.add_argument("--partial", action="store_true", help="print the table even when incomplete (still exits 2)")
    ap.add_argument("-v", action="store_true", help="per-call detail")
    args = ap.parse_args(argv)
    with open(args.path) as f:
        calls = [json.loads(line) for line in f if line.strip()]
    scenarios = [s.strip().upper() for s in args.scenarios.split(",") if s.strip()]
    found = problems(calls, scenarios)
    if found:
        print("INCOMPLETE: this A/B must not be reported (RESULTS.md, backend pin) until these are fixed:",
              file=sys.stderr)
        for p in found:
            print(f"  - {p}", file=sys.stderr)
        if not args.partial:
            return 2
        print("**PARTIAL: not every arm has a full, verified set of scenarios.**\n")
    print("\n".join(table(calls)))
    if args.v:
        for c in calls:
            p = c.get("pass") or {}
            print(f"- {arm_of(c)} {c['scenario']}: {'PASS' if p.get('pass') else 'FAIL'} {str(p.get('why'))[:200]} "
                  f"[{c.get('session_seconds')} s] err={c.get('error')}")
    return 2 if found else 0


if __name__ == "__main__":
    sys.exit(main())
