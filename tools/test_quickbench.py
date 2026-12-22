#!/usr/bin/env python3
"""Unit tests for tools/quickbench/quickbench.py (no network, no key, no call).

Run: python3 -m unittest discover -s tools
"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "quickbench"))
import quickbench as qb  # noqa: E402

TASK = ("What's the weather in London right now?", "Europe/London", {"city": "London", "country": "GB"})


class ArmRequestTests(unittest.TestCase):
    def test_only_model_tier_reasoning_and_cap_differ_from_the_route_request(self):
        route = qb.ai_backend.build_quick_search_request(qb.ai_backend.validate_quick_search(
            {"query": TASK[0], "timezone": TASK[1], "place": TASK[2]}), now=0)
        for arm, spec in qb.ARMS.items():
            request = qb.arm_request(arm, *TASK, now=0)
            self.assertEqual(request["model"], spec["model"], arm)
            self.assertEqual(request.get("service_tier"), spec["service_tier"], arm)
            self.assertEqual(request.get("reasoning"), spec["reasoning"], arm)
            self.assertEqual(request["max_output_tokens"], spec.get("max_output_tokens", qb.ai_backend.QUICK_SEARCH_MAX_OUTPUT_TOKENS))
            rest = {k: v for k, v in request.items() if k not in {"model", "service_tier", "reasoning", "max_output_tokens"}}
            same = {k: v for k, v in route.items() if k not in {"model", "service_tier", "reasoning", "max_output_tokens"}}
            self.assertEqual(rest, same, arm)
            self.assertNotIn("stream", request)  # added only on the wire by stream_once

    def test_the_route_default_is_the_measured_c4_arm_on_gpt_6_luna(self):
        # Build A (founder race, 1 Oct): the route keeps C4's request body; only the model moved to
        # gpt-6-luna (providerbench adapter openai_quick_6luna: fast tier, effort none). S1023 C13: and the token
        # ceiling moved 400 -> 600 for the partial-evidence caveat; arm B6 is that exact body for a rerun.
        c4 = qb.arm_request("C4", *TASK, now=0)
        route = qb.ai_backend.build_quick_search_request(qb.ai_backend.validate_quick_search(
            {"query": TASK[0], "timezone": TASK[1], "place": TASK[2]}), now=0)
        self.assertEqual(route["model"], "gpt-6-luna")
        self.assertEqual(route["max_output_tokens"], 600)
        self.assertEqual({**c4, "model": route["model"], "max_output_tokens": 600}, route)
        self.assertEqual(qb.arm_request("B6", *TASK, now=0), route)


class CostAndCapTests(unittest.TestCase):
    def test_cost_uses_the_returned_tier_and_the_search_fee(self):
        usage = {"input_tokens": 10_000, "output_tokens": 100, "input_tokens_details": {"cached_tokens": 2_000}}
        standard = qb.call_cost("gpt-5.6-luna", "default", usage, 1)
        fast = qb.call_cost("gpt-5.6-luna", "priority", usage, 1)
        self.assertAlmostEqual(standard, (8_000 * 0.20 + 2_000 * 0.02 + 100 * 1.20) / 1e6 + 0.01, places=6)
        self.assertAlmostEqual(fast, (8_000 * 0.40 + 2_000 * 0.04 + 100 * 2.40) / 1e6 + 0.01, places=6)
        self.assertEqual(qb.call_cost("gpt-4.1-mini", None, None, 0), 0.0)

    def test_cap_stops_at_the_call_cap_and_the_usd_cap(self):
        self.assertTrue(qb.cap_allows({"call_cap": 2, "usd_cap": 1.0, "quick_calls": 1, "est_cost_usd": 0.1}))
        self.assertFalse(qb.cap_allows({"call_cap": 2, "usd_cap": 1.0, "quick_calls": 2, "est_cost_usd": 0.1}))
        self.assertFalse(qb.cap_allows({"call_cap": 60, "usd_cap": 0.1, "quick_calls": 1, "est_cost_usd": 0.06}))
        self.assertFalse(qb.cap_allows({}))

    def test_ledger_book_recounts_calls_and_spend(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "ledger.json"
            path.write_text(json.dumps({"budget": "t", "call_cap": 5, "usd_cap": 1.0, "calls": [{"est_cost_usd": 0.02}]}))
            data = qb.ledger_book(path, {"est_cost_usd": 0.01})
            self.assertEqual((data["quick_calls"], data["est_cost_usd"]), (2, 0.03))


if __name__ == "__main__":
    unittest.main()
