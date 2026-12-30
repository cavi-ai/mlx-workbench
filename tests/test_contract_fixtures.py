"""Shared-fixture contract tests.

These consume the same JSON files as the native app's XCTest suite
(mlx-mac/mlx-macTests). Assertions about fixture content must match the
Swift side; see tests/fixtures/README.md.
"""

import json
import os
import shutil
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from mlx_workbench import config

FIXTURES = Path(__file__).resolve().parent / "fixtures"


def _fixture(name):
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


class TaskCapabilityContractFixtureTests(unittest.TestCase):
    def test_pinned_engine_preserves_contracts_consumed_by_native_task_forms(self):
        root = FIXTURES.parent.parent
        expected = _fixture("task-capabilities.json")
        with TemporaryDirectory() as directory:
            result = subprocess.run(
                [sys.executable, str(root / "vendor/mlx-agent/scripts/mlx-agent"), "task", "capabilities", "--json"],
                cwd=root, check=True, capture_output=True, text=True, timeout=15,
                env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1", "XDG_CACHE_HOME": directory},
            )
        envelope = json.loads(result.stdout)
        self.assertEqual(envelope["status"], "ok")
        actual = envelope["data"]
        for field in ("schema", "request_schema", "run_schema"):
            self.assertEqual(actual[field], expected[field])
        contracts = {item["kind"]: item for item in actual["tasks"]}
        native_kinds = {"classification", "music_generation", "transcribe", "speak", "image_generation",
                        "image_understanding", "video_generation", "video_understanding", "embedding", "mesh_generation"}
        self.assertEqual({item["kind"] for item in expected["tasks"] if item["kind"] in native_kinds}, native_kinds)
        for entry in expected["tasks"]:
            if entry["kind"] in native_kinds:
                for field, value in entry.items():
                    self.assertEqual(contracts[entry["kind"]][field], value)


class ConfigContractFixtureTests(unittest.TestCase):
    def setUp(self):
        self.directory = TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "config.json"
        shutil.copy(FIXTURES / "config-premium-keys.json", self.path)

    def test_premium_keys_survive_load_and_save(self):
        loaded = config.load(self.path)
        self.assertEqual(loaded["verification_enabled"], False)
        self.assertEqual(loaded["watch_enabled"], False)
        self.assertEqual(loaded["fit_reserve_gb"], 8)
        self.assertEqual(loaded["reclaim_stale_days"], 30)
        self.assertEqual(loaded["comparison_max_tokens"], 256)
        self.assertEqual(loaded["q_bits"], 8)

        saved = config.save(loaded, self.path)
        for key in (
            "verification_enabled",
            "watch_enabled",
            "fit_reserve_gb",
            "reclaim_stale_days",
            "comparison_max_tokens",
        ):
            self.assertEqual(saved[key], loaded[key])


if __name__ == "__main__":
    unittest.main()
