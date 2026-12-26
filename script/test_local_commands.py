"""Fast stubbed tests for script/test and script/verify."""

import fcntl
import importlib.machinery
import importlib.util
import os
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT_DIR = Path(__file__).resolve().parent
BUILD_ARGS = "build --build-tests -Xswiftc -warnings-as-errors --jobs 3"
CORE_BUNDLE = Path(".build/debug/NeonInkTests.xctest/Contents/MacOS/NeonInkTests")
APP_BUNDLE = Path(".build/debug/NeonInkAppTests.xctest/Contents/MacOS/NeonInkAppTests")

STUB = f"""#!/bin/sh
t="${{0##*/}}"; printf '%s\\t%s\\t%s\\n' "$PWD" "$t" "$*" >> "$STUB_LOG"
if [ "$t" = swift ] && [ -n "$STUB_ENV_LOG" ]; then
  printf '%s %s %s\\n' "$1" "${{CODEX_TOOL_CALL_ID-unset}}" "$DEVELOPER_DIR" >> "$STUB_ENV_LOG"
fi
case "$t:$1:$*" in
  format.sh:*) exit "${{STUB_FMT_RC:-0}}" ;;
  python3:*) exit "${{STUB_PY_RC:-0}}" ;;
  xcrun:*)
    [ -n "$STUB_READY" ] && {{ echo $$ > "$STUB_READY"; exec sleep 30; }}
    if [ -n "$STUB_BARRIER" ]; then
      : > "$STUB_BARRIER/w.$$"
      while [ "$(ls -1 "$STUB_BARRIER" | wc -l | tr -d ' ')" -lt "$STUB_BARRIER_COUNT" ]; do :; done
    fi
    case "$*" in
      *NeonInkAppTests.xctest*)
        printf '%s\\n' "$STUB_APP_OUT"; exit "${{STUB_APP_RC:-0}}" ;;
      *)
        printf '%s\\n' "$STUB_CORE_OUT"; exit "${{STUB_CORE_RC:-0}}" ;;
    esac ;;
  swift:build:*)
    [ -n "$STUB_BUILD_READY" ] && {{ echo $$ > "$STUB_BUILD_READY"; exec sleep 30; }}
    if [ "${{STUB_BUILD_RC:-0}}${{STUB_MK_BUNDLE:-1}}" = 01 ]; then
      mkdir -p "{CORE_BUNDLE.parent}" "{APP_BUNDLE.parent}"
      : > "{CORE_BUNDLE}"
      : > "{APP_BUNDLE}"
    fi
    exit "${{STUB_BUILD_RC:-0}}" ;;
  swift:test:*"--disable-xctest"*)
    [ -n "$STUB_READY" ] && {{ echo $$ > "$STUB_READY"; exec sleep 30; }}
    if [ -n "$STUB_BARRIER" ]; then
      : > "$STUB_BARRIER/w.$$"
      while [ "$(ls -1 "$STUB_BARRIER" | wc -l | tr -d ' ')" -lt "$STUB_BARRIER_COUNT" ]; do :; done
    fi
    printf '%s\\n' "$STUB_ST_OUT"; exit "${{STUB_ST_RC:-0}}" ;;
  swift:test:*) printf 'serial ok\\n'; exit "${{STUB_SERIAL_RC:-0}}" ;;
esac
"""


def _load_test_module():
    spec = importlib.util.spec_from_loader(
        "neonink_test_script",
        importlib.machinery.SourceFileLoader("neonink_test_script", str(SCRIPT_DIR / "test")),
    )
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    with patch.object(sys, "path", [str(SCRIPT_DIR), *sys.path]):
        spec.loader.exec_module(mod)
    return mod


TEST_MOD = _load_test_module()
swift_work = sys.modules["swift_work"]


class HardwareBudgetTests(unittest.TestCase):
    def test_build_plan(self):
        # Logical CPUs, installed GiB and SwiftPM jobs by slot.
        for cpus, gib, jobs in (
            (None, None, (1,)), (1, 64, (1,)), (3, 64, (2,)),
            (6, 24, (2, 2)), (8, 8, (2,)), (8, 16, (4,)), (8, 24, (3, 2)),
            (10, 24, (3, 3)), (12, 64, (4, 4)), (16, 64, (5, 5)),
            (24, 32, (4, 4)), (24, 48, (4, 4, 4)), (24, 64, (4, 4, 4, 4)),
            (32, 128, (5, 4, 4, 4, 4)), (48, 128, (4,) * 8), (48, None, (2,)),
        ):
            with self.subTest(cpus=cpus, gib=gib), patch.dict(os.environ, NEONINK_BUILD_JOBS=""):
                host = swift_work.Hardware(cpus, gib)
                self.assertEqual(host.build_jobs(), jobs)
                self.assertEqual(host.build_jobs(exclusive=True), (sum(jobs),))

    def test_memory_detection_and_fallbacks(self):
        for pages, size, expected in ((4194304, 16384, 64), (2097152, 4096, 8), (-1, -1, None), (0, 4096, None)):
            with patch.object(os, "sysconf", side_effect=[pages, size]):
                self.assertEqual(swift_work.physical_memory_gib(), expected)
        with patch.object(os, "sysconf", side_effect=ValueError):
            self.assertIsNone(swift_work.physical_memory_gib())
        with patch.object(sys, "platform", "darwin"), patch.object(subprocess, "check_output") as probe:
            probe.side_effect = [b"1\n", b"2\n", b"4\n", b"unknown", OSError(), subprocess.TimeoutExpired("sysctl", 1)]
            self.assertEqual([swift_work.memory_pressure() for _ in range(6)], [False, True, True, False, False, False])
        with patch.object(sys, "platform", "linux"), patch.object(subprocess, "check_output") as probe:
            self.assertFalse(swift_work.memory_pressure())
            probe.assert_not_called()

    def test_overrides_must_fit_the_smallest_slot(self):
        host = swift_work.Hardware(8, 24)
        for override, jobs in (("1", (1, 1)), ("2", (2, 2)), ("3", (3,)), ("8", (8,))):
            with patch.dict(os.environ, NEONINK_BUILD_JOBS=override):
                self.assertEqual(host.build_jobs(), jobs)
                self.assertEqual(host.build_jobs(exclusive=True), (int(override),))

    def test_pressure_uses_the_smaller_share_and_rechecks_on_admission(self):
        with tempfile.TemporaryDirectory() as cache, patch.dict(
            os.environ, NEONINK_TOOL_CACHE_DIR=cache, NEONINK_BUILD_JOBS="",
        ), patch.object(swift_work, "hardware", return_value=swift_work.Hardware(8, 24)):
            with patch.object(swift_work, "memory_pressure", side_effect=[True, False]):
                with swift_work.build_slot() as flags:
                    self.assertEqual(flags, ("--jobs", "2"))
                with swift_work.build_slot() as flags:
                    self.assertEqual(flags, ("--jobs", "3"))

    def test_xctest_workers_respect_memory_cpu_and_overrides(self):
        for cpus, gib, pressure, expected in (
            (1, 8, False, 1), (4, 64, False, 3), (8, 8, False, 2), (8, 16, False, 4),
            (12, 64, False, 6), (24, 128, True, 2), (24, None, False, 2),
        ):
            with self.subTest(cpus=cpus, gib=gib), patch.dict(os.environ, NEONINK_TEST_WORKERS=""):
                host = swift_work.Hardware(cpus, gib)
                self.assertEqual(host.test_workers(pressure=pressure), expected)
                os.environ["NEONINK_TEST_WORKERS"] = "7"
                self.assertEqual(host.test_workers(pressure=pressure), 7)
                self.assertEqual(host.test_workers(pressure=pressure, compiling=True), 7)


class LocalCommandsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory()
        base = Path(cls._tmp.name).resolve()
        cls.repo, cls.cwd, cls.bin, cls.xbin, cls.log = (
            base / "repo",
            base / "cwd",
            base / "bin",
            base / "xbin",
            base / "inv.log",
        )
        for d in (cls.repo / "script", cls.cwd, cls.bin, cls.xbin):
            d.mkdir(parents=True)
        for name in ("test", "verify", "build"):
            os.symlink(SCRIPT_DIR / name, cls.repo / "script" / name)
        stub = base / "_stub"
        stub.write_text(STUB, encoding="utf-8")
        stub.chmod(0o755)
        for link in (
            cls.bin / "swift",
            cls.bin / "python3",
            cls.xbin / "xcrun",
            cls.repo / "script" / "format.sh",
        ):
            os.symlink(stub, link)

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    def setUp(self):
        self.log.unlink(missing_ok=True)
        shutil.rmtree(self.repo / ".build", ignore_errors=True)
        shutil.rmtree(self.repo / "Tests", ignore_errors=True)

    def make_bundles(self):
        for rel in (CORE_BUNDLE, APP_BUNDLE):
            (self.repo / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / rel).write_text("", encoding="utf-8")

    def make_test_sources(self):
        for target, suites in (
            ("NeonInkTests", ("AlphaTests", "BetaTests", "GammaTests", "DeltaTests")),
            ("NeonInkAppTests", ("OneTests", "TwoTests", "ThreeTests")),
        ):
            tdir = self.repo / "Tests" / target
            tdir.mkdir(parents=True, exist_ok=True)
            for suite in suites:
                (tdir / f"{suite}.swift").write_text(
                    f"final class {suite}: XCTestCase {{\n    func testExample() {{}}\n}}\n",
                    encoding="utf-8",
                )

    def make_env(self, with_xcrun=True, **extra):
        real_py_dir = str(Path(sys.executable).resolve().parent)
        path = (
            f"{self.bin}:{self.xbin}:{real_py_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"
            if with_xcrun
            else f"{self.bin}:{real_py_dir}:/bin"
        )
        env = {
            **os.environ,
            "PATH": path,
            "NEONINK_BUILD_JOBS": "3",
            "NEONINK_TOOL_CACHE_DIR": str(self.repo.parent / "cache"),
            "STUB_LOG": str(self.log),
            "STUB_BARRIER": "",
            "STUB_BARRIER_COUNT": "0",
            "STUB_READY": "",
            "STUB_APP_OUT": (
                "Test Suite 'NeonInkAppTests.xctest' passed\n"
                "Executed 7 tests, with 1 test skipped and 0 failures"
            ),
            "STUB_CORE_OUT": "Test Suite 'NeonInkTests.xctest' passed\nExecuted 12 tests, with 0 failures",
            "STUB_ST_OUT": "Test run with 4 tests in 1 suite passed after 0.01 seconds.",
        }
        env.pop("NEONINK_TEST_WORKERS", None)
        env.update({k: str(v) for k, v in extra.items()})
        return env

    def run_cmd(self, name, *args, with_xcrun=True, **extra):
        # Invoke script/test directly with the real interpreter when PATH puts stub python3 first.
        cmd = (
            [sys.executable, str(self.repo / "script" / name), *args]
            if name in ("test", "build")
            else [str(self.repo / "script" / name), *args]
        )
        return subprocess.run(
            cmd,
            cwd=self.cwd,
            env=self.make_env(with_xcrun, **extra),
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )

    def invs(self):
        return (
            [tuple(l.split("\t", 2)) for l in self.log.read_text(encoding="utf-8").splitlines()]
            if self.log.exists()
            else []
        )

    def test_help_and_unknown_args(self):
        rt, rv = self.run_cmd("test", "--help"), self.run_cmd("verify", "--help")
        self.assertEqual(
            (rt.returncode, "--serial" in rt.stdout, "--skip-build" in rt.stdout, "--workers" in rt.stdout),
            (0, True, True, True),
        )
        self.assertEqual(
            (rv.returncode, "script/format.sh --lint" in rv.stdout, "script/test" in rv.stdout),
            (0, True, True),
        )
        self.assertEqual(
            (
                self.run_cmd("test", "--bad").returncode,
                self.run_cmd("test", "--workers", "0").returncode,
                self.run_cmd("verify", "--bad").returncode,
            ),
            (2, 2, 2),
        )

    def test_show_budget_skips_build(self):
        result = self.run_cmd("build", "--show-budget", NEONINK_BUILD_JOBS=128, NEONINK_TEST_WORKERS=7)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Physical memory:", result.stdout)
        self.assertIn("Concurrent builds: 1", result.stdout)
        self.assertIn("SwiftPM jobs per build: 128", result.stdout)
        self.assertIn("XCTest workers: 7", result.stdout)
        self.assertFalse(self.invs())

    def test_build_job_override(self):
        for bad in ("0", "-2", "many"):
            result = self.run_cmd("build", NEONINK_BUILD_JOBS=bad)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("NEONINK_BUILD_JOBS", result.stderr)
        self.assertFalse(self.invs())
        result = self.run_cmd("build", "--target", "NeonInkKit", NEONINK_BUILD_JOBS=2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.invs(), [
            (str(self.repo), "swift", "build --jobs 2 -Xswiftc -warnings-as-errors --target NeonInkKit"),
        ])
        for flags in (["--jobs", "5"], ["--jobs=5"], ["-j", "5"], ["-j=5"]):
            result = self.run_cmd("build", *flags)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.invs()[-1][2], "build -Xswiftc -warnings-as-errors " + " ".join(flags))
        result = self.run_cmd("build", "-Xswiftc", "-j", "-Xswiftc", "2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.invs()[-1][2], "build --jobs 3 -Xswiftc -warnings-as-errors -Xswiftc -j -Xswiftc 2")

    def test_agent_invocations_give_swiftpm_stable_manifest_inputs(self):
        env_log = self.repo.parent / "swift-env.log"
        for run in ("first", "second"):
            result = self.run_cmd(
                "test", CODEX_TOOL_CALL_ID=run, DEVELOPER_DIR="/custom/toolchain", STUB_ENV_LOG=env_log,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(env_log.read_text().splitlines(), [
            "build unset /custom/toolchain", "test unset /custom/toolchain",
        ] * 2)

    def launch_helper(self, name, *args, hold=False, jobs="", cpus=12, gib=64, pressure=False, stdout=subprocess.DEVNULL):
        root = self.repo.parent / name
        (root / "script").mkdir(parents=True, exist_ok=True)
        script = root / "script" / args[0]
        if not script.exists():
            script.symlink_to(SCRIPT_DIR / args[0])
        ready = root / "ready.fifo"
        if hold:
            os.mkfifo(ready)
            self.addCleanup(ready.unlink, missing_ok=True)
            fd = os.open(ready, os.O_RDWR)
            self.addCleanup(os.close, fd)
        # Simulate hardware and memory pressure. Exercise real helpers
        # and file locks across processes with a stub Swift compiler.
        runner = f"""
import os, runpy, sys
os.cpu_count = lambda: {cpus}
sys.argv = sys.argv[1:]
sys.path.insert(0, os.path.dirname(os.path.realpath(sys.argv[0])))
import swift_work
swift_work.physical_memory_gib = lambda: {gib}
swift_work.memory_pressure = lambda: {pressure}
runpy.run_path(sys.argv[0], run_name="__main__")
"""
        proc = subprocess.Popen(
            [sys.executable, "-c", runner, str(script), *args[1:]], cwd=self.cwd,
            env=self.make_env(NEONINK_BUILD_JOBS=jobs, STUB_BUILD_READY=ready if hold else ""),
            stdout=stdout, stderr=subprocess.PIPE,
        )
        self.addCleanup(proc.stderr.close)
        self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)) if proc.poll() is None else None)
        return (proc, fd) if hold else proc

    def build_started(self, fd):
        self.assertTrue(select.select([fd], [], [], 5)[0], "Build did not start")
        return int(os.read(fd, 256))

    def assert_waiting(self, proc, label=b"build slot"):
        self.assertTrue(select.select([proc.stderr], [], [], 5)[0], "Missing wait message")
        message = proc.stderr.readline()
        self.assertIn(b"Waiting for", message)
        self.assertIn(label, message)

    def stop_build(self, proc, pid):
        proc.terminate()
        self.assertEqual(proc.wait(timeout=5), 143)
        self.assertRaises(ProcessLookupError, os.kill, pid, 0)

    def test_two_builds_overlap_and_third_takes_first_free_slot(self):
        first, fd = self.launch_helper("repo", "test", hold=True)
        first_pid = self.build_started(fd)
        same = self.launch_helper("repo", "test", "--serial", "--skip-build")
        self.assert_waiting(same, b"this checkout")
        second, fd = self.launch_helper("second checkout", "build", hold=True)
        second_pid = self.build_started(fd)
        third = self.launch_helper("third", "build")
        self.assert_waiting(third)
        self.assertEqual([args for _, _, args in self.invs()], [
            BUILD_ARGS.replace("--jobs 3", "--jobs 4"), "build --jobs 4 -Xswiftc -warnings-as-errors",
        ])
        self.stop_build(second, second_pid)
        self.assertEqual(third.wait(timeout=5), 0)
        self.assertIsNone(first.poll())
        self.assertIsNone(same.poll())
        self.stop_build(first, first_pid)
        self.assertEqual(same.wait(timeout=5), 0)
        self.assertEqual(self.invs()[-1], (str(self.repo), "swift", "test --skip-build"))

    def test_larger_mac_admits_four_and_reuses_any_free_slot(self):
        builds = []
        for i in range(4):
            proc, fd = self.launch_helper(f"large-{i}", "build", cpus=24, hold=True)
            builds.append((proc, self.build_started(fd)))
        fifth = self.launch_helper("large-queued", "build", cpus=24)
        self.assert_waiting(fifth)
        self.assertEqual(len(self.invs()), 4)
        self.stop_build(*builds.pop(2))
        self.assertEqual(fifth.wait(timeout=5), 0)
        self.assertEqual([args for _, _, args in self.invs()], ["build --jobs 4 -Xswiftc -warnings-as-errors"] * 5)
        for proc, pid in builds:
            self.assertIsNone(proc.poll())
            self.stop_build(proc, pid)

    def test_full_suite_leaves_room_for_another_checkout_building(self):
        self.make_bundles()
        self.make_test_sources()

        def run_suite():
            with tempfile.TemporaryFile() as log:
                proc = self.launch_helper("repo", "test", "--skip-build", stdout=log)
                self.assertEqual(proc.wait(timeout=5), 0)
                log.seek(0)
                return log.read()

        build, fd = self.launch_helper("busy-compiler", "build", hold=True)
        pid = self.build_started(fd)
        self.assertIn(b"max 4 active", run_suite())
        self.stop_build(build, pid)
        self.assertIn(b"max 6 active", run_suite())

    def test_odd_budget_follows_the_acquired_slot(self):
        first, fd = self.launch_helper("odd-first", "build", cpus=8, gib=24, hold=True)
        pid = self.build_started(fd)
        second, fd = self.launch_helper("odd-second", "test", cpus=8, gib=24, hold=True)
        other_pid = self.build_started(fd)
        self.stop_build(first, pid)
        third = self.launch_helper("odd-third", "build", cpus=8, gib=24)
        self.assertEqual(third.wait(timeout=5), 0)
        self.assertEqual([cmd for _, _, cmd in self.invs()], [
            "build --jobs 3 -Xswiftc -warnings-as-errors",
            BUILD_ARGS.replace("--jobs 3", "--jobs 2"),
            "build --jobs 3 -Xswiftc -warnings-as-errors",
        ])
        self.stop_build(second, other_pid)

    def test_memory_pressure_drains_active_builds_and_normal_concurrency_resumes(self):
        def start(name):
            proc, fd = self.launch_helper(name, "build", cpus=24, hold=True)
            return proc, self.build_started(fd)

        first, second = start("busy-first"), start("busy-second")
        under_pressure, fd = self.launch_helper("busy-next", "build", cpus=24, hold=True, pressure=True)
        self.assert_waiting(under_pressure)
        later, later_fd = self.launch_helper("busy-later", "build", cpus=24, hold=True)
        self.assert_waiting(later, b"build queue")
        self.stop_build(*first)
        self.stop_build(*second)
        pid = self.build_started(fd)
        self.assertEqual(len(self.invs()), 3)
        self.stop_build(under_pressure, pid)
        later_pid = self.build_started(later_fd)
        another = start("busy-recovered")
        self.stop_build(later, later_pid)
        self.stop_build(*another)

    def test_exclusive_build_drains_both_slots_and_blocks_new_arrivals(self):
        for prefix, jobs, args in (("env", "8", []), ("flag", "", ["-j", "6"])):
            first, fd = self.launch_helper(prefix + "-first", "build", jobs="3", hold=True)
            pid = self.build_started(fd)
            second, other_fd = self.launch_helper(prefix + "-second", "build", hold=True)
            other_pid = self.build_started(other_fd)
            wide, wide_fd = self.launch_helper(prefix + "-wide", "build", *args, jobs=jobs, hold=True)
            self.assert_waiting(wide)
            later = self.launch_helper(prefix + "-later", "build")
            self.assert_waiting(later, b"build queue")
            self.stop_build(first, pid)
            self.stop_build(second, other_pid)
            wide_pid = self.build_started(wide_fd)
            self.assertIsNone(later.poll())
            self.stop_build(wide, wide_pid)
            self.assertEqual(later.wait(timeout=5), 0)
            self.assertEqual(
                [Path(root).name for root, _, _ in self.invs()[-4:]],
                [f"{prefix}-{name}" for name in ("first", "second", "wide", "later")],
            )

    def test_small_runner_keeps_one_build(self):
        for cpus, gib in ((3, 64), (12, 8)):
            first, fd = self.launch_helper(f"small-first-{cpus}", "build", cpus=cpus, gib=gib, hold=True)
            pid = self.build_started(fd)
            other = self.launch_helper(f"small-second-{cpus}", "build", cpus=cpus, gib=gib)
            self.assert_waiting(other)
            self.stop_build(first, pid)
            self.assertEqual(other.wait(timeout=5), 0)
            expected = "build --jobs 2 -Xswiftc -warnings-as-errors"
            self.assertEqual([args for _, _, args in self.invs()[-2:]], [expected] * 2)

    def test_old_exclusive_lock_and_cancelled_waiter(self):
        cache = self.repo.parent / "cache"
        cache.mkdir(exist_ok=True)
        with (cache / "swift-build.lock").open("a") as legacy:
            fcntl.flock(legacy, fcntl.LOCK_EX)
            waiting = self.launch_helper("cancelled", "build")
            self.assert_waiting(waiting)
            waiting.terminate()
            self.assertEqual(waiting.wait(timeout=5), -signal.SIGTERM)
            successor = self.launch_helper("successor", "build")
            self.assert_waiting(successor)
            self.assertFalse(self.invs())
        self.assertEqual(successor.wait(timeout=5), 0)
        self.assertEqual(len(self.invs()), 1)

    def test_sharded_split_covers_all_suites_and_runs_swift_testing_once(self):
        self.make_test_sources()
        barrier = self.log.parent / "barrier"
        barrier.mkdir()
        self.addCleanup(shutil.rmtree, barrier, ignore_errors=True)
        res = self.run_cmd("test", "--workers", "4", STUB_BARRIER=barrier, STUB_BARRIER_COUNT=5)
        self.assertEqual(res.returncode, 0, res.stderr)
        inv = self.invs()
        self.assertEqual(inv[0], (str(self.repo), "swift", BUILD_ARGS))
        xctest_calls = [args for _, tool, args in inv[1:] if tool == "xcrun"]
        st_calls = [args for _, tool, args in inv[1:] if tool == "swift"]
        self.assertEqual(len(xctest_calls), 4)
        self.assertEqual(st_calls, ["test --skip-build --disable-xctest"])

        seen_suites = []
        for call in xctest_calls:
            parts = call.split()
            self.assertEqual(parts[:2], ["xctest", "-XCTest"])
            seen_suites.extend(parts[2].split(","))
        self.assertEqual(
            sorted(seen_suites),
            [
                "NeonInkAppTests.OneTests",
                "NeonInkAppTests.ThreeTests",
                "NeonInkAppTests.TwoTests",
                "NeonInkTests.AlphaTests",
                "NeonInkTests.BetaTests",
                "NeonInkTests.DeltaTests",
                "NeonInkTests.GammaTests",
            ],
        )
        self.assertIn("PASS NeonInkTests (24 tests across 2 shards", res.stdout)
        self.assertIn("PASS NeonInkAppTests (14 tests, 2 skipped across 2 shards", res.stdout)
        self.assertIn("PASS Swift Testing (4 tests", res.stdout)

    def test_suite_discovery_handles_subclasses_package_and_unsafe_fallbacks(self):
        tdir = self.repo / "Tests" / "NeonInkTests"
        tdir.mkdir(parents=True)
        (tdir / "Base.swift").write_text("class SharedBase: XCTestCase {}\n", encoding="utf-8")
        (tdir / "Child.swift").write_text(
            "package final class ChildTests: SharedBase {\n    func testOne() {}\n}\n", encoding="utf-8"
        )
        self.assertIsNone(TEST_MOD.discover_xctest_suites(self.repo / "Tests", "NeonInkTests"))
        (tdir / "Base.swift").write_text("class SharedBase: XCTestCase {\n    func testShared() {}\n}\n", encoding="utf-8")
        suites = TEST_MOD.discover_xctest_suites(self.repo / "Tests", "NeonInkTests")
        self.assertIsNotNone(suites)
        self.assertEqual([s for s, _ in suites], ["NeonInkTests.ChildTests", "NeonInkTests.SharedBase"])

        # @objc renamed, nested, or generic XCTestCase declarations trigger safe fallback.
        for name, body in (
            ("Renamed.swift", "@objc(CustomName)\nfinal class RenamedTests: XCTestCase {}\n"),
            ("Nested.swift", "enum Outer {\n    final class NestedTests: XCTestCase {}\n}\n"),
            ("Generic.swift", "final class GenericTests<T>: XCTestCase {}\n"),
        ):
            extra = tdir / name
            extra.write_text(body, encoding="utf-8")
            try:
                self.assertIsNone(TEST_MOD.discover_xctest_suites(self.repo / "Tests", "NeonInkTests"), name)
            finally:
                extra.unlink()

    def test_missing_filtered_summary_fails_even_when_xctest_exits_successfully(self):
        self.make_bundles()
        self.make_test_sources()
        res = self.run_cmd("test", "--skip-build", "--workers", "4", STUB_CORE_OUT="Test Suite started")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("missing XCTest summary", res.stderr)
        self.assertNotIn("PASS NeonInkTests", res.stdout)

    def test_empty_filtered_shard_fails_even_when_xctest_exits_successfully(self):
        self.make_bundles()
        self.make_test_sources()
        res = self.run_cmd(
            "test", "--skip-build", "--workers", "4",
            STUB_CORE_OUT="Executed 0 tests, with 0 failures (0 unexpected) in 0.000 seconds",
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("selected no tests", res.stderr)
        self.assertIn("NeonInkTests.AlphaTests", res.stderr)
        self.assertNotIn("PASS NeonInkTests", res.stdout)
        self.assertIn("PASS NeonInkAppTests", res.stdout)

    def test_short_bundles_do_not_reserve_a_worker_for_the_whole_run(self):
        weights = [("App", 55.0), ("Kit", 1.5), ("Core", 31.0)]
        self.assertEqual(TEST_MOD.allocate_shards(weights, 6), {"App": 4, "Kit": 1, "Core": 2})
        self.assertEqual(TEST_MOD.allocate_shards(weights, 1), {"App": 1, "Kit": 1, "Core": 1})
        self.assertEqual(TEST_MOD.allocate_shards([], 6), {})

    def make_small_kit_bundle(self):
        kit = self.repo / ".build/debug/NeonInkKitTests.xctest/Contents/MacOS/NeonInkKitTests"
        kit.parent.mkdir(parents=True)
        kit.touch()
        source = self.repo / "Tests/NeonInkKitTests/KitTests.swift"
        source.parent.mkdir()
        source.write_text("final class KitTests: XCTestCase { func testOne() {} }\n")

    def test_queued_bundle_runs_once_with_the_same_worker_limit(self):
        self.make_bundles()
        self.make_test_sources()
        self.make_small_kit_bundle()
        res = self.run_cmd("test", "--skip-build", "--workers", "4")
        self.assertEqual(res.returncode, 0, res.stderr)
        calls = [args for _, tool, args in self.invs() if tool == "xcrun"]
        self.assertEqual(len(calls), 5)
        self.assertEqual(sum("NeonInkKitTests.xctest" in cmd for cmd in calls), 1)
        self.assertIn("5 XCTest shard(s) (max 4 active)", res.stdout)

    def test_workers_one_caps_active_xctest_concurrency(self):
        self.make_bundles()
        self.make_test_sources()
        res = self.run_cmd("test", "--skip-build", "--workers", "1")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("max 1 active", res.stdout)
        xctest_calls = [args for _, tool, args in self.invs() if tool == "xcrun"]
        self.assertEqual(len(xctest_calls), 2)
        self.assertTrue(all(cmd.startswith("xctest -XCTest ") for cmd in xctest_calls))
        self.assertEqual(sum("--disable-xctest" in args for _, _, args in self.invs()), 1)

    def test_unknown_or_swift_testing_only_bundle_uses_one_swiftpm_pass(self):
        self.make_bundles()
        self.make_test_sources()
        target = self.repo / "Tests/NeonInkTests"
        shutil.rmtree(target)
        target.mkdir()
        for source in ("@Test func smoke() {}", "@objc(Renamed) final class Tests: XCTestCase {}"):
            self.log.unlink(missing_ok=True)
            (target / "Tests.swift").write_text(source)
            res = self.run_cmd("test", "--skip-build")
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(self.invs(), [(str(self.repo), "swift", "test --skip-build")])

    def test_failures_wait_for_all_workers_and_show_errors(self):
        self.make_bundles()
        self.make_test_sources()
        for core_rc, app_rc, st_rc, want_rc in ((1, 0, 0, 1), (0, 2, 0, 2), (0, 0, 3, 3)):
            self.log.unlink(missing_ok=True)
            res = self.run_cmd(
                "test",
                "--skip-build",
                "--workers",
                "2",
                STUB_CORE_RC=core_rc,
                STUB_APP_RC=app_rc,
                STUB_ST_RC=st_rc,
                STUB_CORE_OUT="core boom" if core_rc else "Executed 1 test, with 0 failures",
                STUB_APP_OUT="app boom" if app_rc else "Executed 1 test, with 0 failures",
                STUB_ST_OUT="st boom",
            )
            self.assertEqual((res.returncode, len(self.invs())), (want_rc, 3))
            if core_rc:
                self.assertIn("core boom", res.stderr)
            if app_rc:
                self.assertIn("app boom", res.stderr)
            if st_rc:
                self.assertIn("st boom", res.stderr)

    def test_build_failure_stops_before_tests(self):
        self.assertEqual(
            (self.run_cmd("test", STUB_BUILD_RC=1).returncode, self.invs()),
            (1, [(str(self.repo), "swift", BUILD_ARGS)]),
        )

    def test_serial_skip_build_and_fallbacks(self):
        build, serial = (str(self.repo), "swift", BUILD_ARGS), (str(self.repo), "swift", "test --skip-build")
        self.assertEqual((self.run_cmd("test", "--serial").returncode, self.invs()), (0, [build, serial]))
        self.log.unlink()
        self.assertEqual(
            (self.run_cmd("test", "--skip-build", "--serial").returncode, self.invs()), (0, [serial])
        )

        # Missing bundle or missing xcrun falls back to serial swift test --skip-build.
        for args, kw in (((), {"STUB_MK_BUNDLE": 0}), (("--skip-build",), {"with_xcrun": False})):
            self.setUp()
            if "--skip-build" in args:
                self.make_bundles()
            res = self.run_cmd("test", *args, **kw)
            self.assertEqual(
                (res.returncode, "falling back" in res.stderr, self.invs()),
                (0, True, [serial] if "--skip-build" in args else [build, serial]),
            )

        # Uncompiled test target directory under Tests/ also falls back safely to serial.
        self.setUp()
        self.make_bundles()
        self.make_test_sources()
        extra_dir = self.repo / "Tests" / "ExtraTests"
        extra_dir.mkdir(parents=True)
        (extra_dir / "Extra.swift").write_text("final class Extra: XCTestCase {}\n", encoding="utf-8")
        res = self.run_cmd("test", "--skip-build")
        self.assertEqual((res.returncode, "falling back" in res.stderr, self.invs()), (0, True, [serial]))

    def test_nested_signal_during_child_snapshot_preserves_first_exit_code(self):
        # Bound the test even if the handler deadlocks. Interrupt list(active)
        # while the main thread still owns the child registry lock.
        probe = """
import signal
from unittest.mock import patch
from test_local_commands import TEST_MOD

def snapshot(items):
    del TEST_MOD.list
    signal.raise_signal(signal.SIGTERM)
    return list(items)

def interrupt(*args):
    TEST_MOD.list = snapshot
    signal.raise_signal(signal.SIGINT)
    return []

with patch.object(TEST_MOD, "ThreadPoolExecutor") as pool:
    pool.return_value.__enter__.return_value.map.side_effect = interrupt
    raise SystemExit(TEST_MOD.run_jobs([None], None, 1))
"""
        result = subprocess.run([sys.executable, "-B", "-c", probe], cwd=SCRIPT_DIR, timeout=5)
        self.assertEqual(result.returncode, 130)

    def test_sigterm_stops_concurrent_runners(self):
        fifo = self.log.parent / "ready.fifo"
        os.mkfifo(fifo)
        self.addCleanup(fifo.unlink, missing_ok=True)
        self.make_bundles()
        self.make_test_sources()
        self.make_small_kit_bundle()
        fd = os.open(fifo, os.O_RDWR)
        self.addCleanup(os.close, fd)
        proc = subprocess.Popen(
            [sys.executable, str(self.repo / "script" / "test"), "--skip-build", "--workers", "4"],
            cwd=self.cwd,
            env=self.make_env(STUB_READY=fifo),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        self.addCleanup(lambda: (proc.kill(), proc.wait()) if proc.poll() is None else None)
        pids = []
        # 4 XCTest shards + 1 Swift Testing runner = 5 concurrent child processes.
        while len(pids) < 5:
            self.assertTrue(select.select([fd], [], [], 5)[0], "Runners did not start")
            pids.extend(int(pid) for pid in os.read(fd, 256).splitlines())
        # A different checkout can build while these workers run, but must
        # wait before starting a second full suite.
        other = self.repo.parent / "overlap"
        (other / "script").mkdir(parents=True)
        os.symlink(SCRIPT_DIR / "test", other / "script/test")
        waiting = subprocess.Popen(
            [sys.executable, str(other / "script/test"), "--serial"], cwd=self.cwd,
            env=self.make_env(), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )
        self.addCleanup(waiting.stderr.close)
        self.addCleanup(lambda: (waiting.kill(), waiting.wait()) if waiting.poll() is None else None)
        self.assertTrue(select.select([waiting.stderr], [], [], 5)[0])
        self.assertIn(b"test slot", waiting.stderr.readline())
        self.assertEqual(self.invs()[-1], (str(other), "swift", BUILD_ARGS))
        proc.send_signal(signal.SIGTERM)
        self.assertEqual(proc.wait(timeout=5), 143)
        # The fifth shard must remain queued and never launch on cancellation.
        self.assertEqual(sum(tool == "xcrun" for _, tool, _ in self.invs()), 4)
        for pid in pids:
            self.assertRaises(ProcessLookupError, os.kill, pid, 0)
        self.assertEqual(waiting.wait(timeout=5), 0)
        self.assertEqual(self.invs()[-1], (str(other), "swift", "test --skip-build"))

    def test_verify_order_single_build_and_fail_fast(self):
        # Verify runs script/test (which calls swift build + concurrent runners) using real python3 for script/test.
        # Stub script/test directly here so verify's own ordering and fail-fast contract stays isolated.
        test_link = self.repo / "script" / "test"
        test_link.unlink()
        test_stub = self.repo / "script" / "test"
        test_stub.write_text(
            '#!/bin/sh\nprintf "%s\\t%s\\t%s\\n" "$PWD" "test" "$*" >> "$STUB_LOG"\nexit "${STUB_TEST_RC:-0}"\n',
            encoding="utf-8",
        )
        test_stub.chmod(0o755)
        self.addCleanup(lambda: (test_stub.unlink(missing_ok=True), os.symlink(SCRIPT_DIR / "test", test_link)))

        self.assertEqual(
            (self.run_cmd("verify").returncode, self.invs()),
            (
                0,
                [
                    (str(self.repo), "format.sh", "--lint"),
                    (str(self.repo), "test", ""),
                    (str(self.repo), "python3", "-B -m unittest discover -s script"),
                ],
            ),
        )
        self.log.unlink()
        self.assertEqual(
            (self.run_cmd("verify", "--serial").returncode, self.invs()[1]),
            (0, (str(self.repo), "test", "--serial")),
        )
        for step, key, rc in ((1, "STUB_FMT_RC", 2), (2, "STUB_TEST_RC", 3), (3, "STUB_PY_RC", 4)):
            self.log.unlink()
            self.assertEqual((self.run_cmd("verify", **{key: rc}).returncode, len(self.invs())), (rc, step))

    def test_format_uses_shared_cache_or_local_fallback(self):
        version = "0.64.8"
        fmt_repo = self.repo.parent / "fmt_repo"
        (fmt_repo / "script").mkdir(parents=True, exist_ok=True)
        shutil.copy2(SCRIPT_DIR / "format.sh", fmt_repo / "script" / "format.sh")
        (fmt_repo / "script" / "format.sh").chmod(0o755)

        cache_dir = self.repo.parent / "shared_cache"
        cached_bin = cache_dir / f"swiftformat-{version}" / "swiftformat"
        cached_bin.parent.mkdir(parents=True, exist_ok=True)
        cached_bin.write_text('#!/bin/sh\nprintf "cached:%s:%s\\n" "$PWD" "$*"\n', encoding="utf-8")
        cached_bin.chmod(0o755)

        env = {**os.environ, "NEONINK_TOOL_CACHE_DIR": str(cache_dir)}
        res = subprocess.run(
            [str(fmt_repo / "script" / "format.sh"), "--lint"],
            cwd=self.cwd,
            env=env,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), f"cached:{fmt_repo}:. --lint")

        # Falls back to an already-installed local .build/tools binary when shared cache is empty.
        empty_cache = self.repo.parent / "empty_cache"
        local_bin = fmt_repo / ".build" / "tools" / f"swiftformat-{version}" / "swiftformat"
        local_bin.parent.mkdir(parents=True, exist_ok=True)
        local_bin.write_text('#!/bin/sh\nprintf "local:%s:%s\\n" "$PWD" "$*"\n', encoding="utf-8")
        local_bin.chmod(0o755)
        res2 = subprocess.run(
            [str(fmt_repo / "script" / "format.sh"), "--lint"],
            cwd=self.cwd,
            env={**os.environ, "NEONINK_TOOL_CACHE_DIR": str(empty_cache)},
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        self.assertEqual(res2.returncode, 0, res2.stderr)
        self.assertEqual(res2.stdout.strip(), f"local:{fmt_repo}:. --lint")

        # `stdin` passthrough omits the leading `.` so pre-commit can lint staged blobs.
        res3 = subprocess.run(
            [str(fmt_repo / "script" / "format.sh"), "stdin", "--stdinpath", "Sources/A.swift", "--lint"],
            cwd=self.cwd,
            env=env,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        self.assertEqual(res3.returncode, 0, res3.stderr)
        self.assertEqual(res3.stdout.strip(), f"cached:{fmt_repo}:stdin --stdinpath Sources/A.swift --lint")

        focused = subprocess.run(
            [str(fmt_repo / "script/format.sh"), "--files", "Sources/One file.swift", "--lint"],
            cwd=self.cwd, env=env, capture_output=True, text=True, check=True,
        )
        self.assertEqual(
            focused.stdout.strip(),
            f"cached:{fmt_repo}:Sources/One file.swift --lint --config {fmt_repo}/.swiftformat",
        )

        comma = subprocess.run(
            [str(fmt_repo / "script/format.sh"), "--files", "Sources/One,two.swift"],
            cwd=self.cwd, env=env, capture_output=True, text=True,
        )
        self.assertEqual(comma.returncode, 2)
        self.assertIn("commas", comma.stderr)
