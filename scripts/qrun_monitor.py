"""Learn each command's memory use, and pause new jobs at critical pressure."""

from __future__ import annotations

import hashlib
import json
import math
import os
import signal
import subprocess
import threading
import time
from contextlib import suppress
from pathlib import Path

from scripts.qrun_capacity import capacity
from scripts.qrun_slots import record_weight, slot_records

# One slot stands for the 3 GiB that admission budgets for each command.
SLOT_BYTES = 3 * 1024**3
# A command that stayed below both limits in its recent runs skips the queue.
SMALL_BYTES = 512 * 1024**2
SMALL_SECONDS = 15.0
RUNS = 5
INTERVAL = 0.5


class History:
    """Keep the peak memory and run time of recent runs of one command."""

    def __init__(self, queue: Path, cwd: str, argv: list[str]) -> None:
        digest = hashlib.sha256(json.dumps([cwd, argv]).encode()).hexdigest()
        self.folder: Path = queue / "history"
        self.path: Path = self.folder / f"{digest[:32]}.json"
        self.cwd: str = cwd
        self.argv: list[str] = argv

    def runs(self) -> list[tuple[int, float]]:
        try:
            data = json.loads(self.path.read_text())
            return [(int(peak), float(seconds)) for peak, seconds in data["runs"]][
                -RUNS:
            ]
        except (OSError, ValueError, KeyError, TypeError):
            return []

    def weight(self) -> int:
        """Return 0 for a known small command, else one slot per 3 GiB of peak."""
        runs = self.runs()
        if not runs:
            return 1
        peak = max(peak for peak, _ in runs)
        seconds = max(seconds for _, seconds in runs)
        # Two runs keep one lucky sample from skipping the queue.
        if len(runs) >= 2 and peak < SMALL_BYTES and seconds < SMALL_SECONDS:
            return 0
        return max(1, math.ceil(peak / SLOT_BYTES))

    def record(self, peak: int, seconds: float) -> None:
        runs = [*self.runs(), (peak, round(seconds, 2))][-RUNS:]
        data = json.dumps({"cwd": self.cwd, "argv": self.argv, "runs": runs})
        # History is advice. A failed write must not fail the command.
        with suppress(OSError):
            self.folder.mkdir(mode=0o700, exist_ok=True)
            temporary = self.folder / f".{self.path.stem}.{os.getpid()}"
            flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW
            fd = os.open(temporary, flags, 0o600)
            with os.fdopen(fd, "w") as stream:
                _ = stream.write(data)
            os.replace(temporary, self.path)


def tree_memory(pid: int, group: int | None) -> int | None:
    """Sum the resident memory of a command, its descendants and its group."""
    # getrusage reports only the largest child, so sample the whole tree.
    try:
        output = subprocess.check_output(
            ["/bin/ps", "-A", "-o", "pid=,ppid=,pgid=,rss="],
            stdin=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    children: dict[int, list[int]] = {}
    sizes: dict[int, int] = {}
    pending = [pid]
    for line in output.splitlines():
        try:
            process, parent, process_group, size = map(int, line.split())
        except ValueError:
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
    # ps reports resident memory in KiB on Linux and macOS.
    return sum(sizes[process] for process in seen) * 1024


def _parse(record: bytes) -> tuple[float, int, int, bytes] | None:
    """Return the start time, PID, weight and state of a running command."""
    fields = record.split()
    if len(fields) < 6:
        return None
    try:
        pid = int(fields[0])
        start = float(fields[4])
        os.kill(pid, 0)
    except (ValueError, OverflowError, ProcessLookupError):
        return None
    except PermissionError:
        pass
    return start, pid, record_weight(record), fields[5]


class Monitor:
    """Sample one command's memory and, if enabled, pause it at critical pressure."""

    suspended: bool = False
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
        self.done: threading.Event = threading.Event()
        self.thread: threading.Thread | None = None

    def attach(self, pid: int, group: int, lock: int | None, leader: bool) -> None:
        self.pid, self.lock = pid, lock
        # Only a command in its own group can be paused without its caller.
        self.group = group if leader else None
        self.start, self.started = time.time(), time.monotonic()
        self.publish(group, b"r")
        if self.history is not None or self.suspend:
            self.thread = threading.Thread(target=self.watch, daemon=True)
            self.thread.start()

    def publish(self, group: int, state: bytes) -> None:
        if self.lock is None:
            return
        record = f"{self.pid} {group} {os.getsid(0)} {self.weight} {self.start:.3f} "
        _ = os.pwrite(self.lock, record.encode() + state + b"\n", 0)

    def watch(self) -> None:
        delay = 0.1
        while not self.done.wait(delay):
            delay = INTERVAL
            size = tree_memory(self.pid, self.group)
            if size is None:
                self.blind = True
            else:
                self.peak = max(self.peak, size)
            if self.suspend and self.lock is not None and self.group is not None:
                self.balance(self.group)

    def balance(self, group: int) -> None:
        # Like Buck2, never pause the oldest running command, so one always
        # finishes. Resume the oldest paused command first, when it fits again.
        limit, _ = capacity()
        me = (self.start, self.pid)
        others = [
            parsed
            for parsed in map(_parse, slot_records(self.directory))
            if parsed is not None and parsed[1] != self.pid
        ]
        running = [other for other in others if other[3] == b"r"]
        if not self.suspended:
            if limit == 0 and any(other[:2] < me for other in running):
                self.suspended = True
                self.publish(group, b"s")
                with suppress(ProcessLookupError):
                    os.killpg(group, signal.SIGSTOP)
            return
        older = any(other[3] == b"s" and other[:2] < me for other in others)
        load = sum(other[2] for other in running)
        if limit and not older and (not load or load + self.weight <= limit):
            with suppress(ProcessLookupError):
                os.killpg(group, signal.SIGCONT)
            self.publish(group, b"r")
            self.suspended = False

    def finish(self, completed: bool) -> None:
        if self.thread is None:
            return
        self.done.set()
        self.thread.join()
        self.thread = None
        if completed and self.history is not None and not self.blind:
            self.history.record(self.peak, time.monotonic() - self.started)
