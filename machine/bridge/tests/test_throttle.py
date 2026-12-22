"""Tests for aster_bridge.throttle: per-job progress pacing (cloud-bridge P15; critique S3)."""

from __future__ import annotations

import unittest

from aster_bridge import throttle
from aster_bridge.throttle import ProgressThrottle

from . import wire_fixture


def body(step, found=(), slot="running"):
    return {"step": step, "found": list(found), "slot": slot}


class ProgressThrottleTests(unittest.TestCase):
    maxDiff = None

    def test_progress_throttle_3s_change_only_final_flush(self):
        progress = wire_fixture()["limits"]["progress"]
        self.assertEqual((throttle.MIN_INTERVAL_SEC, throttle.FOUND_MAX),
                         (progress["minIntervalSec"], progress["found"]))

        pace = ProgressThrottle()
        self.assertIsNone(pace.take(0.0), "nothing to say yet")
        self.assertIsNone(pace.due_at())
        pace.step_line("Google Flights · opening search", 0.0)
        self.assertEqual(pace.take(0.0), body("Google Flights · opening search"), "the first progress goes at once")

        # at least 3 s apart: changes in between are held, and the newest state goes out
        pace.step_line("Google Flights · reading fares", 1.0)
        self.assertIsNone(pace.take(1.0))
        self.assertEqual(pace.due_at(), 3.0)
        pace.found_line("£84 Ryanair 07:10 STN")
        self.assertIsNone(pace.take(2.99))
        self.assertEqual(pace.take(3.0), body("Google Flights · reading fares", ["£84 Ryanair 07:10 STN"]))

        # change-only: the same step again and a repeated found line are not news, however long it has been
        pace.step_line("Google Flights · reading fares", 4.0)
        pace.found_line("£84 Ryanair 07:10 STN")
        self.assertIsNone(pace.take(30.0))
        self.assertIsNone(pace.due_at())

        pace.found_line("£91 easyJet 9:40 LGW")
        self.assertEqual(pace.take(31.0), body("Google Flights · reading fares",
                                               ["£84 Ryanair 07:10 STN", "£91 easyJet 9:40 LGW"]))
        # final flush: when the run ends, the held change goes out even inside the 3 s, once
        pace.step_line("Google Flights · comparing fares", 32.0)
        self.assertIsNone(pace.take(32.0))
        self.assertEqual(pace.flush(32.5), body("Google Flights · comparing fares",
                                                ["£84 Ryanair 07:10 STN", "£91 easyJet 9:40 LGW"]))
        self.assertIsNone(pace.flush(32.6))
        self.assertIsNone(pace.take(60.0))
        # what goes out is a copy: changing it does not change the throttle
        pace.found_line("£99 Ryanair 18:25")
        sent = pace.take(61.0)
        sent["found"].append("edited")
        self.assertEqual(pace.found, ["£84 Ryanair 07:10 STN", "£91 easyJet 9:40 LGW", "£99 Ryanair 18:25"])

    def test_tool_name_steps_only_after_6s_without_a_step_line(self):
        self.assertEqual(throttle.TOOL_STEPS, {"browser": "Browsing", "web_search": "Searching the web",
                                               "exec": "Working"})
        pace = ProgressThrottle()
        pace.step_line("Google Flights · reading fares", 0.0)
        self.assertFalse(pace.tool("browser", 5.9))
        self.assertEqual(pace.step, "Google Flights · reading fares")
        self.assertTrue(pace.tool("browser", 6.0))
        self.assertEqual(pace.step, "Browsing")
        pace.step_line("Skyscanner · reading fares", 7.0)
        self.assertFalse(pace.tool("web_search", 12.9))
        self.assertTrue(pace.tool("web_search", 13.0))
        self.assertEqual(pace.step, "Searching the web")
        self.assertFalse(pace.tool("web_search", 14.0), "the same step again is no change")

        fresh = ProgressThrottle()
        self.assertTrue(fresh.tool("exec", 0.0), "with no STEP line yet, a tool step counts at once")
        self.assertEqual(fresh.step, "Working")
        self.assertTrue(fresh.tool("browser.navigate", 0.5))
        self.assertEqual(fresh.step, "Browsing")
        self.assertFalse(fresh.tool("memory_search", 1.0), "tools without a coarse step change nothing")
        self.assertFalse(fresh.tool("", 1.0))
        self.assertEqual(fresh.step, "Browsing")

    def test_found_lines_and_odd_states(self):
        pace = ProgressThrottle()
        for line in ("£84 Ryanair 07:10 STN", "£91 easyJet 9:40 LGW", "£84 Ryanair 07:10 STN", "£99 Ryanair 18:25",
                     "£105 Wizz 06:00 LTN"):
            pace.found_line(line)
        self.assertEqual(pace.found, ["£91 easyJet 9:40 LGW", "£99 Ryanair 18:25", "£105 Wizz 06:00 LTN"],
                         "the three newest distinct lines, newest last")
        self.assertEqual(pace.take(0.0), body("Working", pace.found), "found lines with no step yet show under Working")

        # what the throttle is given is cleaned like a STEP or FOUND line
        clean = ProgressThrottle()
        self.assertFalse(clean.step_line("12:40", 0.0), "a step needs a letter")
        self.assertTrue(clean.step_line("Opening https://www.google.com/travel/flights", 0.0))
        self.assertEqual(clean.step, "Opening")
        self.assertFalse(clean.found_line("https://www.skyscanner.net/"))
        self.assertEqual(clean.found, [])

        # a job waiting for one of the machine's run slots
        waiting = ProgressThrottle()
        waiting.set_waiting(True)
        self.assertEqual(waiting.take(0.0), {"step": "Waiting for a free slot", "found": [], "slot": "waiting"})
        waiting.set_waiting(False)
        waiting.step_line("Google Flights · opening search", 1.0)
        self.assertIsNone(waiting.take(1.0))
        self.assertEqual(waiting.take(3.0), body("Google Flights · opening search"))


if __name__ == "__main__":
    unittest.main()
