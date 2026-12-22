"""Learn each command's memory use, and pause new jobs at critical pressure."""

from __future__ import annotations

import fcntl
import hashlib
import json
import math
import os
import resource
import secrets
import signal
import stat
import subprocess
import threading
import time
from _thread import LockType
from collections.abc import Generator
from contextlib import contextmanager, suppress
from pathlib import Path
from typing import cast

from scripts.qrun_capacity import capacity
from scripts.qrun_slots import RECORD_PREFIX, peer_record, slot_records

# One slot stands for the 3 GiB that admission budgets for each command.
SLOT_BYTES = 3 * 1024**3
# A command that stayed below both limits in its recent runs skips the queue.
SMALL_BYTES = 512 * 1024**2
SMALL_SECONDS = 15.0
RUNS = 5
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


class History:
    """Keep the peak memory and run time of recent runs of one command."""

    def __init__(self, queue: Path, cwd: str, argv: list[str]) -> None:
        self.key: str = hashlib.sha256(json.dumps([cwd, argv]).encode()).hexdigest()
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

    def _runs(self, directory: int) -> list[tuple[int, float]]:
        try:
            fd = os.open(
                self.name,
                os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY,
                dir_fd=directory,
            )
        except FileNotFoundError:
            return []
        try:
            private_file(fd)
            encoded = os.read(fd, HISTORY_BYTES + 1)
        finally:
            os.close(fd)
        if len(encoded) > HISTORY_BYTES:
            return []
        try:
            data = cast(object, json.loads(encoded))
        except (ValueError, RecursionError):
            return []
        if not isinstance(data, dict):
            return []
        fields = cast(dict[object, object], data)
        entries = fields.get("runs")
        if (
            fields.get("key") != self.key
            or not isinstance(entries, list)
            or len(cast(list[object], entries)) > RUNS
        ):
            return []
        runs: list[tuple[int, float]] = []
        for entry in cast(list[object], entries):
            if not isinstance(entry, list) or len(cast(list[object], entry)) != 2:
                return []
            sample = _sample(*cast(list[object], entry))
            if sample is None:
                return []
            runs.append(sample)
        return runs

    def weight(self) -> int:
        """Return 0 for a known small command, else one slot per 3 GiB of peak."""
        try:
            with self._directory() as directory:
                runs = self._runs(directory)
        except OSError:
            self.usable = False
            return 1
        if not runs:
            return 1
        peak = max(peak for peak, _ in runs)
        seconds = max(seconds for _, seconds in runs)
        # Two runs keep one lucky sample from skipping the queue.
        if len(runs) >= 2 and peak < SMALL_BYTES and seconds < SMALL_SECONDS:
            return 0
        return max(1, math.ceil(peak / SLOT_BYTES))

    def record(self, peak: int, seconds: float) -> None:
        if _sample(peak, seconds) is None:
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
                        self._record(directory, peak, seconds)
                        return
            finally:
                os.close(lock)

    def _record(self, directory: int, peak: int, seconds: float) -> None:
        runs = [*self._runs(directory), (peak, round(seconds, 2))][-RUNS:]
        data = json.dumps({"key": self.key, "runs": runs})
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
    """Sample one command's memory and, if enabled, pause it at critical pressure."""

    suspended: bool = False
    cancelled: bool = False
    # Wait for the wrapper to consume this stop before resuming the command.
    stop_pending: bool = False
    # A failed sample makes the peak unknown, so the run teaches nothing.
    blind: bool = False

    def __init__(
        self, directory: Path, history: History | None, weight: int, suspend: bool
    ) -> None:
        self.directory: Path = directory
        self.history: History | None = history
        self.weight: int = weight
        self.suspend: bool = suspend
        self.peak: int = 0
        self.pid: int = 0
        self.group: int | None = None
        self.lock: int | None = None
        self.start: float = 0.0
        self.started: float = 0.0
        self.elapsed: float = 0.0
        self.done: threading.Event = threading.Event()
        self.thread: threading.Thread | None = None
        self.state_lock: LockType = threading.Lock()
        self.continuing: bool = False
        self.continued: bool = False
        self.user_stopped: bool = False
        # Cost and effect of supervision, for the event log.
        self.samples: int = 0
        self.sample_seconds: float = 0.0
        self.suspensions: int = 0
        self.suspended_seconds: float = 0.0
        self.suspended_since: float = 0.0
        self.usage: resource.struct_rusage | None = None
        # The errno name, such as ENOENT, when the command could not start.
        self.error: str | None = None

    def attach(self, pid: int, group: int, lock: int | None, leader: bool) -> None:
        self.pid, self.lock = pid, lock
        # Only a command in its own group can be paused without its caller.
        self.group = group if leader else None
        self.start, self.started = time.time(), time.monotonic()
        self.publish(group, b"r")
        self.suspend = self.suspend and lock is not None and leader

    def start_watching(self) -> None:
        if self.history is not None and not self.history.usable:
            self.history = None
        if self.history is not None or self.suspend:
            thread = threading.Thread(target=self.watch, daemon=True)
            try:
                thread.start()
            except RuntimeError:
                self.blind = True
                return
            self.thread = thread

    def publish(self, group: int, state: bytes) -> None:
        if self.lock is None:
            return
        prefix = f"{self.pid} {group} {os.getsid(0)}".encode()
        metadata = f"{self.weight} {self.start} ".encode() + state + b"\n"
        record = prefix.ljust(RECORD_PREFIX) + metadata
        try:
            if os.pwrite(self.lock, record, 0) == len(record):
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
            if self.suspend and self.group is not None:
                if self.cancelled:
                    self._continue(self.group)
                else:
                    self.balance(self.group)
            if self.history is not None and not self.blind:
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

    def _child_event_pending(self, options: int) -> bool:
        if hasattr(os, "waitid"):
            with suppress(OSError):
                return (
                    os.waitid(os.P_PID, self.pid, options | os.WNOHANG | os.WNOWAIT)
                    is not None
                )
        return False

    def observe_continue(self) -> None:
        # A later stop can replace the continue event before waitpid sees it.
        # This signal handler only saves evidence. The supervisor updates state.
        if self.suspended and self._child_event_pending(os.WCONTINUED):
            self.continued = True

    def _clear_pressure_stop(self) -> None:
        self.continued = False
        self.stop_pending = False
        self.continuing = False
        if self.suspended and self.group is not None:
            self.publish(self.group, b"r")
            self.suspended = False
            self.suspended_seconds += time.monotonic() - self.suspended_since

    def consume_stop(self, signum: int) -> bool:
        with self.state_lock:
            if self.continued:
                self._clear_pressure_stop()
            elif signum == signal.SIGSTOP and self.stop_pending:
                self.stop_pending = False
                return True
            self.user_stopped = True
            return False

    def consume_continue(self) -> None:
        with self.state_lock:
            self.user_stopped = False
            self._clear_pressure_stop()

    def _continue(self, group: int) -> None:
        with self.state_lock:
            if (
                self.suspended
                and not (self.stop_pending or self.continuing or self.user_stopped)
                and not self.continued
                and not (
                    hasattr(os, "waitid")
                    and self._child_event_pending(os.WSTOPPED | os.WCONTINUED)
                )
            ):
                self.continuing = True
                with suppress(ProcessLookupError):
                    os.killpg(group, signal.SIGCONT)

    def balance(self, group: int) -> None:
        # Like Buck2, never pause the oldest running command, so one always
        # finishes. Resume the oldest paused command first, when it fits again.
        limit, _ = capacity()
        if self.done.is_set() or self.cancelled or (limit and not self.suspended):
            return
        me = (self.start, self.pid)
        others = [
            parsed
            for parsed in map(peer_record, slot_records(self.directory))
            if parsed is not None and parsed[1] != self.pid
        ]
        running = [other for other in others if other[3] == b"r"]
        if self.done.is_set() or self.cancelled:
            return
        with self.state_lock:
            suspended = self.suspended
            if (
                not suspended
                and not self.user_stopped
                and any(other[:2] < me for other in running)
            ):
                self.suspended = True
                self.suspensions += 1
                self.suspended_since = time.monotonic()
                self.publish(group, b"s")
                self.stop_pending = True
                try:
                    os.killpg(group, signal.SIGSTOP)
                except ProcessLookupError:
                    self.stop_pending = False
        if not suspended:
            # Cancellation can arrive between the flag check and SIGSTOP.
            if self.cancelled:
                self._continue(group)
            return
        older = any(other[3] == b"s" and other[:2] < me for other in others)
        load = sum(other[2] for other in running)
        if not older and (not load or load + self.weight <= limit):
            self._continue(group)

    def finish(self) -> None:
        ended = time.monotonic()
        self.elapsed = ended - self.started
        if self.thread is not None:
            self.done.set()
            self.thread.join()
            self.thread = None
            self.stop_pending = False
            if self.group is not None:
                self._continue(self.group)
        if self.suspended:
            # The command ended while paused, or before its resume was seen.
            self.suspended_seconds += max(0.0, ended - self.suspended_since)

    def record(self) -> None:
        if self.history is not None and self.history.usable and not self.blind:
            self.history.record(self.peak, self.elapsed)
