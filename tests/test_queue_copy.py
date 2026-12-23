import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class QueueCopyTests(unittest.TestCase):
    def test_jobs_import_describes_the_engine_queue(self):
        text = (ROOT / "mlx-mac/mlx-mac/UI/Views/JobsView.swift").read_text(encoding="utf-8")
        self.assertIn("Import this queue into the engine conversion queue.", text)
        self.assertIn("Stop the previous queue worker before importing", text)
        self.assertNotIn("web server", text)
        self.assertNotIn("web UI", text)

    def test_activity_sources_drop_the_unused_web_queue_view(self):
        text = (ROOT / "mlx-mac/mlx-mac/UI/Views/ActivityViews.swift").read_text(encoding="utf-8")
        self.assertNotIn("ActivityWebQueueView", text)
        self.assertNotIn("Web Queue", text)
        self.assertNotIn("web server", text)

    def test_operator_docs_describe_engine_queue_import(self):
        prepare = (ROOT / "docs/mlx-workbench/source/pages/workflows/prepare.md").read_text(encoding="utf-8")
        state = (ROOT / "docs/mlx-workbench/source/pages/reference/state.md").read_text(encoding="utf-8")
        self.assertIn("Stop the previous queue worker before importing", prepare)
        self.assertIn("Stop the previous queue worker before importing", state)
        self.assertIn("engine queue", prepare)
        self.assertIn("engine queue", state)

    def test_serve_recovery_does_not_stat_the_log_while_building(self):
        text = (ROOT / "mlx-mac/mlx-mac/UI/Views/ServeView.swift").read_text(encoding="utf-8")
        marker = 'Button("Reveal server log")'
        index = text.rfind(marker)
        self.assertNotEqual(index, -1)
        window = text[max(0, index - 180) : index]
        self.assertNotIn("fileExists", window)

    def test_compare_views_no_longer_define_output_clips(self):
        media = (ROOT / "mlx-mac/mlx-mac/UI/Views/CompareMediaViews.swift").read_text(encoding="utf-8")
        image = (ROOT / "mlx-mac/mlx-mac/UI/Views/CompareImageInspection.swift").read_text(encoding="utf-8")
        video = (ROOT / "mlx-mac/mlx-mac/UI/Views/CompareVideoInspection.swift").read_text(encoding="utf-8")
        self.assertNotIn("func outputClips", media)
        self.assertNotIn("func imageClips", image)
        self.assertNotIn("func videoClips", video)


if __name__ == "__main__":
    unittest.main()
