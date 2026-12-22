"""Unit tests for the bridge (machine/bridge/aster_bridge). Run them from aster-ios with the tools venv:

    ASTER_REQUIRE_WEBSOCKETS=1 ~/Library/Caches/aster-venv/bin/python3 -m unittest discover -s machine -t machine -p 'test_*.py'

The parent package (machine/bridge/__init__.py) puts machine/bridge on sys.path, so these tests import aster_bridge by
its top-level name. Tests write files only into temporary folders. They read the shared wire fixture where the iOS
test bundle keeps it, as backend/tests/test_m5_import.py reads IOS_FIXTURES.
"""

from __future__ import annotations

import json
import os
import unittest
from pathlib import Path

ASTER_IOS = Path(__file__).resolve().parents[3]
WIRE_DOC = ASTER_IOS / "docs" / "cloud-bridge" / "WIRE.md"
WIRE_FIXTURE = ASTER_IOS / "ios" / "AsterPocketTests" / "Fixtures" / "hands-wire-v1.json"


def wire_fixture():
    return json.loads(WIRE_FIXTURE.read_text(encoding="utf-8"))


def require_websockets():
    """The websockets module, for the tests that need it.

    Without it the calling test skips, except under ASTER_REQUIRE_WEBSOCKETS=1 (the build Mac's gate), where it fails:
    a gate run on an interpreter without websockets (Homebrew's python3) can never look green.
    """
    try:
        import websockets
    except ImportError:
        if os.environ.get("ASTER_REQUIRE_WEBSOCKETS") == "1":
            raise AssertionError("websockets is missing and ASTER_REQUIRE_WEBSOCKETS=1: run the gate with "
                                 "~/Library/Caches/aster-venv/bin/python3, or pip install -r "
                                 "machine/bridge/requirements.txt") from None
        raise unittest.SkipTest("websockets is not installed (pip install -r machine/bridge/requirements.txt)")
    return websockets
