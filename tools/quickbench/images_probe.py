#!/usr/bin/env python3
"""images_probe: ONE capped paid call to see whether gpt-6-luna's web_search returns image results (Patch M4,
docs/visuals-m4/SPEC.md section 3.5, BUILD_PLAN.md P4 item 8). For the founder to run and decide on
ASTER_QUICK_IMAGES. Written by an agent; NOT run by it.

WHAT THIS IS: this Mac -> OpenAI Responses, using the backend's own quick request builder with images=True
(exactly what ASTER_QUICK_IMAGES=on would send: search_content_types ["image", "text"], image_settings
max_results 2, include web_search_call.results), the pinned model (ai_backend.QUICK_SEARCH_MODEL), fast tier,
effort none and max_output_tokens 400 (QUICK_SEARCH_MAX_OUTPUT_TOKENS). One query, one call, never retried.
It is NOT the deployed aster-api, NOT Cloud Run, NOT the iPhone and NOT the glasses. It changes no setting and
no production variable.

WHY: VOICE_ROUTE.md says image search is untested on luna. If the model refuses the image fields (an HTTP 400),
turning ASTER_QUICK_IMAGES on would break EVERY quick search; if it accepts them, this shows how many image
results come back, whether the route's parser keeps one (only from an already-cited page), and the latency.

SPEND: about $0.01-0.03 (one fast-tier call plus one web search). The call is booked in a ledger (--ledger, the
quickbench format) and refused unless the ledger has budget, call_cap and usd_cap set and room for one more call
(quickbench.cap_allows). Nothing is retried.

KEY HANDLING: as quickbench: ASTER_OPENAI_API_KEY is parsed from backend/.env.local inside this process
by the backend's _read_local_config; never printed, logged, written, put in the environment or on a command line.

OUTPUT: one JSON summary line on stdout (status, timings, counts, image hosts only; no headers, no key) and the
full row in ~/Library/Caches/aster-work/quickbench/rows-<tag>.jsonl.

Usage (founder):
  python3 tools/quickbench/images_probe.py --ledger ~/Library/Caches/aster-work/ledgers/images-probe.json \
      --tag images-probe-1 [--query "show me the Pret flat white"] --yes
"""
from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.parse
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import quickbench as qb  # noqa: E402  (also puts backend/ on sys.path and imports ai_backend)

ai_backend = qb.ai_backend
DEFAULT_QUERY = "How much is a flat white at Pret?"
LABEL = ("Mac -> OpenAI Responses, quick request with images=True (ASTER_QUICK_IMAGES on); "
         "not aster-api, not iPhone, not cellular, not glasses")


def probe_request(query: str, timezone: str, place: dict | None, now: float | None = None) -> dict:
    """The route's pinned quick request with images on; nothing else differs from production."""
    payload = {"query": query, "timezone": timezone}
    if place:
        payload["place"] = place
    request = ai_backend.build_quick_search_request(ai_backend.validate_quick_search(payload), now, images=True)
    assert request["max_output_tokens"] == ai_backend.QUICK_SEARCH_MAX_OUTPUT_TOKENS == 400
    assert request["model"] == ai_backend.QUICK_SEARCH_MODEL
    return request


def summarise(got: dict) -> dict:
    """Counts and hosts only: never a URL path, header or key."""
    response = got.get("completed") or {}
    output = response.get("output") or []
    image_results = [result for item in output if isinstance(item, dict) and item.get("type") == "web_search_call"
                     for result in (item.get("results") or []) if isinstance(result, dict)
                     and result.get("type") == "image_result"]
    summary = {"label": LABEL, "http_status": got.get("status"), "api_error": got.get("error"),
               "terminal_event": got.get("terminal_event"), "timing": got.get("timing"),
               "returned_tier": response.get("service_tier"), "image_results": len(image_results),
               "image_hosts": sorted({(urllib.parse.urlsplit(str(r.get("thumbnail_url") or r.get("image_url") or ""))
                                       .hostname or "-") for r in image_results}),
               "usage": {k: v for k, v in (response.get("usage") or {}).items() if isinstance(v, (int, dict))}}
    if response:
        try:
            parsed = ai_backend._extract_quick(response)
            summary.update({"parse_error": None, "route_image_kept": parsed["image"] is not None,
                            "facts": len(parsed["facts"]), "visual": (parsed.get("visual") or {}).get("kind")})
        except ai_backend.BackendError as error:
            summary.update({"parse_error": error.code, "route_image_kept": False})
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--query", default=DEFAULT_QUERY)
    parser.add_argument("--timezone", default="Europe/London")
    parser.add_argument("--place", default="London,GB", help='"City,CC", or "" for none')
    parser.add_argument("--ledger", required=True, type=Path)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--yes", action="store_true", help="confirm the one paid call")
    args = parser.parse_args()
    place = None
    if args.place:
        city, _, country = args.place.rpartition(",")
        place = {"city": city.strip(), "country": country.strip()}
    request = probe_request(args.query, args.timezone, place)
    if not args.yes:
        print(json.dumps({"dry_run": True, "would_send": {k: request[k] for k in
                                                          ("model", "max_output_tokens", "tools", "include")}}))
        return
    ledger = qb.ledger_read(args.ledger)
    if not ledger.get("budget") or not ledger.get("call_cap") or not ledger.get("usd_cap"):
        raise SystemExit("the ledger needs budget, call_cap and usd_cap set before any paid call")
    if not qb.cap_allows(ledger):
        raise SystemExit("[cap] the ledger has no room for one more call")
    values = ai_backend._read_local_config(qb.ENV_FILE)
    key = values.get("ASTER_OPENAI_API_KEY", "")
    del values
    if not key:
        raise SystemExit("ASTER_OPENAI_API_KEY not found in backend/.env.local")
    got = qb.stream_once(key, request)
    del key
    response = got.get("completed") or {}
    searches = sum(1 for item in response.get("output") or [] if isinstance(item, dict)
                   and item.get("type") == "web_search_call" and item.get("status") == "completed")
    summary = summarise(got)
    summary["est_cost_usd"] = qb.call_cost(request["model"], response.get("service_tier"), response.get("usage"), searches)
    summary["at"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    qb.ROWS_DIR.mkdir(parents=True, exist_ok=True)
    with (qb.ROWS_DIR / f"rows-{args.tag}.jsonl").open("a") as rows:
        rows.write(json.dumps({**summary, "query": args.query, "completed": response}) + "\n")
    qb.ledger_book(args.ledger, {"at": summary["at"], "source": "images_probe", "tag": args.tag,
                                 "http_status": summary["http_status"], "returned_tier": summary["returned_tier"],
                                 "est_cost_usd": summary["est_cost_usd"],
                                 "total_ms": (summary["timing"] or {}).get("total_ms")})
    print(json.dumps(summary))


if __name__ == "__main__":
    main()
