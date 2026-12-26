"""Settings and checkout-local protection for Swift commands."""

from __future__ import annotations

import fcntl
import os
import signal
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path
from typing import NamedTuple


def swift_environment(env: dict[str, str] | None = None) -> dict[str, str]:
    # SwiftPM keys compiled manifests on the environment. This identifier
    # changes on each agent command, even within the same checkout and shell.
    child = dict(os.environ if env is None else env)
    child.pop("CODEX_TOOL_CALL_ID", None)
    return child


def physical_memory_gib() -> int | None:
    try:
        pages = os.sysconf("SC_PHYS_PAGES")
        size = os.sysconf("SC_PAGE_SIZE")
    except (AttributeError, OSError, ValueError):
        return None
    return max(1, pages * size // (1 << 30)) if pages > 0 and size > 0 else None


def memory_pressure() -> bool:
    """Use CPU and RAM alone for XCTest if macOS cannot report pressure."""
    if sys.platform != "darwin":
        return False
    try:
        level = subprocess.check_output(
            ("/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"),
            stderr=subprocess.DEVNULL, timeout=1,
        )
        return int(level) > 1  # Normal = 1, warning = 2, critical = 4.
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


class Hardware(NamedTuple):
    cpus: int | None
    gib: int | None

    def test_workers(self, *, pressure: bool) -> int:
        override = os.environ.get("NEONINK_TEST_WORKERS", "").strip()
        try:
            requested = int(override or 0)
            if requested >= 1:
                return requested
        except ValueError:
            pass
        available = (self.cpus or 2) - 1
        return max(1, min(available, (self.gib or 8) // 4, 2 if pressure else 6))


def hardware() -> Hardware:
    return Hardware(os.cpu_count(), physical_memory_gib())


def build_job_flags() -> tuple[str, ...]:
    """Let SwiftPM choose parallelism unless the caller requests a limit."""
    override = os.environ.get("NEONINK_BUILD_JOBS", "").strip()
    if not override:
        return ()
    if not override.isdecimal() or int(override) < 1:
        raise SystemExit("error: NEONINK_BUILD_JOBS must be a positive integer")
    return ("--jobs", str(int(override)))


@contextmanager
def checkout_lock(root: Path):
    # Hold across build and test. SwiftPM's own lock ends before xcrun xctest.
    # Never unlink the file. A waiting process may already have it open.
    path = root / ".build/neonink.lock"
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            start = time.monotonic()
            print("==> Waiting for this checkout...", file=sys.stderr, flush=True)
            fcntl.flock(handle, fcntl.LOCK_EX)
            print(f"==> Acquired this checkout after {time.monotonic() - start:.1f}s", file=sys.stderr, flush=True)
        yield


def run_swift(cmd, root: Path, on_line=None) -> int:
    """Stop SwiftPM and its compilers before releasing the checkout."""
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    proc = subprocess.Popen(
        cmd, cwd=root, env=swift_environment(), start_new_session=True,
        stdout=subprocess.PIPE if on_line else None,
        stderr=subprocess.STDOUT if on_line else None, text=True,
    )
    previous = signal.signal(signal.SIGTERM, terminate)
    try:
        if on_line:
            assert proc.stdout is not None
            with proc.stdout:
                for line in proc.stdout:
                    on_line(line)
        return proc.wait()
    except BaseException:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=5)
        except ProcessLookupError:
            proc.wait()
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
        raise
    finally:
        signal.signal(signal.SIGTERM, previous)
