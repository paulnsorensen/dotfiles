"""Reserve per-user slots for qrun commands."""

from __future__ import annotations

import fcntl
import os
import re
import signal
import stat
import subprocess
import sys
import time
from collections.abc import Generator
from contextlib import contextmanager, suppress
from pathlib import Path

from scripts.qrun_capacity import capacity


def _orphan(lock: int) -> int | None:
    """A command can outlive its wrapper, and still occupies this slot."""
    try:
        pid, group, session = map(int, os.pread(lock, 64, 0).split())
        # The group and session reject a process that reuses the ID.
        if pid <= 0 or os.getpgid(pid) != group:
            return None
        with suppress(PermissionError):
            if os.getsid(pid) != session:
                return None
    except (ProcessLookupError, ValueError, OverflowError):
        return None
    return pid


@contextmanager
def _open_lock(path: Path, *, create: bool = True) -> Generator[int, None, None]:
    # Only the wrapper holds these close-on-exec descriptors. A command can
    # close extra files or leave persistent children without affecting a slot.
    flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
    fd = os.open(path, flags | (os.O_CREAT if create else 0), 0o600)
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_nlink != 1
            or stat.S_IMODE(info.st_mode) & ~0o600
        ):
            sys.exit(f"qrun: unsafe lock file: {path}")
        yield fd
    finally:
        os.close(fd)


class _StopAdmission(Exception):
    """Interrupt an admission sample so the wrapper can stop without locks."""


class AdmissionStop:
    pending: bool = False
    sampling: bool = False

    def __init__(self, native: bool = False) -> None:
        self.native: bool = native

    @contextmanager
    def mask(self) -> Generator[None, None, None]:
        if not self.native:
            yield
            return
        # A native stop must not leave the admission gate locked.
        previous = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTSTP})
        try:
            yield
        finally:
            _ = signal.pthread_sigmask(signal.SIG_SETMASK, previous)

    def request(self, _signum: int, _frame: object) -> None:
        self.pending = True
        if self.sampling:
            raise _StopAdmission

    def sample(self) -> tuple[int, str]:
        try:
            self.sampling = True
            if self.pending:
                raise _StopAdmission
            return capacity()
        finally:
            self.sampling = False

    def pause_if_pending(self) -> bool:
        if not self.pending:
            return False
        self.pending = False
        _ = signal.signal(signal.SIGTSTP, signal.SIG_DFL)
        os.kill(os.getpid(), signal.SIGTSTP)
        _ = signal.signal(signal.SIGTSTP, self.request)
        return True


def _numbered_slots(directory: Path) -> set[Path]:
    return {
        path
        for path in directory.iterdir()
        if re.fullmatch(r"qrun\.\d+\.lock", path.name)
    }


def _next_slot(directory: Path, numbered: set[Path]) -> Path:
    number = 2
    while (path := directory / f"qrun.{number}.lock") in numbered:
        number += 1
    return path


def _private_queue(directory: Path) -> Path:
    queue = directory / "qrun"
    queue.mkdir(mode=0o700, exist_ok=True)
    info = queue.lstat()
    if (
        not stat.S_ISDIR(info.st_mode)
        or info.st_uid != os.getuid()
        or stat.S_IMODE(info.st_mode) != 0o700
    ):
        sys.exit(f"qrun: unsafe lock directory: {queue}")
    return queue


def _try_lock(fd: int) -> bool:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    return True


_STARTING = "another command is starting"
_CONTENDED = "admission lock is busy"
_UNRECORDED = "another wrapper has not recorded its command yet"


def _stopped(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        state = subprocess.check_output(
            ["/bin/ps", "-o", "state=", "-p", str(pid)],
            stderr=subprocess.DEVNULL,
            timeout=0.2,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return state.lstrip().startswith(b"T")


def _probe_slot(fd: int) -> tuple[int | None, str] | None:
    """Return the survivor PID and start status for an occupied slot."""
    locked = _try_lock(fd)
    pid = _orphan(fd) if locked else None
    if locked and pid is None:
        return None
    record = os.pread(fd, 64, 0)
    # Read the timestamp after the record. A command PID write marks the start.
    info = os.fstat(fd)
    if 0 <= time.time() - info.st_mtime < 1:
        return pid, _STARTING
    if len(record) == 5 and record.startswith(b"\0"):
        if not _stopped(int.from_bytes(record[1:], "big")):
            return pid, _UNRECORDED
        # The wrapper may have published a command before stopping.
        info = os.fstat(fd)
        if info.st_size and 0 <= time.time() - info.st_mtime < 1:
            return pid, _STARTING
    return pid, "" if record else _UNRECORDED


def _try_reserve(
    directory: Path, queue: Path, legacy: set[Path], stop: AdmissionStop
) -> tuple[int | None, str]:
    """Count all slots, including those above a newly reduced limit."""
    numbered = _numbered_slots(queue)
    active = 0
    free = None
    survivor = None
    starting = False
    try:
        for path in (directory / "qrun.lock", *numbered, *legacy):
            try:
                with _open_lock(path, create=path not in legacy) as fd:
                    occupied = _probe_slot(fd)
                    if occupied is None:
                        if free is None and path not in legacy:
                            free = os.dup(fd)
                        continue
                    pid, reason = occupied
                    if pid is not None:
                        survivor = pid
                    active += 1
                    if reason == _UNRECORDED:
                        return None, reason
                    starting |= reason == _STARTING
            except FileNotFoundError:
                if path not in legacy:
                    raise

        if starting:
            return None, _STARTING
        limit, reason = stop.sample()
        if active >= limit:
            if limit:
                reason = f"{active} running, limit {limit} ({reason})"
            if survivor is not None:
                reason += f"; command {survivor} outlived its qrun"
            return None, reason
        if free is None:
            with _open_lock(_next_slot(queue, numbered)) as fd:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                free = os.dup(fd)
        os.ftruncate(free, 0)
        if stop.native:
            # Publish the wrapper PID before unmasking. This marker is shorter
            # than a command record and does not count as an orphan.
            _ = os.write(free, b"\0" + os.getpid().to_bytes(4, "big"))
        slot, free = free, None
        return slot, ""
    finally:
        if free is not None:
            os.close(free)


def _refresh_legacy(
    directory: Path, legacy: set[Path], mtime: int | None, missing: Path
) -> tuple[set[Path], int, Path]:
    current = directory.stat().st_mtime_ns
    # Older checkouts fill the first missing number. Check it even when
    # creation can share a directory timestamp.
    if current != mtime or os.path.lexists(missing):
        legacy = _numbered_slots(directory)
        missing = _next_slot(directory, legacy)
    return legacy, current, missing


def reserve(directory: Path, stop: AdmissionStop) -> int:
    # Serialize the snapshot and claim, never the sleep or the command.
    legacy: set[Path] = set()
    legacy_mtime = None
    missing = _next_slot(directory, legacy)
    previous = ""
    waiting_since = time.monotonic()
    while True:
        try:
            with stop.mask(), _open_lock(directory / "qrun.admit.lock") as gate:
                reason = _CONTENDED
                if _try_lock(gate):
                    legacy, legacy_mtime, missing = _refresh_legacy(
                        directory, legacy, legacy_mtime, missing
                    )
                    slot, reason = _try_reserve(
                        directory, _private_queue(directory), legacy, stop
                    )
                    if slot is not None:
                        return slot
        except _StopAdmission:
            reason = ""
        if stop.pause_if_pending():
            previous = ""
            waiting_since = time.monotonic()
            continue
        if reason in (_CONTENDED, _STARTING) and time.monotonic() - waiting_since < 1.5:
            reason = ""
        if reason and reason != previous:
            print(f"qrun: waiting: {reason}", file=sys.stderr, flush=True)
            previous = reason
        time.sleep(0.5)
