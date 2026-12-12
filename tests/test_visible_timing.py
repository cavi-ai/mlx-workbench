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

    def test_cpu_matches_draws_and_never_relaxes_wall_time_budget(self):
        trace = ["WB_MODELS 100"]
        for line in self.trace(101)[1:-1]:
            _, seq, kind, *_ = line.split()
            trace.extend([f"WB_CPU {seq} {kind} 20 21 {90 if int(seq) <= 2 else 26}", line])
        trace.append("WB_FINISHED")
        report = summarize(trace)
        self.assertFalse(report["passed"])
        self.assertEqual(report["main_thread_cpu_ms"]["search"], dict(n=30, p50=6, p95=6, maximum=6))
        for invalid in ([], ["WB_CPU 1 route 20 21 26"], ["WB_CPU 1 search 20 21 19"],
                        ["WB_CPU 2 search 20 21 26"], [trace[1], trace[1]]):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                summarize(trace[:1] + invalid + trace[2:])
