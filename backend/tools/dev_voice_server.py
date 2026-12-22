#!/usr/bin/env python3
"""LAN desk-test launcher for the patched Aster backend (voice route included).

Development only. It is NOT part of the Cloud Run image: the Dockerfile copies
only top-level files and .dockerignore admits an explicit allowlist, so
tools/ never enters a build context. See tools/dev_voice_server.md.

Why a launcher instead of `python3 server.py --host 0.0.0.0`: the baseline
local mode is loopback-only by design (it hands its local token to anyone who
can read /api/status), so it refuses other addresses. This launcher instead
runs the authenticated hosted mode with in-memory pairing, accepts only the
one LAN address you name, and approves pair codes typed at this terminal.

The OpenAI key is read from the process environment (ASTER_OPENAI_API_KEY or
OPENAI_API_KEY) at runtime and is never printed. Nothing here is
hardware-verified.
"""
from __future__ import annotations

import argparse
import ipaddress
import os
import re
import secrets
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from ai_backend import OpenAIBackend, load_config  # noqa: E402
from pairing import PairingError, PairingRelay  # noqa: E402
from server import AsterServer  # noqa: E402

DEFAULT_ORIGIN = "https://aster-web.example.com"


def lan_address(value: str) -> str:
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        raise argparse.ArgumentTypeError("use a literal IP address") from None
    if address.version != 4 or not (address.is_private or address.is_loopback) or address.is_unspecified:
        raise argparse.ArgumentTypeError("use this Mac's private LAN IPv4 address (for example 192.168.1.20)")
    return str(address)


def bind_address(value: str) -> str:
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        raise argparse.ArgumentTypeError("use a literal IP address") from None
    if address.version != 4 or not (address.is_private or address.is_loopback or address.is_unspecified):
        raise argparse.ArgumentTypeError("bind to 0.0.0.0, loopback or a private LAN IPv4 address")
    return str(address)


class LanDevServer(AsterServer):
    """Hosted-mode server that accepts exactly one LAN Host header (<lan-ip>:<port>)."""

    def __init__(self, *, bind: str, port: int, lan_ip: str, origin: str, backend):
        self.pairing_owner = secrets.token_urlsafe(32)
        relay = PairingRelay()
        super().__init__(ROOT, port, backend, host=bind, hosted=True, allowed_origins=(origin,),
                         allowed_hosts=(), owner_setup_code=secrets.token_urlsafe(32), pairing=relay)
        self.lan_host = f"{lan_ip}:{self.server_port}"
        relay.attach(self.pairing_owner)

    def accepts_hosted_host(self, host):
        return host.lower() == self.lan_host or super().accepts_hosted_host(host)

    def approve_code(self, code: str) -> str:
        """The terminal operator stands in for the companion owner claiming a code with assistant access."""
        if not re.fullmatch(r"[0-9]{6}", code):
            return "Type the six digits shown on the phone."
        try:
            self.pairing.claim(self.pairing_owner, code, True)
        except PairingError as error:
            return f"Not claimed: {error.code}."
        return "Claimed with assistant access. Approve on the phone to finish pairing."


def create_server(argv=None, environ=None):
    parser = argparse.ArgumentParser(description="Run the patched Aster backend on this LAN for desk tests.")
    parser.add_argument("--host", type=bind_address, required=True, help="bind address, for example 0.0.0.0")
    parser.add_argument("--port", type=int, default=8787)
    parser.add_argument("--lan-ip", type=lan_address, required=True,
                        help="this Mac's LAN IPv4 address as the phone will dial it")
    parser.add_argument("--origin", default=DEFAULT_ORIGIN,
                        help="the single Origin value the app sends on POST requests")
    args = parser.parse_args(argv)
    if not 1 <= args.port <= 65535:
        parser.error("port must be between 1 and 65535")
    env = os.environ if environ is None else environ
    try:
        config = load_config(ROOT, environ=env)
    except (OSError, ValueError, UnicodeError):
        parser.error("the AI configuration in the environment could not be read")
    backend = OpenAIBackend(config, max_total_seconds=50)
    return LanDevServer(bind=args.host, port=args.port, lan_ip=args.lan_ip, origin=args.origin, backend=backend)


def main():
    server = create_server()
    configured = server.backend.config.configured
    print(f"Aster LAN dev server on http://{server.lan_host} (AI configured: {'yes' if configured else 'no'};"
          f" voice daily cap: {server.voice_daily_cap}).", flush=True)
    print("Plain HTTP on the LAN: use only on a trusted network. Ctrl-C stops it.", flush=True)
    thread = threading.Thread(target=server.serve_forever, name="aster-lan-dev", daemon=True)
    thread.start()
    try:
        while True:
            line = input("Pair code to approve (6 digits): ").strip()
            if line:
                print(server.approve_code(line), flush=True)
    except (KeyboardInterrupt, EOFError):
        pass
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
