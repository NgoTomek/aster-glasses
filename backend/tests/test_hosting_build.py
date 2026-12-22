import hashlib
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from build_hosting import BuildError, DEVICE_STREAM_ENDPOINT, MARKER, STATIC_FILES, STREAM_ENDPOINT, WEARER_SOURCES, build, hosted_index_html, hosted_wearer_html


class HostingBuildTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="aster-hosting-test-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        for name in STATIC_FILES + WEARER_SOURCES:
            shutil.copyfile(ROOT / name, self.root / name)

    def test_allowlist_excludes_configuration_backend_saved_data_and_sources(self):
        for name in (".env.local", "server.py", "pairing.py", "owner-code.txt", "recording.webm"):
            (self.root / name).write_text("private-placeholder", encoding="utf-8")
        result = build(self.root)
        names = {str(path.relative_to(self.root / "web")) for path in (self.root / "web").rglob("*") if path.is_file()}
        self.assertEqual(len(names), result["files"] + 1)
        self.assertTrue(set(STATIC_FILES).issubset(names))
        self.assertNotIn("glasses.js", names)
        self.assertNotIn("wearer-assistant.js", names)
        for name in (".env.local", "server.py", "pairing.py", "owner-code.txt", "recording.webm"):
            self.assertNotIn(name, names)

    def test_hashed_asset_urls_match_bytes_and_wearer_budget(self):
        result = build(self.root)
        html = (self.root / "web/glasses.html").read_text(encoding="utf-8")
        for extension, key in (("css", "cssDigest"), ("js", "bundleDigest")):
            name = f"assets/glasses.{result['wearer'][key]}.{extension}"
            self.assertIn("/" + name, html)
            self.assertEqual(hashlib.sha256((self.root / "web" / name).read_bytes()).hexdigest()[:16], result["wearer"][key])
        self.assertNotIn("?v=", html)
        self.assertLess(result["wearer"]["bytes"], 300000)
        self.assertLess(result["wearer"]["requests"], 15)
        self.assertNotIn("companion-auth", html)
        self.assertEqual(json.loads((self.root / "web/manifest.webmanifest").read_text())["start_url"], "/glasses")

    def test_repeated_build_is_deterministic_and_removes_obsolete_generated_assets(self):
        first = build(self.root)
        before = {str(file.relative_to(self.root / "web")): file.read_bytes() for file in (self.root / "web").rglob("*") if file.is_file()}
        (self.root / "web/assets/obsolete.js").write_text("old", encoding="utf-8")
        second = build(self.root)
        after = {str(file.relative_to(self.root / "web")): file.read_bytes() for file in (self.root / "web").rglob("*") if file.is_file()}
        self.assertEqual(first, second)
        self.assertEqual(before, after)

    def test_refuses_source_and_output_symlinks(self):
        source = self.root / "app.js"
        target = self.root / "outside.js"
        target.write_text("private-placeholder", encoding="utf-8")
        source.unlink();source.symlink_to(target)
        with self.assertRaises(BuildError):
            build(self.root)
        source.unlink();shutil.copyfile(ROOT / "app.js", source)
        (self.root / "web").symlink_to(self.root / "elsewhere")
        with self.assertRaises(BuildError):
            build(self.root)

    def test_refuses_to_replace_an_unowned_directory(self):
        (self.root / "web").mkdir()
        original = self.root / "web/user-note.txt"
        original.write_text("keep this", encoding="utf-8")
        with self.assertRaises(BuildError):
            build(self.root)
        self.assertEqual(original.read_text(), "keep this")

    def test_firebase_config_serves_only_generated_package_and_routes_api_first(self):
        hosting = json.loads((ROOT / "firebase.json").read_text())["hosting"]
        self.assertEqual(hosting["public"], "web")
        self.assertEqual(hosting["rewrites"][0], {"source": "/api/**", "run": {"serviceId": "aster-api", "region": "europe-west2", "pinTag": True}})
        self.assertEqual(hosting["rewrites"][1], {"source": "/glasses", "destination": "/glasses.html"})
        self.assertFalse(hosting["trailingSlash"])
        manifest = next(value for value in hosting["headers"] if value["source"] == "/manifest.webmanifest")
        self.assertIn({"key": "Content-Type", "value": "application/manifest+json; charset=utf-8"}, manifest["headers"])
        self.assertIn("**/.*", hosting["ignore"])

    def test_hosted_stream_setting_is_injected_only_into_generated_companion(self):
        original = (self.root / "index.html").read_bytes()
        build(self.root)
        hosted = (self.root / "web/index.html").read_text(encoding="utf-8")
        self.assertEqual((self.root / "index.html").read_bytes(), original)
        self.assertNotIn(b"aster-stream-endpoint", original)
        self.assertIn(f'<meta name="aster-stream-endpoint" content="{STREAM_ENDPOINT}">', hosted)
        self.assertNotIn("aster-stream-endpoint", (self.root / "web/glasses.html").read_text())
        self.assertNotIn("aster-device-stream-endpoint", (self.root / "glasses.html").read_text())
        self.assertIn(f'<meta name="aster-device-stream-endpoint" content="{DEVICE_STREAM_ENDPOINT}">', (self.root / "web/glasses.html").read_text())
        self.assertNotIn("aster-device-stream-endpoint", hosted)

    def test_device_stream_config_is_exact_and_never_mutates_local_source(self):
        html = (self.root / "glasses.html").read_text()
        for endpoint in (STREAM_ENDPOINT, DEVICE_STREAM_ENDPOINT + "?token=private", DEVICE_STREAM_ENDPOINT + "#part",
                         DEVICE_STREAM_ENDPOINT.replace("https://", "https://name:password@"),
                         DEVICE_STREAM_ENDPOINT.replace(".app/", ".app:443/"), DEVICE_STREAM_ENDPOINT.replace("aster-api-", "other-api-")):
            with self.subTest(endpoint=endpoint), self.assertRaises(BuildError):
                hosted_wearer_html(html, endpoint)
        with self.assertRaises(BuildError):
            hosted_wearer_html(hosted_wearer_html(html))

    def test_stream_config_refuses_other_services_credentials_url_parts_and_duplicate_meta(self):
        html = (self.root / "index.html").read_text()
        for endpoint in ("https://example.com/api/ask/stream", STREAM_ENDPOINT + "?token=private", STREAM_ENDPOINT + "#part",
                         STREAM_ENDPOINT.replace("https://", "https://name:password@"), STREAM_ENDPOINT.replace(".app/", ".app:443/"),
                         STREAM_ENDPOINT.replace("aster-api-", "other-api-"), STREAM_ENDPOINT.replace("https:", "http:")):
            with self.subTest(endpoint=endpoint), self.assertRaises(BuildError):
                hosted_index_html(html, endpoint)
        with self.assertRaises(BuildError):
            hosted_index_html(hosted_index_html(html))

    def test_csp_allows_only_the_exact_stream_backend_and_self_connections(self):
        hosting = json.loads((ROOT / "firebase.json").read_text())["hosting"]
        csp = next(header["value"] for group in hosting["headers"] for header in group["headers"] if header["key"] == "Content-Security-Policy")
        connection = next(directive.strip() for directive in csp.split(";") if directive.strip().startswith("connect-src"))
        self.assertEqual(connection, "connect-src 'self' https://aster-api-000000000000.europe-west2.run.app")


if __name__ == "__main__":
    unittest.main()
