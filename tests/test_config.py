import json
import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from mlx_workbench import config


def _fake_agent(root):
    script = root / "scripts" / "mlx-agent"
    script.parent.mkdir(parents=True)
    script.write_text("", encoding="utf-8")
    return root


class ConfigTests(unittest.TestCase):
    def setUp(self):
        self.directory = TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "config.json"

    def test_explicit_empty_scan_roots_do_not_discover_other_folders(self):
        with patch.object(config, "discover_gguf_roots", return_value=["/excluded"]):
            self.assertEqual(config.scan_roots({"gguf_roots": []}), [])
            self.assertEqual(config.defaults()["gguf_roots"], [])

    def test_missing_file_yields_defaults(self):
        value = config.load(self.path)
        self.assertEqual(value["schema_version"], config.SCHEMA_VERSION)
        self.assertEqual(value["q_bits"], 4)
        self.assertEqual(value["host"], "127.0.0.1")

    def test_save_round_trip(self):
        saved = config.save({"gguf_roots": ["~/models"], "q_bits": 8}, self.path)
        self.assertEqual(saved["q_bits"], 8)
        self.assertTrue(saved["gguf_roots"][0].endswith("/models"))
        self.assertNotIn("~", saved["gguf_roots"][0])
        self.assertEqual(config.load(self.path)["q_bits"], 8)

    def test_partial_update_keeps_defaults(self):
        saved = config.save({"port": 9100}, self.path)
        self.assertEqual(saved["port"], 9100)
        self.assertEqual(saved["q_bits"], 4)

    def test_rejects_bad_q_bits(self):
        for bits in (7, 9):
            with self.assertRaises(config.ConfigError):
                config.save({"q_bits": bits}, self.path)

    def test_five_and_six_bit_defaults_round_trip(self):
        for bits in (2, 3, 4, 5, 6, 8, 16, 32):
            config.save({"q_bits": bits}, self.path)
            self.assertEqual(config.load(self.path)["q_bits"], bits)

    def test_rejects_bad_port(self):
        with self.assertRaises(config.ConfigError):
            config.save({"port": 0}, self.path)

    def test_non_boolean_signatures_uses_the_shared_default(self):
        for malformed in (0, 1, "false", [], None):
            self.path.write_text(json.dumps({"signatures": malformed}), encoding="utf-8")
            self.assertIs(config.load(self.path)["signatures"], True)
        self.assertIs(config.save({"signatures": False}, self.path)["signatures"], False)

    def test_rejects_non_string_roots(self):
        with self.assertRaises(config.ConfigError):
            config.save({"gguf_roots": [1]}, self.path)

    def test_rejects_too_many_roots(self):
        with self.assertRaises(config.ConfigError):
            config.save({"gguf_roots": ["/x"] * (config.MAX_ROOTS + 1)}, self.path)

    def test_rejects_unreadable_file(self):
        self.path.write_text("{not json", encoding="utf-8")
        with self.assertRaises(config.ConfigError):
            config.load(self.path)

    def test_unknown_keys_are_rejected(self):
        # Keys neither the web UI nor the native app writes are refused, so
        # a corrupted or hostile config cannot smuggle arbitrary fields into
        # every save.
        with self.assertRaises(config.ConfigError):
            config.save({"surprise": True}, self.path)

    def test_load_rejects_unknown_keys_naming_them(self):
        self.path.write_text(
            json.dumps({**config.defaults(), "sneaky_key": 1}),
            encoding="utf-8",
        )
        with self.assertRaises(config.ConfigError) as caught:
            config.load(self.path)
        self.assertIn("sneaky_key", str(caught.exception))

    def test_foreign_keys_are_listed_and_preserved(self):
        # The universe is explicit: native premium keys are the only foreign
        # keys a config may carry.
        self.assertEqual(
            sorted(config._FOREIGN_KEYS),
            sorted([
                "verification_enabled",
                "watch_enabled",
                "fit_reserve_gb",
                "reclaim_stale_days",
                "comparison_max_tokens",
            ]),
        )
        self.assertEqual(
            sorted(config._ALLOWED_KEYS - config._FOREIGN_KEYS),
            sorted(config._KNOWN_FIELDS),
        )

    def test_native_app_premium_keys_survive_a_web_save(self):
        premium = {
            "verification_enabled": False,
            "watch_enabled": False,
            "fit_reserve_gb": 8,
            "reclaim_stale_days": 30,
            "comparison_max_tokens": 256,
        }
        original = dict(premium)
        original["q_bits"] = 8
        config.save(original, self.path)
        # What _api_config_post does: overlay the posted fields on the
        # current loaded config, then save.
        combined = config.load(self.path)
        combined.update({"port": 9100})
        saved = config.save(combined, self.path)
        for key, value in premium.items():
            self.assertEqual(saved[key], value)
        reloaded = config.load(self.path)
        for key, value in premium.items():
            self.assertEqual(reloaded[key], value)

    def test_scan_roots_preserves_an_explicit_empty_selection(self):
        self.assertEqual(
            config.scan_roots({"gguf_roots": ["/a"]}), ["/a"]
        )
        self.assertEqual(
            config.scan_roots({"gguf_roots": []}), []
        )

    def test_discover_gguf_roots_includes_dot_models_when_present(self):
        home = Path(self.directory.name) / "home"
        (home / ".models").mkdir(parents=True)
        with patch.object(config.Path, "home", return_value=home):
            self.assertIn(str(home / ".models"), config.discover_gguf_roots())

    def test_discover_agent_path_finds_vendor_checkout(self):
        root = Path(self.directory.name)
        _fake_agent(root / "vendor" / "mlx-agent")
        with patch.dict(os.environ, {}, clear=True):
            found = config.discover_agent_path(root)
        self.assertEqual(found, str(root / "vendor" / "mlx-agent"))

    def test_discover_agent_path_finds_a_sibling_checkout(self):
        root = Path(self.directory.name)
        _fake_agent(root / "mlx-agent")
        with patch.dict(os.environ, {}, clear=True):
            found = config.discover_agent_path(root / "mlx-workbench")
        self.assertEqual(found, str(root / "mlx-agent"))

    def test_discover_agent_path_prefers_the_environment(self):
        root = Path(self.directory.name)
        _fake_agent(root / "elsewhere")
        with patch.dict(os.environ, {config.AGENT_ENV: str(root / "elsewhere")}, clear=True):
            self.assertEqual(config.discover_agent_path(root), str(root / "elsewhere"))

    def test_discover_agent_path_is_empty_without_a_checkout(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(config.discover_agent_path(Path(self.directory.name) / "nope"), "")


if __name__ == "__main__":
    unittest.main()
