#!/usr/bin/env python3
import json
import os
import statistics
import subprocess
import sys
import tempfile

METRICS = ("open", "edit", "move", "scroll", "firstMax", "laterMax", "peakMiB")
TARGETS = (("50kib.md", 50 * 1024), ("500kib.md", 500 * 1024), ("2mib.md", 2 * 1024 * 1024))
SECTION = """## Section {n}: Café — 日本語

Short line.
Prose with **bold**, *italic*, `inline_{n}`, and [link {n}](https://example.com/{n}).

### Notes

- Bullet with **emphasis** and `code`
- Unicode: naïve résumé, λ, “quotes”
1. Ordered item with [ref](doc-{n}.md)

A short closing line.

"""


def make_fixture(path: str, target_bytes: int) -> str:
    head = "# Synthetic Markdown Benchmark\n\n"
    chunks, size, n = [head], len(head.encode()), 1
    while size < target_bytes:
        block = SECTION.format(n=n)
        chunks.append(block)
        size += len(block.encode())
        n += 1
    with open(path, "w", encoding="utf-8") as f:
        f.write("".join(chunks))
    return path


def run_once(binary: str, mode: str, path: str) -> dict:
    proc = subprocess.run([binary, "--bench", mode, path], stdout=subprocess.PIPE, text=True)
    if proc.returncode:
        sys.exit(f"Benchmark failed for {path} ({mode})")
    return json.loads(proc.stdout)


def bench_file(binary: str, path: str) -> dict[str, list[float]]:
    for mode in ("plain", "live"):
        run_once(binary, mode, path)
    runs = {"plain": [], "live": []}
    for i in range(5):
        for mode in (("plain", "live") if i % 2 == 0 else ("live", "plain")):
            runs[mode].append(run_once(binary, mode, path))
    return {
        mode: [
            max(r[k] for r in runs[mode]) if k.endswith("Max") else statistics.median(r[k] for r in runs[mode])
            for k in METRICS
        ]
        for mode in ("plain", "live")
    }


def main() -> int:
    if len(sys.argv) < 2:
        sys.exit(f"usage: {sys.argv[0]} <binary> [file.md ...]")
    binary, given = sys.argv[1], sys.argv[2:]
    with tempfile.TemporaryDirectory(prefix="live-preview-bench-") as tmp:
        files = [(p, os.path.basename(p)) for p in given] if given else [
            (make_fixture(os.path.join(tmp, name), size), name) for name, size in TARGETS
        ]
        w = max(8, *(len(label) for _, label in files))
        hdr = f"{'file':<{w}} {'mode':<5} " + " ".join(f"{m:>9}" for m in METRICS)
        print(hdr)
        print("-" * len(hdr), flush=True)
        for path, label in files:
            summary = bench_file(binary, path)
            for mode in ("plain", "live"):
                print(f"{label:<{w}} {mode:<5} " + " ".join(f"{v:>9.2f}" for v in summary[mode]), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
