import unittest

from scripts.visible_timing import summarize, summarize_refresh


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


class LibraryRefreshTimingTests(unittest.TestCase):
    sample = [
        "WB_REFRESH 7 start 1000000",
        "WB_REFRESH 7 discovery 2000000",
        "WB_DISCOVERY 4000000 14000000",
        "WB_REFRESH 7 received 15000000",
        "WB_REFRESH 7 snapshot 19000000",
        "WB_REFRESH 7 indexed 21000000",
        "WB_REFRESH 7 published 22000000",
        "WB_REFRESH 7 projecting 24000000",
        "WB_REFRESH 7 rows 28000000",
        "WB_REFRESH 7 drawn 34000000",
    ]

    def test_refresh_separates_engine_and_rendering_without_counting_waits_twice(self):
        report = summarize_refresh(self.sample)
        self.assertTrue(report["passed"])
        self.assertEqual(report["milliseconds"], [dict(
            attempt="7", prepare=3, engine=10, decode=1, snapshot=4, index=2,
            publish=3, projection=4, draw=6, total=33)])

    def test_scan_root_wait_and_resolution_partition_prepare_for_new_traces(self):
        roots = ["WB_REFRESH 7 resolvingRoots 1250000", "WB_REFRESH 7 resolvedRoots 1750000"]
        sample = self.sample[:1] + roots + self.sample[1:]
        record = summarize_refresh(sample)["milliseconds"][0]
        self.assertEqual(record["prepare_breakdown"], dict(queue=.25, resolve=.5, dispatch=2.25))
        self.assertEqual(record["prepare"], sum(record["prepare_breakdown"].values()))
        for invalid in (roots[:1], roots[1:], roots[::-1], roots[:1] + ["WB_REFRESH 7 resolvedRoots 1100000"]):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                summarize_refresh(self.sample[:1] + invalid + self.sample[1:])

    def test_refresh_rejects_stale_draw_missing_or_ambiguous_discovery_and_bad_clocks(self):
        for bad in (self.sample[:-1], self.sample[:-1] + ["WB_REFRESH 6 drawn 34000000"],
                    self.sample[:2] + self.sample[3:], self.sample[:3] + self.sample[2:],
                    self.sample[:-1] + ["WB_REFRESH 7 drawn 27000000"]):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                summarize_refresh(bad)

    def test_superseded_refresh_is_never_reported_as_a_fast_sample(self):
        report = summarize_refresh(["WB_REFRESH 4 start 100", "WB_REFRESH 4 cancelled 123"] + self.sample)
        self.assertEqual(report["cancelled"], 1)
        self.assertFalse(report["passed"])
        self.assertEqual(len(report["milliseconds"]), 1)
