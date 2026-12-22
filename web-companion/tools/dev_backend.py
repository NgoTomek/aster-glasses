#!/usr/bin/env python3
"""Run a COPY of the real Aster backend in hosted mode on this computer only.

Hosted mode is what production runs: /api/auth/session exists, sessions are
signed and bound to the workspace key, errors are 401 auth_required. Here the
pairing relay is the in-memory one (no Firestore) and no AI key is loaded.

Never point this at the live backend folder: copy it first, without dotfiles
(so no .env or .env.local comes along):

    rsync -a --exclude '.*' --exclude '__pycache__' "../backend/" /tmp/aster-backend-copy/
    ASTER_DEV_ACCESS_CODE=$(python3 -c 'import secrets;print(secrets.token_urlsafe(32))') \\
      python3 tools/dev_backend.py --backend-dir /tmp/aster-backend-copy --port 8767
    node tools/dev-server.mjs --backend http://127.0.0.1:8767 \\
      --backend-host companion.test --backend-origin https://companion.test

Development only. It prints the access code it was given (or generated) because
that code exists only in this process.
"""
import argparse
import os
import secrets
import sys
import tempfile
from pathlib import Path

HOST_NAME = "companion.test"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--backend-dir", required=True, help="a temp copy of aster-ios/backend")
    parser.add_argument("--port", type=int, default=8767)
    args = parser.parse_args()

    backend_dir = Path(args.backend_dir).resolve()
    if backend_dir.name == "backend" and backend_dir.parent.name == "aster-ios":
        parser.error("use a temp copy, not aster-ios/backend itself")
    if not (backend_dir / "server.py").is_file():
        parser.error("no server.py in --backend-dir")
    sys.path.insert(0, str(backend_dir))

    from ai_backend import OpenAIBackend, load_config  # noqa: E402
    from pairing import PairingRelay  # noqa: E402
    from server import AsterServer  # noqa: E402

    code = os.environ.get("ASTER_DEV_ACCESS_CODE") or secrets.token_urlsafe(32)
    # An empty folder and an empty environment: no AI key is read from anywhere.
    no_ai = OpenAIBackend(load_config(Path(tempfile.mkdtemp()), environ={}))
    server = AsterServer(backend_dir, args.port, no_ai, host="127.0.0.1", hosted=True,
                         allowed_origins=(f"https://{HOST_NAME}",), allowed_hosts=(HOST_NAME,),
                         owner_setup_code=code, pairing=PairingRelay())
    print(f"Hosted-mode Aster API (copy) on http://127.0.0.1:{server.server_port}", flush=True)
    print(f"Expects Host {HOST_NAME} and Origin https://{HOST_NAME} (the dev server rewrites them).", flush=True)
    print(f"Development access code: {code}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
