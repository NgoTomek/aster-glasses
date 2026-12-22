"""aster-bridge: joins aster-api's hands lane to OpenClaw on Aster's machine (the cloud VM).

The bridge dials out to aster-api and to the OpenClaw gateway on loopback; nothing dials in. The wire is
docs/cloud-bridge/WIRE.md and the design is docs/wave2/cloud-bridge-design.md §4.

It runs on Python 3.11 (Debian 12) and newer, so it uses no 3.12+ syntax. One third-party package: websockets==16.0.
Import it as `aster_bridge` only (the tests reach it through machine/bridge/__init__.py).
"""

VERSION = "1.0.0"
