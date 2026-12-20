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


def doc_line(
    workload: str,
    load_ms: float,
    render_ms: float,
    layout_ms: float = 22.0,
    steps: list[float] | None = None,
    peak_mib: float = 182.4,
    delta_mib: float = 112.0,
    chars: int = 2048000,
    headings: int = 250,
    displayed: bool = True,
) -> str:
    step_list = [4.0, 4.5, 5.0, 9.5, 18.0] if steps is None else steps
    payload = {
        "schema_version": 2,
        "workload": workload,
        "document_path": "archive/2097152.md" if "corpus" in workload else "exact-2mib.md",
        "document_bytes": 2097152,
        "chars": chars,
        "headings": headings,
        "load_ms": load_ms,
        "render_ms": render_ms,
        "layout_display_ms": layout_ms,
        "first_readable_ms": round(load_ms + render_ms + layout_ms, 2),
        "displayed_native_pixels": displayed,
        "scroll": {
            "step_count": len(step_list),
            "step_points": 240.0,
            "step_times_ms": step_list,
            "step_median_ms": 5.0,
            "step_p95_ms": 18.0,
            "step_max_ms": 18.0,
            "frame_budget_ms": 16.67,
            "hitch_count": 1,
            "hitch_rate_pct": 20.0,
            "over_budget_ms": 1.33,
            "hitch_count_60hz": 1,
            "hitch_rate_60hz_pct": 20.0,
            "over_budget_60hz_ms": 1.33,
            "hitch_count_120hz": 2,
            "hitch_rate_120hz_pct": 40.0,
            "over_budget_120hz_ms": 10.84,
        },
        "memory_mib": {
            "baseline_footprint": round(peak_mib - delta_mib, 2),
            "after_first_readable_footprint": round(peak_mib - 10.0, 2),
            "after_scroll_footprint": peak_mib,
            "peak_footprint": peak_mib,
            "delta_footprint": delta_mib,
            "resident": round(peak_mib + 12.0, 2),
        },
    }
    return f"[NeonInkBench] {json.dumps(payload, sort_keys=True)}\n"


def mermaid_line(
    workload: str = "mermaid_cache",
    first_readable_ms: float = 18.5,
    cold_ms: float = 420.0,
    mem_ms: float = 0.8,
    disk_ms: float = 4.2,
    diagrams: int = 2,
    cold_misses: int | None = None,
    memory_hits: int | None = None,
    disk_hits: int | None = None,
    disk_entries: int | None = None,
    disk_bytes: int = 48_120,
    peak_mib: float = 96.5,
) -> str:
    payload = {
        "schema_version": 2,
        "workload": workload,
        "document_paths": ["survey/Guide.md"] if "corpus" in workload else ["DiagramPlan.md"],
        "diagrams": diagrams,
        "total_diagram_blocks": diagrams,
        "renderer_version": "mermaid-10.9.5-neonink-v1",
        "load_ms": 2.0,
        "render_ms": 8.5,
        "layout_display_ms": round(max(0.0, first_readable_ms - 10.5), 2),
        "first_readable_ms": first_readable_ms,
        "displayed_native_pixels": True,
        "cache": {
            "cold_render_ms": cold_ms,
            "cold_misses": diagrams if cold_misses is None else cold_misses,
            "memory_hit_ms": mem_ms,
            "memory_hits": diagrams if memory_hits is None else memory_hits,
            "disk_hit_ms": disk_ms,
            "disk_hits": diagrams if disk_hits is None else disk_hits,
            "disk_cache_entries": diagrams if disk_entries is None else disk_entries,
            "disk_cache_bytes": disk_bytes,
        },
        "memory_mib": {
            "baseline_footprint": 60.0,
            "after_first_readable_footprint": 68.0,
            "after_cold_render_footprint": peak_mib,
            "after_disk_reopen_footprint": 80.0,
            "peak_footprint": peak_mib,
            "delta_footprint": round(peak_mib - 60.0, 2),
            "resident": round(peak_mib + 10.0, 2),
        },
    }
    return f"[NeonInkBench] {json.dumps(payload, sort_keys=True)}\n"


def make_corpus(base: Path) -> Path:
    (base / "Harbor" / "archive").mkdir(parents=True)
    (base / "Ridge").mkdir(parents=True)
    (base / "Harbor" / "archive" / "2097152.md").write_text("# 2097152\n", encoding="utf-8")
    return base


def cp(rc: int = 0, out: str = "", err: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess([], rc, out, err)


def context_stub(cmd: list[str], commit: str = "deadbee") -> subprocess.CompletedProcess[str]:
    if cmd == ["git", "rev-parse", "--short", "HEAD"]:
        return cp(0, f"{commit}\n")
    if cmd == ["git", "rev-parse", "HEAD"]:
        return cp(0, f"{commit}000000000000000000000000000000000\n")
    if cmd == ["git", "rev-parse", "--abbrev-ref", "HEAD"]:
        return cp(0, "feature/m6-reader-performance\n")
    if cmd == ["git", "status", "--porcelain"]:
        return cp(0, "")
    if cmd == ["swift", "--version"]:
        return cp(0, "Apple Swift version 6.2.3\n")
    if cmd == ["sw_vers", "-buildVersion"]:
        return cp(0, "27A123\n")
    if cmd == ["sysctl", "-n", "machdep.cpu.brand_string"]:
        return cp(0, "Apple M3\n")
    if cmd == ["sysctl", "-n", "hw.memsize"]:
        return cp(0, str(16 * 1024**3) + "\n")
    return cp(1, "")


class BenchTests(unittest.TestCase):
    def test_parse_document_mermaid_and_summarize(self):
        # 5 steps: [4.0, 4.5, 5.0, 9.5, 18.0] -> at 16.67ms: 1 hitch (1.33ms over); at 8.33ms: 2 hitches
        doc = bench.parse_document_sample("noise\n" + doc_line("synthetic_2mib", 114.0, 290.0, 20.0), "synthetic_2mib", 16.67)
        self.assertEqual((doc["load_ms"], doc["render_ms"], doc["layout_display_ms"], doc["first_readable_ms"]), (114.0, 290.0, 20.0, 424.0))
        self.assertEqual(doc["scroll"]["hitch_count"], 1)
        self.assertEqual(doc["scroll"]["over_budget_ms"], 1.33)
        self.assertEqual(doc["scroll"]["hitch_count_120hz"], 2)
        self.assertEqual(doc["memory_mib"]["peak_footprint"], 182.4)

        # Custom 8.33 ms budget recomputes primary hitches from raw step_times_ms
        doc_120 = bench.parse_document_sample(doc_line("synthetic_2mib", 114.0, 290.0, 20.0), "synthetic_2mib", 8.33)
        self.assertEqual(doc_120["scroll"]["hitch_count"], 2)
        self.assertEqual(doc_120["scroll"]["hitch_rate_pct"], 40.0)

        mer = bench.parse_mermaid_sample(mermaid_line("mermaid_cache", cold_ms=400.0, mem_ms=0.5, disk_ms=4.0), "mermaid_cache")
        self.assertEqual((mer["diagrams"], mer["cold_render_ms"], mer["memory_hit_ms"], mer["disk_hit_ms"]), (2, 400.0, 0.5, 4.0))

        # Validation rejects missing, duplicate, empty steps, and fake cache hits
        for bad in (
            "",
            "[NeonInkBench] not-json\n",
            doc_line("synthetic_2mib", 10.0, 20.0, chars=0),
            doc_line("synthetic_2mib", 10.0, 20.0, steps=[]),
            doc_line("synthetic_2mib", 10.0, 20.0) * 2,
        ):
            with self.assertRaises(bench.BenchError):
                bench.parse_document_sample(bad, "synthetic_2mib", 16.67)

        for bad_mer in (
            "",
            mermaid_line("mermaid_cache", cold_misses=1, diagrams=2),  # fake cold hit
            mermaid_line("mermaid_cache", memory_hits=1, diagrams=2),
            mermaid_line("mermaid_cache", disk_hits=1, diagrams=2),
            mermaid_line("mermaid_cache", disk_entries=1, diagrams=2),
            mermaid_line("mermaid_cache", disk_bytes=0, diagrams=2),
        ):
            with self.assertRaises(bench.BenchError):
                bench.parse_mermaid_sample(bad_mer, "mermaid_cache")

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
            porcelain = (
                f"worktree /gone\x00HEAD 1\x00branch refs/heads/test/reader-corpus\x00prunable x\x00\x00"
                f"worktree {wt}\x00HEAD 2\x00branch refs/heads/test/reader-corpus\x00\x00"
            )
            self.assertEqual(
                bench.resolve_corpus(bench.AUTO_CORPUS, {}, root, runner=lambda *_: cp(0, porcelain)),
                wt_gen.resolve(),
            )
            self.assertEqual(bench.resolve_corpus(str(wt), {}, root), wt_gen.resolve())
            with self.assertRaises(bench.BenchError):
                bench.resolve_corpus(str(root / "missing"), {}, root)

    def test_default_build_warmup_and_fresh_xctest_samples(self):
        with tempfile.TemporaryDirectory() as tmp:
            calls: list[tuple[list[str], dict[str, str]]] = []
            syn_samples = iter(
                [
                    doc_line("synthetic_2mib", 110.0, 410.0),
                    doc_line("synthetic_2mib", 100.0, 400.0),
                    doc_line("synthetic_2mib", 120.0, 430.0),
                    doc_line("synthetic_2mib", 105.0, 405.0),
                    doc_line("synthetic_2mib", 115.0, 420.0),
                ]
            )
            mer_samples = iter(
                [
                    mermaid_line("mermaid_cache", cold_ms=410.0, mem_ms=0.8, disk_ms=4.1),
                    mermaid_line("mermaid_cache", cold_ms=400.0, mem_ms=0.7, disk_ms=4.0),
                    mermaid_line("mermaid_cache", cold_ms=430.0, mem_ms=0.9, disk_ms=4.3),
                    mermaid_line("mermaid_cache", cold_ms=405.0, mem_ms=0.8, disk_ms=4.2),
                    mermaid_line("mermaid_cache", cold_ms=420.0, mem_ms=0.8, disk_ms=4.4),
                ]
            )

            def runner(cmd, cwd, env):
                calls.append((cmd, dict(env or {})))
                if cmd[:2] == ["swift", "test"]:
                    return cp(0, doc_line("synthetic_2mib", 999.0, 1999.0) + mermaid_line("mermaid_cache", cold_ms=9999.0))
                if cmd[:2] == ["xcrun", "xctest"]:
                    return cp(0, next(syn_samples) if bench.SYN_XCTEST in cmd else next(mer_samples))
                return context_stub(cmd)

            out, err = io.StringIO(), io.StringIO()
            self.assertEqual(
                bench.main([], env={}, runner=runner, repo_root=Path(tmp), out=out, err=err),
                0,
                err.getvalue(),
            )
            self.assertEqual(
                calls[0][0],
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
                    bench.DEFAULT_WARMUP_FILTER,
                ],
            )
            self.assertEqual(calls[0][1].get("NEONINK_RUN_BENCHMARKS"), "1")
            self.assertEqual(calls[0][1].get("NEONINK_BENCH_FRAME_BUDGET_MS"), "16.67")
            xctest_cmds = [c for c, _ in calls if c[:2] == ["xcrun", "xctest"]]
            self.assertEqual(
                xctest_cmds,
                [["xcrun", "xctest", "-XCTest", bench.SYN_XCTEST, bench.BUNDLE]] * 5
                + [["xcrun", "xctest", "-XCTest", bench.MERMAID_XCTEST, bench.BUNDLE]] * 5,
            )
            rendered = out.getvalue()
            self.assertIn("110.0 ms", rendered)
            self.assertIn("Mermaid Cache (Synthetic)", rendered)
            self.assertIn("Proxy notes:", rendered)
            self.assertNotIn("999.0 ms", rendered)
            self.assertNotIn("9999.0 ms", rendered)

    def test_corpus_skip_build_json_output_and_custom_budget(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, corpus = Path(tmp) / "repo", make_corpus(Path(tmp) / "corpus")
            out_json = Path(tmp) / "reports" / "run.json"
            (repo / bench.BUNDLE).mkdir(parents=True)
            calls: list[tuple[list[str], dict[str, str]]] = []
            queues = {
                bench.SYN_XCTEST: iter([doc_line("synthetic_2mib", 900.0, 900.0), doc_line("synthetic_2mib", 100.0, 300.0), doc_line("synthetic_2mib", 120.0, 340.0)]),
                bench.MERMAID_XCTEST: iter([mermaid_line("mermaid_cache", cold_ms=900.0), mermaid_line("mermaid_cache", cold_ms=400.0, mem_ms=0.5, disk_ms=4.0), mermaid_line("mermaid_cache", cold_ms=440.0, mem_ms=0.7, disk_ms=4.4)]),
                bench.CORPUS_2MIB_XCTEST: iter([doc_line("corpus_2mib", 900.0, 900.0), doc_line("corpus_2mib", 140.0, 600.0), doc_line("corpus_2mib", 160.0, 640.0)]),
                bench.CORPUS_MERMAID_XCTEST: iter([mermaid_line("corpus_mermaid", cold_ms=900.0, diagrams=1), mermaid_line("corpus_mermaid", cold_ms=300.0, mem_ms=0.4, disk_ms=3.0, diagrams=1), mermaid_line("corpus_mermaid", cold_ms=340.0, mem_ms=0.6, disk_ms=3.4, diagrams=1)]),
            }

            def runner(cmd, cwd, env):
                calls.append((cmd, dict(env or {})))
                if cmd[:2] == ["swift", "test"]:
                    return cp(
                        0,
                        doc_line("synthetic_2mib", 500.0, 500.0)
                        + mermaid_line("mermaid_cache", cold_ms=500.0)
                        + doc_line("corpus_2mib", 500.0, 500.0)
                        + mermaid_line("corpus_mermaid", cold_ms=500.0, diagrams=1),
                    )
                if cmd[:2] == ["xcrun", "xctest"]:
                    for key, it in queues.items():
                        if key in cmd:
                            return cp(0, next(it))
                return context_stub(cmd, commit="abc1234")

            out = io.StringIO()
            self.assertEqual(
                bench.main(
                    [
                        "--skip-build",
                        "--runs",
                        "2",
                        "--corpus",
                        str(corpus),
                        "--frame-budget-ms",
                        "8.33",
                        "--output",
                        str(out_json),
                        "--json",
                    ],
                    env={},
                    runner=runner,
                    repo_root=repo,
                    out=out,
                    err=io.StringIO(),
                ),
                0,
            )
            self.assertFalse(any(c[:2] == ["swift", "test"] for c, _ in calls))
            payload = json.loads(out.getvalue())
            self.assertEqual(payload, json.loads(out_json.read_text(encoding="utf-8")))
            self.assertEqual(payload["schema_version"], 2)
            self.assertEqual(payload["context"]["commit"], "abc1234")
            self.assertEqual(payload["context"]["cpu_brand"], "Apple M3")
            self.assertEqual(payload["context"]["memory_gib"], 16.0)
            self.assertEqual(payload["context"]["frame_budget_ms"], 8.33)
            self.assertGreaterEqual(len(payload["methodology"]["proxies_and_limits"]), 4)
            self.assertEqual(payload["workloads"]["synthetic_2mib"]["metrics_ms"]["load"]["median"], 110.0)
            self.assertEqual(payload["workloads"]["synthetic_2mib"]["scroll"]["hitch_count"]["median"], 2.0)
            self.assertEqual(payload["workloads"]["corpus_2mib"]["metrics_ms"]["load"]["median"], 150.0)
            self.assertEqual(payload["workloads"]["mermaid_cache"]["cache"]["memory_speedup_vs_cold"], 700.0)
            self.assertEqual(payload["workloads"]["corpus_mermaid"]["diagrams"], 1)
            human = bench.format_report(payload)
            self.assertIn("Dense 2 MiB Corpus", human)
            self.assertIn("Corpus Mermaid Cache", human)

            # Combined build+warmup when --skip-build is omitted uses CORPUS_WARMUP_FILTER
            calls.clear()
            queues = {
                bench.SYN_XCTEST: iter([doc_line("synthetic_2mib", 100.0, 300.0)]),
                bench.MERMAID_XCTEST: iter([mermaid_line("mermaid_cache")]),
                bench.CORPUS_2MIB_XCTEST: iter([doc_line("corpus_2mib", 140.0, 600.0)]),
                bench.CORPUS_MERMAID_XCTEST: iter([mermaid_line("corpus_mermaid", diagrams=1)]),
            }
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
            self.assertEqual(calls[0][0][-1], bench.CORPUS_WARMUP_FILTER)
            self.assertEqual(calls[0][1]["NEONINK_CORPUS_DIR"], str(corpus.resolve()))
            self.assertEqual(calls[0][1]["NEONINK_RUN_BENCHMARKS"], "1")

    def test_compare_and_baseline_including_v1_compatibility(self):
        with tempfile.TemporaryDirectory() as tmp:
            base_path = Path(tmp) / "baseline.json"
            cand_path = Path(tmp) / "candidate.json"
            v1_path = Path(tmp) / "legacy_v1.json"

            base_report = {
                "schema_version": 2,
                "context": {"commit": "aaa1111", "macos": "26.7", "arch": "arm64", "cpu_brand": "Apple M3", "frame_budget_ms": 16.67, "runs": 5},
                "workloads": {
                    "synthetic_2mib": {
                        "metrics_ms": {"load": {"median": 100.0}, "render": {"median": 300.0}, "first_readable": {"median": 420.0}},
                        "scroll": {"frame_budget_ms": 16.67, "step_median_ms": {"median": 5.0}, "hitch_count": {"median": 0.0}},
                        "memory_mib": {"peak_footprint": {"median": 180.0}},
                    }
                },
            }
            cand_report = {
                "schema_version": 2,
                "context": {"commit": "bbb2222", "macos": "27.0", "arch": "arm64", "cpu_brand": "Apple M3", "frame_budget_ms": 8.33, "runs": 5},
                "workloads": {
                    "synthetic_2mib": {
                        "metrics_ms": {"load": {"median": 90.0}, "render": {"median": 270.0}, "first_readable": {"median": 380.0}},
                        "scroll": {"frame_budget_ms": 8.33, "step_median_ms": {"median": 4.0}, "hitch_count": {"median": 1.0}},
                        "memory_mib": {"peak_footprint": {"median": 171.0}},
                    },
                    "mermaid_cache": {
                        "metrics_ms": {"cold_render": {"median": 400.0}},
                    },
                },
            }
            v1_report = {
                "context": {"commit": "0001111", "macos": "27.0", "arch": "arm64", "runs": 5},
                "workloads": {
                    "corpus_2mib": {
                        "metrics_ms": {"load": {"median": 150.0}, "render": {"median": 600.0}, "total": {"median": 750.0}, "scroll_step": {"median": 4.5}},
                    }
                },
            }
            base_path.write_text(json.dumps(base_report), encoding="utf-8")
            cand_path.write_text(json.dumps(cand_report), encoding="utf-8")
            v1_path.write_text(json.dumps(v1_report), encoding="utf-8")

            out = io.StringIO()
            self.assertEqual(
                bench.main(["--compare", str(base_path), str(cand_path), "--json"], out=out, err=io.StringIO()),
                0,
            )
            diff = json.loads(out.getvalue())
            self.assertEqual(diff["baseline_commit"], "aaa1111")
            self.assertEqual(diff["candidate_commit"], "bbb2222")
            self.assertEqual(diff["only_in_candidate"], ["mermaid_cache"])
            self.assertTrue(any("macOS differs" in w for w in diff["context_warnings"]))
            self.assertTrue(any("Frame budget" in w for w in diff["context_warnings"]))
            rows = {r["metric"]: r for r in diff["workloads"]["synthetic_2mib"]}
            self.assertEqual(rows["metrics_ms.load"]["delta"], -10.0)
            self.assertEqual(rows["metrics_ms.load"]["delta_pct"], -10.0)
            self.assertIsNone(rows["scroll.hitch_count"]["delta_pct"])  # 0.0 baseline -> None (n/a)

            human_out = io.StringIO()
            self.assertEqual(
                bench.main(["--compare", str(base_path), str(cand_path)], out=human_out, err=io.StringIO()),
                0,
            )
            self.assertIn("Comparison (aaa1111 -> bbb2222)", human_out.getvalue())
            self.assertIn("Warning: macOS differs", human_out.getvalue())
            self.assertIn("n/a", human_out.getvalue())

            # Legacy v1 corpus_2mib scroll_step maps cleanly to scroll.step_median_ms
            v2_corpus = {
                "schema_version": 2,
                "context": {"commit": "ccc3333", "macos": "27.0", "arch": "arm64", "runs": 5},
                "workloads": {
                    "corpus_2mib": {
                        "metrics_ms": {"load": {"median": 135.0}, "render": {"median": 540.0}, "total": {"median": 675.0}},
                        "scroll": {"frame_budget_ms": 16.67, "step_median_ms": {"median": 4.05}},
                    }
                },
            }
            v1_diff = bench.compare_reports(v1_report, v2_corpus)
            v1_rows = {r["metric"]: r for r in v1_diff["workloads"]["corpus_2mib"]}
            self.assertEqual(v1_rows["scroll.step_median_ms"]["delta"], -0.45)
            self.assertEqual(v1_rows["metrics_ms.total"]["delta_pct"], -10.0)

            # Live run with --baseline embeds comparison
            repo = Path(tmp) / "repo"
            (repo / bench.BUNDLE).mkdir(parents=True)
            queues = {
                bench.SYN_XCTEST: iter([doc_line("synthetic_2mib", 900.0, 900.0), doc_line("synthetic_2mib", 90.0, 270.0)]),
                bench.MERMAID_XCTEST: iter([mermaid_line("mermaid_cache"), mermaid_line("mermaid_cache")]),
            }

            def runner(cmd, cwd, env):
                if cmd[:2] == ["xcrun", "xctest"]:
                    for key, it in queues.items():
                        if key in cmd:
                            return cp(0, next(it))
                return context_stub(cmd, commit="bbb2222")

            live_out = io.StringIO()
            self.assertEqual(
                bench.main(
                    ["--skip-build", "--runs", "1", "--baseline", str(base_path), "--json"],
                    env={},
                    runner=runner,
                    repo_root=repo,
                    out=live_out,
                    err=io.StringIO(),
                ),
                0,
            )
            live_payload = json.loads(live_out.getvalue())
            self.assertIn("comparison", live_payload)
            self.assertEqual(live_payload["comparison"]["baseline_commit"], "aaa1111")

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
            ["--frame-budget-ms", "0"],
            ["--frame-budget-ms", "-4"],
            ["--frame-budget-ms", "nan"],
            ["--warmup", "2"],
            ["--scratch-path", "/tmp/x"],
        ):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                bench.parse_args(bad)
        for bad_err in (
            ["--corpus", " "],
            ["--output", " "],
            ["--baseline", " "],
            ["--compare", "a.json", " "],
            ["--compare", "a.json", "b.json", "--baseline", "c.json"],
            ["--compare", "a.json", "b.json", "--skip-build"],
            ["--compare", "a.json", "b.json", "--corpus"],
        ):
            with self.assertRaises(bench.BenchError):
                bench.parse_args(bad_err)
        help_res = subprocess.run(
            [str(BENCH_PATH), "--help"], cwd="/tmp", capture_output=True, text=True, check=False
        )
        self.assertEqual(help_res.returncode, 0, help_res.stderr)
        for flag in ("--runs", "--corpus", "--skip-build", "--json", "--frame-budget-ms", "--output", "--baseline", "--compare"):
            self.assertIn(flag, help_res.stdout)
        self.assertNotIn("--scratch-path", help_res.stdout)
        self.assertNotIn("--warmup", help_res.stdout)


if __name__ == "__main__":
    unittest.main()
