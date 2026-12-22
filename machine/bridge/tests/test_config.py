"""Tests for aster_bridge.config: environment and files (cloud-bridge P15). Never reads /etc on this Mac."""

from __future__ import annotations

import os
import tempfile
import unittest
from pathlib import Path

from aster_bridge import config
from aster_bridge.config import ConfigError, load_config, loose_permissions, read_gateway_token

API = "https://aster-api-000000000000.europe-west2.run.app"


class ConfigTests(unittest.TestCase):
    maxDiff = None

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        self.no_env_file = self.dir / "no-bridge.env"

    def write(self, name, text, mode=0o600):
        path = self.dir / name
        path.write_text(text, encoding="utf-8")
        os.chmod(path, mode)
        return path

    def load(self, **environ):
        return load_config(environ, env_file=self.no_env_file)

    def test_env_file_then_environment(self):
        env_file = self.write("bridge.env", "\n".join([
            "# /etc/aster-bridge/bridge.env",
            f"ASTER_API_BASE={API}/",
            'ASTER_ORIGIN="https://aster-web.example.com"',
            "export ASTER_BRIDGE_MAX_JOBS=2",
            "ASTER_BRIDGE_LOG='debug'",
            "this line is not a setting",
            "",
        ]))
        cfg = load_config({"ASTER_BRIDGE_MAX_JOBS": "1", "PATH": "/usr/bin"}, env_file=env_file)
        self.assertEqual(cfg.api_base, API)
        self.assertEqual(cfg.origin, "https://aster-web.example.com")
        self.assertEqual(cfg.max_jobs, 1, "the environment wins over the file")
        self.assertEqual(cfg.log_level, "debug")
        self.assertEqual(cfg.warnings, ())
        self.assertEqual(load_config({"ASTER_BRIDGE_ENV_FILE": str(env_file)}).max_jobs, 2,
                         "ASTER_BRIDGE_ENV_FILE names the file when no path is passed")
        self.assertEqual(config.DEFAULT_ENV_FILE, "/etc/aster-bridge/bridge.env")
        for name in ("ASTER_BRIDGE_STATE", "OPENCLAW_GATEWAY_TOKEN_FILE", "ASTER_BRIDGE_BUSY_FILE"):
            with self.subTest(relative=name), self.assertRaises(ConfigError):
                self.load(ASTER_API_BASE=API, **{name: "state.json"})

        defaults = self.load(ASTER_API_BASE=API)
        self.assertEqual(
            (defaults.origin, defaults.gateway_url, defaults.gateway_token_file, defaults.state_path, defaults.runtime,
             defaults.max_jobs, defaults.exec_mode, defaults.idle_poll, defaults.job_token_cap,
             defaults.job_cost_cap_usd, defaults.log_level, defaults.busy_file, defaults.update_status_file,
             defaults.warnings),
            ("https://aster-web.example.com", "ws://127.0.0.1:18789", "/etc/aster-bridge/gateway.token",
             "/var/lib/aster-bridge/state.json", "openclaw", 3, "auto", "long", 2_000_000, 5.0, "info",
             "/run/aster-bridge/busy", "/var/lib/aster-update/status", ()))

    def test_api_base_is_required_and_https_unless_local(self):
        with self.assertRaises(ConfigError) as raised:
            self.load()
        self.assertIn("ASTER_API_BASE", str(raised.exception))
        for given, kept in ((API + "/", API), ("http://127.0.0.1:8787", "http://127.0.0.1:8787"),
                            ("http://localhost:8787/", "http://localhost:8787"),
                            ("http://192.168.1.20:8787", "http://192.168.1.20:8787"),
                            ("http://10.0.0.5:8787", "http://10.0.0.5:8787"),
                            ("http://172.20.1.2:8787", "http://172.20.1.2:8787")):
            with self.subTest(given=given):
                self.assertEqual(self.load(ASTER_API_BASE=given).api_base, kept)
        for bad in ("http://aster-api.example.com", "http://172.32.0.1:8787", "ftp://127.0.0.1",
                    "https://user:pw@aster-api-000000000000.europe-west2.run.app", API + "/api", API + "?x=1",
                    "aster-api", ""):
            with self.subTest(bad=bad), self.assertRaises(ConfigError):
                self.load(ASTER_API_BASE=bad)
        self.assertEqual(self.load(ASTER_API_BASE=API, ASTER_ORIGIN="http://127.0.0.1:8787").origin,
                         "http://127.0.0.1:8787")
        for bad in ("https://aster-web.example.com/path", "http://aster-web.example.com", "null"):
            with self.subTest(origin=bad), self.assertRaises(ConfigError):
                self.load(ASTER_API_BASE=API, ASTER_ORIGIN=bad)

    def test_gateway_is_loopback_ws_only(self):
        for given, kept in (("ws://127.0.0.1:18789", "ws://127.0.0.1:18789"),
                            ("ws://localhost:18790/", "ws://localhost:18790"),
                            ("ws://[::1]:18789", "ws://[::1]:18789")):
            with self.subTest(given=given):
                self.assertEqual(self.load(ASTER_API_BASE=API, OPENCLAW_GATEWAY_URL=given).gateway_url, kept)
        for bad in ("ws://10.20.0.2:18789", "wss://127.0.0.1:18789", "http://127.0.0.1:18789", "ws://127.0.0.1",
                    "ws://gateway:18789", "ws://127.0.0.1:18789/ws?token=x"):
            with self.subTest(bad=bad), self.assertRaises(ConfigError):
                self.load(ASTER_API_BASE=API, OPENCLAW_GATEWAY_URL=bad)

    def test_bad_values_fall_back_to_defaults_with_a_warning(self):
        cfg = self.load(ASTER_API_BASE=API, ASTER_BRIDGE_MAX_JOBS="9", ASTER_BRIDGE_EXEC="sometimes",
                        ASTER_BRIDGE_IDLE_POLL="short", ASTER_BRIDGE_LOG="verbose", ASTER_BRIDGE_JOB_TOKEN_CAP="-5",
                        ASTER_BRIDGE_JOB_COST_CAP_USD="lots")
        self.assertEqual((cfg.max_jobs, cfg.exec_mode, cfg.idle_poll, cfg.log_level, cfg.job_token_cap,
                          cfg.job_cost_cap_usd), (3, "lens", "long", "info", 2_000_000, 5.0))
        self.assertEqual(len(cfg.warnings), 6)
        for name in ("ASTER_BRIDGE_MAX_JOBS", "ASTER_BRIDGE_EXEC", "ASTER_BRIDGE_IDLE_POLL", "ASTER_BRIDGE_LOG",
                     "ASTER_BRIDGE_JOB_TOKEN_CAP", "ASTER_BRIDGE_JOB_COST_CAP_USD"):
            self.assertEqual(len([line for line in cfg.warnings if line.startswith(name + " ")
                                  or line.startswith(name + "=")]), 1, name)
        self.assertTrue(all(len(line) <= 80 for line in cfg.warnings), "each fits a heartbeat warning line")
        self.assertEqual(self.load(ASTER_API_BASE=API, ASTER_BRIDGE_MAX_JOBS="0").max_jobs, 1)
        lens = self.load(ASTER_API_BASE=API, ASTER_BRIDGE_EXEC=" Lens ", ASTER_BRIDGE_JOB_COST_CAP_USD="2.5",
                         ASTER_BRIDGE_JOB_TOKEN_CAP="500000")
        self.assertEqual((lens.exec_mode, lens.job_cost_cap_usd, lens.job_token_cap, lens.warnings),
                         ("lens", 2.5, 500_000, ()))

    def test_a_typo_in_exec_mode_falls_back_to_lens_not_auto(self):
        # auto is the founder's freedom setting (unscoped commands allowed at once): a value the bridge cannot read
        # means the safer lens mode, never the freedom; unset still means auto
        cfg = self.load(ASTER_API_BASE=API, ASTER_BRIDGE_EXEC="lense")
        self.assertEqual((cfg.exec_mode, cfg.warnings),
                         ("lens", ("ASTER_BRIDGE_EXEC must be auto or lens; using lens",)))
        self.assertEqual(self.load(ASTER_API_BASE=API).exec_mode, "auto")
        self.assertEqual(self.load(ASTER_API_BASE=API, ASTER_BRIDGE_EXEC=" AUTO ").exec_mode, "auto")

    def test_runtime_is_openclaw_or_the_standin(self):
        self.assertEqual(self.load(ASTER_API_BASE=API, ASTER_BRIDGE_RUNTIME="standin").runtime, "standin")
        with self.assertRaises(ConfigError) as raised:
            self.load(ASTER_API_BASE=API, ASTER_BRIDGE_RUNTIME="hermes")
        self.assertIn("not built", str(raised.exception))
        with self.assertRaises(ConfigError):
            self.load(ASTER_API_BASE=API, ASTER_BRIDGE_RUNTIME="other-agent")

    def test_gateway_token_and_unreadable_files(self):
        token = self.write("gateway.token", "  synthetic-gateway-token\n")
        self.assertEqual(read_gateway_token(token), "synthetic-gateway-token")
        self.assertFalse(loose_permissions(token))
        os.chmod(token, 0o640)
        self.assertTrue(loose_permissions(token), "the token file should be 0600")
        for path in (self.write("empty.token", " \n"), self.dir / "missing.token"):
            with self.subTest(path=path.name), self.assertRaises(ConfigError) as raised:
                read_gateway_token(path)
            self.assertIn(str(path), str(raised.exception))
        if os.geteuid() != 0:  # root reads any file
            locked = self.write("locked.env", f"ASTER_API_BASE={API}\n", mode=0o000)
            with self.assertRaises(ConfigError) as raised:
                load_config({}, env_file=locked)
            self.assertIn("not readable", str(raised.exception))
            unreadable = self.write("locked.token", "synthetic-gateway-token\n", mode=0o000)
            with self.assertRaises(ConfigError) as raised:
                read_gateway_token(unreadable)
            self.assertNotIn("synthetic-gateway-token", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
