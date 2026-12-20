"""Focused unit tests for script/bench."""

from __future__ import annotations

import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from importlib.machinery import SourceFileLoader
from pathlib import Path

BENCH_PATH = Path(__file__).resolve().with_name("bench")
_SPEC = importlib.util.spec_from_loader("neonink_bench", SourceFileLoader("neonink_bench", str(BENCH_PATH)))
assert _SPEC and _SPEC.loader
bench = importlib.util.module_from_spec(_SPEC)
sys.modules["neonink_bench"] = bench
_SPEC.loader.exec_module(bench)


def syn_line(load_s: float, render_s: float, chars: int = 2048000) -> str:
    return f"[NeonInkTests] 2 MiB Markdown load={load_s:.3f}s render={render_s:.3f}s chars={chars}\n"


def cor_line(load_s: float, render_s: float, scroll_ms: float, headings: int = 250) -> str:
    return f"[CorpusWalkthrough] 2097152.md load={load_s:.3f}s render={render_s:.3f}s medianScrollStep={scroll_ms:.2f}ms headings={headings}\n"


def make_corpus(base: Path) -> Path:
    (base / "Harbor" / "archive").mkdir(parents=True)
    (base / "Ridge").mkdir(parents=True)
    (base / "Harbor" / "archive" / "2097152.md").write_text("# 2097152\n", encoding="utf-8")
    return base


def cp(rc: int = 0, out: str = "", err: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess([], rc, out, err)


class BenchTests(unittest.TestCase):
    def test_parse_and_summarize(self):
        syn = bench.parse_synthetic("log\n" + syn_line(0.114, 0.290, 2048123))
        self.assertEqual(
            (syn["load_ms"], syn["render_ms"], syn["total_ms"], syn["chars"]), (114.0, 290.0, 404.0, 2048123)
        )
        cor = bench.parse_corpus(
            "[CorpusWalkthrough] 1048576.md load=0.05s render=0.10s headings=10\n"
            + cor_line(0.145, 0.612, 4.25)
        )
        self.assertEqual(
            (cor["load_ms"], cor["render_ms"], cor["scroll_step_ms"], cor["headings"]),
            (145.0, 612.0, 4.25, 250),
        )
        for bad in ("", "skipped\n", syn_line(0.1, 0.2, 0), syn_line(0.1, 0.2) * 2):
            with self.assertRaises(bench.BenchError):
                bench.parse_synthetic(bad)
        for bad in (
            "",
            "[CorpusWalkthrough] 2097152.md load=0.1s render=0.2s headings=5\n",
            cor_line(0.1, 0.2, 3.0) * 2,
        ):
            with self.assertRaises(bench.BenchError):
                bench.parse_corpus(bad)
        self.assertEqual(
            bench.summarize_ms([125.0, 118.0, 120.0]), {"median": 120.0, "min": 118.0, "max": 125.0}
        )
        self.assertEqual(bench.summarize_ms([100.0, 140.0, 110.0, 120.0])["median"], 115.0)
        with self.assertRaises(bench.BenchError):
            bench.summarize_ms([])

    def test_corpus_resolution(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.assertIsNone(bench.resolve_corpus(None, {"NEONINK_CORPUS_DIR": " "}, root))
            env_dir = make_corpus(root / "env_corpus")
            self.assertEqual(
                bench.resolve_corpus(None, {"NEONINK_CORPUS_DIR": str(env_dir)}, root), env_dir.resolve()
            )
            self.assertEqual(
                bench.resolve_corpus(bench.AUTO_CORPUS, {"NEONINK_CORPUS_DIR": str(env_dir)}, root),
                env_dir.resolve(),
            )
            wt = root / "corpus wt"
            wt_gen = make_corpus(wt / "Benchmarks" / "Generated")
            porcelain = f"worktree /gone\x00HEAD 1\x00branch refs/heads/test/reader-corpus\x00prunable x\x00\x00worktree {wt}\x00HEAD 2\x00branch refs/heads/test/reader-corpus\x00\x00"
            self.assertEqual(
                bench.resolve_corpus(bench.AUTO_CORPUS, {}, root, runner=lambda *_: cp(0, porcelain)),
                wt_gen.resolve(),
            )
            self.assertEqual(bench.resolve_corpus(str(wt), {}, root), wt_gen.resolve())
            with self.assertRaises(bench.BenchError):
                bench.resolve_corpus(str(root / "missing"), {}, root)

    def test_default_build_warmup_and_fresh_xctest_samples(self):
        with tempfile.TemporaryDirectory() as tmp:
            calls: list[list[str]] = []
            samples = iter(
                [
                    syn_line(0.11, 0.41),
                    syn_line(0.10, 0.40),
                    syn_line(0.12, 0.43),
                    syn_line(0.105, 0.405),
                    syn_line(0.115, 0.42),
                ]
            )

            def runner(cmd, cwd, env):
                calls.append(cmd)
                if cmd[:2] == ["swift", "test"]:
                    return cp(0, syn_line(0.999, 1.999))
                return cp(0, next(samples)) if cmd[:2] == ["xcrun", "xctest"] else cp(0, "deadbee\n")

            out, err = io.StringIO(), io.StringIO()
            self.assertEqual(
                bench.main([], env={}, runner=runner, repo_root=Path(tmp), out=out, err=err),
                0,
                err.getvalue(),
            )
            self.assertEqual(
                calls[0],
                [
                    "swift",
                    "test",
                    "--scratch-path",
                    ".build/bench",
                    "-c",
                    "release",
                    "-Xswiftc",
                    "-warnings-as-errors",
                    "--filter",
                    bench.SYN_FILTER,
                ],
            )
            self.assertEqual(
                [c for c in calls if c[:2] == ["xcrun", "xctest"]],
                [["xcrun", "xctest", "-XCTest", bench.SYN_XCTEST, bench.BUNDLE]] * 5,
            )
            self.assertIn("110.0 ms", out.getvalue())
            self.assertNotIn("999.0 ms", out.getvalue())

    def test_corpus_skip_build_combined_warmup_and_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, corpus = Path(tmp) / "repo", make_corpus(Path(tmp) / "corpus")
            (repo / bench.BUNDLE).mkdir(parents=True)
            calls: list[tuple[list[str], str | None]] = []
            syn_it = iter([syn_line(0.9, 0.9), syn_line(0.10, 0.30), syn_line(0.12, 0.34)])
            cor_it = iter([cor_line(0.9, 0.9, 9.9), cor_line(0.14, 0.60, 4.10), cor_line(0.16, 0.64, 4.50)])

            def runner(cmd, cwd, env):
                calls.append((cmd, (env or {}).get("NEONINK_CORPUS_DIR")))
                if cmd[:2] == ["swift", "test"]:
                    return cp(0, syn_line(0.5, 0.5) + cor_line(0.5, 0.5, 5.0))
                return (
                    cp(0, next(syn_it) if bench.SYN_XCTEST in cmd else next(cor_it))
                    if cmd[:2] == ["xcrun", "xctest"]
                    else cp(0, "abc1234\n")
                )

            out = io.StringIO()
            self.assertEqual(
                bench.main(
                    ["--skip-build", "--runs", "2", "--corpus", str(corpus), "--json"],
                    env={},
                    runner=runner,
                    repo_root=repo,
                    out=out,
                    err=io.StringIO(),
                ),
                0,
            )
            self.assertFalse(any(c[0][:2] == ["swift", "test"] for c in calls))
            payload = json.loads(out.getvalue())
            self.assertEqual(payload["workloads"]["synthetic_2mib"]["metrics_ms"]["load"]["median"], 110.0)
            self.assertEqual(payload["workloads"]["corpus_2mib"]["metrics_ms"]["scroll_step"]["median"], 4.3)
            self.assertIn("Dense 2 MiB Corpus", bench.format_report(payload))

            calls.clear()
            syn_it, cor_it = iter([syn_line(0.10, 0.30)]), iter([cor_line(0.14, 0.60, 4.10)])
            self.assertEqual(
                bench.main(
                    ["--runs", "1", "--corpus", str(corpus)],
                    env={},
                    runner=runner,
                    repo_root=repo,
                    out=io.StringIO(),
                    err=io.StringIO(),
                ),
                0,
            )
            self.assertEqual(calls[0][0][-1], f"{bench.SYN_FILTER}|{bench.CORPUS_FILTER}")
            self.assertEqual(calls[0][1], str(corpus.resolve()))

    def test_failures_and_cli_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            for argv, res, expected in (
                (["--skip-build"], cp(), "missing"),
                (["--runs", "1"], cp(1, "", "compiler error\n"), "compiler error"),
                (["--runs", "1"], cp(0, "Test skipped\n"), "Test skipped"),
            ):
                err = io.StringIO()
                self.assertEqual(
                    bench.main(
                        argv,
                        env={},
                        runner=lambda *_, r=res: r,
                        repo_root=Path(tmp),
                        out=io.StringIO(),
                        err=err,
                    ),
                    1,
                )
                self.assertIn(expected, err.getvalue())
        for bad in (
            ["--runs", "0"],
            ["--runs", "-1"],
            ["--runs", "x"],
            ["--warmup", "2"],
            ["--scratch-path", "/tmp/x"],
        ):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                bench.parse_args(bad)
        with self.assertRaises(bench.BenchError):
            bench.parse_args(["--corpus", " "])
        help_res = subprocess.run(
            [str(BENCH_PATH), "--help"], cwd="/tmp", capture_output=True, text=True, check=False
        )
        self.assertEqual(help_res.returncode, 0, help_res.stderr)
        for flag in ("--runs", "--corpus", "--skip-build", "--json"):
            self.assertIn(flag, help_res.stdout)
        self.assertNotIn("--scratch-path", help_res.stdout)
        self.assertNotIn("--warmup", help_res.stdout)


if __name__ == "__main__":
    unittest.main()
