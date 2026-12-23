"""Summarize the same complete --perf windows from offline game runs."""
import argparse
from pathlib import Path
import re
from statistics import median


WINDOW = re.compile(r"^\[m5-perf\] frame=(\d+) avg/frame over (\d+): (.*)")
PRESENT = re.compile(r"^\[metal-present\] frame=(\d+) fps=([\d.]+) \((\d+x\d+ sync=\d+)\)")
METRICS = ("cpu_encode_ms", "gpu_ms", "draws", "passes", "pso_builds")


def summarize(lines, after, through):
    if after < 0 or through <= after or after % 120 or through % 120:
        raise ValueError("Frame boundaries must be increasing multiples of 120")
    windows, fps, modes = [], [], set()
    previous = None
    for line in lines:
        match = WINDOW.match(line)
        if match and after < int(match[1]) <= through:
            end = int(match[1])
            if int(match[2]) != 120 or end != after + 120 * (len(windows) + 1):
                raise ValueError(f"Incomplete or unexpected window at frame {end}")
            fields = dict(re.findall(r"(\w+)=([\d.]+)", match[3]))
            if not all(key in fields for key in METRICS):
                raise ValueError(f"Missing metrics at frame {end}")
            windows.append({key: float(fields[key]) for key in METRICS})
        match = PRESENT.match(line)
        if match:
            end = int(match[1])
            if after < end <= through:
                modes.add(match[3])
                # FPS reports cover the interval since the previous report.
                if previous is not None and previous >= after:
                    fps.append(float(match[2]))
            previous = end
    if len(windows) != (through - after) // 120 or not fps:
        raise ValueError("Missing windows or no complete FPS interval in the requested range")
    if len(modes) != 1:
        raise ValueError("Resolution or sync changed during the measurement")
    metrics = {key: median(row[key] for row in windows) for key in METRICS}
    metrics["pso_builds"] = int(sum(row["pso_builds"] for row in windows))
    metrics["fps"] = median(fps)
    return modes.pop(), metrics


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path, nargs="+")
    parser.add_argument("--after", type=int, default=1680)
    parser.add_argument("--through", type=int, default=3120)
    args = parser.parse_args()
    results = []
    for path in args.logs:
        try:
            with path.open(errors="replace") as log:
                mode, metrics = summarize(log, args.after, args.through)
        except (OSError, ValueError) as error:
            parser.error(f"{path} — {error}")
        if results and results[0][1] != mode:
            parser.error("Resolution or sync differs between logs")
        results.append((path, mode, metrics))
    print(f"Frames {args.after + 1}–{args.through}, medians except total pso_builds")
    for path, mode, metrics in results:
        print(path, mode, *(f"{key}={value:.4f}" for key, value in metrics.items()))
