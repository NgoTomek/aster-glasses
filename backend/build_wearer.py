#!/usr/bin/env python3
"""Build the small wearer entry point without a dependency or framework change.

Supports this project's named imports and top-level named declaration exports.
Unsupported module syntax fails rather than silently producing a broken bundle.
Run after source edits: python3 build_wearer.py
"""

from dataclasses import dataclass
import argparse
import hashlib
import json
from pathlib import Path
import re


class BuildError(ValueError):
    pass


@dataclass(frozen=True)
class Token:
    value: str
    start: int
    end: int
    depth: int


def _quoted(source, index, quote):
    cursor = index + 1
    while cursor < len(source):
        if source[cursor] == "\\":
            cursor += 2
        elif source[cursor] == quote:
            return cursor + 1
        else:
            cursor += 1
    raise BuildError("An unterminated JavaScript string was found.")


def _template(source, index):
    cursor = index + 1
    while cursor < len(source):
        if source[cursor] == "\\":
            cursor += 2
        elif source[cursor] == "`":
            return cursor + 1
        elif source.startswith("${", cursor):
            _, cursor = _tokens(source, cursor + 2, expression=True)
        else:
            cursor += 1
    raise BuildError("An unterminated JavaScript template was found.")


def _regex(source, index):
    cursor, character_class = index + 1, False
    while cursor < len(source):
        char = source[cursor]
        if char == "\\":
            cursor += 2
            continue
        if char == "[":
            character_class = True
        elif char == "]":
            character_class = False
        elif char == "/" and not character_class:
            cursor += 1
            while cursor < len(source) and source[cursor].isalpha():
                cursor += 1
            return cursor
        if char in "\r\n":
            break
        cursor += 1
    raise BuildError("An unterminated JavaScript regular expression was found.")


def _tokens(source, start=0, expression=False):
    """Find declarations outside comments, strings, regexes, and nested blocks."""
    result, stack = [], []
    cursor, previous = start, None
    regex_after = {None, "(", "[", "{", "=", ":", ",", ";", "!", "?", "=>",
                   "return", "throw", "case", "&&", "||", "??", "in", "of"}
    while cursor < len(source):
        char = source[cursor]
        if char.isspace():
            cursor += 1
            continue
        if source.startswith("//", cursor):
            end = source.find("\n", cursor + 2)
            cursor = len(source) if end < 0 else end + 1
            continue
        if source.startswith("/*", cursor):
            end = source.find("*/", cursor + 2)
            if end < 0:
                raise BuildError("An unterminated JavaScript comment was found.")
            cursor = end + 2
            continue
        beginning, depth = cursor, len(stack)
        if char in "'\"":
            cursor = _quoted(source, cursor, char)
            value = source[beginning:cursor]
        elif char == "`":
            cursor = _template(source, cursor)
            value = "<template>"
        elif char == "/" and previous in regex_after:
            cursor = _regex(source, cursor)
            value = "<regex>"
        elif char.isalpha() or char in "_$":
            cursor += 1
            while cursor < len(source) and (source[cursor].isalnum() or source[cursor] in "_$"):
                cursor += 1
            value = source[beginning:cursor]
        else:
            value = next((operator for operator in ("=>", "&&", "||", "??", "++", "--")
                          if source.startswith(operator, cursor)), char)
            cursor += len(value)
            if value in "({[" and len(value) == 1:
                stack.append(value)
            elif value in ")}]" and len(value) == 1:
                if expression and value == "}" and not stack:
                    return result, cursor
                if not stack or "({["[")}]".index(value)] != stack.pop():
                    raise BuildError("Unbalanced JavaScript delimiters were found.")
                depth = len(stack)
        result.append(Token(value, beginning, cursor, depth))
        previous = value
    if stack or expression:
        raise BuildError("Unbalanced JavaScript delimiters were found.")
    return result, cursor


def _identifier(value):
    return re.fullmatch(r"[A-Za-z_$][A-Za-z0-9_$]*", value) is not None


def _named(items, import_names=False):
    bindings = []
    for item in items.split(","):
        if not item.strip():
            continue
        pieces = item.strip().split()
        if len(pieces) == 1 and _identifier(pieces[0]):
            original = local = pieces[0]
        elif len(pieces) == 3 and pieces[1] == "as" and all(_identifier(pieces[i]) for i in (0, 2)):
            original, local = pieces[0], pieces[2]
        else:
            raise BuildError("Only named JavaScript bindings are supported.")
        bindings.append((original, local) if import_names else (local, original))
    return bindings


def transform_module(source, dependency=False):
    tokens, _ = _tokens(source)
    edits, exports, imports = [], [], []
    index = 0
    while index < len(tokens):
        token = tokens[index]
        if token.depth != 0 or token.value not in ("import", "export"):
            index += 1
            continue
        if index and tokens[index - 1].value == ".":
            # A property called import/export is not a module declaration.
            index += 1
            continue
        if token.value == "import":
            end_index = next((i for i in range(index + 1, len(tokens))
                              if tokens[i].depth == 0 and tokens[i].value == ";"), None)
            if end_index is None:
                raise BuildError("Named imports must end with a semicolon.")
            end = tokens[end_index].end
            declaration = source[token.start:end]
            match = re.fullmatch(r"import\s*\{([^{}]*)\}\s*from\s*(['\"])([^'\"]+)\2\s*;", declaration, re.S)
            if not match or dependency:
                raise BuildError("Only entry-point named imports from bundled files are supported.")
            imports.append((match[3], _named(match[1], import_names=True)))
            edits.append((token.start, end, ""))
            index = end_index + 1
            continue
        if not dependency:
            raise BuildError("The wearer entry point must not export bindings.")
        following = tokens[index + 1:]
        if not following:
            raise BuildError("An incomplete JavaScript export was found.")
        offset = 1 if following[0].value == "async" else 0
        kind = following[offset].value
        if kind in ("function", "class"):
            name_offset = offset + 1
            if following[name_offset].value == "*":
                name_offset += 1
            name = following[name_offset].value
            if not _identifier(name):
                raise BuildError("Exported functions and classes must be named.")
            exports.append((name, name))
            edits.append((token.start, token.end, ""))
        elif kind in ("const", "let", "var"):
            declaration = []
            for item in following[offset + 1:]:
                if item.depth == 0 and item.value == ";":
                    break
                declaration.append(item)
            else:
                raise BuildError("Exported variables must end with a semicolon.")
            if not declaration or not _identifier(declaration[0].value):
                raise BuildError("Exported destructuring is not supported.")
            names = [declaration[0].value]
            for position, item in enumerate(declaration[:-1]):
                if item.depth == 0 and item.value == ",":
                    name = declaration[position + 1].value
                    if not _identifier(name):
                        raise BuildError("Exported destructuring is not supported.")
                    names.append(name)
            exports.extend((name, name) for name in names)
            edits.append((token.start, token.end, ""))
        elif kind == "{":
            end_index = next((i for i in range(index + 2, len(tokens))
                              if tokens[i].depth == 0 and tokens[i].value == "}"), None)
            if end_index is None:
                raise BuildError("An incomplete named export was found.")
            closing = tokens[end_index]
            names = " ".join(item.value for item in tokens[index + 2:end_index])
            exports.extend(_named(names))
            final = end_index + 1
            if final < len(tokens) and tokens[final].value == "from":
                raise BuildError("Re-exported modules are not supported.")
            semicolon = final < len(tokens) and tokens[final].value == ";"
            end = tokens[final].end if semicolon else closing.end
            edits.append((token.start, end, ""))
            index = final + 1 if semicolon else final
            continue
        else:
            raise BuildError("Default or unsupported JavaScript exports are not supported.")
        index += 1
    if len({public for public, _ in exports}) != len(exports):
        raise BuildError("Duplicate named exports were found.")
    for beginning, end, replacement in reversed(edits):
        source = source[:beginning] + replacement + source[end:]
    return source, exports, imports


MODULES = (("./glasses-core.js", "__asterWearerCore"), ("./input-debug.js", "__asterInputDebug"),
           ("./wearer-assistant.js", "__asterWearerAssistant"))


def bundle_sources(root):
    root = Path(root)
    chunks = ["/* Generated by build_wearer.py. Edit the source modules. */\n(() => {\n'use strict';\n"]
    available = {}
    for path, namespace in MODULES:
        source = (root / path[2:]).read_text(encoding="utf-8")
        body, exports, imports = transform_module(source, dependency=True)
        if imports:
            raise BuildError("Bundled dependencies must be self-contained.")
        available[path] = (namespace, {public for public, _ in exports})
        returned = ", ".join(f"{public}: {local}" for public, local in exports)
        chunks.append(f"const {namespace} = (() => {{\n{body.rstrip()}\nreturn {{{returned}}};\n}})();\n")
    body, _, imports = transform_module((root / "glasses.js").read_text(encoding="utf-8"))
    bound = set()
    for path, bindings in imports:
        if path not in available:
            raise BuildError("The wearer entry point imports an unbundled file.")
        namespace, exported = available[path]
        for original, local in bindings:
            if original not in exported or local in bound or local in {item[1] for item in MODULES}:
                raise BuildError("An import is missing or has a duplicate local binding.")
            bound.add(local)
        destructure = ", ".join(original if original == local else f"{original}: {local}" for original, local in bindings)
        chunks.append(f"const {{{destructure}}} = {namespace};\n")
    chunks.append(body.rstrip() + "\n})();\n")
    return "".join(chunks).encode("utf-8")


def digest(data):
    return hashlib.sha256(data).hexdigest()[:16]


def version_html(html, css_digest, bundle_digest):
    stylesheet = re.compile(r'(<link\b[^>]*\bhref\s*=\s*)([\'\"])/glasses\.css(?:\?[^\'\"]*)?\2', re.I)
    html, count = stylesheet.subn(lambda match: f'{match[1]}{match[2]}/glasses.css?v={css_digest}{match[2]}', html)
    if count != 1:
        raise BuildError("The wearer page must contain exactly one glasses stylesheet.")
    script = re.compile(r'(<script\b[^>]*\bsrc\s*=\s*)([\'\"])/glasses(?:\.bundle)?\.js(?:\?[^\'\"]*)?\2', re.I)
    html, count = script.subn(lambda match: f'{match[1]}{match[2]}/glasses.bundle.js?v={bundle_digest}{match[2]}', html)
    if count != 1:
        raise BuildError("The wearer page must contain exactly one glasses entry script.")
    additions = []
    if not re.search(r'<link\b[^>]*\brel=[\'\"]manifest[\'\"]', html, re.I):
        additions.append('  <link rel="manifest" href="/manifest.webmanifest">')
    if not re.search(r'<link\b[^>]*\brel=[\'\"]icon[\'\"]', html, re.I):
        additions.append('  <link rel="icon" href="/aster-icon.svg" type="image/svg+xml">')
    if not re.search(r'<meta\b[^>]*\bname=[\'\"]theme-color[\'\"]', html, re.I):
        additions.append('  <meta name="theme-color" content="#c8e9dd">')
    if additions:
        if html.count("</head>") != 1:
            raise BuildError("The wearer page must contain one closing head tag.")
        html = html.replace("</head>", "\n".join(additions) + "\n</head>")
    return html


def startup_budget(root, html=None, bundle=None):
    """Conservative cold startup: page, linked assets, launcher icon, first APIs."""
    root = Path(root)
    html = html if html is not None else (root / "glasses.html").read_text(encoding="utf-8")
    paths = set(re.findall(r'(?:src|href)=[\'\"](/[^\'\"?#]+)', html))
    paths.add("/aster-icon.svg")
    total = len(html.encode("utf-8"))
    for path in sorted(paths):
        data = bundle if path == "/glasses.bundle.js" and bundle is not None else (root / path.lstrip("/")).read_bytes()
        total += len(data)
    return {"bytes": total, "requests": 1 + len(paths) + 2}


def build(root):
    root = Path(root)
    bundle = bundle_sources(root)
    css_digest, bundle_digest = digest((root / "glasses.css").read_bytes()), digest(bundle)
    html = version_html((root / "glasses.html").read_text(encoding="utf-8"), css_digest, bundle_digest)
    budget = startup_budget(root, html, bundle)
    if budget["bytes"] >= 300000 or budget["requests"] >= 15:
        raise BuildError("The wearer startup exceeds the 300 KB / 15 request budget.")
    (root / "glasses.bundle.js").write_bytes(bundle)
    (root / "glasses.html").write_bytes(html.encode("utf-8"))
    return {"bundle": "glasses.bundle.js", "bundleDigest": bundle_digest,
            "cssDigest": css_digest, **budget}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent)
    arguments = parser.parse_args()
    try:
        print(json.dumps(build(arguments.root), sort_keys=True))
    except (BuildError, OSError, UnicodeError) as error:
        parser.exit(1, f"Wearer build failed: {error}\n")
