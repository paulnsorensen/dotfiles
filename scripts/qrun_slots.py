"""Reserve per-user slots for qrun commands."""

from __future__ import annotations

import fcntl
import math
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
from typing import NamedTuple

from scripts.qrun_capacity import capacity

RECORD_PREFIX = 64
RECORD_SIZE = 128
# Waiting that no named reason causes: probing, claiming and starting.
ADMISSION = "admission checks"


class Admission(NamedTuple):
    """A claimed slot and the load that admission compared with its limit."""

    slot: int
    limit: int
    active: int
    # The resource that set the limit, such as "memory headroom in host".
    reason: str


def live_pid(fields: list[bytes]) -> int | None:
    """Reject a reused PID unless it still has the recorded group and session."""
    try:
        pid, group, session = map(int, fields[:3])
        if min(pid, group, session) <= 0 or os.getpgid(pid) != group:
            return None
        try:
            return pid if os.getsid(pid) == session else None
        except PermissionError:
            # macOS can deny a different session. The live group still matches.
            return pid
    except (ProcessLookupError, PermissionError, ValueError, OverflowError):
        return None


def _orphan(lock: int) -> int | None:
    """A command can outlive its wrapper, and still occupies this slot."""
    return live_pid(os.pread(lock, RECORD_PREFIX, 0).split())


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
    pending_since: float = 0.0

    def __init__(self, native: bool = False) -> None:
        self.native: bool = native

    @contextmanager
    def mask(self, budget: WaitBudget) -> Generator[None, None, None]:
        if not self.native:
            yield
            return
        # Charge active time before a native stop or resume can change the clock.
        previous = signal.pthread_sigmask(
            signal.SIG_BLOCK, {signal.SIGTSTP, signal.SIGCONT}
        )
        try:
            yield
        finally:
            # A pending SIGTSTP can stop us as soon as the mask is restored.
            budget.charge(time.monotonic())
            _ = signal.pthread_sigmask(signal.SIG_SETMASK, previous)

    def request(self, _signum: int, _frame: object) -> None:
        if not self.pending:
            self.pending_since = time.monotonic()
        self.pending = True
        if self.sampling:
            raise _StopAdmission

    def sample(self, budget: WaitBudget) -> tuple[int, str]:
        try:
            self.sampling = True
            if self.pending:
                raise _StopAdmission
            return capacity(budget.cap_timeout)
        finally:
            self.sampling = False

    def pause_if_pending(self, budget: WaitBudget) -> bool:
        if not self.pending:
            return False
        budget.charge(self.pending_since)
        self.pending = False
        _ = signal.signal(signal.SIGTSTP, signal.SIG_DFL)
        os.kill(os.getpid(), signal.SIGTSTP)
        _ = signal.signal(signal.SIGTSTP, self.request)
        budget.reset_clock()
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


def private_queue(directory: Path) -> Path:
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


def _stopped(pid: int, budget: WaitBudget) -> bool:
    if pid <= 0:
        return False
    try:
        state = subprocess.check_output(
            ["/bin/ps", "-o", "state=", "-p", str(pid)],
            stderr=subprocess.DEVNULL,
            timeout=budget.cap_timeout(0.2),
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return state.lstrip().startswith(b"T")


def _record_metadata(record: bytes) -> tuple[int, float, bytes] | None:
    if len(record) <= RECORD_PREFIX or not record.endswith(b"\n"):
        return None
    prefix = record[:RECORD_PREFIX].split()
    fields = record[RECORD_PREFIX:].split()
    if len(prefix) != 3 or not all(field.isdigit() for field in prefix):
        return None
    if len(fields) != 3 or fields[2] not in (b"r", b"s"):
        return None
    try:
        weight, start = int(fields[0]), float(fields[1])
    except ValueError:
        return None
    if weight < 1 or not math.isfinite(start) or start <= 0:
        return None
    return weight, start, fields[2]


def peer_record(record: bytes) -> tuple[float, int, int, bytes] | None:
    """Return the start time, PID, weight and state of a running command."""
    metadata = _record_metadata(record)
    if metadata is None:
        return None
    weight, start, state = metadata
    if start > time.time():
        return None
    pid = live_pid(record[:RECORD_PREFIX].split())
    return (start, pid, weight, state) if pid is not None else None


def _probe_slot(fd: int, budget: WaitBudget) -> tuple[int | None, str, int] | None:
    """Return the survivor PID, start status and weight for an occupied slot."""
    locked = _try_lock(fd)
    record = os.pread(fd, RECORD_SIZE, 0)
    pid = _orphan(fd) if locked else None
    if locked and pid is None:
        return None
    # Read the timestamp after the record. A command PID write marks the start.
    info = os.fstat(fd)
    if 0 <= time.time() - info.st_mtime < 1:
        return pid, _STARTING, 1
    if len(record) == 5 and record.startswith(b"\0"):
        if not _stopped(int.from_bytes(record[1:], "big"), budget):
            return pid, _UNRECORDED, 1
        # The wrapper may have published a command before stopping.
        info = os.fstat(fd)
        if info.st_size and 0 <= time.time() - info.st_mtime < 1:
            return pid, _STARTING, 1
        return pid, "", 1
    metadata = _record_metadata(record)
    if metadata is not None:
        return pid, "", metadata[0]
    fields = record.split()
    if (
        len(record) < RECORD_PREFIX
        and record.endswith(b"\n")
        and len(fields) == 3
        and all(field.isdigit() for field in fields)
    ):
        return pid, "", 1
    return pid, _UNRECORDED, 1


def _try_reserve(
    directory: Path,
    queue: Path,
    legacy: set[Path],
    stop: AdmissionStop,
    weight: int,
    budget: WaitBudget,
) -> tuple[Admission | None, str, str]:
    """Count all slots, including those above a newly reduced limit.

    Return the admission, or the reason to wait and its cause without counts.
    """
    numbered = _numbered_slots(queue)
    active = 0
    free = None
    survivor = None
    starting = False
    try:
        for path in (directory / "qrun.lock", *numbered, *legacy):
            try:
                with _open_lock(path, create=path not in legacy) as fd:
                    occupied = _probe_slot(fd, budget)
                    if occupied is None:
                        if free is None and path not in legacy:
                            free = os.dup(fd)
                        continue
                    pid, reason, used = occupied
                    if pid is not None:
                        survivor = pid
                    active += used
                    if reason == _UNRECORDED:
                        return None, reason, reason
                    starting |= reason == _STARTING
            except FileNotFoundError:
                if path not in legacy:
                    raise

        if starting:
            return None, _STARTING, _STARTING
        limit, reason = stop.sample(budget)
        # A heavy command can start alone even above the limit, or it would
        # never start. A zero limit still stops every new command.
        if limit == 0 or (active and active + weight > limit):
            # Drop the scope, such as "in host", so causes add up across groups.
            cause = reason.split(" in ", 1)[0]
            if limit:
                need = f", needs {weight}" if weight != 1 else ""
                reason = f"{active} running{need}, limit {limit} ({reason})"
            if survivor is not None:
                reason += f"; command {survivor} outlived its qrun"
            return None, reason, cause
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
        return Admission(slot, limit, active, reason), "", ""
    finally:
        if free is not None:
            os.close(free)


def slot_records(directory: Path) -> list[bytes]:
    """Read every command record without taking a lock."""
    queue = directory / "qrun"
    paths = [directory / "qrun.lock"]
    for parent in (queue, directory):
        with suppress(OSError):
            paths.extend(sorted(_numbered_slots(parent)))
    records: list[bytes] = []
    for path in paths:
        with suppress(OSError):
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            try:
                records.append(os.pread(fd, RECORD_SIZE, 0))
            finally:
                os.close(fd)
    return records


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


class QueueTimeout(Exception):
    """The command waited longer than its limit and did not start."""


class WaitBudget:
    """Count active waiting across admission and spawn retries, by cause."""

    def __init__(self, max_wait: float) -> None:
        self.max_wait: float = max_wait
        self.charged: float = 0.0
        self.mark: float = time.monotonic()
        self.resumed: float = self.mark
        self.reason: str = ""
        self.cause: str = ADMISSION
        self.causes: dict[str, float] = {}

    def charge(self, now: float) -> None:
        spent = max(0.0, now - max(self.mark, self.resumed))
        self.charged += spent
        self.causes[self.cause] = self.causes.get(self.cause, 0.0) + spent
        self.mark = now

    def reset_clock(self) -> None:
        # Keep the resume mark separate because SIGCONT can interrupt charge().
        self.resumed = time.monotonic()

    def check(self, reason: str = "", cause: str | None = None) -> None:
        self.reason = reason or self.reason
        self.charge(time.monotonic())
        # Charge the time until the next check to this cause.
        if cause is not None:
            self.cause = cause or ADMISSION
        if self.max_wait and self.charged >= self.max_wait:
            raise QueueTimeout(self.reason)

    def cap_timeout(self, default: float) -> float:
        self.check()
        if not self.max_wait:
            return default
        return min(default, self.max_wait - self.charged)

    def sleep(self) -> None:
        self.check()
        delay = min(0.5, self.max_wait - self.charged) if self.max_wait else 0.5
        time.sleep(max(0.0, delay))


def reserve(
    directory: Path, stop: AdmissionStop, weight: int, budget: WaitBudget
) -> Admission:
    # Serialize the snapshot and claim, never the sleep or the command.
    legacy: set[Path] = set()
    legacy_mtime = None
    missing = _next_slot(directory, legacy)
    previous = ""
    while True:
        if stop.pause_if_pending(budget):
            previous = ""
        # Charge the sleep to the last cause. The scan below is admission work.
        budget.check(cause=ADMISSION)
        admission = None
        reason = cause = _CONTENDED
        try:
            with stop.mask(budget), _open_lock(directory / "qrun.admit.lock") as gate:
                if _try_lock(gate):
                    legacy, legacy_mtime, missing = _refresh_legacy(
                        directory, legacy, legacy_mtime, missing
                    )
                    admission, reason, cause = _try_reserve(
                        directory,
                        private_queue(directory),
                        legacy,
                        stop,
                        weight,
                        budget,
                    )
            if stop.pending:
                previous = ""
                continue
            budget.check(reason, cause)
            if admission is not None:
                claimed, admission = admission, None
                return claimed
        except _StopAdmission:
            continue
        finally:
            if admission is not None:
                os.close(admission.slot)
        if reason in (_CONTENDED, _STARTING) and budget.charged < 1.5:
            reason = ""
        if reason and reason != previous:
            print(f"qrun: waiting: {reason}", file=sys.stderr, flush=True)
            previous = reason
        with stop.mask(budget):
            budget.sleep()
