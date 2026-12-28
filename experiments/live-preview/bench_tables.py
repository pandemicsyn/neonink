#!/usr/bin/env python3
"""Measure the mounted Live workspace in fresh release processes, one table per note."""

import argparse
import csv
import os
from pathlib import Path
import random
import re
import statistics
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "script"))
from swift_work import checkout_lock

TEST = "NeonInkAppTests.AppEditorControllerTests/testLiveWorkspaceTypingBenchmark"
BUNDLE = ".build/release/NeonInkAppTests.xctest"


def shape(text: str) -> tuple[int, int]:
    match = re.fullmatch(r"(\d+)(?:[xX](\d+))?", text)
    if match:
        try:
            rows, columns = int(match[1]), int(match[2] or 3)
        except ValueError as error:
            raise argparse.ArgumentTypeError("Table dimensions are too large.") from error
        if max(rows, columns) > sys.maxsize:
            raise argparse.ArgumentTypeError("Table dimensions are too large.")
        if rows >= 4 and columns >= 3:
            return rows, columns
    raise argparse.ArgumentTypeError("Use rows or rowsxcolumns, with at least 4 rows and 3 columns.")


def sample(rows: int, columns: int, mode: str) -> dict[str, float]:
    env = dict(os.environ, NEONINK_LIVE_BENCH=mode, NEONINK_LIVE_TABLE_ROWS=str(rows),
               NEONINK_LIVE_TABLE_COLUMNS=str(columns))
    env.pop("NEONINK_LIVE_OPEN_ONLY", None)
    proc = subprocess.run(["xcrun", "xctest", "-XCTest", TEST, BUNDLE], env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    result = {}
    for line in proc.stdout.splitlines():
        p95 = [float(x) for x in re.findall(r"p95 ([\d.]+) ms", line)]
        if line.startswith("Open "):
            result["first_draw_ms"] = float(line.split("draw ")[-1].split()[0])
        elif line.startswith("Table "):
            measured = re.search(r" (\d+) rows .*?, (\d+) columns\)", line)
            if not measured or (int(measured[1]), int(measured[2])) != (rows, columns):
                sys.exit(f"Expected {rows}x{columns}, got {line}")
            result["enter_ms"], result["exit_above_ms"], result["unchanged_ms"] = p95
        elif line.startswith("Editor "):
            result[f"typing_{line.split()[3]}_ms"] = p95[0]
        elif line.startswith("Scroll "):
            result["scroll_ms"] = p95[0]
        elif line.startswith("Below "):
            result["exit_below_ms"] = p95[0]
    required = {"exit_below_ms"} if mode == "below" else {
        "first_draw_ms", "exit_above_ms", "typing_live_ms", "typing_source_ms"
    }
    if proc.returncode or "Executed 1 test, with 0 failures" not in proc.stdout or not required <= result.keys():
        sys.exit(f"Benchmark failed for {rows}x{columns} ({mode})\n{proc.stdout}")
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("shapes", nargs="+", type=shape, metavar="ROWS[xCOLUMNS]")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--below", action="store_true", help="Measure leaving through the bottom separately.")
    parser.add_argument("--skip-build", action="store_true")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    with checkout_lock(ROOT):
        if not args.skip_build:
            build = subprocess.run(
                ["swift", "test", "-c", "release", "-Xswiftc", "-warnings-as-errors", "--filter", "LivePreviewTableTests"],
                cwd=ROOT, stdout=sys.stderr,
            )
            if build.returncode:
                sys.exit(build.returncode)

        sizes = list(dict.fromkeys(args.shapes))
        by_size = {size: [] for size in sizes}
        order = sizes.copy()
        for iteration in range(args.runs):
            if iteration:
                random.Random(iteration).shuffle(order)
            for rows, columns in order:
                print(f"Run {iteration + 1}/{args.runs} · {rows}x{columns}", file=sys.stderr, flush=True)
                result = sample(rows, columns, "scale")
                if args.below:
                    result["exit_below_ms"] = sample(rows, columns, "below")["exit_below_ms"]
                by_size[rows, columns].append(result)

    output = csv.writer(sys.stdout)
    metrics = ["first_draw_ms", "enter_ms", "typing_live_ms", "typing_source_ms", "scroll_ms",
               "exit_above_ms", "unchanged_ms"]
    if args.below:
        metrics.append("exit_below_ms")
    output.writerow(["body_rows", "columns", *metrics])
    for size, runs in by_size.items():
        values = [round(statistics.median(r[key] for r in runs), 2) if key in runs[0] else "" for key in metrics]
        output.writerow([*size, *values])


if __name__ == "__main__":
    main()
