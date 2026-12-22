#!/usr/bin/env python3
"""Prepare an isolated Firebase Hosting package; never copy the project tree."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import tempfile

from build_wearer import BuildError, bundle_sources, startup_budget, version_html


STATIC_FILES = (
    "index.html", "styles.css", "app.js", "core.js", "recorder.js", "storage.js",
    "icons.js", "research-core.js", "research-client.js", "tools.js", "live-capture.js",
    "live-context.js", "memory-core.js", "meeting-brief-core.js", "meeting-brief-ui.js",
    "brief-research-core.js", "brief-research-ui.js", "glance-ui.js", "next-steps-core.js",
    "pairing-client.js", "companion-auth.js", "glasses.html", "aster-icon.svg",
    "manifest.webmanifest",
)
WEARER_SOURCES = ("glasses.js", "glasses-core.js", "input-debug.js", "wearer-assistant.js", "glasses.css")
MARKER = ".aster-static-build"
STREAM_ENDPOINT = "https://aster-api-000000000000.europe-west2.run.app/api/ask/stream"
DEVICE_STREAM_ENDPOINT = "https://aster-api-000000000000.europe-west2.run.app/api/device/ask/stream"


def digest(data):
    return hashlib.sha256(data).hexdigest()[:16]


def regular_file(root, name):
    file = root / name
    if file.is_symlink() or file.resolve().parent != root or not file.is_file():
        raise BuildError(f"The required static file is missing or not a regular file: {name}")
    return file


def hosted_index_html(html, endpoint=STREAM_ENDPOINT):
    if endpoint != STREAM_ENDPOINT:
        raise BuildError("The hosted stream endpoint is not the canonical Aster backend.")
    if re.search(r'<meta\b[^>]*\bname\s*=\s*[\'"]aster-stream-endpoint[\'"]', html, re.I):
        raise BuildError("The source companion must not contain a hosted stream setting.")
    if html.count("</head>") != 1:
        raise BuildError("The companion entry point needs one closing head tag.")
    return html.replace("</head>", f'  <meta name="aster-stream-endpoint" content="{endpoint}">\n</head>', 1)


def hosted_wearer_html(html, endpoint=DEVICE_STREAM_ENDPOINT):
    if endpoint != DEVICE_STREAM_ENDPOINT:
        raise BuildError("The wearer stream endpoint is not the canonical Aster backend.")
    if re.search(r'<meta\b[^>]*\bname\s*=\s*[\'\"]aster-device-stream-endpoint[\'\"]', html, re.I):
        raise BuildError("The source wearer must not contain a hosted stream setting.")
    if html.count("</head>") != 1:
        raise BuildError("The wearer entry point needs one closing head tag.")
    return html.replace("</head>", f'  <meta name="aster-device-stream-endpoint" content="{endpoint}">\n</head>', 1)


def build(root):
    root = Path(root).resolve()
    output = root / "web"
    if output.is_symlink() or (output.exists() and not output.is_dir()):
        raise BuildError("The generated web path is not a regular directory.")
    if output.exists() and any(output.iterdir()) and not (output / MARKER).is_file():
        raise BuildError("The web directory contains files from another source; move them before building.")
    files = {name: regular_file(root, name) for name in STATIC_FILES + WEARER_SOURCES}
    companion_html = hosted_index_html(files["index.html"].read_text(encoding="utf-8"))
    bundle = bundle_sources(root)
    css = files["glasses.css"].read_bytes()
    css_hash, bundle_hash = digest(css), digest(bundle)
    wearer_html = hosted_wearer_html(version_html(files["glasses.html"].read_text(encoding="utf-8"), css_hash, bundle_hash))
    budget = startup_budget(root, wearer_html, bundle)
    if budget["bytes"] >= 300000 or budget["requests"] >= 15:
        raise BuildError("The wearer startup exceeds the 300 KB / 15 request budget.")
    wearer_html = wearer_html.replace(f"/glasses.css?v={css_hash}", f"/assets/glasses.{css_hash}.css")
    wearer_html = wearer_html.replace(f"/glasses.bundle.js?v={bundle_hash}", f"/assets/glasses.{bundle_hash}.js")
    with tempfile.TemporaryDirectory(prefix=".aster-hosting-", dir=root) as temporary:
        staging = Path(temporary) / "web"
        staging.mkdir()
        for name in STATIC_FILES:
            if name == "glasses.html":
                (staging / name).write_text(wearer_html, encoding="utf-8")
            elif name == "index.html":
                (staging / name).write_text(companion_html, encoding="utf-8")
            else:
                shutil.copyfile(files[name], staging / name)
        assets = staging / "assets"
        assets.mkdir()
        (assets / f"glasses.{css_hash}.css").write_bytes(css)
        (assets / f"glasses.{bundle_hash}.js").write_bytes(bundle)
        (staging / MARKER).write_text("Aster generated static assets only.\n", encoding="utf-8")
        expected = set(STATIC_FILES) | {f"assets/glasses.{css_hash}.css", f"assets/glasses.{bundle_hash}.js", MARKER}
        actual = {str(path.relative_to(staging)) for path in staging.rglob("*") if path.is_file()}
        if actual != expected:
            raise BuildError("The hosting package contains an unexpected file.")
        # The marker makes this cleanup exclusive to our generated package.
        if output.exists():
            shutil.rmtree(output)
        shutil.move(str(staging), output)
    return {"directory": "web", "files": len(expected) - 1,
            "wearer": {"cssDigest": css_hash, "bundleDigest": bundle_hash, **budget}}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent)
    arguments = parser.parse_args()
    print(json.dumps(build(arguments.root), sort_keys=True))
