"""Fast stubbed tests for script/test and script/verify."""

import os
import select
import shutil
import signal
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
BUILD_ARGS = "build --build-tests -Xswiftc -warnings-as-errors"
BUNDLE_BIN = Path(".build/debug/NeonInkAppTests.xctest/Contents/MacOS/NeonInkAppTests")
STUB = f"""#!/bin/sh
t="${{0##*/}}"; printf '%s\\t%s\\t%s\\n' "$PWD" "$t" "$*" >> "$STUB_LOG"
case "$t:$1:$*" in
  format.sh:*) exit "${{STUB_FMT_RC:-0}}" ;;
  python3:*) exit "${{STUB_PY_RC:-0}}" ;;
  xcrun:*)
    [ -n "$STUB_READY" ] && {{ echo $$ > "$STUB_READY"; exec sleep 30; }}
    [ -n "$STUB_SYNC" ] && echo ok > "$STUB_SYNC"
    printf '%s\\n' "$STUB_APP_OUT"; exit "${{STUB_APP_RC:-0}}" ;;
  swift:build:*)
    [ "${{STUB_BUILD_RC:-0}}${{STUB_MK_BUNDLE:-1}}" = 01 ] && {{ mkdir -p "{BUNDLE_BIN.parent}"; : > "{BUNDLE_BIN}"; }}
    exit "${{STUB_BUILD_RC:-0}}" ;;
  swift:test:*"--skip NeonInkAppTests"*)
    [ -n "$STUB_READY" ] && {{ echo $$ > "$STUB_READY"; exec sleep 30; }}
    [ -n "$STUB_SYNC" ] && read _ < "$STUB_SYNC"
    printf '%s\\n' "$STUB_CORE_OUT"; exit "${{STUB_CORE_RC:-0}}" ;;
  swift:test:*) printf 'serial ok\\n'; exit "${{STUB_SERIAL_RC:-0}}" ;;
esac
"""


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
        for name in ("test", "verify"):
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

    def make_bundle(self):
        (self.repo / BUNDLE_BIN).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / BUNDLE_BIN).write_text("", encoding="utf-8")

    def make_env(self, with_xcrun=True, **extra):
        path = (
            f"{self.bin}:{self.xbin}:{os.environ.get('PATH', '/usr/bin:/bin')}"
            if with_xcrun
            else f"{self.bin}:/bin"
        )
        return {
            **os.environ,
            "PATH": path,
            "STUB_LOG": str(self.log),
            "STUB_SYNC": "",
            "STUB_READY": "",
            "STUB_APP_OUT": "Test Suite 'NeonInkAppTests.xctest' passed\nExecuted 7 tests, with 0 failures",
            "STUB_CORE_OUT": "Test Suite 'NeonInkTests' passed\nExecuted 12 tests, with 0 failures\nTest run with 4 tests passed",
            **{k: str(v) for k, v in extra.items()},
        }

    def run_cmd(self, name, *args, with_xcrun=True, **extra):
        return subprocess.run(
            [str(self.repo / "script" / name), *args],
            cwd=self.cwd,
            env=self.make_env(with_xcrun, **extra),
            capture_output=True,
            text=True,
            timeout=5,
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
            (rt.returncode, "--serial" in rt.stdout, "--skip-build" in rt.stdout), (0, True, True)
        )
        self.assertEqual(
            (rv.returncode, "script/format.sh --lint" in rv.stdout, "script/test --serial" in rv.stdout),
            (0, True, True),
        )
        self.assertEqual(
            (self.run_cmd("test", "--bad").returncode, self.run_cmd("verify", "--bad").returncode), (2, 2)
        )

    def test_default_concurrent_split_and_pass_audit(self):
        fifo = self.log.parent / "sync.fifo"
        os.mkfifo(fifo)
        self.addCleanup(fifo.unlink, missing_ok=True)
        res = self.run_cmd(
            "test",
            STUB_SYNC=fifo,
            STUB_APP_OUT="Test Case 'x' passed\nTest Suite 'NeonInkAppTests.xctest' passed\nExecuted 7 tests",
        )
        self.assertEqual((res.returncode, self.invs()[0]), (0, (str(self.repo), "swift", BUILD_ARGS)))
        self.assertEqual(
            set(self.invs()[1:]),
            {
                (str(self.repo), "xcrun", "xctest .build/debug/NeonInkAppTests.xctest"),
                (str(self.repo), "swift", "test --skip-build --skip NeonInkAppTests"),
            },
        )
        for tok in (
            "NeonInkAppTests.xctest",
            "Executed 7 tests",
            "NeonInkTests",
            "Executed 12 tests",
            "Test run with 4 tests",
        ):
            self.assertIn(tok, res.stdout)
        self.assertNotIn("Test Case 'x'", res.stdout)

    def test_failures_wait_for_both_and_show_errors(self):
        self.make_bundle()
        for app_rc, core_rc, want_rc in ((1, 0, 1), (0, 2, 2), (1, 3, 1)):
            self.log.unlink(missing_ok=True)
            res = self.run_cmd(
                "test",
                "--skip-build",
                STUB_APP_RC=app_rc,
                STUB_CORE_RC=core_rc,
                STUB_APP_OUT="app boom",
                STUB_CORE_OUT="core boom",
            )
            self.assertEqual((res.returncode, len(self.invs())), (want_rc, 2))
            self.assertIn("app boom", res.stderr if app_rc else res.stdout)
            self.assertIn("core boom", res.stderr if core_rc else res.stdout)

    def test_build_failure_stops_before_tests(self):
        self.assertEqual(
            (self.run_cmd("test", STUB_BUILD_RC=1).returncode, self.invs()),
            (1, [(str(self.repo), "swift", BUILD_ARGS)]),
        )

    def test_serial_skip_build_and_fallbacks(self):
        build, serial = (str(self.repo), "swift", BUILD_ARGS), (str(self.repo), "swift", "test --skip-build")
        self.assertEqual((self.run_cmd("test", "--serial").returncode, self.invs()), (0, [build, serial]))
        self.log.unlink()
        self.assertEqual((self.run_cmd("test", "--skip-build").returncode, len(self.invs())), (0, 2))
        self.log.unlink()
        self.assertEqual(
            (self.run_cmd("test", "--skip-build", "--serial").returncode, self.invs()), (0, [serial])
        )
        for args, kw in (((), {"STUB_MK_BUNDLE": 0}), (("--skip-build",), {"with_xcrun": False})):
            self.setUp()
            if "--skip-build" in args:
                self.make_bundle()
            res = self.run_cmd("test", *args, **kw)
            self.assertEqual(
                (res.returncode, "falling back" in res.stderr, self.invs()),
                (0, True, [serial] if "--skip-build" in args else [build, serial]),
            )

    def test_sigterm_stops_concurrent_runners(self):
        fifo = self.log.parent / "ready.fifo"
        os.mkfifo(fifo)
        self.addCleanup(fifo.unlink, missing_ok=True)
        self.make_bundle()
        fd = os.open(fifo, os.O_RDWR)
        self.addCleanup(os.close, fd)
        proc = subprocess.Popen(
            [str(self.repo / "script" / "test"), "--skip-build"],
            cwd=self.cwd,
            env=self.make_env(STUB_READY=fifo),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        self.addCleanup(lambda: (proc.kill(), proc.wait()) if proc.poll() is None else None)
        pids = []
        # Bound startup too, so a runner failing before writing its PID cannot hang CI.
        while len(pids) < 2:
            self.assertTrue(select.select([fd], [], [], 5)[0], "Runners did not start")
            pids.extend(int(pid) for pid in os.read(fd, 128).splitlines())
        proc.send_signal(signal.SIGTERM)
        self.assertEqual(proc.wait(timeout=3), 143)
        for pid in pids:
            self.assertRaises(ProcessLookupError, os.kill, pid, 0)

    def test_verify_order_single_build_and_fail_fast(self):
        self.assertEqual(
            (self.run_cmd("verify").returncode, self.invs()),
            (
                0,
                [
                    (str(self.repo), "format.sh", "--lint"),
                    (str(self.repo), "swift", BUILD_ARGS),
                    (str(self.repo), "swift", "test --skip-build"),
                    (str(self.repo), "python3", "-B -m unittest discover -s script"),
                ],
            ),
        )
        for step, key, rc in (
            (1, "STUB_FMT_RC", 2),
            (2, "STUB_BUILD_RC", 3),
            (3, "STUB_SERIAL_RC", 4),
            (4, "STUB_PY_RC", 5),
        ):
            self.log.unlink()
            self.assertEqual((self.run_cmd("verify", **{key: rc}).returncode, len(self.invs())), (rc, step))
