#!/usr/bin/env python3
"""Stand in for the iPhone app against a LOCAL dev backend (tools/dev_backend.py).

    python3 tools/fake_phone.py --port 8767            # show a code, then approve when claimed
    python3 tools/fake_phone.py --port 8767 --decline  # ... or decline it

It calls /api/pair/start, polls /api/pair/poll until the web page claims the
code, then /api/pair/approve. Refuses anything but 127.0.0.1.
"""
import argparse
import json
import time
import urllib.error
import urllib.request

HOST_NAME = "companion.test"


def call(port, path, body):
    data = json.dumps(body).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, method="POST", headers={
        "Host": HOST_NAME, "Origin": f"https://{HOST_NAME}", "Content-Type": "application/json",
        "Content-Length": str(len(data))})
    try:
        with urllib.request.urlopen(req, timeout=10) as res:
            return res.status, json.loads(res.read() or b"null")
    except urllib.error.HTTPError as error:
        return error.code, json.loads(error.read() or b"null")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8767)
    parser.add_argument("--decline", action="store_true")
    args = parser.parse_args()
    status, started = call(args.port, "/api/pair/start", {})
    if status != 200:
        raise SystemExit(f"start failed: {status} {started}")
    code, secret = started["code"], started["secret"]
    print(f"LENS CODE {code[:3]} {code[3:]}  (expires in {started['expiresIn']} s)", flush=True)
    while True:
        status, polled = call(args.port, "/api/pair/poll", {"secret": secret})
        if status != 200:
            raise SystemExit(f"poll ended: {status} {polled}")
        if polled.get("status") == "awaitingApproval":
            break
        time.sleep(1)
    print("claimed by the web page; " + ("declining" if args.decline else "approving"), flush=True)
    status, result = call(args.port, "/api/pair/approve", {"secret": secret, "approved": not args.decline})
    print(f"approve -> {status} {sorted(result) if isinstance(result, dict) else result}", flush=True)


if __name__ == "__main__":
    main()
