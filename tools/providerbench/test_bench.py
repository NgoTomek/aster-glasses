"""No-network tests for providerbench helpers. Run: python3 tools/providerbench/test_bench.py"""
import json
import re
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import bench  # noqa: E402
import race_local  # noqa: E402  (imports the backend; reads no key at import)


class BenchTests(unittest.TestCase):
    def test_json_object_tolerates_prose_and_fence(self):
        self.assertEqual(bench._json_object('I searched.\n```json\n{"answer": "x"}\n```'), {"answer": "x"})
        self.assertIsNone(bench._json_object("no json here"))

    def test_normalise_and_gate(self):
        result = bench.normalise_quick({"answer": "18°C and cloudy.", "facts": ["18°C"], "unsure": False,
                                        "fact": {"value": "18°C", "label": "Now · London"}},
                                       [{"title": "Met Office", "url": "https://www.metoffice.gov.uk/x"},
                                        {"title": "dup", "url": "https://www.metoffice.gov.uk/x"}, {"url": "javascript:x"}])
        self.assertEqual(len(result["sources"]), 1)
        self.assertEqual(bench.quality_gate(result), (True, "pass"))
        self.assertEqual(bench.quality_gate({**result, "sources": []})[1], "no_source")
        self.assertEqual(bench.quality_gate({**result, "answer": "I couldn't find the current temperature."})[1], "hedge")
        self.assertEqual(bench.quality_gate({**result, "unsure": True})[1], "unsure")

    def test_redact(self):
        bench._KEYS["ANTHROPIC_API_KEY"] = "sk-ant-abcdefghijklmnop"
        try:
            self.assertNotIn("abcdefghijklmnop", bench.redact("bad key sk-ant-abcdefghijklmnop here"))
            self.assertNotIn("Zz12345678901234567890", bench.redact("AIzaZz12345678901234567890"))
        finally:
            bench._KEYS.pop("ANTHROPIC_API_KEY")

    def test_grade(self):
        q = {"id": "q31", "checks": [{"type": "any", "terms": ["25 Oct"]}, {"type": "range", "min": 1, "max": 31}]}
        self.assertTrue(bench.grade_row({"result": {"answer": "Sunday 25 October."}}, q)["auto_pass"])
        self.assertFalse(bench.grade_row({"result": {"answer": "Sunday 26 October."}}, q)["auto_pass"])

    def test_s1023_questions_shape(self):
        data = json.loads((HERE / "questions_s1023.json").read_text(encoding="utf-8"))
        questions = data["quick"]
        self.assertGreaterEqual(len(questions), 10)
        self.assertEqual(len({q["id"] for q in questions}), len(questions))
        for q in questions:
            self.assertRegex(q["id"], r"\As\d\d\Z")
            self.assertTrue(60 <= len(q["q"]) <= 200, q["id"])
            self.assertTrue(q["checks"], q["id"])
            self.assertTrue({check["type"] for check in q["checks"]} <= {"any", "none", "range", "live"}, q["id"])
            for check in q["checks"]:
                for term in check.get("terms", []):
                    re.compile(term)
        # A bare refusal fails a price question; a figure with its date and catch passes its "none" check.
        q = next(q for q in questions if q["id"] == "s01")
        refusal = bench.grade_row({"result": {"answer": "I can't check live prices for that date."}}, q)
        figure = bench.grade_row({"result": {"answer": "From £42 one way on 14 Nov; listed fare, may change."}}, q)
        self.assertFalse(refusal["auto_pass"])
        self.assertTrue(figure["auto_pass"])


class ReplayGraceTests(unittest.TestCase):
    """race_local.replay_grace (S1023 critique C8): one --to-completion run gives every grace value offline."""

    def arms(self, **gates):
        return [{"arm": arm, "ms": ms, "gate": gate} for arm, (gate, ms) in gates.items()]

    def test_a_first_pass_wins_whatever_the_grace(self):
        arms = self.arms(openai=("pass", 4000), gemini=("abandoned", None), anthropic=("skipped", None))
        for grace in (0.5, 1.0, 3.0):
            self.assertEqual(race_local.replay_grace(arms, grace), {"provider": "openai", "outcome": "pass", "ms": 4000})

    def test_the_one_rescue_needs_more_than_the_gap(self):
        # 1 Oct: one arm failed at 5.3 s and the other passed 0.77 s later.
        arms = self.arms(openai=("fail", 5324), gemini=("pass", 6094), anthropic=("skipped", None))
        self.assertEqual(race_local.replay_grace(arms, 1.0), {"provider": "gemini", "outcome": "pass", "ms": 6094})
        self.assertEqual(race_local.replay_grace(arms, 0.5), {"provider": "openai", "outcome": "fallback", "ms": 5824})

    def test_a_failure_with_nothing_after_it_waits_the_grace(self):
        arms = self.arms(openai=("fail", 4158), gemini=("abandoned", None), anthropic=("skipped", None))
        self.assertEqual(race_local.replay_grace(arms, 1.0)["ms"], 5158)
        self.assertEqual(race_local.replay_grace(arms, 3.0)["ms"], 7158)
        # Both arms answered and failed inside the grace: the race ends at the last answer.
        arms = self.arms(openai=("fail", 4000), gemini=("fail", 4500), anthropic=("skipped", None))
        self.assertEqual(race_local.replay_grace(arms, 1.0), {"provider": "openai", "outcome": "fallback", "ms": 4500})

    def test_a_haiku_backup_keeps_its_own_window(self):
        arms = self.arms(openai=("fail", 100), gemini=("error", 200), anthropic=("pass", 2000))
        self.assertEqual(race_local.replay_grace(arms, 1.0, 4.5)["provider"], "anthropic")
        self.assertEqual(race_local.replay_grace(arms, 1.0, 1.0), {"provider": "openai", "outcome": "fallback",
                                                                    "ms": 1200})
        self.assertEqual(race_local.PRODUCTION_BACKUP_GRACE, 4.5)

    def test_every_arm_failing_is_none(self):
        arms = self.arms(openai=("error", 300), gemini=("error", 500), anthropic=("error", 900))
        self.assertEqual(race_local.replay_grace(arms, 1.0), {"provider": None, "outcome": "none", "ms": 900})


if __name__ == "__main__":
    unittest.main()
