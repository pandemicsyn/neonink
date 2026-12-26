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
from typing import NamedTuple, TextIO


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
    """Use the hardware budget alone if macOS can't report current pressure."""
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

    @property
    def build_budget(self) -> int:
        return max(1, min((self.cpus or 2) * 2 // 3, (self.gib or 8) // 4))

    def build_jobs(self, *, exclusive: bool = False) -> tuple[int, ...]:
        """Return the SwiftPM job count for each numbered build slot."""
        budget = self.build_budget
        # Two four-job cold builds peaked near 10 GiB combined on the mini.
        # Leave room for the desktop and tests. Share smaller budgets two ways
        # only when each build still gets at least two jobs.
        slots = 1 if exclusive or (self.gib or 8) < 24 or budget < 4 else max(2, budget // 4)
        jobs, extra = divmod(budget, slots)
        override = os.environ.get("NEONINK_BUILD_JOBS", "").strip()
        if override:
            if not override.isdecimal() or int(override) < 1:
                raise SystemExit("error: NEONINK_BUILD_JOBS must be a positive integer")
            requested = int(override)
            # An override must fit even the smallest slot to share safely.
            return (requested,) if requested > jobs else (requested,) * slots
        # The first free slot gets priority. Bind the remainder to specific
        # slots so any sequence of arrivals stays within the total budget.
        return (jobs + 1,) * extra + (jobs,) * (slots - extra)

    def test_workers(self, *, pressure: bool, compiling: bool = False) -> int:
        override = os.environ.get("NEONINK_TEST_WORKERS", "").strip()
        try:
            requested = int(override or 0)
            if requested >= 1:
                return requested
        except ValueError:
            pass
        # While another worktree builds, leave room for the build queue to fill.
        available = (self.cpus or 2) - (self.build_budget if compiling else 1)
        return max(1, min(available, (self.gib or 8) // 4, 2 if pressure else 6))


def hardware() -> Hardware:
    return Hardware(os.cpu_count(), physical_memory_gib())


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


def test_slot():
    return _lock(tool_cache() / "swift-test.lock", "the Neon Ink test slot")


def build_active() -> bool:
    # All builds hold this lock. Probe without waiting or creating a cache.
    # A benchmark can hold it while waiting for our test slot.
    try:
        with (tool_cache() / "swift-build.lock").open("r") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return True
    except OSError:
        return False
    return False


def _try_build_slot(handles: list[TextIO]) -> int | None:
    for index, handle in enumerate(handles):
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return index
        except BlockingIOError:
            continue
    return None


def _take_build_slot(held: ExitStack, cache: Path, label: str, count: int) -> int:
    handles = [held.enter_context((cache / f"swift-build-{i}.lock").open("a")) for i in range(1, count + 1)]
    index = _try_build_slot(handles)
    if index is not None:
        return index
    # Blocking on one file would miss another build finishing first.
    with _waiting_for(label):
        while (index := _try_build_slot(handles)) is None:
            time.sleep(0.1)
        return index


@contextmanager
def build_slot(*, exclusive: bool = False, reserve_only: bool = False):
    """Yield SwiftPM flags for the acquired slot. A reservation without flags is exclusive."""
    cache = tool_cache()
    label = "the Neon Ink build slot"
    jobs = () if reserve_only else hardware().build_jobs(exclusive=exclusive)
    with ExitStack() as held:
        # Only one waiter scans the slots. An exclusive request that
        # reaches the front prevents new arrivals from slipping past it.
        with _lock(cache / "swift-build-queue.lock", "the Neon Ink build queue"):
            index = 0
            if len(jobs) > 1:
                index = _take_build_slot(held, cache, label, len(jobs))
            # Sample after waiting. Under pressure, drain every active build
            # before starting this one. Older helpers also use this lock.
            share = len(jobs) > 1 and not memory_pressure()
            held.enter_context(_lock(cache / "swift-build.lock", label, shared=share))
        if jobs:
            # Under pressure run alone with the smallest normal share.
            assigned = jobs[index] if share else jobs[-1]
            yield ("--jobs", str(assigned))
        else:
            yield ()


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
