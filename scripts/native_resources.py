"""Sample one macOS Workbench process tree without recording commands or arguments."""
import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import time

DURATIONS = {"visible": 600, "minimized": 600, "recovery": 60}
INTERVAL = 2


def cpu_seconds(value):
    # macOS ps reports cumulative CPU in minutes:seconds.hundredths.
    minutes, seconds = value.rsplit(":", 1)
    result = int(minutes) * 60 + float(seconds)
    if not math.isfinite(result) or result < 0:
        raise ValueError("Invalid CPU clock")
    return result


def snapshot(pid, lines):
    processes = {}
    children = {}
    for line in lines:
        parts = line.split(None, 4)
        if len(parts) != 5:
            continue
        child, parent, cpu, rss, executable = parts
        child, parent = int(child), int(parent)
        processes[child] = (cpu, rss, executable)
        children.setdefault(parent, []).append(child)
    if pid not in processes or Path(processes[pid][2]).name != "mlx-workbench":
        raise ValueError("Workbench PID missing or changed")

    result = {}
    pending = [pid]
    while pending:
        current = pending.pop()
        if current in result:
            continue
        cpu, rss, _ = processes[current]
        result[current] = (cpu_seconds(cpu), int(rss))
        pending.extend(children.get(current, []))
    return result


def sample(pid, seconds):
    start = time.monotonic()
    while True:
        output = subprocess.check_output(
            ["/bin/ps", "-axo", "pid=,ppid=,time=,rss=,comm="],
            env=dict(os.environ, LC_ALL="C"), text=True, errors="replace")
        stamp = time.monotonic() - start
        yield stamp, snapshot(pid, output.splitlines())
        if stamp >= seconds:
            return
        deadline = start + min(seconds, (int(stamp // INTERVAL) + 1) * INTERVAL)
        time.sleep(max(0, deadline - time.monotonic()))


def summarize(pid, samples):
    if len(samples) < 2:
        raise ValueError("Incomplete resource capture")
    times = [stamp for stamp, _ in samples]
    gaps = [b - a for a, b in zip(times, times[1:])]
    if not all(math.isfinite(t) for t in times) or min(gaps) <= 0:
        raise ValueError("Invalid resource clock")
    elapsed = times[-1] - times[0]
    initial = samples[0][1]
    seen = set(initial)
    app_cpu = child_cpu = 0
    peak_app = peak_children = peak_tree = 0
    previous = initial
    for _, processes in samples:
        if pid not in processes:
            raise ValueError("Workbench exited during capture")
        app = processes[pid][1]
        children = sum(rss for child, (_, rss) in processes.items() if child != pid)
        peak_app = max(peak_app, app)
        peak_children = max(peak_children, children)
        peak_tree = max(peak_tree, app + children)
        for child, (cpu, rss) in processes.items():
            if child in seen and child not in previous:
                raise ValueError("Process ID reused during capture")
            delta = cpu - previous.get(child, (0, 0))[0]
            if not math.isfinite(delta) or delta < 0 or rss < 0:
                raise ValueError("Invalid resource measurement or process restart")
            if child == pid:
                app_cpu += delta
            else:
                child_cpu += delta
        seen.update(processes)
        previous = processes

    return {
        "samples": len(samples), "elapsed_seconds": elapsed, "max_gap_seconds": max(gaps),
        "app_cpu_percent": 100 * app_cpu / elapsed,
        "observed_child_cpu_percent": 100 * child_cpu / elapsed,
        "initial_children": len(initial) - 1, "final_children": len(previous) - 1,
        "new_children_observed": len(seen) - len(initial),
        "peak_rss_kib": {"app": peak_app, "children": peak_children, "combined": peak_tree},
        "final_rss_kib": {"app": app, "children": children, "combined": app + children},
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pid", type=int)
    parser.add_argument("phase", choices=DURATIONS)
    parser.add_argument("--revision", required=True)
    args = parser.parse_args()
    try:
        readings = list(sample(args.pid, DURATIONS[args.phase]))
        report = summarize(args.pid, readings)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    gap = report["max_gap_seconds"] > 2 * INTERVAL or readings[0][0] > INTERVAL
    print(json.dumps(dict(report, revision=args.revision, phase=args.phase, sampling_gap=gap), indent=2))
    raise SystemExit(1 if gap else 0)
