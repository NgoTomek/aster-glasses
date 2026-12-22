#!/usr/bin/env python3
"""One paid smoke call of POST /api/device/search/quick through the in-process route.

WHAT THIS IS: this Mac -> a local server.py on 127.0.0.1 (a fresh in-memory test pairing) -> OpenAI
Responses + web_search, using the backend's own route, guards, request builder and parser. It is NOT the
deployed aster-api, NOT the iPhone, NOT cellular and NOT the glasses.

SPEND: one upstream call per run (about $0.01-0.03). The ledger refuses a second run unless --again is
given, and every run is recorded there. Nothing is retried.

KEY HANDLING: ASTER_OPENAI_API_KEY is parsed from backend/.env.local inside this process with
the backend's _read_local_config and passed to the backend object only. It is never printed, logged,
written or put in the environment or on a command line.

OUTPUT: a sanitized summary on stdout and in the ledger (status, ms, code, lengths, tier, source kinds).
The full raw upstream response (it contains model and web text) is kept only under
~/Library/Caches/aster-work/quick-smoke/ for checking the undocumented feed-source shape.
"""
from __future__ import annotations

import argparse
import http.client
import json
import secrets
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ASTER_IOS = HERE.parent.parent
BACKEND_DIR = ASTER_IOS / "backend"
ENV_FILE = ASTER_IOS / "backend" / ".env.local"
WORK = Path.home() / "Library" / "Caches" / "aster-work"
LEDGER = WORK / "ledgers" / "quick-smoke-ledger.json"
RAW_DIR = WORK / "quick-smoke"
LABEL = "Mac -> local server.py route -> OpenAI; not aster-api, not iPhone, not cellular, not glasses"

sys.path.insert(0, str(BACKEND_DIR))
import ai_backend  # noqa: E402
from pairing import PairingRelay  # noqa: E402
from server import QUICK_SEARCH_PATH, AsterServer  # noqa: E402


class RecordingOpener:
    """Wraps the backend's no-redirect opener and keeps the raw response body in memory only."""

    def __init__(self):
        import urllib.request
        self.inner = urllib.request.build_opener(ai_backend._NoRedirect())
        self.raw = None
        self.status = None

    def open(self, request, timeout):
        response = self.inner.open(request, timeout=timeout)
        body = response.read(ai_backend.MAX_RESPONSE_BYTES + 1)
        self.raw, self.status = body, getattr(response, "status", None)
        response.close()
        import email.message
        import io

        class Replay(io.BytesIO):
            headers = email.message.Message()
        return Replay(body)


def shape(value, depth=0):
    """Keys and types only, so the ledger never holds web or model text."""
    if depth > 6:
        return "…"
    if isinstance(value, dict):
        return {key: shape(item, depth + 1) for key, item in value.items()}
    if isinstance(value, list):
        return [shape(value[0], depth + 1), f"len={len(value)}"] if value else []
    return type(value).__name__


def ledger_read():
    try:
        return json.loads(LEDGER.read_text())
    except (OSError, ValueError):
        return {"runs": []}


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--query", default="weather Leeds this afternoon")
    ap.add_argument("--timezone", default="Europe/London")
    ap.add_argument("--place", default="Leeds,GB", help='"City,CC", or "" for none')
    ap.add_argument("--again", action="store_true", help="allow another paid call after a recorded one")
    args = ap.parse_args()
    ledger = ledger_read()
    if ledger["runs"] and not args.again:
        print(f"[cap] {len(ledger['runs'])} smoke call(s) already recorded in {LEDGER}; pass --again only with approval.",
              file=sys.stderr)
        sys.exit(3)
    values = ai_backend._read_local_config(ENV_FILE)
    opener = RecordingOpener()
    backend = ai_backend.OpenAIBackend(ai_backend.Config(values.get("ASTER_OPENAI_API_KEY", "")), opener)
    del values
    if not backend.config.configured:
        raise SystemExit("ASTER_OPENAI_API_KEY not found in backend/.env.local")
    relay = PairingRelay()
    server = AsterServer(port=0, backend=backend, pairing=relay, quick_search_daily_cap_value=1)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        owner = secrets.token_urlsafe(32)
        relay.attach(owner)
        pending = relay.start()
        relay.claim(owner, pending["code"], True)
        device = relay.approve(pending["pairSecret"], True)["deviceToken"]
        body = {"query": args.query, "timezone": args.timezone}
        if args.place:
            city, _, country = args.place.rpartition(",")
            body["place"] = {"city": city.strip(), "country": country.strip()}
        host = f"127.0.0.1:{server.server_port}"
        started = time.perf_counter()
        connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=30)
        connection.request("POST", QUICK_SEARCH_PATH, body=json.dumps(body).encode(),
                           headers={"Host": host, "Origin": "http://" + host, "Content-Type": "application/json",
                                    "X-Aster-Device": device})
        response = connection.getresponse()
        raw = response.read()
        wall_ms = round((time.perf_counter() - started) * 1000, 1)
        connection.close()
    finally:
        server.shutdown()
        server.server_close()
    result = json.loads(raw)
    upstream = None
    stamp = time.strftime("%Y%m%dT%H%M%S")
    if opener.raw is not None:
        RAW_DIR.mkdir(parents=True, exist_ok=True)
        (RAW_DIR / f"raw-{stamp}.json").write_bytes(opener.raw)
        try:
            upstream = json.loads(opener.raw)
        except ValueError:
            upstream = None
    output = (upstream or {}).get("output") or []
    search_sources = [source for item in output if isinstance(item, dict) and item.get("type") == "web_search_call"
                      for source in ((item.get("action") or {}).get("sources") or [])]
    summary = {
        "at": stamp, "label": LABEL, "route_status": response.status, "wall_ms": wall_ms,
        "error": (result.get("error") or {}).get("code"), "upstream_http_status": opener.status,
        "model": result.get("model"), "serviceTier": result.get("serviceTier"), "elapsedMs": result.get("elapsedMs"),
        "answer_chars": len(result.get("answer") or ""), "facts_chars": [len(fact) for fact in result.get("facts") or []],
        "unsure": result.get("unsure"), "live": result.get("live"),
        "sources": [{"id": s.get("id"), "feed": s.get("feed"), "has_url": s.get("url") is not None}
                    for s in result.get("sources") or []],
        "upstream_status": (upstream or {}).get("status"),
        "upstream_output_types": [item.get("type") for item in output if isinstance(item, dict)],
        "web_search_calls": sum(1 for item in output if isinstance(item, dict) and item.get("type") == "web_search_call"),
        "raw_source_shapes": sorted({json.dumps(shape(source), sort_keys=True) for source in search_sources}),
        "raw_feed_like": sorted({str(v) for source in search_sources if isinstance(source, dict)
                                 for v in source.values() if isinstance(v, str) and v.startswith("oai-")}),
        "usage": {k: v for k, v in ((upstream or {}).get("usage") or {}).items() if isinstance(v, int)},
        "query_chars": len(args.query), "place_sent": bool(args.place),
    }
    LEDGER.parent.mkdir(parents=True, exist_ok=True)
    ledger["runs"].append(summary)
    LEDGER.write_text(json.dumps(ledger, indent=2))
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
