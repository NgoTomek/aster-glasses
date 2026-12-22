"""Package-level checks for aster_bridge and the stand-in (cloud-bridge P15-P18): one import path, Python 3.11
grammar, no hidden characters, the pin, git."""

from __future__ import annotations

import ast
import importlib
import re
import sys
import unittest
from pathlib import Path

import aster_bridge

from . import ASTER_IOS, require_websockets

BRIDGE = ASTER_IOS / "machine" / "bridge"
PACKAGE = BRIDGE / "aster_bridge"
STANDIN = ASTER_IOS / "machine" / "standin"
MODULES = ("__main__", "config", "gateway", "jobtext", "lane", "openclaw_runtime", "protocol_keys", "runtime", "state",
           "throttle")


class PackageTests(unittest.TestCase):
    def test_version(self):
        self.assertEqual(aster_bridge.VERSION, "1.0.0")

    def test_aster_bridge_is_imported_one_way(self):
        self.assertEqual(Path(aster_bridge.__file__).resolve(), PACKAGE / "__init__.py")
        for name in MODULES:
            module = importlib.import_module("aster_bridge." + name)
            self.assertEqual(Path(module.__file__).resolve(), PACKAGE / (name + ".py"))
        others = sorted(name for name in sys.modules if "aster_bridge" in name and not name.startswith("aster_bridge"))
        self.assertEqual(others, [], "never also imported as bridge.aster_bridge or machine.bridge.aster_bridge")
        self.assertEqual(sorted(path.stem for path in PACKAGE.glob("*.py") if path.stem != "__init__"),
                         sorted(MODULES), "every module is checked here")
        on_path = [Path(entry).resolve() for entry in sys.path if entry]
        self.assertIn(BRIDGE, on_path)
        self.assertIn(ASTER_IOS / "machine" / "standin", on_path)

    def test_sources_parse_as_python_3_11(self):
        # Debian 12 ships Python 3.11. ast's feature_version catches 3.12 grammar such as type statements and type
        # parameter lists (not every 3.12 f-string form; those are checked by compiling under an older interpreter).
        paths = (sorted(PACKAGE.glob("*.py")) + [BRIDGE / "__init__.py"] + sorted((BRIDGE / "tests").glob("*.py"))
                 + sorted(STANDIN.glob("*.py")))
        self.assertGreater(len(paths), len(MODULES))
        self.assertIn(STANDIN / "standin_gateway.py", paths)
        for path in paths:
            with self.subTest(path=path.name):
                ast.parse(path.read_text(encoding="utf-8"), filename=str(path), feature_version=(3, 11))
        with self.assertRaises(SyntaxError):
            ast.parse("type Seconds = float\n", feature_version=(3, 11))

    def test_sources_hold_no_invisible_or_bidi_characters(self):
        # Such characters can make code read differently from how it runs; patterns spell them as \u escapes.
        hidden = re.compile("[\u0000-\u0008\u000b-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2060-\u2069\ufeff]")
        paths = (sorted(PACKAGE.glob("*.py")) + [BRIDGE / "__init__.py", BRIDGE / "requirements.txt"]
                 + sorted((BRIDGE / "tests").glob("*.py")) + sorted(STANDIN.glob("*.py"))
                 + sorted((STANDIN / "scenarios").glob("*.json")))
        self.assertIn(STANDIN / "scenarios" / "tick_silence.json", paths)
        for path in paths:
            with self.subTest(path=path.name):
                found = sorted({f"U+{ord(char):04X}" for char in hidden.findall(path.read_text(encoding="utf-8"))})
                self.assertEqual(found, [])

    def test_requirements_pin_websockets_16(self):
        lines = [line.strip() for line in (BRIDGE / "requirements.txt").read_text(encoding="utf-8").splitlines()]
        self.assertEqual([line for line in lines if line and not line.startswith("#")], ["websockets==16.0"])

    def test_websockets_present_for_the_gate(self):
        websockets = require_websockets()
        self.assertGreaterEqual(int(websockets.__version__.split(".")[0]), 16)

    def test_gitignore_keeps_state_and_tokens_out(self):
        lines = (ASTER_IOS / ".gitignore").read_text(encoding="utf-8").splitlines()
        for pattern in ("machine/**/state.json", "machine/**/*.token", "*.env", "__pycache__/"):
            self.assertIn(pattern, lines)


if __name__ == "__main__":
    unittest.main()
