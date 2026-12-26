"""Coordinate Swift work on one developer's Mac, including linked worktrees."""

from __future__ import annotations

import fcntl
import os
import signal
import subprocess
import sys
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path
from typing import TextIO


def swift_environment(env: dict[str, str] | None = None) -> dict[str, str]:
    # SwiftPM keys compiled manifests on the environment. This identifier
    # changes on each agent command, even within the same checkout and shell.
    child = dict(os.environ if env is None else env)
    child.pop("CODEX_TOOL_CALL_ID", None)
    return child


def _build_plan(exclusive: bool = False) -> tuple[int, bool]:
    """Return the job count and whether a second build can share the budget."""
    # SwiftPM cannot lend jobs to a second build once the first has started.
    budget = max(1, min(8, (os.cpu_count() or 2) * 2 // 3))
    share = not exclusive and budget >= 4
    jobs = budget // 2 if share else budget
    override = os.environ.get("NEONINK_BUILD_JOBS", "").strip()
    if override:
        if not override.isdecimal() or int(override) < 1:
            raise SystemExit("error: NEONINK_BUILD_JOBS must be a positive integer")
        jobs = int(override)
    return jobs, share and jobs <= budget // 2


def build_flags(*, exclusive: bool = False) -> tuple[str, ...]:
    jobs, _ = _build_plan(exclusive)
    return ("--jobs", str(jobs))


def tool_cache() -> Path:
    configured = os.environ.get("NEONINK_TOOL_CACHE_DIR")
    if configured:
        return Path(configured)
    default = Path.home() / ("Library/Caches" if sys.platform == "darwin" else ".cache")
    return Path(os.environ.get("XDG_CACHE_HOME") or default) / "neonink/tools"


@contextmanager
def _waiting_for(label: str):
    start = time.monotonic()
    print(f"==> Waiting for {label}...", file=sys.stderr, flush=True)
    yield
    print(f"==> Acquired {label} after {time.monotonic() - start:.1f}s", file=sys.stderr, flush=True)


@contextmanager
def _lock(path: Path, label: str, *, shared: bool = False):
    # Never unlink a lock file. A queued process may already have it open.
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = fcntl.LOCK_SH if shared else fcntl.LOCK_EX
    with path.open("a") as handle:
        try:
            fcntl.flock(handle, mode | fcntl.LOCK_NB)
        except BlockingIOError:
            with _waiting_for(label):
                fcntl.flock(handle, mode)
        yield


def checkout_lock(root: Path):
    # Hold across build -> test. SwiftPM's own lock ends before xcrun xctest.
    return _lock(root / ".build/neonink.lock", "this checkout")


def _try_build_slot(handles: list[TextIO]) -> bool:
    for handle in handles:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            continue
    return False


def _take_build_slot(held: ExitStack, cache: Path, label: str) -> None:
    handles = [held.enter_context((cache / f"swift-build-{i}.lock").open("a")) for i in (1, 2)]
    if _try_build_slot(handles):
        return
    # Blocking on one file would miss the other finishing first.
    with _waiting_for(label):
        while not _try_build_slot(handles):
            time.sleep(0.1)


@contextmanager
def slot(kind: str, *, exclusive: bool = False):
    cache = tool_cache()
    path = cache / f"swift-{kind}.lock"
    label = f"the Neon Ink {kind} slot"
    if kind != "build":
        with _lock(path, label):
            yield
        return

    share = not exclusive and _build_plan()[1]
    with ExitStack() as held:
        # Only one waiter scans the two slots. An exclusive request that
        # reaches the front prevents new arrivals from slipping past it.
        with _lock(cache / "swift-build-queue.lock", "the Neon Ink build queue"):
            if share:
                _take_build_slot(held, cache, label)
            # Older helpers take this same lock exclusively.
            held.enter_context(_lock(path, label, shared=share))
        yield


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
