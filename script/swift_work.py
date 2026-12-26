"""Coordinate Swift work on one developer's Mac, including linked worktrees."""

from __future__ import annotations

import fcntl
import os
import signal
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path


def swift_environment(env: dict[str, str] | None = None) -> dict[str, str]:
    # SwiftPM keys compiled manifests on the environment. This identifier
    # changes on each agent command, even within the same checkout and shell.
    child = dict(os.environ if env is None else env)
    child.pop("CODEX_TOOL_CALL_ID", None)
    return child


def build_flags() -> tuple[str, ...]:
    # Leave room for the desktop and a suite testing a different checkout.
    jobs = max(1, min(8, (os.cpu_count() or 2) * 2 // 3))
    override = os.environ.get("NEONINK_BUILD_JOBS", "").strip()
    if override:
        if not override.isdecimal() or int(override) < 1:
            raise SystemExit("error: NEONINK_BUILD_JOBS must be a positive integer")
        jobs = int(override)
    return ("--jobs", str(jobs))


def tool_cache() -> Path:
    configured = os.environ.get("NEONINK_TOOL_CACHE_DIR")
    if configured:
        return Path(configured)
    default = Path.home() / ("Library/Caches" if sys.platform == "darwin" else ".cache")
    return Path(os.environ.get("XDG_CACHE_HOME") or default) / "neonink/tools"


@contextmanager
def _lock(path: Path, label: str):
    # Never unlink a lock file. A queued process may already have it open.
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            start = time.monotonic()
            print(f"==> Waiting for {label}...", file=sys.stderr, flush=True)
            fcntl.flock(handle, fcntl.LOCK_EX)
            print(f"==> Acquired {label} after {time.monotonic() - start:.1f}s", file=sys.stderr, flush=True)
        yield


def checkout_lock(root: Path):
    # Hold across build -> test. SwiftPM's own lock ends before xcrun xctest.
    return _lock(root / ".build/neonink.lock", "this checkout")


def slot(kind: str):
    return _lock(tool_cache() / f"swift-{kind}.lock", f"the Neon Ink {kind} slot")


def run_swift(cmd, root: Path, on_line=None) -> int:
    """Keep the slot until SwiftPM and its compilers have been told to stop."""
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
