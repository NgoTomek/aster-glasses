import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from calculator import CalculatorError, calculate


class CalculatorTests(unittest.TestCase):
    def test_precedence_parentheses_and_unary_signs(self):
        cases = {
            "2 + 3 * 4": 14,
            "(2 + 3) * 4": 20,
            "-2 ** 2": -4,
            "(-2) ** 2": 4,
            "+3 - -4": 7,
            "9 / 4": 2.25,
        }
        for expression, expected in cases.items():
            with self.subTest(expression=expression):
                self.assertEqual(calculate(expression)["result"], expected)

    def test_power_alias_and_right_association(self):
        self.assertEqual(calculate("2^3^2")["result"], 512)
        self.assertEqual(calculate("4 ** .5")["result"], 2)
        self.assertEqual(calculate("2^-3")["result"], 0.125)

    def test_numeric_percentages_have_explicit_arithmetic_semantics(self):
        cases = {
            "15% * 240": 36,
            "240 * 15 %": 36,
            "200 * (1 + 10%)": 220.00000000000003,
            "200 + 10%": 200.1,
            "-50% * 10": -5,
            "50% + 50%": 1,
            ".5% * 200": 1,
            "1e2% * 3": 3,
        }
        for expression, expected in cases.items():
            with self.subTest(expression=expression):
                self.assertEqual(calculate(expression)["result"], expected)

    def test_schema_strips_outer_whitespace_and_normalizes_display(self):
        self.assertEqual(
            calculate(" 15% * 240 "),
            {"expression": "15% * 240", "result": 36.0, "display": "36"},
        )
        self.assertEqual(calculate("1 / 3")["display"], "0.333333333333")
        self.assertEqual(calculate("200 * (1 + 10%)")["display"], "220")
        self.assertEqual(calculate("-0.0")["display"], "0")
        self.assertEqual(calculate("1e20")["display"], "1e+20")
        json.dumps(calculate("2 ** 100"), allow_nan=False)

    def test_scientific_notation_and_boundary_values(self):
        self.assertEqual(calculate("1.5e2 + 2E-1")["result"], 150.2)
        self.assertEqual(calculate("10 ** 100")["result"], 10 ** 100)
        self.assertEqual(calculate("1e100 - 1e100")["result"], 0)
        self.assertEqual(calculate("2 ** -100")["result"], 2 ** -100)

    def test_rejects_code_calls_attributes_names_and_non_numeric_literals(self):
        expressions = [
            "__import__('os').system('echo unsafe')",
            "(1).__class__",
            "open('/tmp/unsafe', 'w')",
            "sqrt(4)", "abs(-2)", "round(1.5)",
            "True + 1", "False", "None", "nan", "inf", "pi",
            "[1, 2]", "{'x': 1}", "1 if 1 else 0", "1; 2", "'1'",
        ]
        for expression in expressions:
            with self.subTest(expression=expression):
                with self.assertRaises(CalculatorError):
                    calculate(expression)

    def test_rejects_unsupported_arithmetic_and_ambiguous_percentage_syntax(self):
        for expression in ["5 // 2", "5 % 2", "(5 + 5)%", "10%%", "15% of 240", "0xff", "1_000", "2(3)", "1..2%", "1e%"]:
            with self.subTest(expression=expression):
                with self.assertRaises(CalculatorError):
                    calculate(expression)

    def test_rejects_empty_invalid_type_and_syntax(self):
        for expression in ["", "   ", None, 2, False, [], "1 +", "(1 + 2", "1 + 2)", ")1(", "1\n2"]:
            with self.subTest(expression=expression):
                with self.assertRaises(CalculatorError):
                    calculate(expression)

    def test_bounds_input_nodes_and_nesting_before_evaluation(self):
        for expression in ["1" * 201, " + ".join(["1"] * 22), "(" * 17 + "1" + ")" * 17, "+" * 25 + "1"]:
            with self.subTest(expression=expression):
                with self.assertRaises(CalculatorError):
                    calculate(expression)
        self.assertEqual(calculate("(" * 16 + "1" + ")" * 16)["result"], 1)

    def test_rejects_excessive_exponents_without_computing_them(self):
        for expression in ["2 ** 101", "2 ** -101", "2 ** (10 ** 10)", "9^9^9", "1.0001 ** 1e100"]:
            with self.subTest(expression=expression):
                with self.assertRaisesRegex(CalculatorError, "Exponents"):
                    calculate(expression)

    def test_rejects_non_finite_and_excessive_intermediate_numbers(self):
        for expression in ["1e309", "1e309%", "1e101", "1e100 * 2", "1e100 + 1e100", "(1e100 * 2) / 2", "10 ** 100 * 10", "1e100 ** 100", "1e-100 ** -100"]:
            with self.subTest(expression=expression):
                with self.assertRaises(CalculatorError):
                    calculate(expression)

    def test_rejects_division_by_zero_and_non_real_results(self):
        for expression in ["1 / 0", "1 / (2 - 2)", "0 ** -1", "1 / 0%"]:
            with self.subTest(expression=expression):
                with self.assertRaisesRegex(CalculatorError, "Division by zero"):
                    calculate(expression)
        with self.assertRaisesRegex(CalculatorError, "negative numbers"):
            calculate("(-1) ** .5")

    def test_error_contract_is_value_error(self):
        self.assertTrue(issubclass(CalculatorError, ValueError))


if __name__ == "__main__":
    unittest.main()
