#!/usr/bin/env python3
"""Build A local race check (docs/BUILD_A_PLAN.md section 5 Q item 2): run the backend's own quick_search race
(backend/ai_backend.py OpenAIBackend.quick_search) against the real providers for a few providerbench questions.

- Keys are read in-process from backend/.env.local (OpenAI) and backend/.env.providers (Anthropic, Gemini),
  passed to ai_backend.Config only, and never printed, logged or written. Nothing goes through aster-api.
- Its own ledger (out/race-local-ledger.json) and cap (default $3, worst case booked BEFORE each question: every arm
  that may start is counted, because an abandoned arm is still billed).
- Output: out/race-local-rows.jsonl (provider, arms, ms, answer; no key) and a summary on stdout.

Usage: python3 race_local.py [--n 10] [--cap 3] [--tag main] [--questions questions_s1023.json] [--to-completion]
                             [--longer]
Arms (founder, 1 Oct): gpt-6-luna + gemini-3.8-flash from 0 s; Haiku only when Gemini is unavailable or fails.
Mac -> provider timings only: not Cloud Run, not the iPhone, not cellular.

S1023 (docs/s1023/backend-design.md, critique C8):
- --questions FILE: another question set in the questions.json shape (questions_s1023.json: long spoken price, travel
  and hours questions).
- --to-completion: the in-process grace windows equal the deadline, so after a gate failure every other arm runs until
  it answers or the deadline passes; each row records every arm's ms, gate, reason, searches and error code, and
  replay_grace() computes offline what each grace value would have returned, from one paid run.
- --longer: runs backend.longer_look (OpenAI + Claude Sonnet, Gemini as the backup) instead of quick_search.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ASTER_IOS = HERE.parent.parent
BACKEND = ASTER_IOS / "backend"
OUT = HERE / "out"
LEDGER = OUT / "race-local-ledger.json"
sys.path.insert(0, str(BACKEND))

import ai_backend  # noqa: E402
from bench import OPENAI_ENV, PROVIDERS_ENV, _parse_env  # noqa: E402  (the bench's literal .env reader)

# Worst case per launched arm (USD; providerbench RESULTS.md per-call costs, rounded up). The longer look's arms search
# up to three times (Sonnet 5.5 cost $0.044 a call on the bench).
ARM_WORST_USD = {"openai": 0.02, "anthropic": 0.035, "gemini": 0.04}
LONGER_ARM_WORST_USD = {"openai": 0.05, "anthropic": 0.07, "gemini": 0.04}
REPLAY_GRACES = (0.5, 1.0, 2.0, 3.0)
# The production backup window, read before --to-completion stretches the in-process one.
PRODUCTION_BACKUP_GRACE = ai_backend.QUICK_BACKUP_GRACE_SECONDS
TZ = "Europe/London"
PLACE = {"city": "London", "country": "GB"}


def _ledger() -> dict:
    if LEDGER.exists():
        return json.loads(LEDGER.read_text())
    return {"booked_usd": 0.0, "runs": []}


def replay_grace(arms: list, grace_s: float, backup_grace_s: float | None = None) -> dict:
    """What the quick race would have returned with another grace, replayed from arms recorded with --to-completion:
    {"provider": arm or None, "outcome": "pass" | "fallback" | "none", "ms": when the race returns}. The rules are
    OpenAIBackend.quick_search's: the first pass wins; the first gate failure becomes the fallback and opens grace_s;
    a Haiku backup started when Gemini errored keeps backup_grace_s from its launch. An arm that never answered in the
    recorded run ("abandoned" or "skipped") never answers here. Pure: no network."""
    grace = grace_s * 1000
    backup = (grace_s if backup_grace_s is None else backup_grace_s) * 1000
    launched = {arm["arm"] for arm in arms if arm.get("gate") != "skipped"}
    returned = sorted((arm["ms"], arm["arm"], arm["gate"]) for arm in arms
                      if arm.get("gate") in ("pass", "fail", "error") and isinstance(arm.get("ms"), (int, float)))
    answered_at = {name: ms for ms, name, _ in returned}
    fallback = fail_by = backup_at = None
    for ms, name, gate in returned:
        if fail_by is not None and ms > fail_by:
            break
        if gate == "error":
            if name == "gemini" and "anthropic" in launched:
                backup_at = ms
                if fail_by is not None:
                    fail_by = max(fail_by, ms + backup)
            continue
        if gate == "pass":
            return {"provider": name, "outcome": "pass", "ms": ms}
        if fallback is None:
            fallback, fail_by = name, ms + grace
            if backup_at is not None and answered_at.get("anthropic", float("inf")) > ms:
                fail_by = max(fail_by, backup_at + backup)
    if fallback is None:
        return {"provider": None, "outcome": "none", "ms": returned[-1][0] if returned else None}
    still_out = [name for name in launched if answered_at.get(name, float("inf")) > fail_by]
    end = fail_by if still_out else max(ms for ms, _, _ in returned if ms <= fail_by)
    return {"provider": fallback, "outcome": "fallback", "ms": round(end)}


def _run_to_completion():
    """Every grace window equals the deadline (in this process only)."""
    ai_backend.QUICK_FAIL_GRACE_SECONDS = ai_backend.QUICK_SEARCH_LONG_DEADLINE_SECONDS
    ai_backend.QUICK_BACKUP_GRACE_SECONDS = ai_backend.QUICK_SEARCH_LONG_DEADLINE_SECONDS
    ai_backend.LONGER_FAIL_GRACE_SECONDS = ai_backend.LONGER_LOOK_DEADLINE_SECONDS


def _arm_text(arm: dict) -> str:
    return (f"{arm['arm']}:{arm['gate']}:{arm['ms']}" + (f":{arm['reason']}" if arm.get("reason") else "")
            + (f":s{arm['searches']}" if "searches" in arm else "") + (f":{arm['code']}" if arm.get("code") else ""))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--n", type=int, default=10)
    parser.add_argument("--offset", type=int, default=0)
    parser.add_argument("--cap", type=float, default=3.0)
    parser.add_argument("--tag", default="main")
    parser.add_argument("--questions", default="questions.json")
    parser.add_argument("--to-completion", action="store_true")
    parser.add_argument("--longer", action="store_true")
    args = parser.parse_args()
    questions_path = Path(args.questions)
    if not questions_path.is_absolute():
        questions_path = HERE / questions_path
    questions = json.loads(questions_path.read_text())["quick"][args.offset:args.offset + args.n]
    keys = {**_parse_env(OPENAI_ENV), **_parse_env(PROVIDERS_ENV)}
    environ = {"ASTER_OPENAI_API_KEY": keys.get("ASTER_OPENAI_API_KEY", ""),
               "ANTHROPIC_API_KEY": keys.get("ANTHROPIC_API_KEY", ""), "GEMINI_API_KEY": keys.get("GEMINI_API_KEY", "")}
    config = ai_backend.load_config(Path("/nonexistent-aster-race"), environ)
    present = {"openai": config.configured, "anthropic": bool(config.anthropic_api_key), "gemini": bool(config.gemini_api_key)}
    print("keys present:", present)
    if not config.configured:
        return 2
    if args.to_completion:
        _run_to_completion()
    worst_table = LONGER_ARM_WORST_USD if args.longer else ARM_WORST_USD
    backend = ai_backend.OpenAIBackend(config)
    search = backend.longer_look if args.longer else backend.quick_search
    OUT.mkdir(exist_ok=True)
    ledger = _ledger()
    rows = []
    for question in questions:
        worst = sum(worst_table[arm] for arm, ok in present.items() if ok)
        if ledger["booked_usd"] + worst > args.cap:
            print("cap reached before", question["id"])
            break
        ledger["booked_usd"] = round(ledger["booked_usd"] + worst, 4)
        LEDGER.write_text(json.dumps(ledger, indent=1))
        started = time.monotonic()
        row = {"tag": args.tag, "qid": question["id"], "mode": "longer" if args.longer else "quick",
               "to_completion": args.to_completion, "query_chars": len(question["q"][:300])}
        try:
            result = search({"query": question["q"][:300], "timezone": TZ, "place": PLACE}, environ=environ)
            # arms carry ms and gate, and (S1023) searches, reason on "fail", code / status / cause on "error".
            row.update(ok=True, provider=result["provider"], model=result["model"], arms=result["arms"],
                       server_ms=result["elapsedMs"], unsure=result["unsure"], gate=ai_backend.quick_gate(result)[1],
                       answer=result["answer"], facts=result["facts"], fact=result.get("fact"),
                       visual=(result.get("visual") or {}).get("kind"), sources=len(result["sources"]))
        except ai_backend.BackendError as error:
            row.update(ok=False, error=error.code)
        row["ms"] = round((time.monotonic() - started) * 1000)
        if args.to_completion and not args.longer and row.get("arms"):
            row["replay"] = {str(grace): replay_grace(row["arms"], grace, PRODUCTION_BACKUP_GRACE)
                             for grace in REPLAY_GRACES}
        launched = [arm["arm"] for arm in row.get("arms", []) if arm.get("gate") != "skipped"] or ["openai"]
        booked = round(sum(worst_table[arm] for arm in launched), 4)
        ledger["booked_usd"] = round(ledger["booked_usd"] - worst + booked, 4)
        ledger["runs"].append({"tag": args.tag, "qid": question["id"], "arms": launched, "usd_worst": booked})
        LEDGER.write_text(json.dumps(ledger, indent=1))
        rows.append(row)
        with (OUT / "race-local-rows.jsonl").open("a") as handle:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")
        arms = " ".join(_arm_text(arm) for arm in row.get("arms", []))
        print(f"{question['id']} {row['ms']:>6} ms {row.get('provider', row.get('error')):>9} {row.get('gate', '')} | {arms}")
    ok = [row for row in rows if row["ok"]]
    times = sorted(row["ms"] for row in ok)
    if times:
        def pct(p):
            return times[min(len(times) - 1, int(round(p * (len(times) - 1))))]
        wins = {}
        for row in ok:
            wins[row["provider"]] = wins.get(row["provider"], 0) + 1
        print(f"n={len(rows)} ok={len(ok)} usable={sum(1 for r in ok if r['gate'] == 'pass')} "
              f"unsure={sum(1 for r in ok if r['unsure'])} p50={pct(0.5)} p90={pct(0.9)} max={times[-1]} wins={wins} "
              f"booked_worst=${ledger['booked_usd']:.2f}")
    replays = [row["replay"] for row in rows if row.get("replay")]
    for grace in REPLAY_GRACES:
        outcomes = [replay[str(grace)] for replay in replays]
        if outcomes:
            done = sorted(outcome["ms"] for outcome in outcomes if outcome["ms"] is not None)
            print(f"replay grace={grace}s: pass={sum(1 for o in outcomes if o['outcome'] == 'pass')} "
                  f"fallback={sum(1 for o in outcomes if o['outcome'] == 'fallback')} "
                  f"none={sum(1 for o in outcomes if o['outcome'] == 'none')} "
                  f"p50={done[len(done) // 2] if done else '-'} max={done[-1] if done else '-'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
