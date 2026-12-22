import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from build_wearer import BuildError, build, bundle_sources, digest, transform_module, version_html


HTML = '''<!doctype html><html><head><meta charset="utf-8">
<link rel="stylesheet" href="/glasses.css"></head><body>
<script type="module" src="/glasses.js"></script></body></html>'''


class WearerBuildTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="aster-wearer-build-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        for name in ("glasses.js", "glasses-core.js", "input-debug.js", "wearer-assistant.js", "glasses.css",
                     "aster-icon.svg", "manifest.webmanifest"):
            shutil.copyfile(ROOT / name, self.root / name)
        (self.root / "glasses.html").write_text(HTML, encoding="utf-8")

    def fixture(self, core, debug, entry):
        for name, body in (("glasses-core.js", core), ("input-debug.js", debug), ("glasses.js", entry)):
            (self.root / name).write_text(body, encoding="utf-8")

    def test_real_sources_build_deterministically_without_source_mutation(self):
        before = {name: (self.root / name).read_bytes() for name in ("glasses.js", "glasses-core.js", "input-debug.js", "glasses.css")}
        first = build(self.root)
        bundle, html = (self.root / "glasses.bundle.js").read_bytes(), (self.root / "glasses.html").read_bytes()
        second = build(self.root)
        self.assertEqual(first, second)
        self.assertEqual((self.root / "glasses.bundle.js").read_bytes(), bundle)
        self.assertEqual((self.root / "glasses.html").read_bytes(), html)
        for name, content in before.items():
            self.assertEqual((self.root / name).read_bytes(), content)
        self.assertNotIn(b"from './glasses-core.js'", bundle)
        self.assertNotIn(b"from './input-debug.js'", bundle)

    def test_hash_urls_match_actual_css_and_bundle_bytes(self):
        result = build(self.root)
        html = (self.root / "glasses.html").read_text(encoding="utf-8")
        css_hash = hashlib.sha256((self.root / "glasses.css").read_bytes()).hexdigest()[:16]
        js_hash = hashlib.sha256((self.root / "glasses.bundle.js").read_bytes()).hexdigest()[:16]
        self.assertEqual(result["cssDigest"], css_hash)
        self.assertEqual(result["bundleDigest"], js_hash)
        self.assertIn(f'/glasses.css?v={css_hash}', html)
        self.assertIn(f'/glasses.bundle.js?v={js_hash}', html)
        self.assertNotIn('src="/glasses.js"', html)
        (self.root / "glasses.css").write_bytes(b"/* another real byte */\n")
        updated = build(self.root)
        self.assertNotEqual(updated["cssDigest"], css_hash)
        self.assertEqual(updated["bundleDigest"], js_hash)

    def test_node_parses_current_bundle(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("Node is unavailable; bundling and byte budget still verified.")
        build(self.root)
        result = subprocess.run([node, "--check", str(self.root / "glasses.bundle.js")], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_iife_scopes_preserve_colliding_module_names_and_import_aliases(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("Node is unavailable.")
        self.fixture("const shared='core'; export function readCore(){return shared;}",
                     "const shared='debug'; export function readDebug(){return shared;}",
                     "import {readCore} from './glasses-core.js';\nimport {readDebug as debug} from './input-debug.js';\nconsole.log(JSON.stringify([readCore(),debug()]));")
        build(self.root)
        result = subprocess.run([node, str(self.root / "glasses.bundle.js")], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), ["core", "debug"])

    def test_named_exports_function_class_variables_and_aliases(self):
        source = "export async function run(){}\nexport class Thing{}\nexport const first=1, second=2;\nconst local=3; export {local as exposed};\n"
        body, exports, imports = transform_module(source, dependency=True)
        self.assertEqual(exports, [("run", "run"), ("Thing", "Thing"), ("first", "first"), ("second", "second"), ("exposed", "local")])
        self.assertEqual(imports, [])
        self.assertNotIn("export ", body)
        self.assertIn("async function run", body)
        self.assertIn("const local=3;", body)

    def test_comments_strings_templates_and_regex_are_never_module_declarations(self):
        source = '''/*\nexport function fake() {}\n*/
// import {fake} from './fake.js';
const literal="export function quoted(){}";
const regex=/[{}'"/]+/g;
const template=`start ${`nested ${'{export}'}`}\nexport function template(){} end`;
export function actual(){return literal+template+regex.source;}
'''
        body, exports, _ = transform_module(source, dependency=True)
        self.assertEqual(exports, [("actual", "actual")])
        self.assertIn("export function fake", body)
        self.assertIn("export function quoted", body)
        self.assertIn("export function template", body)
        self.assertIn("function actual", body)

    def test_top_level_property_names_are_preserved_and_export_lists_allow_asi(self):
        source = "const item={}; item.export=1; item.import=2;\nconst a=1,b=2;\nexport {a}\nexport {b}\n"
        body, exports, imports = transform_module(source, dependency=True)
        self.assertEqual(exports, [("a", "a"), ("b", "b")])
        self.assertEqual(imports, [])
        self.assertIn("item.export=1; item.import=2;", body)
        self.assertNotIn("export {", body)

    def test_unsupported_or_missing_module_dependencies_fail_without_writing(self):
        cases = ["import thing from './glasses-core.js';", "import {missing} from './glasses-core.js';",
                 "import {capability} from './remote.js';", "import('https://example.com/module.js');",
                 "export default function app(){}"]
        for source in cases:
            with self.subTest(source=source):
                (self.root / "glasses.js").write_text(source, encoding="utf-8")
                before = (self.root / "glasses.html").read_bytes()
                with self.assertRaises(BuildError):
                    build(self.root)
                self.assertEqual((self.root / "glasses.html").read_bytes(), before)
                self.assertFalse((self.root / "glasses.bundle.js").exists())

    def test_duplicate_import_aliases_and_exports_fail(self):
        self.fixture("export function first(){} export function second(){}", "export function helper(){}",
                     "import {first as same,second as same} from './glasses-core.js';")
        with self.assertRaises(BuildError):
            bundle_sources(self.root)
        with self.assertRaises(BuildError):
            transform_module("export const a=1; export {a};", dependency=True)
        with self.assertRaises(BuildError):
            transform_module("export {a} from './remote.js';", dependency=True)

    def test_version_patch_is_idempotent_and_preserves_existing_launcher_metadata(self):
        html = HTML.replace("</head>", '<link rel="manifest" href="/manifest.webmanifest"><link rel="icon" href="/aster-icon.svg"><meta name="theme-color" content="#c8e9dd"></head>')
        updated = version_html(html, "a" * 16, "b" * 16)
        self.assertEqual(version_html(updated, "a" * 16, "b" * 16), updated)
        for marker in ('rel="manifest"', 'rel="icon"', 'name="theme-color"'):
            self.assertEqual(updated.count(marker), 1)
        for broken in (HTML.replace('/glasses.css', '/missing.css'), HTML.replace('/glasses.js', '/missing.js')):
            with self.assertRaises(BuildError):
                version_html(broken, "a" * 16, "b" * 16)

    def test_actual_cold_start_budget_has_headroom(self):
        result = build(self.root)
        self.assertLess(result["bytes"], 300000)
        self.assertLess(result["requests"], 15)
        html = (self.root / "glasses.html").read_text(encoding="utf-8")
        self.assertEqual(html.count("<script"), 1)
        self.assertIn('/manifest.webmanifest', html)

    def test_over_budget_build_rejects_before_mutating_files(self):
        (self.root / "glasses.css").write_bytes(b"x" * 300000)
        before = (self.root / "glasses.html").read_bytes()
        with self.assertRaises(BuildError):
            build(self.root)
        self.assertFalse((self.root / "glasses.bundle.js").exists())
        self.assertEqual((self.root / "glasses.html").read_bytes(), before)

    def test_launcher_manifest_and_transparent_monochrome_icon(self):
        manifest = json.loads((ROOT / "manifest.webmanifest").read_bytes().decode("utf-8"))
        self.assertEqual(manifest["start_url"], "/glasses")
        self.assertFalse(manifest["start_url"].endswith("/"))
        self.assertEqual(manifest["theme_color"], "#c8e9dd")
        self.assertEqual(manifest["icons"], [{"src": "/aster-icon.svg", "sizes": "any", "type": "image/svg+xml", "purpose": "any"}])
        icon = ET.fromstring((ROOT / "aster-icon.svg").read_bytes())
        self.assertEqual(icon.get("viewBox"), "0 0 64 64")
        self.assertNotIn("background", (ROOT / "aster-icon.svg").read_text(encoding="utf-8"))
        colors = {element.get("fill") for element in icon.iter() if element.get("fill")}
        self.assertEqual(colors, {"#ffffff"})
        self.assertEqual(len(list(icon)), 1)


if __name__ == "__main__":
    unittest.main()
