import unittest

from scripts.native_resources import snapshot, summarize


class ResourceTimingTests(unittest.TestCase):
    def test_counts_only_observed_descendants_and_uses_concurrent_peak(self):
        before = snapshot(11, [
            "31 21 0:00.25 200 worker",
            "21 11 0:05.00 100 engine",
            "11 1 1:59.75 300 /Applications/Example App/Contents/MacOS/mlx-workbench",
            "40 1 0:50.00 999 unrelated",
        ])
        middle = snapshot(11, [
            "11 1 2:00.00 400 mlx-workbench",
            "21 11 0:05.25 150 engine",
            "31 1 0:02.00 200 orphan",
        ])
        end = snapshot(11, ["11 1 2:00.25 375 mlx-workbench", "22 11 0:00.25 50 new"])
        report = summarize(11, [(0, before), (2, middle), (4, end)])
        self.assertEqual(report["app_cpu_percent"], 12.5)
        self.assertEqual(report["observed_child_cpu_percent"], 12.5)
        self.assertEqual(report["initial_children"], 2)
        self.assertEqual(report["new_children_observed"], 1)
        self.assertEqual(report["final_children"], 1)
        self.assertEqual(report["peak_rss_kib"], dict(app=400, children=300, combined=600))
        self.assertEqual(report["final_rss_kib"]["combined"], 425)

    def test_rejects_missing_application_and_clock_regression(self):
        with self.assertRaises(ValueError):
            snapshot(1, ["1 0 0:00.00 126 other-app"])
        first = {1: (2, 50)}
        for end in [(2, {}), (2, {1: (1, 50)}), (0, first)]:
            with self.subTest(end=end), self.assertRaises(ValueError):
                summarize(1, [(0, first), end])
