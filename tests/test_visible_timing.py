import unittest

from scripts.visible_timing import summarize


class VisibleTimingTests(unittest.TestCase):
    def trace(self, duration=100):
        return ["WB_MODELS 100"] + [
            f"WB_TIMING {i + 1} {kind} 0 10 {duration if i >= 2 else 900} drawn"
            for i, kind in enumerate(["search"] * 32 + ["route"] * 32)
        ] + ["WB_FINISHED"]

    def test_warm_percentiles_and_budget(self):
        self.assertTrue(summarize(self.trace())["passed"])
        result = summarize(self.trace(101))
        self.assertFalse(result["passed"])
        self.assertTrue(result["milliseconds"]["route"]["passed"])
        self.assertEqual(result["milliseconds"]["search"]["misses"], 30)

    def test_cancellation_with_enough_draws_still_fails(self):
        trace = self.trace()
        trace.insert(-1, "WB_TIMING 65 search 0 -1 10 cancelled")
        report = summarize(trace)
        self.assertFalse(report["passed"])
        self.assertEqual(report["milliseconds"]["search"]["cancelled"], 1)

    def test_incomplete_or_stale_draws_are_not_a_pass(self):
        with self.assertRaises(ValueError):
            summarize(self.trace()[:-2] + ["WB_FINISHED"])
        trace = self.trace()
        trace[4] = "WB_TIMING 4 search 0 50 40 drawn"
        with self.assertRaises(ValueError):
            summarize(trace)
        trace[4] = "WB_TIMING 4 search 0 -1 40 cancelled"
        with self.assertRaises(ValueError):
            summarize(trace)
