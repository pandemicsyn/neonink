"""Focused table-driven unit tests for script/bench."""

from __future__ import annotations

import argparse
import fcntl
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from importlib.machinery import SourceFileLoader
from pathlib import Path
from unittest import mock

BENCH_PATH = Path(__file__).resolve().with_name("bench")
_SPEC = importlib.util.spec_from_loader("neonink_bench", SourceFileLoader("neonink_bench", str(BENCH_PATH)))
assert _SPEC and _SPEC.loader
bench = importlib.util.module_from_spec(_SPEC)
sys.modules["neonink_bench"] = bench
_SPEC.loader.exec_module(bench)
reader_corpus = bench.reader_corpus

SYN_ID = bench.WORKLOAD_SPECS["synthetic_2mib"][2]
MER_ID = bench.WORKLOAD_SPECS["mermaid_cache"][2]
C2M_ID = bench.WORKLOAD_SPECS["corpus_2mib"][2]
CME_ID = bench.WORKLOAD_SPECS["corpus_mermaid"][2]
DEFAULT_REV = "a" * 64


def doc_line(
    workload: str, load_ms: float, render_ms: float, *, layout_ms: float = 20.0,
    steps: list[float] | None = None, displayed: bool = True, doc_path: str | None = None,
    chars: int = 2048000, meta: dict | None = None, omit: tuple[str, ...] = (),
) -> str:
    payload = {
        "schema_version": 2, "workload": workload,
        "document_path": doc_path or ("archive/2097152.md" if "corpus" in workload else "exact-2mib.md"),
        "document_revision": DEFAULT_REV, "viewport_points": [780.0, 700.0], "backing_scale": 2.0,
        "document_bytes": 2097152, "chars": chars, "headings": 250,
        "load_ms": load_ms, "render_ms": render_ms, "layout_display_ms": layout_ms,
        "first_readable_ms": round(load_ms + render_ms + layout_ms, 2),
        "displayed_native_pixels": displayed,
        # Minimal Swift raw scroll schema: only step_points & step_times_ms required.
        "scroll": {"step_points": 240.0, "step_times_ms": [4.0, 4.5, 5.0, 9.5, 18.0] if steps is None else steps},
        "memory_mib": {"baseline_footprint": 70.0, "peak_footprint": 182.4, "delta_footprint": 112.4, "resident": 194.0},
        **(meta or {}),
    }
    for key in omit:
        payload.pop(key, None)
    return f"[NeonInkBench] {json.dumps(payload, sort_keys=True)}\n"


def mer_line(
    workload: str = "mermaid_cache", *, cold_ms: float = 420.0, mem_ms: float = 0.0425, disk_ms: float = 3.85,
    diagrams: int = 2, total_blocks: int | None = None, displayed: bool = True, cache_overrides: dict | None = None,
    meta: dict | None = None, omit: tuple[str, ...] = (),
) -> str:
    cache = {
        "cold_render_ms": cold_ms, "cold_misses": diagrams, "memory_hit_ms": mem_ms, "memory_hits": diagrams,
        "disk_hit_ms": disk_ms, "disk_hits": diagrams, "disk_cache_entries": diagrams, "disk_cache_bytes": 48120,
        **(cache_overrides or {}),
    }
    payload = {
        "schema_version": 2, "workload": workload,
        "document_paths": ["survey/Guide.md"] if "corpus" in workload else ["DiagramPlan.md"],
        "document_revision": DEFAULT_REV, "viewport_points": [780.0, 700.0], "backing_scale": 2.0,
        "diagrams": diagrams, "total_diagram_blocks": diagrams if total_blocks is None else total_blocks,
        "renderer_version": "mermaid-10.9.5-neonink-v1",
        "load_ms": 2.0, "render_ms": 8.5, "layout_display_ms": 8.0, "first_readable_ms": 18.5,
        "displayed_native_pixels": displayed, "cache": cache,
        "memory_mib": {"baseline_footprint": 60.0, "peak_footprint": 96.5, "delta_footprint": 36.5, "resident": 106.0},
        **(meta or {}),
    }
    for key in omit:
        payload.pop(key, None)
    return f"[NeonInkBench] {json.dumps(payload, sort_keys=True)}\n"


def v2_context(**overrides) -> dict:
    return {
        "commit": "aaa1111", "git_dirty": False, "skip_build": False,
        "build_configuration": "release", "swift_version": "Apple Swift version 6.2.3",
        "macos": "27.3", "macos_build": "27A123", "arch": "arm64",
        "cpu_brand": "Apple M3", "cpu_cores": 8, "memory_gib": 16.0,
        "runs": 5, "warmup": 1, "frame_budget_ms": 16.67,
        "corpus_enabled": False, "corpus_source": None, "corpus_fingerprint": None,
        **overrides,
    }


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
    def setUp(self):
        cache = tempfile.TemporaryDirectory()
        self.addCleanup(cache.cleanup)
        env = mock.patch.dict(os.environ, {"NEONINK_TOOL_CACHE_DIR": cache.name, "NEONINK_BUILD_JOBS": "3"})
        env.start()
        self.addCleanup(env.stop)

    def load_tables(self):
        path = BENCH_PATH.parents[1] / "experiments/live-preview/bench_tables.py"
        spec = importlib.util.spec_from_file_location("bench_tables", path)
        tables = importlib.util.module_from_spec(spec)
        with mock.patch.object(sys, "path", sys.path.copy()):
            spec.loader.exec_module(tables)
        return tables

    def test_table_sweep_rejects_overflow_and_mislabeled_samples(self):
        tables = self.load_tables()
        for size in (f"{sys.maxsize + 1}x3", f"4x{sys.maxsize + 1}"):
            with self.assertRaises(argparse.ArgumentTypeError):
                tables.shape(size)
        output = """Open 2048 KiB to first Live draw 1 ms
Table 2048 KiB 4 rows entry p95 1 ms · changed exit p95 2 ms · cached exit p95 3 ms (40 transitions, 1601 columns)
Editor 2048 KiB live p50 1 ms p95 2 ms
Editor 2048 KiB source p50 1 ms p95 2 ms
Executed 1 test, with 0 failures"""
        with mock.patch.object(subprocess, "run", return_value=cp(out=output)):
            self.assertEqual(tables.sample(*tables.shape("4x1601"), "scale")["unchanged_ms"], 3)
            for rows, columns in ((5, 1601), (4, 3)):
                with self.assertRaisesRegex(SystemExit, "Expected"):
                    tables.sample(rows, columns, "scale")

    def test_table_sweep_locks_checkout_for_build_and_samples(self):
        tables = self.load_tables()
        with tempfile.TemporaryDirectory() as tmp:
            tables.ROOT = Path(tmp)
            lock = tables.ROOT / ".build/neonink.lock"
            lock.parent.mkdir()

            def check_lock(*args, **kwargs):
                with lock.open("a") as handle, self.assertRaises(BlockingIOError):
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return cp() if kwargs else {"exit_below_ms": 1}

            for flags in ([], ["--skip-build"]):
                with mock.patch.object(sys, "argv", ["bench_tables", "4", "--runs", "2", "--below", *flags]), \
                        mock.patch.object(subprocess, "run", side_effect=check_lock) as build, \
                        mock.patch.object(tables, "sample", side_effect=check_lock) as sample, \
                        redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    tables.main()
                    self.assertEqual(build.call_count, 0 if flags else 1)
                    self.assertEqual(sample.call_count, 4)

    def test_explicit_corpus_rejects_unreadable_subdirectory(self):
        with tempfile.TemporaryDirectory() as tmp:
            corpus = make_corpus(Path(tmp))
            assets = corpus / "Harbor/assets"
            assets.mkdir()
            scan = os.scandir

            def deny_assets(path):
                if Path(path).resolve() == assets.resolve():
                    raise PermissionError("unreadable assets")
                return scan(path)

            with mock.patch("os.scandir", deny_assets), self.assertRaisesRegex(bench.BenchError, "unreadable assets"):
                bench._validate_corpus(corpus, "--corpus")

    def test_compare_rejects_explicit_measurement_options(self):
        compare = ["--compare", "a", "b", "--output", "out", "--json"]
        self.assertTrue(bench.parse_args(compare).json_output)
        for option, value in (("--runs", "1"), ("--runs", "5"), ("--frame-budget-ms", "8.33"),
                              ("--frame-budget-ms", "16.67")):
            for flags in ([option, value], [f"{option}={value}"]):
                with self.subTest(flags=flags), self.assertRaises(bench.BenchError):
                    bench.parse_args(compare + flags)

    def test_parse_validation_metadata_and_subms_precision(self):
        doc = bench.parse_sample(
            "log\n" + doc_line(
                "synthetic_2mib", 114.0, 290.0,
                meta={"viewport_points": [780, 700], "backing_scale": 2.0},
            ),
            "synthetic_2mib", 16.67,
        )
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
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, omit=("document_revision",))),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, omit=("viewport_points",))),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, omit=("backing_scale",))),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, meta={"viewport_points": [0, 700]})),
            ("synthetic_2mib", doc_line("synthetic_2mib", 10.0, 20.0, meta={"backing_scale": 0})),
            ("mermaid_cache", mer_line(displayed=False)),
            ("mermaid_cache", mer_line(omit=("document_revision",))),
            ("mermaid_cache", mer_line(omit=("viewport_points",))),
            ("mermaid_cache", mer_line(omit=("backing_scale",))),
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
            bench.summarize_series([])

    def test_precision_and_comparison_guards(self):
        def sample(revision, width=780, steps=None):
            line = doc_line("synthetic_2mib", 80, 400, steps=[6.9444, 6.9445, 8.3302] if steps is None else steps, meta={
                "document_revision": revision, "viewport_points": [width, 700], "backing_scale": 2.0,
            })
            return bench.parse_sample(line, "synthetic_2mib", 6.9444)

        first = sample("a" * 64)
        self.assertEqual(first["scroll"]["frame_budget_ms"], 6.9444)
        self.assertEqual(first["scroll"]["hitch_count"], 2)
        self.assertEqual(first["scroll"]["over_budget_ms"], 1.3859)
        self.assertEqual(first["scroll"]["over_budget_120hz_ms"], 0.0002)
        for other in (sample("b" * 64), sample("a" * 64, 600)):
            with self.assertRaisesRegex(bench.BenchError, "changed between samples"):
                bench._aggregate_samples("doc", [first, other])
        with self.assertRaisesRegex(bench.BenchError, "document_revision"):
            sample("/path/to/a/file")

        # Keep over_budget_ms and over_budget_120hz_ms at 4 decimals through aggregation & comparison.
        tiny_a = bench._aggregate_samples("doc", [sample("a" * 64, steps=[6.9444, 6.9445, 8.3301])])
        tiny_b = bench._aggregate_samples("doc", [sample("a" * 64, steps=[6.9444, 6.9447, 8.3304])])
        self.assertEqual(tiny_a["scroll"]["over_budget_ms"]["median"], 1.3858)
        self.assertEqual(tiny_a["scroll"]["over_budget_120hz_ms"]["median"], 0.0001)
        self.assertEqual(tiny_b["scroll"]["over_budget_120hz_ms"]["median"], 0.0004)

        def report(revision, ctx_overrides=None, doc_workload=None, mer_overrides=None):
            mer = bench._aggregate_samples("mermaid", [bench.parse_sample(mer_line(**(mer_overrides or {})), "mermaid_cache")])
            return {
                "schema_version": 2,
                "context": v2_context(frame_budget_ms=6.9444, **(ctx_overrides or {})),
                "workloads": {
                    "synthetic_2mib": bench._aggregate_samples("doc", [sample(revision)]) if doc_workload is None else doc_workload,
                    "mermaid_cache": mer,
                },
            }

        a, b = report("a" * 64), report("b" * 64)
        self.assertTrue(bench.compare_reports(a, a)["compatible"])
        for value in (16, 16.0, -5, 0, "fast", True, float("inf")):
            left, right = report(DEFAULT_REV), report(DEFAULT_REV)
            for side, budget in ((left, value), (right, 16.0 if value == 16 else value)):
                side["context"]["frame_budget_ms"] = budget
                side["workloads"]["synthetic_2mib"]["scroll"]["frame_budget_ms"] = budget
            result = bench.compare_reports(left, right)
            with self.subTest(budget=value):
                self.assertEqual(result["compatible"], value == 16)
                expected = "16ms" if value == 16 else "unknown"
                self.assertIn(f"Over-budget ({expected})", bench.format_comparison(result))

        empty = report(DEFAULT_REV)
        for section in ("metrics_ms", "memory_mib"):
            empty["workloads"]["mermaid_cache"][section].clear()
        partial = bench.compare_reports(a, empty)
        self.assertFalse(partial["compatible"])
        self.assertIn("synthetic_2mib", partial["workloads"])
        self.assertTrue(any("mermaid_cache" in w and "no matching" in w for w in partial["warnings"]))

        for group, key in (("metrics_ms", "load"), ("scroll", "hitch_count"), ("memory_mib", "resident")):
            for raw in ("true", "1e999"):
                invalid = report(DEFAULT_REV)
                invalid["workloads"]["synthetic_2mib"][group][key]["median"] = json.loads(raw)
                with self.subTest(group=group, raw=raw), self.assertRaisesRegex(bench.BenchError, "median"):
                    bench.compare_reports(a, invalid)

        mismatch = bench.compare_reports(a, b)
        self.assertFalse(mismatch["compatible"])
        self.assertTrue(any("document_revision" in w for w in mismatch["warnings"]))
        self.assertFalse(bench.compare_reports(a, {**a, "workloads": {}})["compatible"])

        ov_comp = bench.compare_reports(report("a" * 64, doc_workload=tiny_a), report("a" * 64, doc_workload=tiny_b))
        self.assertTrue(ov_comp["compatible"])
        ov_rows = {r["metric"]: r for r in ov_comp["workloads"]["synthetic_2mib"]}
        self.assertEqual(ov_rows["scroll.over_budget_ms"]["delta"], 0.0005)
        self.assertEqual(ov_rows["scroll.over_budget_120hz_ms"]["baseline"], 0.0001)
        self.assertEqual(ov_rows["scroll.over_budget_120hz_ms"]["candidate"], 0.0004)
        self.assertEqual(ov_rows["scroll.over_budget_120hz_ms"]["delta"], 0.0003)
        self.assertIn("0.0001 ms", bench.format_comparison(ov_comp))

        # Missing or unknown v2 comparison metadata (one- or two-sided) must never report compatible.
        for field, bad_val in (
            ("cpu_cores", None), ("memory_gib", None), ("macos_build", "unknown"),
            ("swift_version", "unknown"), ("cpu_brand", "unknown"), ("arch", None),
        ):
            with self.subTest(ctx_one_sided=field):
                comp = bench.compare_reports(a, report("a" * 64, ctx_overrides={field: bad_val}))
                self.assertFalse(comp["compatible"])
            with self.subTest(ctx_two_sided=field):
                comp = bench.compare_reports(
                    report("a" * 64, ctx_overrides={field: bad_val}),
                    report("a" * 64, ctx_overrides={field: bad_val}),
                )
                self.assertFalse(comp["compatible"])

        # Differing new context & mermaid metadata fields must flag incompatibility.
        for field, alt_val in (("cpu_cores", 10), ("memory_gib", 32.0), ("macos_build", "27A999"), ("swift_version", "Apple Swift version 6.3")):
            with self.subTest(ctx_diff=field):
                comp = bench.compare_reports(a, report("a" * 64, ctx_overrides={field: alt_val}))
                self.assertFalse(comp["compatible"])
        self.assertFalse(bench.compare_reports(a, report("a" * 64, mer_overrides={"total_blocks": 3}))["compatible"])

        # Missing workload metadata (one- or two-sided) must never report compatible.
        for w_name, field in (("synthetic_2mib", "document_revision"), ("synthetic_2mib", "viewport_points"),
                              ("synthetic_2mib", "backing_scale"), ("mermaid_cache", "displayed_native_pixels"), ("mermaid_cache", "total_diagram_blocks")):
            stripped_one = report("a" * 64)
            stripped_one["workloads"][w_name].pop(field)
            stripped_two = report("a" * 64)
            stripped_two["workloads"][w_name].pop(field)
            self.assertFalse(bench.compare_reports(a, stripped_one)["compatible"])
            self.assertFalse(bench.compare_reports(stripped_one, stripped_two)["compatible"])

        # Dirty and skip-build provenance must appear explicitly in comparison output.
        dirty_cand = report("a" * 64, ctx_overrides={"commit": "bbb2222", "git_dirty": True, "skip_build": True})
        prov_comp = bench.compare_reports(a, dirty_cand)
        self.assertTrue(prov_comp["compatible"])
        self.assertEqual(prov_comp["baseline_provenance"], {"git_dirty": False, "skip_build": False})
        self.assertEqual(prov_comp["candidate_provenance"], {"git_dirty": True, "skip_build": True})
        prov_text = bench.format_comparison(prov_comp)
        self.assertIn("aaa1111 -> bbb2222 [dirty, skip-build]", prov_text)
        unknown_prov = bench.compare_reports(report("a" * 64, ctx_overrides={"git_dirty": None}), a)
        self.assertIn("dirty=unknown", bench.format_comparison(unknown_prov))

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
            local_dir = root / ".build" / "reader-corpus"
            local_dir.parent.mkdir(parents=True)
            reader_corpus.generate(local_dir)
            wt = root / "corpus wt"
            wt_gen = make_corpus(wt / "Benchmarks" / "Generated")
            porcelain = f"worktree /gone\x00branch refs/heads/test/reader-corpus\x00prunable x\x00\x00worktree {wt}\x00branch refs/heads/test/reader-corpus\x00\x00"

            self.assertIsNone(bench._resolve_corpus_with_source(None, {"NEONINK_CORPUS_DIR": " "}, root)[0])
            self.assertEqual(bench._resolve_corpus_with_source(bench.AUTO_CORPUS, {"NEONINK_CORPUS_DIR": str(env_dir)}, root)[0], env_dir.resolve())
            self.assertEqual(bench._resolve_corpus_with_source(bench.AUTO_CORPUS, {}, root)[0], local_dir.resolve())

            # Altering an embedded PNG in .build/reader-corpus must fail validation.
            flag = local_dir / "Harbor" / "assets" / "flag.png"
            flag.write_bytes(flag.read_bytes() + b"\x00")
            with self.assertRaisesRegex(bench.BenchError, "Changed file"):
                bench._resolve_corpus_with_source(bench.AUTO_CORPUS, {}, root)

            # Without .build/reader-corpus, fall back to git worktree, then fail with generator hint.
            empty_repo = root / "empty_repo"
            empty_repo.mkdir()
            self.assertEqual(bench._resolve_corpus_with_source(bench.AUTO_CORPUS, {}, empty_repo, runner=lambda *_: cp(0, porcelain))[0], wt_gen.resolve())
            self.assertEqual(bench._resolve_corpus_with_source(str(wt), {}, empty_repo)[0], wt_gen.resolve())
            with self.assertRaises(bench.BenchError) as ctx:
                bench._resolve_corpus_with_source(bench.AUTO_CORPUS, {}, empty_repo, runner=lambda *_: cp(0, ""))
            self.assertIn("python3 -B script/reader_corpus.py generate", str(ctx.exception))

    def test_workloads_and_warmup_select_real_benchmark_methods(self):
        swift = next((BENCH_PATH.parents[1] / "Tests").rglob(f"{bench.BENCH_CLASS}.swift")).read_text(encoding="utf-8")
        self.assertRegex(swift, rf"\bclass {bench.BENCH_CLASS}\b")
        methods = set(re.findall(r"\bfunc (test\w+)\(", swift))
        for key, (_, _, selector) in bench.WORKLOAD_SPECS.items():
            suite, _, method = selector.partition("/")
            self.assertEqual(suite, f"NeonInkAppTests.{bench.BENCH_CLASS}", key)
            self.assertIn(method, methods, key)
        self.assertEqual(
            {method for method in methods if re.search(bench.DEFAULT_WARMUP_FILTER, method)},
            {"testSyntheticTwoMiBReaderBenchmark", "testMermaidCacheLifecycleBenchmark"},
        )

    def test_generated_corpus_fingerprint_single_validation_and_altered_png(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            (repo / bench.BUNDLE).mkdir(parents=True)
            gen_corpus = Path(tmp) / "gen-corpus"
            reader_corpus.generate(gen_corpus)
            expected_fp = reader_corpus.validate(gen_corpus)

            def run_once(runs: int) -> dict:
                queues = {
                    SYN_ID: iter([doc_line("synthetic_2mib", 100.0, 300.0)] * (runs + 1)),
                    MER_ID: iter([mer_line(cold_ms=400.0, mem_ms=0.05)] * (runs + 1)),
                    C2M_ID: iter([doc_line("corpus_2mib", 140.0, 600.0)] * (runs + 1)),
                    CME_ID: iter([mer_line("corpus_mermaid", cold_ms=300.0, mem_ms=0.03, diagrams=1)] * (runs + 1)),
                }

                def runner(cmd, cwd, env):
                    if cmd[:2] == ["xcrun", "xctest"]:
                        for k, it in queues.items():
                            if k in cmd:
                                return cp(0, next(it))
                    return ctx_stub(cmd)

                out = io.StringIO()
                rc = bench.main(
                    ["--skip-build", "--runs", str(runs), "--corpus", str(gen_corpus), "--json"],
                    env={}, runner=runner, repo_root=repo, out=out, err=io.StringIO(),
                )
                self.assertEqual(rc, 0)
                return json.loads(out.getvalue())

            # Validate once per invocation even across multiple measured runs.
            with mock.patch.object(reader_corpus, "validate", wraps=reader_corpus.validate) as spy:
                clean = run_once(3)
                self.assertEqual(spy.call_count, 1)
            self.assertEqual(clean["context"]["corpus_fingerprint"], expected_fp)
            self.assertTrue(bench.compare_reports(clean, clean)["compatible"])

            # Altering an embedded PNG changes the corpus fingerprint so comparisons cannot pass as compatible.
            flag = gen_corpus / "Harbor" / "assets" / "flag.png"
            flag.write_bytes(flag.read_bytes() + b"\x00")
            altered = run_once(3)
            self.assertNotEqual(altered["context"]["corpus_fingerprint"], expected_fp)
            diff = bench.compare_reports(clean, altered)
            self.assertFalse(diff["compatible"])
            self.assertTrue(any("Corpus fingerprint differs" in w for w in diff["warnings"]))

            # Missing corpus_fingerprint on one or both sides of a v2 corpus comparison is incompatible.
            missing_fp = json.loads(json.dumps(clean))
            missing_fp["context"].pop("corpus_fingerprint")
            self.assertFalse(bench.compare_reports(clean, missing_fp)["compatible"])
            self.assertFalse(bench.compare_reports(missing_fp, missing_fp)["compatible"])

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
                if cmd[:2] in (["swift", "test"], ["xcrun", "xctest"]):
                    with (repo / ".build/neonink.lock").open("a") as lock:
                        with self.assertRaises(BlockingIOError):
                            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    self.assertFalse(list(Path(os.environ["NEONINK_TOOL_CACHE_DIR"]).glob("swift-*.lock")))
                if cmd[:2] == ["swift", "test"]:
                    return cp(0, doc_line("synthetic_2mib", 999.0, 999.0) + mer_line(cold_ms=9999.0))
                if cmd[:2] == ["xcrun", "xctest"]:
                    for k, it in queues.items():
                        if k in cmd:
                            return cp(0, next(it))
                return ctx_stub(cmd)

            out = io.StringIO()
            self.assertEqual(bench.main(["--runs", "3"], env={}, runner=runner, repo_root=repo, out=out, err=io.StringIO()), 0)
            warmup = calls[0][0]
            self.assertEqual(warmup[2:4], ["--jobs", "3"])
            self.assertEqual(warmup[warmup.index("--test-product") + 1], "NeonInkAppTests")
            self.assertEqual(warmup[-1], bench.DEFAULT_WARMUP_FILTER)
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

    def test_report_version_required_before_comparison_or_benchmark(self):
        report = {"workloads": {"synthetic_2mib": {"metrics_ms": {"load": {"median": 1.0}}}}}
        valid = {**report, "schema_version": 2}
        with tempfile.TemporaryDirectory() as tmp:
            good, bad = Path(tmp) / "good.json", Path(tmp) / "bad.json"
            good.write_text(json.dumps(valid), encoding="utf-8")
            for version in (None, 1, 3, "2", 2.0, True):
                invalid = report if version is None else {**report, "schema_version": version}
                bad.write_text(json.dumps(invalid), encoding="utf-8")
                with self.subTest(version=version):
                    with self.assertRaisesRegex(bench.BenchError, "schema_version 2"):
                        bench.compare_reports(valid, invalid)
                    for argv in (["--compare", str(good), str(bad)], ["--baseline", str(bad)]):
                        with self.assertRaisesRegex(bench.BenchError, "schema_version 2"):
                            bench.run_benchmark(argv, runner=lambda *_: self.fail("Unexpected benchmark run"))

    def test_missing_scroll_metadata_ignores_legacy_metric(self):
        workload = {"metrics_ms": {"total": {"median": 750.0}, "scroll_step": {"median": 4.5}}}
        report = {"schema_version": 2, "context": v2_context(), "workloads": {"synthetic_2mib": workload}}
        diff = bench.compare_reports(report, report)
        self.assertFalse(diff["compatible"])
        self.assertTrue(any("scroll.step_count missing" in w for w in diff["warnings"]))
        self.assertEqual([r["metric"] for r in diff["workloads"]["synthetic_2mib"]], ["metrics_ms.total"])

    def test_comparisons_incompatibility_and_cli_errors(self):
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
            for report in (base, cand):
                scroll = report["workloads"]["synthetic_2mib"]["scroll"]
                scroll.update(over_budget_ms={"median": 1}, hitch_count_120hz={"median": 2})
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
            for key in ("scroll.hitch_count", "scroll.over_budget_ms"):
                self.assertIn("16.67ms -> 8.33ms", syn_rows[key]["label"])
                self.assertIn(syn_rows[key]["label"], bench.format_comparison(diff))
            self.assertEqual(syn_rows["scroll.hitch_count_120hz"]["label"], "Hitches 120Hz")
            del base["workloads"]["synthetic_2mib"]["scroll"]["frame_budget_ms"]
            unknown = bench.compare_reports(base, cand)
            self.assertIn("unknown -> 8.33ms", bench.format_comparison(unknown))
            self.assertIn("[INCOMPATIBLE]", bench.format_comparison(diff))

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
