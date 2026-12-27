"""Record the running command and measure its observed memory use."""

from __future__ import annotations

import os
import resource
import subprocess
import threading
import time
from contextlib import suppress

from scripts.qrun_slots import RECORD_PREFIX

INTERVAL = 0.5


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

    # A failed sample makes the peak unknown.
    blind: bool = False

    def __init__(self, sampling: bool) -> None:
        self.sampling: bool = sampling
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

    def attach(self, pid: int, group: int, lock: int, leader: bool) -> None:
        self.pid = pid
        # Only a command in its own group can be sampled without its caller.
        self.group = group if leader else None
        self.started = time.monotonic()
        self._publish(lock, group)

    def start_watching(self) -> None:
        if self.sampling:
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
        metadata = f"1 {time.time()} r\n".encode()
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
                    # Other errors do not prove that the child was reaped.
                    pass
            self.blind = True
            return

    def stop_watching(self) -> None:
        self.elapsed = time.monotonic() - self.started
        self.done.set()

    def join(self) -> None:
        if self.thread is not None:
            self.thread.join()
            self.thread = None
