#!/usr/bin/env python3
"""R1 replay for Memory import M5 (SPEC.md rev 2 section 9.3): every synthetic fixture through a LOCAL aster-api.

WHAT THIS IS: this Mac -> an in-process server.py on 127.0.0.1 (a fresh in-memory test pairing) -> the import route
POST /api/device/memory/import -> the live readers (Gemini, OpenAI, Anthropic) with the backend's own validator,
request builders, reconcile and expansion. It is NOT the deployed aster-api, NOT the iPhone (no phone OCR, no
acceptance guards, no merge), NOT the glasses. Fixtures are synthetic (invented university, no personal data).

DEFAULT IS A DRY RUN: it builds every request exactly as the phone would (JPEG re-encode <= 2,048 px q0.85 without
EXIF; a raw PDF part when <= 6 MB and <= 20 pages), validates each with the backend's validate_memory_import, and
prints sizes. No network. `--live` sends them (paid provider calls; founder approval for synthetic fixtures only).

KEYS: read inside this process from dotenv files (default backend/.env.providers of this tree; --env, repeatable),
allowlisted names only (ASTER_OPENAI_API_KEY / OPENAI_API_KEY, ANTHROPIC_API_KEY, GEMINI_API_KEY), handed to the
backend Config object and nowhere else: never printed, logged, written, put in the environment or on a command line.
The route needs an OpenAI key (server "configured"); without one every request is 503 not_configured.

OUTPUT: one record per fixture run (route JSON + per-upstream status, ms, usage and parsed body) under --out
(default ~/Library/Caches/aster-work/m5bench/<stamp>/), then score.py's table. `--recordings DIR` also writes the raw
reader responses per fixture for the backend tests (backend/tests/fixtures/m5/ is P4's; the integrator points it
there in Step 6). A ledger (~/Library/Caches/aster-work/ledgers/m5bench-ledger.json) counts live requests, no text.

    python3 tools/m5bench/replay.py                       # dry run: build + validate every request
    python3 tools/m5bench/replay.py --live --runs 3       # R1 (paid)
    python3 tools/m5bench/replay.py --live --only v1_png tt_ampm
"""
from __future__ import annotations

import argparse
import base64
import http.client
import io
import json
import re
import secrets
import stat
import sys
import threading
import time
import urllib.parse
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
TREE = HERE.parent.parent
BACKEND_DIR = TREE / "backend"
FIXTURES = TREE / "docs" / "memory-import-m5" / "fixtures"
WORK = Path.home() / "Library" / "Caches" / "aster-work"
LEDGER = WORK / "ledgers" / "m5bench-ledger.json"
LABEL = "Mac -> local server.py import route -> live readers; not aster-api, not iPhone, not glasses; synthetic fixtures"

sys.path.insert(0, str(HERE))
import score  # noqa: E402

ALLOWED_KEYS = ("ASTER_OPENAI_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY")
MAX_IMAGE_SIDE = 2048
JPEG_QUALITY = 85
MAX_RAW_PDF = 5_900_000  # Step 6: the phone's ImportRequestBuilder.pdfRawMaxBytes (base64 + JSON must fit the 8 MiB body)
MAX_PDF_PAGES = 20
TIMEZONE = "Europe/London"
HTTP_TIMEOUT = 75


def read_provider_env(path: Path) -> dict[str, str]:
    """A small literal dotenv: allowlisted names only, no shell evaluation. Values never leave this dict."""
    if not path.exists():
        return {}
    st = path.lstat()
    if not stat.S_ISREG(st.st_mode) or st.st_size > 16384:
        raise ValueError("the provider env must be a regular file under 16 KiB")
    values = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        name, value = (part.strip() for part in line.split("=", 1))
        if name not in ALLOWED_KEYS:
            continue
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if value and len(value) <= 4096 and all(33 <= ord(c) <= 126 for c in value):
            values[name] = value
    return values


def redact(text: str, secrets_: dict[str, str]) -> str:
    for value in secrets_.values():
        if value:
            text = text.replace(value, "[redacted]")
    return re.sub(r"(sk-[A-Za-z0-9_-]{8,}|AIza[A-Za-z0-9_-]{8,})", "[redacted]", text)


# --- request building (what the phone sends) ---------------------------------------------------------------------


def pdf_pages(data: bytes) -> int:
    """Page count of a PDF by its page objects (the fixtures are uncompressed object streams)."""
    return len(re.findall(rb"/Type\s*/Page(?![s\w])", data))


def image_part(path: Path) -> dict:
    """Re-encode like the phone: <= 2,048 px long side, JPEG q0.85, no EXIF/GPS (a fresh encode carries none)."""
    from PIL import Image
    with Image.open(path) as img:
        img = img.convert("RGB")
        img.thumbnail((MAX_IMAGE_SIDE, MAX_IMAGE_SIDE))
        buf = io.BytesIO()
        img.save(buf, "JPEG", quality=JPEG_QUALITY)
    return {"type": "image", "mime": "image/jpeg", "data": base64.b64encode(buf.getvalue()).decode("ascii")}


def pdf_part(path: Path) -> dict:
    data = path.read_bytes()
    pages = pdf_pages(data)
    if len(data) > MAX_RAW_PDF or not 1 <= pages <= MAX_PDF_PAGES:
        raise ValueError(f"{path.name}: needs page renders (over 6 MB or 20 pages), not built by this bench")
    return {"type": "pdf", "mime": "application/pdf", "data": base64.b64encode(data).decode("ascii"), "pages": pages}


def schedule_ref(ref: str, truth: dict) -> dict:
    """What the phone sends about an existing set (titles masked on the phone; fixtures hold nothing sealed)."""
    s = truth["schedule"]
    titles = []
    for e in s["entries"]:
        if e["title"] not in titles:
            titles.append(e["title"])
    return {"ref": ref, "label": s.get("label") or "Autumn term 2026 timetable", "kind": s.get("kind", "classes"),
            "valid_from": s.get("valid_from"), "valid_to": s.get("valid_to"),
            "weekdays": sorted({e["weekday"] for e in s["entries"] if e.get("weekday")}), "titles": titles[:20]}


def build_request(bench: dict, prior: dict | None = None) -> dict:
    truth = score.truth_for(bench)
    issued = truth.get("issued", "2026-09-21")
    at = truth.get("at") or f"{issued}T13:05:00+01:00"
    parts = []
    for name in bench["files"]:
        path = FIXTURES / name
        parts.append(pdf_part(path) if path.suffix == ".pdf" else image_part(path))
    body = {"job": str(uuid.uuid4()), "origin": bench.get("origin", "share"), "timezone": TIMEZONE, "at": at,
            "parts": parts, "hint": "timetable", "notes": [], "schedules": []}
    if prior is not None:
        body["schedules"] = [schedule_ref("s1", prior)]
    return body


def plan(only: list[str] | None) -> list[dict]:
    """Bench rows to send, in an order where every "with" fixture is sent before its dependant."""
    rows = [b for b in score.BENCH if not b.get("union")]
    if only:
        wanted = set(only)
        for b in score.BENCH:
            if b["id"] in wanted and b.get("union"):
                wanted.update(b["union"])
        for b in list(rows):
            if b["id"] in wanted and b.get("with"):
                wanted.add(b["with"])
        rows = [b for b in rows if b["id"] in wanted]
    return rows


# --- live sending ------------------------------------------------------------------------------------------------


class RecordingOpener:
    """Wraps the backend's no-redirect opener; keeps each upstream response (status, ms, parsed body) in memory."""

    def __init__(self, ai_backend):
        import urllib.request
        self.inner = urllib.request.build_opener(ai_backend._NoRedirect())
        self.max = ai_backend.MAX_RESPONSE_BYTES
        self.lock = threading.Lock()
        self.calls: list[dict] = []

    def open(self, request, timeout):
        import email.message
        import urllib.error
        host = urllib.parse.urlsplit(request.full_url).hostname
        started = time.perf_counter()
        status, body = None, b""
        try:
            response = self.inner.open(request, timeout=timeout)
            body = response.read(self.max + 1)
            status = getattr(response, "status", None)
            response.close()
        except urllib.error.HTTPError as error:
            status, body = error.code, error.read(self.max + 1)
            self._keep(host, status, started, body)
            raise
        self._keep(host, status, started, body)

        class Replay(io.BytesIO):
            headers = email.message.Message()
        replay = Replay(body)
        replay.status = status
        return replay

    def _keep(self, host, status, started, body):
        try:
            parsed = json.loads(body)
        except ValueError:
            parsed = None
        with self.lock:
            self.calls.append({"host": host, "status": status, "ms": round((time.perf_counter() - started) * 1000, 1),
                               "body": parsed})

    def take(self) -> list[dict]:
        with self.lock:
            calls, self.calls = self.calls, []
        return calls


def _ledger_add(n: int) -> None:
    try:
        ledger = json.loads(LEDGER.read_text())
    except (OSError, ValueError):
        ledger = {"runs": []}
    ledger["runs"].append({"at": time.strftime("%Y-%m-%dT%H:%M:%S"), "requests": n, "label": LABEL})
    LEDGER.parent.mkdir(parents=True, exist_ok=True)
    LEDGER.write_text(json.dumps(ledger, indent=2))


def read_provider_envs(paths: list[Path]) -> dict[str, str]:
    """Several provider env files merged in order (a later file wins a name). Same rules as read_provider_env."""
    keys: dict[str, str] = {}
    for path in paths:
        keys.update(read_provider_env(path))
    return keys


def run_live(rows: list[dict], runs: int, env_paths: list[Path], out: Path, recordings: Path | None) -> int:
    sys.path.insert(0, str(BACKEND_DIR))
    import ai_backend
    from pairing import PairingRelay
    from server import AsterServer
    keys = read_provider_envs(env_paths)
    openai = keys.get("ASTER_OPENAI_API_KEY") or keys.get("OPENAI_API_KEY") or ""
    opener = RecordingOpener(ai_backend)
    config = ai_backend.Config(openai, anthropic_api_key=keys.get("ANTHROPIC_API_KEY", ""),
                               gemini_api_key=keys.get("GEMINI_API_KEY", ""))
    backend = ai_backend.OpenAIBackend(config, opener)
    present = sorted(name for name in ("openai", "anthropic", "gemini")
                     if {"openai": openai, "anthropic": config.anthropic_api_key, "gemini": config.gemini_api_key}[name])
    del openai
    print(f"[keys] providers present: {', '.join(present) or 'none'} (values never printed)")
    if not backend.config.configured:
        print("[stop] no OpenAI key in the provider env: the route answers 503 not_configured. Pass --env with "
              "a local env file that holds one.", file=sys.stderr)
        return 3
    relay = PairingRelay()
    server = AsterServer(port=0, backend=backend, pairing=relay)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    out.mkdir(parents=True, exist_ok=True)
    sent = 0
    try:
        owner = secrets.token_urlsafe(32)
        relay.attach(owner)
        pending = relay.start()
        relay.claim(owner, pending["code"], True)
        device = relay.approve(pending["pairSecret"], True)["deviceToken"]
        host = f"127.0.0.1:{server.server_port}"
        path = getattr(ai_backend, "MEMORY_IMPORT_PATH", "/api/device/memory/import")
        for run in range(runs):
            for bench in rows:
                prior = score.truth_for(score.BENCH_BY_ID[bench["with"]]) if bench.get("with") else None
                body = json.dumps(build_request(bench, prior)).encode()
                opener.take()
                started = time.perf_counter()
                conn = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=HTTP_TIMEOUT)
                conn.request("POST", path, body=body, headers={
                    "Host": host, "Origin": "http://" + host, "Content-Type": "application/json",
                    "Content-Length": str(len(body)), "X-Aster-Device": device})
                response = conn.getresponse()
                raw = response.read()
                wall = round((time.perf_counter() - started) * 1000, 1)
                conn.close()
                sent += 1
                try:
                    payload = json.loads(raw)
                except ValueError:
                    payload = None
                upstream = opener.take()
                record = {"v": 1, "fixture": bench["id"], "run": run, "label": LABEL,
                          "at": time.strftime("%Y-%m-%dT%H:%M:%S"), "status": response.status, "wall_ms": wall,
                          "request_bytes": len(body), "response": payload,
                          "upstream": [{**u, "usage": (u.get("body") or {}).get("usage")
                                        or (u.get("body") or {}).get("usageMetadata")} for u in upstream]}
                (out / f"{bench['id']}.run{run}.json").write_text(json.dumps(record, indent=1))
                if recordings is not None:
                    recordings.mkdir(parents=True, exist_ok=True)
                    (recordings / f"{bench['id']}.run{run}.readers.json").write_text(
                        json.dumps({"fixture": bench["id"], "synthetic": True, "upstream": record["upstream"]},
                                   indent=1))
                code = ((payload or {}).get("error") or {}).get("code")
                print(f"[{run}] {bench['id']}: {response.status}{' ' + code if code else ''} {wall} ms")
                if response.status == 404:
                    print("[stop] the import route is missing on this server.py (P4 not merged?)", file=sys.stderr)
                    return 4
    except Exception as error:   # keep key material out of any message
        print("[error] " + redact(f"{type(error).__name__}: {error}", keys), file=sys.stderr)
        return 5
    finally:
        server.shutdown()
        server.server_close()
        if sent:
            _ledger_add(sent)
        keys.clear()
    report = score.score_all(score.load_records(out))
    print(score.markdown(report))
    (out / "report.json").write_text(json.dumps(report, indent=2))
    return 0 if report["pass"] else 1


def dry_run(rows: list[dict]) -> int:
    """Build and validate every request; no network."""
    validate = None
    try:
        sys.path.insert(0, str(BACKEND_DIR))
        import ai_backend
        validate = getattr(ai_backend, "validate_memory_import", None)
    except Exception as error:   # the backend may be mid-edit; building still works
        print(f"[warn] backend not importable ({type(error).__name__}); requests built but not validated")
    bad = 0
    for bench in rows:
        prior = score.truth_for(score.BENCH_BY_ID[bench["with"]]) if bench.get("with") else None
        try:
            body = build_request(bench, prior)
            size = len(json.dumps(body))
            note = ""
            if validate is not None:
                task = validate(json.loads(json.dumps(body)))
                note = f" valid pages={task.get('pages')}"
            print(f"{bench['id']}: {len(body['parts'])} part(s), {size / 1e6:.2f} MB{note}")
        except Exception as error:
            bad += 1
            print(f"{bench['id']}: FAILED {type(error).__name__}: {error}")
    return 1 if bad else 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--live", action="store_true", help="send the requests (paid provider calls)")
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--only", nargs="*", help="bench ids (see score.BENCH)")
    ap.add_argument("--env", type=Path, action="append", default=None,
                    help="provider key file (read only); repeat to merge several (default backend/.env.providers)")
    ap.add_argument("--out", type=Path, default=None)
    ap.add_argument("--recordings", type=Path, default=None, help="also write raw reader responses here")
    args = ap.parse_args(argv)
    rows = plan(args.only)
    if not args.live:
        return dry_run(rows)
    out = args.out or WORK / "m5bench" / time.strftime("%Y%m%dT%H%M%S")
    return run_live(rows, max(1, args.runs), args.env or [BACKEND_DIR / ".env.providers"], out, args.recordings)


if __name__ == "__main__":
    sys.exit(main())
