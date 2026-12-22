#!/usr/bin/env python3
"""Unit tests for voicebench/ab_reasoning.py using synthetic rows (no network, no key).

Run: python3 -m unittest discover -s tools
"""
from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "voicebench"))
import ab_reasoning as ab  # noqa: E402


def echo(kind, reasoning, max_out):
    session = {"model": "gpt-realtime-2.1-mini", "max_output_tokens": max_out}
    if reasoning is not None:
        session["reasoning"] = reasoning
    return {"dir": "in", "type": kind, "ev": {"type": kind, "session": session}, "t_ms": 1.0}


def row(scenario, requested=("minimal", 300), applied=("minimal", 300), echoed=True, error=None):
    req_reason = None if requested[0] == "none" else {"effort": requested[0]}
    app_reason = None if applied[0] == "none" else {"effort": applied[0]}
    events = [echo("session.created", app_reason, applied[1])] if echoed else []
    return {"scenario": scenario, "reasoning": req_reason, "max_output_tokens": requested[1], "events": events,
            "turns": [], "pass": {"pass": True}, "session_seconds": 10, "est_cost_usd": 0.01, "error": error}


class EchoTests(unittest.TestCase):
    def test_last_echo_wins_and_outgoing_events_are_ignored(self):
        events = [echo("session.created", {"effort": "low"}, 300),
                  {"dir": "out", "type": "session.update", "detail": {"session": {"reasoning": {"effort": "high"}}}},
                  echo("session.updated", {"effort": "minimal"}, 200)]
        self.assertEqual(ab.server_session_echo(events)["reasoning"], {"effort": "minimal"})
        self.assertEqual(ab.applied_fields(events), ({"effort": "minimal"}, 200, True))
        self.assertEqual(ab.applied_fields([]), (None, None, False))

    def test_arm_uses_the_applied_values(self):
        r = row("A", requested=("minimal", 300), applied=("none", 300))
        self.assertEqual(ab.arm_of(r), ("none", 300))
        r = {**row("A"), "server_reasoning": {"effort": "low"}, "server_max_output_tokens": 400}
        self.assertEqual(ab.arm_of(r), ("low", 400))


class CoverageTests(unittest.TestCase):
    SCN = ["A", "B", "C"]

    def test_complete_verified_arms_pass(self):
        calls = [row(s, ("minimal", 300), ("minimal", 300)) for s in self.SCN]
        calls += [row(s, ("none", 300), ("none", 300)) for s in self.SCN]
        self.assertEqual(ab.problems(calls, self.SCN), [])

    def test_missing_scenario_is_reported(self):
        calls = [row("C")]
        found = ab.problems(calls, self.SCN)
        self.assertEqual(len(found), 1)
        self.assertIn("missing scenario(s) A,B", found[0])

    def test_dropped_or_clamped_field_is_reported(self):
        calls = [row(s, ("minimal", 300), ("minimal", 300)) for s in self.SCN]
        calls[1] = row("B", ("minimal", 300), ("none", 300))
        found = ab.problems(calls, self.SCN)
        self.assertTrue(any("server applied none/300" in p for p in found), found)

    def test_no_echo_and_errors_are_reported(self):
        calls = [row("A", echoed=False), row("B", error="timeout"), row("C")]
        found = ab.problems(calls, self.SCN)
        self.assertTrue(any("no session.created/updated echo" in p for p in found))
        self.assertTrue(any("ended with an error" in p for p in found))

    def test_main_exits_2_and_prints_no_table_when_incomplete(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write(json.dumps(row("C")) + "\n")
            path = f.name
        try:
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = ab.main([path, "--scenarios", "A,B,C"])
            self.assertEqual(code, 2)
            self.assertIn("INCOMPLETE", err.getvalue())
            self.assertNotIn("| effort", out.getvalue())
            out = io.StringIO()
            with redirect_stdout(out), redirect_stderr(io.StringIO()):
                code = ab.main([path, "--scenarios", "A,B,C", "--partial"])
            self.assertEqual(code, 2)
            self.assertIn("PARTIAL", out.getvalue())
            self.assertIn("| minimal | 300 |", out.getvalue())
        finally:
            os.unlink(path)


if __name__ == "__main__":
    unittest.main()
