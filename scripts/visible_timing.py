"""Summarize one isolated Debug run. The first two draws per condition warm the UI."""
import argparse
import json
import math
from pathlib import Path

BUDGET_MS = {"search": 100, "route": 150}


def _duration(start, publish, end):
    start, publish, end = map(float, (start, publish, end))
    if not 0 <= start <= publish <= end or not math.isfinite(end):
        raise ValueError("Unordered event, publication or draw")
    return end - start


def _stats(values):
    warm = sorted(values[2:])
    n = len(warm)
    return dict(n=n, p50=warm[math.ceil(.50 * n) - 1], p95=warm[math.ceil(.95 * n) - 1], maximum=warm[-1])


def summarize(lines, *, comparison_count=None):
    # A manual comparison run has no driver finish marker. Require the
    # independent count of attempted selections to detect a missing final draw.
    manual = comparison_count is not None
    budgets = {"comparison": 300} if manual else BUDGET_MS
    samples = {key: [] for key in budgets}
    cpu = {key: [] for key in budgets}
    pending_cpu = None
    cancelled = dict.fromkeys(budgets, 0)
    generation = models = 0
    finished = False
    for line in lines:
        if line.startswith("WB_ERROR "):
            raise ValueError("The timing driver reported an error")
        if line.startswith("WB_MODELS "):
            models = int(line.split()[1])
        if line.strip() == "WB_FINISHED":
            finished = True
        if line.startswith("WB_CPU "):
            _, seq, kind, start, publish, end = line.split()
            if pending_cpu or finished or int(seq) != generation + 1:
                raise ValueError("Unexpected CPU sample")
            pending_cpu = (kind, _duration(start, publish, end))
            continue
        if not line.startswith("WB_TIMING "):
            continue
        _, seq, kind, start, publish, end, state = line.split()
        generation += 1
        if int(seq) != generation or kind not in samples or finished:
            raise ValueError("Invalid generation or condition")
        if pending_cpu:
            if state != "drawn" or pending_cpu[0] != kind:
                raise ValueError("Mismatched CPU sample")
            cpu[kind].append(pending_cpu[1])
            pending_cpu = None
        if state == "cancelled":
            cancelled[kind] += 1
            continue
        if state != "drawn":
            raise ValueError("Invalid draw state")
        samples[kind].append(_duration(start, publish, end))
    if manual:
        if generation != comparison_count or pending_cpu or finished:
            raise ValueError("Incomplete or mixed comparison run")
        if not cpu["comparison"]:
            raise ValueError("Missing comparison CPU measurements")
    elif not finished or models < 2 or pending_cpu:
        raise ValueError("Incomplete run or no populated inventory")
    result = {}
    for key, values in samples.items():
        if len(values) < 32:
            raise ValueError(f"Need 30 warm {key} draws after warmup")
        budget = budgets[key]
        stats = _stats(values)
        result[key] = dict(stats, budget=budget, cancelled=cancelled[key],
                           misses=sum(v > budget for v in values[2:]),
                           passed=stats["p95"] <= budget and not cancelled[key])
    report = {"models": models, "milliseconds": result, "passed": all(i["passed"] for i in result.values())}
    if manual:
        report.pop("models")
        report["selections"] = generation
    # Older Debug builds only recorded wall time. Never compare partial CPU runs.
    if any(cpu.values()):
        if any(len(cpu[k]) != len(samples[k]) for k in samples):
            raise ValueError("Incomplete CPU samples")
        report["main_thread_cpu_ms"] = {k: _stats(values) for k, values in cpu.items()}
    return report


REFRESH_MARKS = ("start", "discovery", "received", "snapshot", "indexed", "published",
                 "projecting", "rows", "drawn")
ROOT_MARKS = ("start", "resolvingRoots", "resolvedRoots", *REFRESH_MARKS[1:])


def summarize_refresh(lines):
    """Split committed refreshes by monotonic boundaries. Never pair a stale draw with a new scan."""
    pending, commands, samples = {}, [], []
    cancelled = 0
    for line in lines:
        if line.startswith("WB_DISCOVERY "):
            _, start, end = line.split()
            commands.append((int(start), int(end)))
            continue
        if not line.startswith("WB_REFRESH "):
            continue
        _, token, phase, stamp = line.split()
        if phase == "start" and token not in pending:
            pending[token] = {}
        if token not in pending:
            raise ValueError("Unknown refresh attempt")
        if phase == "cancelled":
            pending.pop(token)
            cancelled += 1
            continue
        marks = pending[token]
        phases = ROOT_MARKS if "resolvingRoots" in marks or phase == "resolvingRoots" else REFRESH_MARKS
        if len(marks) >= len(phases) or phase != phases[len(marks)]:
            raise ValueError("Incomplete or out-of-order refresh")
        marks[phase] = int(stamp)
        if phase != "drawn":
            continue

        pending.pop(token)
        bounds = list(marks.values())
        if bounds[0] < 0 or bounds != sorted(bounds):
            raise ValueError("Invalid refresh clock")
        spans = [(a, b) for a, b in commands if marks["discovery"] <= a <= b <= marks["received"]]
        if len(spans) != 1:
            raise ValueError("Expected one matching discovery command")
        start, end = spans[0]
        commands.remove((start, end))
        samples.append(dict(
            attempt=token,
            prepare=(start - marks["start"]) / 1e6,
            engine=(end - start) / 1e6,
            decode=(marks["received"] - end) / 1e6,
            snapshot=(marks["snapshot"] - marks["received"]) / 1e6,
            index=(marks["indexed"] - marks["snapshot"]) / 1e6,
            publish=(marks["projecting"] - marks["indexed"]) / 1e6,
            projection=(marks["rows"] - marks["projecting"]) / 1e6,
            draw=(marks["drawn"] - marks["rows"]) / 1e6,
            total=(marks["drawn"] - marks["start"]) / 1e6,
        ))
        if "resolvingRoots" in marks:
            # These are parts of prepare, not extra elapsed time.
            samples[-1]["prepare_breakdown"] = dict(
                queue=(marks["resolvingRoots"] - marks["start"]) / 1e6,
                resolve=(marks["resolvedRoots"] - marks["resolvingRoots"]) / 1e6,
                dispatch=(start - marks["resolvedRoots"]) / 1e6,
            )
    if pending or not samples:
        raise ValueError("Missing refresh draw")
    return dict(passed=not cancelled, cancelled=cancelled, milliseconds=samples)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--date", required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--comparison", type=int, metavar="SELECTIONS",
                      help="Count of saved run selections, including two warmup draws")
    mode.add_argument("--refresh", action="store_true", help="Report Library scan and first draw phases")
    args = parser.parse_args()
    try:
        lines = args.trace.read_text(errors="replace").splitlines()
        report = summarize_refresh(lines) if args.refresh else summarize(lines, comparison_count=args.comparison)
    except ValueError as error:
        report = {"passed": False, "error": str(error)}
    print(json.dumps(dict(report, revision=args.revision, date=args.date), indent=2))
    raise SystemExit(0 if report["passed"] else 1)
