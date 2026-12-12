"""Summarize one isolated Debug run. The first two draws per condition warm the UI."""
import argparse
import json
import math
from pathlib import Path

BUDGET_MS = {"search": 100, "route": 150}


def summarize(lines):
    samples = {key: [] for key in BUDGET_MS}
    cancelled = dict.fromkeys(BUDGET_MS, 0)
    generation = models = 0
    finished = False
    for line in lines:
        if line.startswith("WB_MODELS "):
            models = int(line.split()[1])
        if line.strip() == "WB_FINISHED":
            finished = True
        if not line.startswith("WB_TIMING "):
            continue
        _, seq, kind, start, publish, end, state = line.split()
        generation += 1
        if int(seq) != generation or kind not in samples or finished:
            raise ValueError("Invalid generation or condition")
        if state == "cancelled":
            cancelled[kind] += 1
            continue
        start, publish, end = map(float, (start, publish, end))
        if state != "drawn" or not 0 <= start <= publish <= end or not math.isfinite(end):
            raise ValueError("Unordered event, publication or draw")
        samples[kind].append(end - start)
    if not finished or models < 2:
        raise ValueError("Incomplete run or no populated inventory")
    result = {}
    for key, values in samples.items():
        warm = sorted(values[2:])
        if len(warm) < 30:
            raise ValueError(f"Need 30 warm {key} draws after warmup")
        budget = BUDGET_MS[key]
        p95 = warm[math.ceil(.95 * len(warm)) - 1]
        result[key] = dict(n=len(warm), p50=warm[math.ceil(.50 * len(warm)) - 1], p95=p95,
                           maximum=warm[-1], budget=budget, cancelled=cancelled[key],
                           misses=sum(v > budget for v in warm), passed=p95 <= budget and not cancelled[key])
    return {"models": models, "milliseconds": result, "passed": all(i["passed"] for i in result.values())}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--date", required=True)
    args = parser.parse_args()
    try:
        report = summarize(args.trace.read_text(errors="replace").splitlines())
    except ValueError as error:
        report = {"passed": False, "error": str(error)}
    print(json.dumps(dict(report, revision=args.revision, date=args.date), indent=2))
    raise SystemExit(0 if report["passed"] else 1)
