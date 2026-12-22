"""Small, deterministic arithmetic calculator with no executable expressions."""

import ast
import math
import re


MAX_EXPRESSION_LENGTH = 200
MAX_AST_NODES = 64
MAX_PARENTHESIS_DEPTH = 16
MAX_AST_DEPTH = 24
MAX_EXPONENT = 100
MAX_MAGNITUDE = 1e100

_ALLOWED_CHARACTERS = re.compile(r"[0-9.eE+\-*/^()%\s]+", flags=re.ASCII)
_NUMBER_PERCENT = re.compile(
    r"(?<![\w.])((?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+\-]?[0-9]+)?)\s*%",
    flags=re.ASCII,
)


class CalculatorError(ValueError):
    """The expression is unsupported or outside the calculator's limits."""


def _bounded(value):
    if type(value) not in (int, float):
        raise CalculatorError("Only real-number arithmetic is supported.")
    if isinstance(value, float) and not math.isfinite(value):
        raise CalculatorError("The calculation must produce finite numbers.")
    if abs(value) > MAX_MAGNITUDE:
        raise CalculatorError("Numbers must have a magnitude no greater than 1e100.")
    return value


def _prepare(expression):
    if not isinstance(expression, str):
        raise CalculatorError("Enter an arithmetic expression as text.")
    if len(expression) > MAX_EXPRESSION_LENGTH:
        raise CalculatorError("Keep expressions to 200 characters or fewer.")
    original = expression.strip()
    if not original:
        raise CalculatorError("Enter an arithmetic expression.")
    if not _ALLOWED_CHARACTERS.fullmatch(original):
        raise CalculatorError("Use numbers, arithmetic operators, parentheses, and numeric percentages only.")

    depth = 0
    for character in original:
        if character == "(":
            depth += 1
            if depth > MAX_PARENTHESIS_DEPTH:
                raise CalculatorError("Use no more than 16 nested parentheses.")
        elif character == ")":
            depth -= 1
            if depth < 0:
                raise CalculatorError("Check the expression's parentheses.")
    if depth:
        raise CalculatorError("Check the expression's parentheses.")

    # Percentages are numeric postfix values, not modulo or implicit additions.
    # For example, 15% * 240 becomes (15/100) * 240.
    prepared = _NUMBER_PERCENT.sub(r"(\1/100)", original.replace("^", "**"))
    if "%" in prepared:
        raise CalculatorError("Use % after a number, for example 15% * 240.")
    return original, prepared


def _evaluate(node, depth=0):
    if depth > MAX_AST_DEPTH:
        raise CalculatorError("The expression is too deeply nested.")
    if isinstance(node, ast.Constant):
        return _bounded(node.value)
    if isinstance(node, ast.UnaryOp) and isinstance(node.op, (ast.UAdd, ast.USub)):
        operand = _evaluate(node.operand, depth + 1)
        return _bounded(operand if isinstance(node.op, ast.UAdd) else -operand)
    if isinstance(node, ast.BinOp) and isinstance(
        node.op, (ast.Add, ast.Sub, ast.Mult, ast.Div, ast.Pow)
    ):
        left = _evaluate(node.left, depth + 1)
        right = _evaluate(node.right, depth + 1)
        try:
            if isinstance(node.op, ast.Add):
                result = left + right
            elif isinstance(node.op, ast.Sub):
                result = left - right
            elif isinstance(node.op, ast.Mult):
                result = left * right
            elif isinstance(node.op, ast.Div):
                result = left / right
            else:
                if abs(right) > MAX_EXPONENT:
                    raise CalculatorError("Exponents must be between -100 and 100.")
                if left < 0 and not float(right).is_integer():
                    raise CalculatorError("Fractional powers of negative numbers are not supported.")
                result = left ** right
        except ZeroDivisionError as error:
            raise CalculatorError("Division by zero is not defined.") from error
        except OverflowError as error:
            raise CalculatorError("The result is too large. Try smaller numbers or powers.") from error
        return _bounded(result)
    raise CalculatorError("Only +, -, *, /, powers, parentheses, and numeric percentages are supported.")


def calculate(expression):
    """Return {expression, result, display}, or raise CalculatorError.

    Supports +, -, *, /, ** (or ^), parentheses, scientific notation, and
    numeric postfix percentages such as ``15% * 240``. ``200 + 10%`` means
    200 + 0.1; use ``200 * (1 + 10%)`` to increase 200 by ten percent.
    Parenthesized percentages, functions, names, units, and modulo are rejected.
    ``result`` is an int/float; ``display`` uses 12 significant digits.
    """
    original, prepared = _prepare(expression)
    try:
        tree = ast.parse(prepared, mode="eval")
    except (SyntaxError, ValueError, RecursionError) as error:
        raise CalculatorError("Check the arithmetic expression's syntax.") from error
    if sum(1 for _ in ast.walk(tree)) > MAX_AST_NODES:
        raise CalculatorError("The expression is too complex. Use fewer operations.")
    result = _evaluate(tree.body)
    if result == 0:
        result = 0
    return {"expression": original, "result": result, "display": format(result, ".12g")}
