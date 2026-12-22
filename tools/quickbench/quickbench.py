#!/usr/bin/env python3
"""quickbench (reduced): time and grade shortlisted quick_search configs directly against OpenAI.

WHAT THIS IS: this Mac -> OpenAI Responses + web_search, using the backend's own request builder
(`ai_backend.build_quick_search_request`) with only model / service_tier / reasoning swapped per arm,
and the route's own parser (`ai_backend._extract_quick`). It is NOT the deployed aster-api, NOT the
iPhone, NOT cellular and NOT the glasses.

The request is sent with "stream": true so time to first byte (TTFB: response headers), first SSE event
and first answer token can be seen; the route itself is non-streaming, and the final `response.completed`
object is parsed exactly as the route parses its non-streaming body. A streamed total is close to, not
identical to, the route's total.

SPEND: every call is booked in the ledger (--ledger) before the next one starts. The run refuses to start
a call when the ledger's call count reaches its `call_cap` or its estimated spend would pass `usd_cap`; a
run that skipped anything prints "[cap] INCOMPLETE" and exits 3. Nothing is retried.

KEY HANDLING: ASTER_OPENAI_API_KEY is parsed from backend/.env.local inside this process with
the backend's _read_local_config. It is never printed, logged, written, put in the environment or on a
command line. Rows never contain headers.

OUTPUT: rows (with model text, for grading) go to ~/Library/Caches/aster-work/quickbench/rows-<tag>.jsonl
only, never into the repo.
"""
from __future__ import annotations

import argparse
import http.client
import json
import ssl
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ASTER_IOS = HERE.parent.parent
BACKEND_DIR = ASTER_IOS / "backend"
ENV_FILE = ASTER_IOS / "backend" / ".env.local"
WORK = Path.home() / "Library" / "Caches" / "aster-work"
ROWS_DIR = WORK / "quickbench"
LABEL = "Mac -> OpenAI Responses (streamed copy of the route's request); not aster-api, not iPhone, not cellular, not glasses"

sys.path.insert(0, str(BACKEND_DIR))
import ai_backend  # noqa: E402

# Arms (FAST_SEARCH_AND_VISION_SPEC.md section 7.2 shortlist). Only these three fields differ per arm.
# Round 1 (2026-10-01) ran A0-D at the then-pinned 200-token cap; it is fixed here so a rerun matches.
ARMS = {
    "A0": {"model": "gpt-4.1-mini", "service_tier": None, "reasoning": None, "max_output_tokens": 200},
    "A": {"model": "gpt-4.1-mini", "service_tier": "fast", "reasoning": None, "max_output_tokens": 200},
    "B": {"model": "gpt-6-luna", "service_tier": "fast", "reasoning": {"effort": "none"}, "max_output_tokens": 200},
    "C": {"model": "gpt-5.6-luna", "service_tier": "fast", "reasoning": {"effort": "none"}, "max_output_tokens": 200},
    "D": {"model": "gpt-5.4-mini", "service_tier": "fast", "reasoning": {"effort": "none"}, "max_output_tokens": 200},
    "N": {"model": "gpt-4.1-nano", "service_tier": "fast", "reasoning": None, "max_output_tokens": 200},
    # Round 2 (2026-10-01): effort "none" still returned 25-200 reasoning tokens with web_search, and 3 of 15
    # reasoning-arm rows ended incomplete at the pinned 200-token cap; the same arms with a 400 cap.
    "B4": {"model": "gpt-6-luna", "service_tier": "fast", "reasoning": {"effort": "none"}, "max_output_tokens": 400},
    "C4": {"model": "gpt-5.6-luna", "service_tier": "fast", "reasoning": {"effort": "none"}, "max_output_tokens": 400},
    "D4": {"model": "gpt-5.4-mini", "service_tier": "fast", "reasoning": {"effort": "none"}, "max_output_tokens": 400},
    # S1023 C13 (docs/s1023/backend-design.md): the route's body since then, gpt-6-luna with a 600-token ceiling.
    "B6": {"model": "gpt-6-luna", "service_tier": "fast", "reasoning": {"effort": "none"}, "max_output_tokens": 600},
}

# The five task prompts, written as the voice model would phrase a quick_search query.
PROMPTS = [
    {"id": "weather", "query": "What's the weather in London right now?"},
    {"id": "football", "query": "What was the latest Premier League result?"},
    {"id": "museum", "query": "Is the British Museum open today?"},
    {"id": "fx", "query": "What's the pound to euro exchange rate right now?"},
    {"id": "news", "query": "What's the top UK news headline today?"},
]

# USD per 1M tokens (input, cached input, output) from aster-work/raw/pricing.md, short context.
PRICES = {
    "standard": {"gpt-6-luna": (0.10, 0.01, 0.50), "gpt-5.6-luna": (0.20, 0.02, 1.20),
                 "gpt-5.4-mini": (0.75, 0.075, 4.50), "gpt-4.1-mini": (0.40, 0.10, 1.60),
                 "gpt-4.1-nano": (0.10, 0.025, 0.40)},
    "fast": {"gpt-6-luna": (0.20, 0.02, 1.00), "gpt-5.6-luna": (0.40, 0.04, 2.40),
             "gpt-5.4-mini": (1.50, 0.15, 9.00), "gpt-4.1-mini": (0.70, 0.175, 2.80),
             "gpt-4.1-nano": (0.20, 0.05, 0.80)},
}
WEB_SEARCH_CALL_USD = 0.01   # $10 / 1k calls
WORST_CASE_CALL_USD = 0.05   # spec section 7.6
FAST_TIERS = {"fast", "priority"}


def call_cost(model: str, returned_tier: str | None, usage: dict | None, searches: int) -> float:
    """Estimated USD for one call: tokens at the RETURNED tier's rates plus the per-search fee."""
    table = PRICES["fast" if returned_tier in FAST_TIERS else "standard"]
    p = table.get(model)
    usage = usage or {}
    cached = ((usage.get("input_tokens_details") or {}).get("cached_tokens") or 0)
    fresh = max(0, (usage.get("input_tokens") or 0) - cached)
    tokens = 0.0 if p is None else (fresh * p[0] + cached * p[1] + (usage.get("output_tokens") or 0) * p[2]) / 1e6
    return round(tokens + WEB_SEARCH_CALL_USD * searches, 6)


def arm_request(arm: str, query: str, timezone: str, place: dict | None, now: float | None = None) -> dict:
    """The route's pinned request for this task, with the arm's model / tier / reasoning swapped in."""
    payload = {"query": query, "timezone": timezone}
    if place:
        payload["place"] = place
    request = ai_backend.build_quick_search_request(ai_backend.validate_quick_search(payload), now)
    spec = ARMS[arm]
    request["model"] = spec["model"]
    request.pop("service_tier", None)
    request.pop("reasoning", None)
    if spec["service_tier"] is not None:
        request["service_tier"] = spec["service_tier"]
    if spec["reasoning"] is not None:
        request["reasoning"] = dict(spec["reasoning"])
    if spec.get("max_output_tokens"):
        request["max_output_tokens"] = spec["max_output_tokens"]
    return request


def ledger_read(path: Path) -> dict:
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return {}


def ledger_book(path: Path, entry: dict) -> dict:
    data = ledger_read(path)
    data.setdefault("calls", []).append(entry)
    data["quick_calls"] = len(data["calls"])
    data["est_cost_usd"] = round(sum(c.get("est_cost_usd", 0) for c in data["calls"]), 5)
    path.write_text(json.dumps(data, indent=1))
    return data


def cap_allows(data: dict) -> bool:
    if data.get("quick_calls", 0) >= data.get("call_cap", 0):
        return False
    return data.get("est_cost_usd", 0.0) + WORST_CASE_CALL_USD <= data.get("usd_cap", 0.0)


def stream_once(key: str, request: dict, timeout: float = 20.0) -> dict:
    """POST the request with stream:true; return timings (ms from send) and the completed response object."""
    body = json.dumps({**request, "stream": True}).encode()
    conn = http.client.HTTPSConnection("api.openai.com", 443, timeout=timeout, context=ssl.create_default_context())
    t0 = time.perf_counter()
    ms = lambda t: None if t is None else round((t - t0) * 1000, 1)  # noqa: E731
    out = {"status": None, "error": None, "completed": None}
    t_first_event = t_first_text = t_search_done = None
    try:
        conn.request("POST", "/v1/responses", body=body, headers={
            "Authorization": "Bearer " + key, "Content-Type": "application/json", "Accept": "text/event-stream"})
        resp = conn.getresponse()
        t_headers = time.perf_counter()
        out["status"] = resp.status
        if resp.status != 200:
            raw = resp.read(65536)
            try:
                err = json.loads(raw).get("error") or {}
                out["error"] = {"type": err.get("type"), "code": err.get("code"), "param": err.get("param"),
                                "message": str(err.get("message"))[:300]}
            except ValueError:
                out["error"] = {"message": "non-json error body"}
        else:
            event_type = None
            while True:
                line = resp.readline()
                if not line:
                    break
                line = line.decode("utf-8", "replace").rstrip("\r\n")
                if line.startswith("event:"):
                    event_type = line[6:].strip()
                    continue
                if not line.startswith("data:"):
                    continue
                now = time.perf_counter()
                if t_first_event is None:
                    t_first_event = now
                data = line[5:].strip()
                if data == "[DONE]":
                    break
                try:
                    ev = json.loads(data)
                except ValueError:
                    continue
                typ = ev.get("type") or event_type
                if typ == "response.web_search_call.completed" and t_search_done is None:
                    t_search_done = now
                elif typ == "response.output_text.delta" and t_first_text is None:
                    t_first_text = now
                elif typ in ("response.completed", "response.incomplete", "response.failed"):
                    out["completed"] = ev.get("response")
                    out["terminal_event"] = typ
                    break
        t_end = time.perf_counter()
    except (OSError, http.client.HTTPException) as e:
        t_headers = t_headers if "t_headers" in locals() else None
        t_end = time.perf_counter()
        out["error"] = {"message": type(e).__name__}
    finally:
        conn.close()
    out["timing"] = {"ttfb_headers_ms": ms(t_headers), "first_event_ms": ms(t_first_event),
                     "search_done_ms": ms(t_search_done), "first_text_ms": ms(t_first_text), "total_ms": ms(t_end)}
    return out


def run_row(key: str, arm: str, prompt: dict, timezone: str, place: dict | None, run: int, tag: str) -> dict:
    request = arm_request(arm, prompt["query"], timezone, place)
    got = stream_once(key, request)
    response = got.get("completed")
    output = (response or {}).get("output") or []
    searches = sum(1 for o in output if isinstance(o, dict) and o.get("type") == "web_search_call"
                   and o.get("status") == "completed")
    fcalls = sum(1 for o in output if isinstance(o, dict) and o.get("type") == "function_call")
    usage = (response or {}).get("usage") or {}
    returned_tier = (response or {}).get("service_tier")
    row = {"kind": "quick_row", "label": LABEL, "tag": tag, "at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
           "arm": arm, "model": ARMS[arm]["model"], "requested_tier": ARMS[arm]["service_tier"],
           "reasoning": ARMS[arm]["reasoning"], "returned_tier": returned_tier, "prompt": prompt["id"],
           "query": prompt["query"], "timezone": timezone, "place": place, "run": run,
           "http_status": got["status"], "api_error": got["error"], "terminal_event": got.get("terminal_event"),
           "timing": got["timing"], "web_search_calls": searches, "function_calls": fcalls,
           "usage": {k: v for k, v in usage.items() if isinstance(v, (int, dict))},
           "est_cost_usd": call_cost(ARMS[arm]["model"], returned_tier, usage, searches)}
    if response is not None:
        try:
            parsed = ai_backend._extract_quick(response)
            facts = parsed["facts"]
            row.update({"parse_error": None, "answer": parsed["answer"], "facts": facts, "unsure": parsed["unsure"],
                        "sources": [s.get("feed") or s.get("url") for s in parsed["sources"]], "live": parsed["live"],
                        "card": bool(facts), "answer_chars": len(parsed["answer"])})
        except ai_backend.BackendError as e:
            row.update({"parse_error": e.code, "card": False})
        # The model's own facts before the server's lens filter (to see why a card was dropped).
        texts = [c.get("text") for o in output if isinstance(o, dict) and o.get("type") == "message"
                 for c in (o.get("content") or []) if isinstance(c, dict) and c.get("type") == "output_text"]
        try:
            raw = json.loads("".join(t for t in texts if isinstance(t, str)))
            row["raw_facts"] = raw.get("facts") if isinstance(raw, dict) else None
        except ValueError:
            row["raw_facts"] = None
        row["incomplete_details"] = response.get("incomplete_details")
        row["server_reasoning"] = response.get("reasoning")
        row["server_max_output_tokens"] = response.get("max_output_tokens")
    return row


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--arms", default="A0,A,B,C,D")
    ap.add_argument("--prompts", default=",".join(p["id"] for p in PROMPTS))
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--timezone", default="Europe/London")
    ap.add_argument("--place", default="London,GB", help='"City,CC", or "" for none')
    ap.add_argument("--ledger", required=True, type=Path, help="ledger with call_cap / usd_cap / budget set")
    ap.add_argument("--tag", required=True)
    args = ap.parse_args()
    ledger = ledger_read(args.ledger)
    if not ledger.get("budget") or not ledger.get("call_cap") or not ledger.get("usd_cap"):
        raise SystemExit("the ledger needs budget, call_cap and usd_cap set before any paid call")
    values = ai_backend._read_local_config(ENV_FILE)
    key = values.get("ASTER_OPENAI_API_KEY", "")
    del values
    if not key:
        raise SystemExit("ASTER_OPENAI_API_KEY not found in backend/.env.local")
    place = None
    if args.place:
        city, _, country = args.place.rpartition(",")
        place = {"city": city.strip(), "country": country.strip()}
    arms = [a.strip() for a in args.arms.split(",") if a.strip()]
    prompts = [p for pid in args.prompts.split(",") for p in PROMPTS if p["id"] == pid.strip()]
    ROWS_DIR.mkdir(parents=True, exist_ok=True)
    rows_path = ROWS_DIR / f"rows-{args.tag}.jsonl"
    skipped = 0
    for run in range(args.runs):
        for i, prompt in enumerate(prompts):
            # Rotate the arm order per prompt so no arm always goes first.
            order = arms[i % len(arms):] + arms[:i % len(arms)]
            for arm in order:
                if not cap_allows(ledger_read(args.ledger)):
                    skipped += 1
                    continue
                row = run_row(key, arm, prompt, args.timezone, place, run, args.tag)
                with rows_path.open("a") as f:
                    f.write(json.dumps(row) + "\n")
                ledger_book(args.ledger, {"at": row["at"], "source": "quickbench", "tag": args.tag, "arm": arm,
                                          "prompt": prompt["id"], "http_status": row["http_status"],
                                          "returned_tier": row["returned_tier"], "est_cost_usd": row["est_cost_usd"],
                                          "total_ms": row["timing"]["total_ms"]})
                t = row["timing"]
                print(f"{arm:3s} {prompt['id']:9s} http={row['http_status']} tier={row['returned_tier']} "
                      f"ttfb={t['ttfb_headers_ms']} text1={t['first_text_ms']} total={t['total_ms']} "
                      f"card={row.get('card')} err={row.get('parse_error') or (row['api_error'] or {}).get('code')} "
                      f"${row['est_cost_usd']}", flush=True)
    del key
    if skipped:
        print(f"[cap] INCOMPLETE: {skipped} call(s) skipped by the ledger cap", file=sys.stderr)
        sys.exit(3)


if __name__ == "__main__":
    main()
