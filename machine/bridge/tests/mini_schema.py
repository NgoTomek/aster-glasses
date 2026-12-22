"""A small JSON Schema (draft-07) validator for the vendored subset of OpenClaw's protocol.schema.json.

It covers what that schema uses: type (one or a list), const, enum, anyOf, oneOf, allOf, properties, required,
additionalProperties (true, false or a schema), patternProperties, items (a schema or a tuple), additionalItems,
minItems, maxItems, uniqueItems, minLength, maxLength, pattern, minimum, maximum, exclusiveMinimum and
exclusiveMaximum. Any other keyword ("description", "x-openclaw-since" ...) is ignored, so an unknown constraint passes:
this checks shapes, it is not a complete validator. errors() returns readable lines, [] when the value is valid.
"""

from __future__ import annotations

import json
import re

_PATTERNS = {}


def _same(left, right):
    return json.dumps(left, sort_keys=True) == json.dumps(right, sort_keys=True)


def _is(value, kind):
    if kind == "string":
        return isinstance(value, str)
    if kind == "integer":
        return (isinstance(value, int) and not isinstance(value, bool)) or (isinstance(value, float)
                                                                            and value.is_integer())
    if kind == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if kind == "boolean":
        return isinstance(value, bool)
    if kind == "object":
        return isinstance(value, dict)
    if kind == "array":
        return isinstance(value, list)
    if kind == "null":
        return value is None
    return True


def _search(pattern, text):
    compiled = _PATTERNS.get(pattern)
    if compiled is None:
        compiled = _PATTERNS[pattern] = re.compile(pattern)
    return compiled.search(text) is not None


def _short(value):
    return json.dumps(value, ensure_ascii=False)[:60]


def errors(value, schema, path="$"):
    """What in `value` breaks `schema`, as lines naming the path; [] when it is valid."""
    if schema is True or schema == {}:
        return []
    if schema is False:
        return [f"{path}: no value is allowed here"]
    if "type" in schema:
        kinds = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(_is(value, kind) for kind in kinds):
            return [f"{path}: expected {'|'.join(kinds)}, got {_short(value)}"]
    found = []
    if "const" in schema and not _same(value, schema["const"]):
        found.append(f"{path}: must be {_short(schema['const'])}, got {_short(value)}")
    if "enum" in schema and not any(_same(value, item) for item in schema["enum"]):
        found.append(f"{path}: {_short(value)} is not one of {_short(schema['enum'])}")
    if "anyOf" in schema:
        branches = [errors(value, branch, path) for branch in schema["anyOf"]]
        if all(branches):
            closest = min(branches, key=len)
            found.append(f"{path}: no anyOf branch fits; the closest says: " + "; ".join(closest[:4]))
    if "oneOf" in schema:
        branches = [errors(value, branch, path) for branch in schema["oneOf"]]
        fits = sum(1 for branch in branches if not branch)
        if fits != 1:
            found.append(f"{path}: {fits} oneOf branches fit, not 1")
    for branch in schema.get("allOf", []):
        found += errors(value, branch, path)
    if isinstance(value, str):
        if len(value) < schema.get("minLength", 0):
            found.append(f"{path}: shorter than {schema['minLength']}")
        if "maxLength" in schema and len(value) > schema["maxLength"]:
            found.append(f"{path}: longer than {schema['maxLength']}")
        if "pattern" in schema and not _search(schema["pattern"], value):
            found.append(f"{path}: {_short(value)} does not match {schema['pattern']}")
    if _is(value, "number"):
        if "minimum" in schema and value < schema["minimum"]:
            found.append(f"{path}: below {schema['minimum']}")
        if "maximum" in schema and value > schema["maximum"]:
            found.append(f"{path}: above {schema['maximum']}")
        if "exclusiveMinimum" in schema and value <= schema["exclusiveMinimum"]:
            found.append(f"{path}: not above {schema['exclusiveMinimum']}")
        if "exclusiveMaximum" in schema and value >= schema["exclusiveMaximum"]:
            found.append(f"{path}: not below {schema['exclusiveMaximum']}")
    if isinstance(value, list):
        if len(value) < schema.get("minItems", 0):
            found.append(f"{path}: fewer than {schema['minItems']} items")
        if "maxItems" in schema and len(value) > schema["maxItems"]:
            found.append(f"{path}: more than {schema['maxItems']} items")
        if schema.get("uniqueItems") and len({json.dumps(item, sort_keys=True) for item in value}) != len(value):
            found.append(f"{path}: items are not unique")
        items = schema.get("items")
        if isinstance(items, list):
            for index, (item, sub) in enumerate(zip(value, items)):
                found += errors(item, sub, f"{path}[{index}]")
            extra = schema.get("additionalItems", True)
            for index in range(len(items), len(value)):
                found += errors(value[index], extra, f"{path}[{index}]") if extra is not True else []
        elif isinstance(items, dict):
            for index, item in enumerate(value):
                found += errors(item, items, f"{path}[{index}]")
    if isinstance(value, dict):
        properties = schema.get("properties", {})
        found += [f"{path}: missing key {name!r}" for name in schema.get("required", []) if name not in value]
        patterned = schema.get("patternProperties", {})
        additional = schema.get("additionalProperties", True)
        for key, item in value.items():
            matched = key in properties
            if matched:
                found += errors(item, properties[key], f"{path}.{key}")
            for pattern, sub in patterned.items():
                if _search(pattern, key):
                    matched = True
                    found += errors(item, sub, f"{path}.{key}")
            if not matched and additional is not True:
                found += errors(item, additional, f"{path}.{key}") if additional is not False else [
                    f"{path}: unknown key {key!r}"]
    return found
