"""Focused table-driven unit tests for script/bench."""

from __future__ import annotations

import importlib.util
import io
import json
import os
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

SYN_ID = bench.WORKLOAD_SPECS["synthetic_2mib"][2]
MER_ID = bench.WORKLOAD_SPECS["mermaid_cache"][2]
C2M_ID = bench.WORKLOAD_SPECS["corpus_2mib"][2]
CME_ID = bench.WORKLOAD_SPECS["corpus_mermaid"][2]


def doc_line(
    workload: str, load_ms: float, render_ms: float, *, layout_ms: float = 20.0,
    steps: list[float] | None = None, displayed: bool = True, doc_path: str | None = None,
    chars: int = 2048000, meta: dict | None = None,
) -> str:
    payload = {
        "schema_version": 2, "workload": workload,
        "document_path": doc_path or ("archive/2097152.md" if "corpus" in workload else "exact-2mib.md"),
        "document_bytes": 2097152, "chars": chars, "headings": 250,
        "load_ms": load_ms, "render_ms": render_ms, "layout_display_ms": layout_ms,
        "first_readable_ms": round(load_ms + render_ms + layout_ms, 2),
        "displayed_native_pixels": displayed,
        # Minimal Swift raw scroll schema: only step_points & step_times_ms required.
        "scroll": {"step_points": 240.0, "step_times_ms": [4.0, 4.5, 5.0, 9.5, 18.0] if steps is None else steps},
        "memory_mib": {"baseline_footprint": 70.0, "peak_footprint": 182.4, "delta_footprint": 112.4, "resident": 194.0},
        **(meta or {}),
    }
    return f"[NeonInkBench] {json.dumps(payload, sort_keys=True)}\n"


def mer_line(
    workload: str = "mermaid_cache", *, cold_ms: float = 420.0, mem_ms: float = 0.0425, disk_ms: float = 3.85,
    diagrams: int = 2, displayed: bool = True, cache_overrides: dict | None = None, meta: dict | None = None,
) -> str:
    cache = {
        "cold_render_ms": cold_ms, "cold_misses": diagrams, "memory_hit_ms": mem_ms, "memory_hits": diagrams,
        "disk_hit_ms": disk_ms, "disk_hits": diagrams, "disk_cache_entries": diagrams, "disk_cache_bytes": 48120,
        **(cache_overrides or {}),
    }
    payload = {
        "schema_version": 2, "workload": workload,
        "document_paths": ["survey/Guide.md"] if "corpus" in workload else ["DiagramPlan.md"],
        "diagrams": diagrams, "total_diagram_blocks": diagrams, "renderer_version": "mermaid-10.9.5-neonink-v1",
        "load_ms": 2.0, "render_ms": 8.5, "layout_display_ms": 8.0, "first_readable_ms": 18.5,
        "displayed_native_pixels": displayed, "cache": cache,
        "memory_mib": {"baseline_footprint": 60.0, "peak_footprint": 96.5, "delta_footprint": 36.5, "resident": 106.0},
        **(meta or {}),
    }
    return f"[NeonInkBench] {json.dumps(payload, sort_keys=True)}\n"


def make_corpus(base: Path) -> Path:
    (base / "Harbor" / "archive").mkdir(parents=True)
    (base / "Ridge").mkdir(parents=True)
    (base / "Harbor" / "archive" / "2097152.md").write_text("# 2097152\n", encoding="utf-8")
    return base


def cp(rc: int = 0, out: str = "", err: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess([], rc, out, err)


def ctx_stub(cmd: list[str], commit: str = "deadbee") -> subprocess.CompletedProcess[str]:
    table = {
        ("git", "rev-parse", "--short", "HEAD"): f"{commit}\n",
        ("git", "rev-parse", "--abbrev-ref", "HEAD"): "feature/m6-reader-performance\n",
        ("git", "status", "--porcelain"): "",
        ("swift", "--version"): "Apple Swift version 6.2.3\n",
        ("sw_vers", "-buildVersion"): "27A123\n",
        ("sysctl", "-n", "machdep.cpu.brand_string"): "Apple M3\n",
        ("sysctl", "-n", "hw.memsize"): f"{16 * 1024**3}\n",
    }
    key = tuple(cmd)
    return cp(0, table[key]) if key in table else cp(1)


class BenchTests(unittest.TestCase):
    def test_parse_validation_metadata_and_subms_precision(self):
        doc = bench.parse_sample("log\n" + doc_line("synthetic_2mib", 114.0, 290.0, meta={"metadata": {"viewport_points": [780, 700], "backing_scale": 2.0}}), "synthetic_2mib", 16.67)
        self.assertEqual((doc["first_readable_ms"], doc["scroll"]["hitch_count"], doc["scroll"]["hitch_count_120hz"]), (424.0, 1, 2))
        self.assertEqual((doc["viewport_points"], doc["backing_scale"]), ([780.0, 700.0], 2.0))
        self.assertEqual(bench.parse_sample(doc_line("synthetic_2mib", 10.0, 20.0), "synthetic_2mib", 8.33)["scroll"]["hitch_count"], 2)

        mer = bench.parse_sample(mer_line(cold_ms=400.0, mem_ms=0.0425, disk_ms=0.4567, meta={"backing_scale": 2}), "mermaid_cache")
        self.assertEqual((mer["memory_hit_ms"], mer["disk_hit_ms"], mer["backing_scale"]), (0.0425, 0.4567, 2.0))

        bad_cases = [
            ("synthetic_2mib", ""),
            ("synthetic_2mib", "[NeonInkBench] {bad}\n"),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, displayed=False)),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, doc_path="/private/secret.md")),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, chars=0)),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, steps=[])),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0) * 2),
            ("mermaid_cache", mer_line(displayed=False)),
            ("mermaid_cache", mer_line(cache_overrides={"cold_misses": 1})),
            ("mermaid_cache", mer_line(cache_overrides={"memory_hits": 1})),
            ("mermaid_cache", mer_line(cache_overrides={"disk_hits": 1})),
            ("mermaid_cache", mer_line(cache_overrides={"disk_cache_entries": 1})),
            ("mermaid_cache", mer_line(cache_overrides={"disk_cache_bytes": 0})),
        ]
        for workload, raw in bad_cases:
            with self.subTest(workload=workload), self.assertRaises(bench.BenchError):
                bench.parse_sample(raw, workload, 16.67)

        self.assertEqual(bench.summarize_series([0.041, 0.044, 0.0425], decimals=4), {"median": 0.0425, "min": 0.041, "max": 0.044})
        with self.assertRaises(bench.BenchError):
            bench.summarize_ms([])

    def test_precision_and_comparison_guards(self):
        def sample(revision, width=780):
            line = doc_line("synthetic_2mib", 80, 400, steps=[6.9444, 6.9445], meta={
                "document_revision": revision, "viewport_points": [width, 700],
            })
            return bench.parse_sample(line, "synthetic_2mib", 6.9444)

        first = sample("a" * 64)
        self.assertEqual(first["scroll"]["frame_budget_ms"], 6.9444)
        self.assertEqual(first["scroll"]["hitch_count"], 1)
        for other in (sample("b" * 64), sample("a" * 64, 600)):
            with self.assertRaisesRegex(bench.BenchError, "changed between samples"):
                bench._aggregate_samples("doc", [first, other])
        with self.assertRaisesRegex(bench.BenchError, "document_revision"):
            sample("/path/to/a/file")

        def report(revision):
            return {"schema_version": 2, "workloads": {
                "synthetic_2mib": bench._aggregate_samples("doc", [sample(revision)])
            }}

        a, b = report("a" * 64), report("b" * 64)
        self.assertTrue(bench.compare_reports(a, a)["compatible"])
        mismatch = bench.compare_reports(a, b)
        self.assertFalse(mismatch["compatible"])
        self.assertIn("document_revision", mismatch["warnings"][0])
        self.assertFalse(bench.compare_reports(a, {"workloads": {}})["compatible"])

    def test_refuses_to_store_a_report_in_the_corpus(self):
        with tempfile.TemporaryDirectory() as tmp:
            corpus = make_corpus(Path(tmp))
            report = corpus / "Harbor" / "report.json"
            with self.assertRaisesRegex(bench.BenchError, "outside"):
                bench.run_benchmark(["--corpus", str(corpus), "--output", str(report)], env={})
            self.assertFalse(report.exists())

    def test_corpus_resolution_order_and_hint(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_dir = make_corpus(root / "env_corpus")
            local_dir = make_corpus(root / ".build" / "reader-corpus")
            wt = root / "corpus wt"
            wt_gen = make_corpus(wt / "Benchmarks" / "Generated")
            porcelain = f"worktree /gone\x00branch refs/heads/test/reader-corpus\x00prunable x\x00\x00worktree {wt}\x00branch refs/heads/test/reader-corpus\x00\x00"

            self.assertIsNone(bench.resolve_corpus(None, {"NEONINK_CORPUS_DIR": " "}, root))
            self.assertEqual(bench.resolve_corpus(bench.AUTO_CORPUS, {"NEONINK_CORPUS_DIR": str(env_dir)}, root), env_dir.resolve())
            self.assertEqual(bench.resolve_corpus(bench.AUTO_CORPUS, {}, root), local_dir.resolve())

            # Without .build/reader-corpus, fall back to git worktree, then fail with generator hint.
            empty_repo = root / "empty_repo"
            empty_repo.mkdir()
            self.assertEqual(bench.resolve_corpus(bench.AUTO_CORPUS, {}, empty_repo, runner=lambda *_: cp(0, porcelain)), wt_gen.resolve())
            self.assertEqual(bench.resolve_corpus(str(wt), {}, empty_repo), wt_gen.resolve())
            with self.assertRaises(bench.BenchError) as ctx:
                bench.resolve_corpus(bench.AUTO_CORPUS, {}, empty_repo, runner=lambda *_: cp(0, ""))
            self.assertIn("python3 -B script/reader_corpus.py generate", str(ctx.exception))

    def test_default_and_corpus_runs_privacy_and_output_guards(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, corpus = Path(tmp) / "repo", make_corpus(Path(tmp) / "private-corpus")
            (repo / bench.BUNDLE).mkdir(parents=True)
            calls: list[tuple[list[str], dict[str, str]]] = []
            queues = {
                SYN_ID: iter([doc_line("synthetic_2mib", 110.0, 410.0), doc_line("synthetic_2mib", 100.0, 400.0), doc_line("synthetic_2mib", 120.0, 420.0)]),
                MER_ID: iter([mer_line(cold_ms=410.0, mem_ms=0.04), mer_line(cold_ms=400.0, mem_ms=0.0425), mer_line(cold_ms=420.0, mem_ms=0.045)]),
            }

            def runner(cmd, cwd, env):
                calls.append((cmd, dict(env or {})))
                if cmd[:2] == ["swift", "test"]:
                    return cp(0, doc_line("synthetic_2mib", 999.0, 999.0) + mer_line(cold_ms=9999.0))
                if cmd[:2] == ["xcrun", "xctest"]:
                    for k, it in queues.items():
                        if k in cmd:
                            return cp(0, next(it))
                return ctx_stub(cmd)

            out = io.StringIO()
            self.assertEqual(bench.main(["--runs", "3"], env={}, runner=runner, repo_root=repo, out=out, err=io.StringIO()), 0)
            self.assertEqual(calls[0][0][-1], bench.DEFAULT_WARMUP_FILTER)
            self.assertEqual(calls[0][1]["NEONINK_RUN_BENCHMARKS"], "1")
            xctest_cmds = [c for c, _ in calls if c[:2] == ["xcrun", "xctest"]]
            self.assertEqual(xctest_cmds, [["xcrun", "xctest", "-XCTest", SYN_ID, bench.BUNDLE]] * 3 + [["xcrun", "xctest", "-XCTest", MER_ID, bench.BUNDLE]] * 3)
            self.assertIn("NeonInkAppTests.xctest", bench.BUNDLE)
            self.assertIn("0.0425 ms", out.getvalue())
            self.assertNotIn("999.0 ms", out.getvalue())

            # --skip-build + --corpus + --output + --json must not leak private corpus path.
            out_file = Path(tmp) / "reports" / "m6.json"
            queues = {
                SYN_ID: iter([doc_line("synthetic_2mib", 900.0, 900.0), doc_line("synthetic_2mib", 100.0, 300.0, meta={"viewport_points": [780, 700], "backing_scale": 2.0})]),
                MER_ID: iter([mer_line(cold_ms=900.0), mer_line(cold_ms=400.0, mem_ms=0.05)]),
                C2M_ID: iter([doc_line("corpus_2mib", 900.0, 900.0), doc_line("corpus_2mib", 140.0, 600.0)]),
                CME_ID: iter([mer_line("corpus_mermaid", cold_ms=900.0, diagrams=1), mer_line("corpus_mermaid", cold_ms=300.0, mem_ms=0.03, diagrams=1)]),
            }
            calls.clear()
            jout = io.StringIO()
            self.assertEqual(
                bench.main(["--skip-build", "--runs", "1", "--corpus", str(corpus), "--frame-budget-ms", "8.33", "--output", str(out_file), "--json"], env={}, runner=runner, repo_root=repo, out=jout, err=io.StringIO()),
                0,
            )
            self.assertFalse(any(c[:2] == ["swift", "test"] for c, _ in calls))
            raw_json = jout.getvalue()
            self.assertNotIn("private-corpus", raw_json)
            self.assertNotIn(str(tmp), raw_json)
            payload = json.loads(raw_json)
            self.assertEqual(payload, json.loads(out_file.read_text(encoding="utf-8")))
            self.assertEqual((payload["context"]["corpus_enabled"], payload["context"]["corpus_source"]), (True, "arg"))
            self.assertEqual(payload["workloads"]["mermaid_cache"]["metrics_ms"]["memory_hit"]["median"], 0.05)
            self.assertEqual(payload["workloads"]["mermaid_cache"]["cache"]["memory_speedup_vs_cold"], 8000.0)
            self.assertNotIn("private-corpus", bench.format_report(payload))

            # Refuse overwriting existing file or broken symlink before running commands.
            dangling = Path(tmp) / "dangling.json"
            os.symlink(Path(tmp) / "nonexistent.json", dangling)
            for existing in (out_file, dangling):
                calls.clear()
                err = io.StringIO()
                self.assertEqual(bench.main(["--output", str(existing)], env={}, runner=runner, repo_root=repo, out=io.StringIO(), err=err), 1)
                self.assertIn("Refusing to overwrite", err.getvalue())
                self.assertEqual(calls, [])

    def test_comparisons_incompatibility_v1_compat_and_cli_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            base_p, cand_p = Path(tmp) / "base.json", Path(tmp) / "cand.json"
            base = {
                "schema_version": 2, "context": {"commit": "aaa1111", "macos": "26.7", "arch": "arm64", "frame_budget_ms": 16.67, "runs": 5},
                "workloads": {
                    "synthetic_2mib": {"chars": 2048000, "backing_scale": 2.0, "metrics_ms": {"load": {"median": 100.0}}, "scroll": {"frame_budget_ms": 16.67, "hitch_count": {"median": 0.0}}},
                    "mermaid_cache": {"diagrams": 2, "metrics_ms": {"memory_hit": {"median": 0.05}}},
                },
            }
            cand = {
                "schema_version": 2, "context": {"commit": "bbb2222", "macos": "27.0", "arch": "arm64", "frame_budget_ms": 8.33, "runs": 5},
                "workloads": {
                    "synthetic_2mib": {"chars": 2048000, "backing_scale": 1.0, "metrics_ms": {"load": {"median": 90.0}}, "scroll": {"frame_budget_ms": 8.33, "hitch_count": {"median": 1.0}}},
                    "mermaid_cache": {"diagrams": 2, "metrics_ms": {"memory_hit": {"median": 0.0425}}},
                },
            }
            base_p.write_text(json.dumps(base), encoding="utf-8")
            cand_p.write_text(json.dumps(cand), encoding="utf-8")

            out = io.StringIO()
            self.assertEqual(bench.main(["--compare", str(base_p), str(cand_p), "--json"], out=out, err=io.StringIO()), 0)
            diff = json.loads(out.getvalue())
            self.assertFalse(diff["compatible"])
            self.assertTrue(any("macOS differs" in w for w in diff["warnings"]))
            self.assertTrue(any("backing_scale differs" in w for w in diff["warnings"]))
            syn_rows = {r["metric"]: r for r in diff["workloads"]["synthetic_2mib"]}
            mer_rows = {r["metric"]: r for r in diff["workloads"]["mermaid_cache"]}
            self.assertEqual((syn_rows["metrics_ms.load"]["delta"], syn_rows["scroll.hitch_count"]["delta_pct"]), (-10.0, None))
            self.assertEqual(mer_rows["metrics_ms.memory_hit"]["delta"], -0.0075)
            self.assertIn("[INCOMPATIBLE]", bench.format_comparison(diff))

            # Legacy v1 corpus report compatibility & live --baseline run.
            v1 = {"context": {"commit": "0001111"}, "workloads": {"corpus_2mib": {"metrics_ms": {"total": {"median": 750.0}, "scroll_step": {"median": 4.5}}}}}
            v2 = {"schema_version": 2, "context": {"commit": "ccc3333"}, "workloads": {"corpus_2mib": {"metrics_ms": {"total": {"median": 675.0}}, "scroll": {"step_median_ms": {"median": 4.05}}}}}
            v1_rows = {r["metric"]: r for r in bench.compare_reports(v1, v2)["workloads"]["corpus_2mib"]}
            self.assertEqual((v1_rows["metrics_ms.total"]["delta_pct"], v1_rows["scroll.step_median_ms"]["delta"]), (-10.0, -0.45))

            repo = Path(tmp) / "repo"
            (repo / bench.BUNDLE).mkdir(parents=True)
            live_q = {SYN_ID: iter([doc_line("synthetic_2mib", 900.0, 900.0), doc_line("synthetic_2mib", 90.0, 270.0)]), MER_ID: iter([mer_line(), mer_line()])}
            live_out = io.StringIO()
            self.assertEqual(
                bench.main(["--skip-build", "--runs", "1", "--baseline", str(base_p), "--json"], env={}, repo_root=repo, out=live_out, err=io.StringIO(),
                           runner=lambda cmd, *_: cp(0, next(live_q[SYN_ID if SYN_ID in cmd else MER_ID])) if cmd[:2] == ["xcrun", "xctest"] else ctx_stub(cmd, "bbb2222")),
                0,
            )
            self.assertEqual(json.loads(live_out.getvalue())["comparison"]["baseline_commit"], "aaa1111")

            for argv, res, expected in ((["--skip-build"], cp(), "missing"), (["--runs", "1"], cp(1, "", "compiler error\n"), "compiler error"), (["--runs", "1"], cp(0, "Test skipped\n"), "Test skipped")):
                err = io.StringIO()
                self.assertEqual(bench.main(argv, env={}, runner=lambda *_, r=res: r, repo_root=Path(tmp) / "nobundle", out=io.StringIO(), err=err), 1)
                self.assertIn(expected, err.getvalue())

            for bad in (["--runs", "0"], ["--runs", "x"], ["--frame-budget-ms", "0"], ["--frame-budget-ms", "nan"], ["--warmup", "2"], ["--scratch-path", "/tmp/x"]):
                with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                    bench.parse_args(bad)
            for bad_err in (["--corpus", " "], ["--output", " "], ["--baseline", " "], ["--compare", "a", " "], ["--compare", "a", "b", "--baseline", "c"], ["--compare", "a", "b", "--skip-build"], ["--compare", "a", "b", "--corpus"]):
                with self.assertRaises(bench.BenchError):
                    bench.parse_args(bad_err)
            help_res = subprocess.run([str(BENCH_PATH), "--help"], cwd="/tmp", capture_output=True, text=True, check=False)
            self.assertEqual(help_res.returncode, 0, help_res.stderr)
            for flag in ("--runs", "--corpus", "--skip-build", "--json", "--frame-budget-ms", "--output", "--baseline", "--compare"):
                self.assertIn(flag, help_res.stdout)
            for omitted in ("--scratch-path", "--warmup"):
                self.assertNotIn(omitted, help_res.stdout)


if __name__ == "__main__":
    unittest.main()
