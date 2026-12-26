"""Learn each command's memory use and run time."""

from __future__ import annotations

import fcntl
import hashlib
import json
import math
import os
import resource
import secrets
import stat
import subprocess
import threading
import time
from collections.abc import Generator
from contextlib import contextmanager, suppress
from pathlib import Path
from typing import cast

from scripts.qrun_capacity import GIB, SLOT_BYTES
from scripts.qrun_slots import RECORD_PREFIX, Cost

# A command that stayed below both limits in its recent runs skips the queue.
SMALL_BYTES = 512 * 1024**2
SMALL_SECONDS = 15.0
# A one-slot command that stayed below this may start despite high load.
SHORT_SECONDS = 60.0
RUNS = 5
# The checkouts that ran a command, most recent last.
CHECKOUTS = 64
INTERVAL = 0.5
HISTORY_BYTES = 4096
HISTORY_LOCK_WAIT = 1.0
MAX_SAMPLE = 2**63 - 1


def _sample(peak: object, seconds: object) -> tuple[int, float] | None:
    if (
        type(peak) is int
        and 0 <= peak <= MAX_SAMPLE
        and type(seconds) in (int, float)
        and 0 <= cast(float, seconds) <= MAX_SAMPLE
    ):
        return peak, float(cast(float, seconds))
    return None


def private_file(fd: int) -> None:
    info = os.fstat(fd)
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_uid != os.getuid()
        or info.st_nlink != 1
        or stat.S_IMODE(info.st_mode) != 0o600
    ):
        raise OSError("unsafe history file")


def project(cwd: str) -> list[str]:
    """Name a directory by its Git repository and its path in the checkout.

    All worktrees of a repository share one Git directory, so a new worktree
    starts with what qrun learned in the others.
    """
    path = Path(cwd)
    with suppress(OSError, ValueError):
        for root in (path, *path.parents):
            shared = root / ".git"
            if shared.is_file():
                marker = shared.read_text(encoding="utf-8").strip()
                kind, _, target = marker.partition("gitdir: ")
                if kind or not target:
                    continue
                # A submodule has no commondir file, and shares nothing.
                shared = root / target
                common = shared / "commondir"
                if common.is_file():
                    shared /= common.read_text(encoding="utf-8").strip()
            # A Codex sandbox mounts an empty .git for a moment, even in /tmp.
            if (shared / "HEAD").is_file():
                return [os.path.realpath(shared), str(path.relative_to(root))]
    return [cwd]


def _slots(peak: int) -> int:
    return max(1, math.ceil(peak / SLOT_BYTES))


def _after_failure(
    runs: list[tuple[int, float]], sample: tuple[int, float]
) -> list[tuple[int, float]]:
    """Return the known runs, raised to the figures of a failed run.

    A failed run can stop at its first step, so its figures are only a lower
    limit. It never counts as a run of its own, and never pushes one out.
    """
    peak, seconds = sample
    if runs:
        known, longest = runs[-1]
        return [*runs[:-1], (max(known, peak), max(longest, seconds))]
    # Without a known run, keep only what rules out a small or short command.
    if _slots(peak) > 1 or seconds >= SHORT_SECONDS:
        return [sample]
    return []


class History:
    """Keep the peak memory and run time of recent runs of one command."""

    def __init__(self, queue: Path, cwd: str, argv: list[str]) -> None:
        identity = json.dumps([project(cwd), argv]).encode()
        self.key: str = hashlib.sha256(identity).hexdigest()
        # Worktrees share the runs. The record also names who made them.
        self.checkout: str = hashlib.sha256(json.dumps(cwd).encode()).hexdigest()[:8]
        self.folder: Path = queue / "history"
        # Bound the directory to 4096 buckets. A different key is a cache miss.
        self.name: str = f"{self.key[:3]}.json"
        self.usable: bool = True

    @contextmanager
    def _directory(self) -> Generator[int, None, None]:
        self.folder.mkdir(mode=0o700, exist_ok=True)
        fd = os.open(self.folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            info = os.fstat(fd)
            if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
                raise OSError("unsafe history directory")
            yield fd
        finally:
            os.close(fd)

    def _load(self, directory: int) -> tuple[list[tuple[int, float]], list[object]]:
        """Return the recent runs, and the checkouts that ran the command."""
        try:
            fd = os.open(
                self.name,
                os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY,
                dir_fd=directory,
            )
        except FileNotFoundError:
            return [], []
        try:
            private_file(fd)
            encoded = os.read(fd, HISTORY_BYTES + 1)
        finally:
            os.close(fd)
        if len(encoded) > HISTORY_BYTES:
            return [], []
        try:
            data = cast(object, json.loads(encoded))
        except (ValueError, RecursionError):
            return [], []
        if not isinstance(data, dict):
            return [], []
        fields = cast(dict[object, object], data)
        entries = fields.get("runs")
        checkouts = fields.get("checkouts")
        if (
            fields.get("key") != self.key
            or not isinstance(entries, list)
            or len(cast(list[object], entries)) > RUNS
            or not isinstance(checkouts, list)
        ):
            return [], []
        runs: list[tuple[int, float]] = []
        for entry in cast(list[object], entries):
            if not isinstance(entry, list) or len(cast(list[object], entry)) != 2:
                return [], []
            sample = _sample(*cast(list[object], entry))
            if sample is None:
                return [], []
            runs.append(sample)
        return runs, cast(list[object], checkouts)

    def cost(self) -> Cost:
        """Return what recent runs say about the command.

        A command that stayed small needs 0 slots, once it ran in this checkout.
        Others need one per 3 GiB of peak.
        """
        try:
            with self._directory() as directory:
                runs, checkouts = self._load(directory)
        except OSError:
            self.usable = False
            return Cost()
        if not runs:
            return Cost()
        peak = max(peak for peak, _ in runs)
        seconds = max(seconds for _, seconds in runs)
        # Two runs keep one lucky sample from skipping the queue.
        known = len(runs) >= 2
        # The first run in a new checkout can cost much more, such as a build
        # with an empty cache. Keep it in the queue, where others count it.
        ran_here = self.checkout in checkouts
        if known and ran_here and peak < SMALL_BYTES and seconds < SMALL_SECONDS:
            return Cost(0, True)
        weight = _slots(peak)
        short = known and weight == 1 and seconds < SHORT_SECONDS
        # A cold checkout or one slow run needs a full history before we
        # budget less than a slot. It still has to pass the normal CPU checks.
        steady = (
            len(runs) == RUNS
            and seconds < 2 * SHORT_SECONDS
            and sum(elapsed >= SHORT_SECONDS for _, elapsed in runs) <= 1
        )
        # Samples can miss spikes. Budget twice the worst peak, at least 1 GiB.
        if 0 < peak < SLOT_BYTES // 2 and ((short and ran_here) or steady):
            return Cost(weight, short, max(GIB, 2 * peak))
        return Cost(weight, short)

    def record(self, peak: int, seconds: float, failed: bool = False) -> None:
        sample = _sample(peak, round(seconds, 2))
        if sample is None:
            return
        # History is advice. A failed write must not fail the command.
        with suppress(OSError), self._directory() as directory:
            flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
            lock = os.open(".lock", flags, 0o600, dir_fd=directory)
            try:
                private_file(lock)
                deadline = time.monotonic() + HISTORY_LOCK_WAIT
                while True:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0:
                            return
                        time.sleep(min(0.05, remaining))
                        if time.monotonic() >= deadline:
                            return
                    else:
                        self._record(directory, sample, failed)
                        return
            finally:
                os.close(lock)

    def _record(self, directory: int, sample: tuple[int, float], failed: bool) -> None:
        runs, checkouts = self._load(directory)
        if failed:
            raised = _after_failure(runs, sample)
            if raised == runs:
                return
            runs = raised
        else:
            runs = [*runs, sample][-RUNS:]
            others = [checkout for checkout in checkouts if checkout != self.checkout]
            checkouts = [*others, self.checkout][-CHECKOUTS:]
        data = json.dumps({"key": self.key, "runs": runs, "checkouts": checkouts})
        temporary = f".{secrets.token_hex(16)}"
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
        fd = os.open(temporary, flags, 0o600, dir_fd=directory)
        try:
            with os.fdopen(fd, "w") as stream:
                _ = stream.write(data)
            os.replace(temporary, self.name, src_dir_fd=directory, dst_dir_fd=directory)
        finally:
            with suppress(FileNotFoundError):
                os.unlink(temporary, dir_fd=directory)


def tree_memory(pid: int, group: int | None) -> tuple[int | None, bool]:
    """Return tree RSS and whether the process table was usable."""
    # getrusage reports only the largest child, so sample the whole tree.
    try:
        output = subprocess.check_output(
            ["/bin/ps", "-A", "-o", "pid=,ppid=,pgid=,rss="],
            stdin=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
        )
    except (OSError, subprocess.SubprocessError):
        return None, False
    children: dict[int, list[int]] = {}
    sizes: dict[int, int] = {}
    pending = [pid]
    malformed = False
    for line in output.splitlines():
        fields = line.split()
        if not fields:
            continue
        try:
            process, parent, process_group, size = map(int, fields)
        except ValueError:
            malformed = True
            continue
        if process < 0 or size < 0:
            malformed = True
            continue
        if process == 0:
            continue
        sizes[process] = size
        children.setdefault(parent, []).append(process)
        if process_group == group:
            pending.append(process)
    seen: set[int] = set()
    while pending:
        process = pending.pop()
        if process in seen or process not in sizes:
            continue
        seen.add(process)
        pending.extend(children.get(process, ()))
    if not seen:
        return None, bool(sizes) and not malformed
    # ps reports resident memory in KiB on Linux and macOS.
    return sum(sizes[process] for process in seen) * 1024, True


class Monitor:
    """Record a command in its slot and sample its memory."""

    # A failed sample makes the peak unknown, so the run teaches nothing.
    blind: bool = False

    def __init__(self, history: History | None, weight: int) -> None:
        self.history: History | None = history
        self.weight: int = weight
        self.peak: int = 0
        self.pid: int = 0
        self.group: int | None = None
        self.started: float = 0.0
        self.elapsed: float = 0.0
        self.done: threading.Event = threading.Event()
        self.thread: threading.Thread | None = None
        # Cost of supervision, for the event log.
        self.samples: int = 0
        self.sample_seconds: float = 0.0
        self.usage: resource.struct_rusage | None = None
        # The errno name, such as ENOENT, when the command could not start.
        self.error: str | None = None
        # A cancelled command can still exit 0.
        self.cancelled: bool = False

    def attach(self, pid: int, group: int, lock: int | None, leader: bool) -> None:
        self.pid = pid
        # Only a command in its own group can be sampled without its caller.
        self.group = group if leader else None
        self.started = time.monotonic()
        if lock is not None:
            self._publish(lock, group)

    def start_watching(self) -> None:
        if self.history is not None and not self.history.usable:
            self.history = None
        if self.history is not None:
            thread = threading.Thread(target=self.watch, daemon=True)
            try:
                thread.start()
            except RuntimeError:
                self.blind = True
                return
            self.thread = thread

    def _publish(self, lock: int, group: int) -> None:
        prefix = f"{self.pid} {group} {os.getsid(0)}".encode()
        # Wrappers from an older checkout also need the start time and state.
        metadata = f"{self.weight} {time.time()} r\n".encode()
        record = prefix.ljust(RECORD_PREFIX) + metadata
        try:
            if os.pwrite(lock, record, 0) == len(record):
                return
        except OSError:
            # Report this like a short write and keep supervising the child.
            pass
        with suppress(OSError):
            _ = os.write(2, b"qrun: could not publish command slot\n")

    def watch(self) -> None:
        delay = 0.1
        while not self.done.wait(delay):
            delay = INTERVAL
            began = time.monotonic()
            size, table_usable = tree_memory(self.pid, self.group)
            self.samples += 1
            self.sample_seconds += time.monotonic() - began
            if size is not None:
                self.peak = max(self.peak, size)
                continue
            if table_usable and self.peak:
                # The supervisor may have reaped the child during ps.
                try:
                    os.kill(self.pid, 0)
                except ProcessLookupError:
                    return
                except OSError:
                    # Other errors do not prove the child was reaped, so do not learn from this run.
                    pass
            self.blind = True
            return

    def finish(self) -> None:
        self.elapsed = time.monotonic() - self.started
        if self.thread is not None:
            self.done.set()
            self.thread.join()
            self.thread = None

    def record(self, status: int) -> None:
        if self.history is not None and self.history.usable and not self.blind:
            failed = status != 0 or self.cancelled
            self.history.record(self.peak, self.elapsed, failed)
