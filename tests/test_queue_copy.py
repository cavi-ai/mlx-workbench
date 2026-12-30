import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class QueueCopyTests(unittest.TestCase):
    def test_operator_docs_describe_engine_queue_import(self):
        prepare = (ROOT / "docs/mlx-workbench/source/pages/workflows/prepare.md").read_text(encoding="utf-8")
        state = (ROOT / "docs/mlx-workbench/source/pages/reference/state.md").read_text(encoding="utf-8")
        self.assertIn("Stop the previous queue worker before importing", prepare)
        self.assertIn("Stop the previous queue worker before importing", state)
        self.assertIn("engine queue", prepare)
        self.assertIn("engine queue", state)


if __name__ == "__main__":
    unittest.main()
