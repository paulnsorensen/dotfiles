"""Reserve per-user slots for qrun commands."""

from __future__ import annotations

import fcntl
import os
import random
import re
import signal
import stat
import subprocess
import sys
import time
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path
from typing import NamedTuple

from scripts.qrun_capacity import Limit, capacity
from scripts.qrun_order import Place

RECORD_PREFIX = 64
RECORD_SIZE = 128
# Waiting that no named reason causes: probing, claiming and starting.
ADMISSION = "admission checks"


class Admission(NamedTuple):
    """A claimed slot and the load that admission compared with its limit."""

    slot: int
    limit: int
    active: int
    # The resource that set the limit, such as "CPU affinity".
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

    def sample(self, budget: WaitBudget) -> Limit:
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
        try:
            os.kill(os.getpid(), signal.SIGTSTP)
        finally:
            # A cancellation on resume must not count the stopped time as a wait.
            budget.reset_clock()
        _ = signal.signal(signal.SIGTSTP, self.request)
        return True


def _numbered_slots(directory: Path) -> set[Path]:
    # The legacy directory also holds thousands of unrelated temporary files.
    return {
        directory / name
        for name in os.listdir(directory)
        if name.startswith("qrun.") and re.fullmatch(r"qrun\.\d+\.lock", name)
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
_EARLIER = "an earlier command is waiting"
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


def _command_record(record: bytes) -> bool:
    if not record.endswith(b"\n"):
        return False
    prefix = record[:RECORD_PREFIX].split()
    if len(prefix) != 3 or not all(field.isdigit() for field in prefix):
        return False
    if len(record) < RECORD_PREFIX:
        return True
    fields = record[RECORD_PREFIX:].split()
    return len(fields) == 3 and fields[0].isdigit() and int(fields[0]) > 0


def _probe_slot(fd: int, budget: WaitBudget) -> tuple[int | None, str] | None:
    """Return the survivor PID and start status for an occupied slot."""
    locked = _try_lock(fd)
    record = os.pread(fd, RECORD_SIZE, 0)
    pid = _orphan(fd) if locked else None
    if locked and pid is None:
        return None
    # Read the timestamp after the record. A command PID write marks the start.
    info = os.fstat(fd)
    if 0 <= time.time() - info.st_mtime < 1:
        return pid, _STARTING
    if len(record) == 5 and record.startswith(b"\0"):
        if not _stopped(int.from_bytes(record[1:], "big"), budget):
            return pid, _UNRECORDED
        # The wrapper may have published a command before stopping.
        info = os.fstat(fd)
        if info.st_size and 0 <= time.time() - info.st_mtime < 1:
            return pid, _STARTING
        return pid, ""
    return pid, "" if _command_record(record) else _UNRECORDED


def _try_reserve(
    directory: Path,
    legacy: set[Path],
    stop: AdmissionStop,
    budget: WaitBudget,
    place: Place,
) -> tuple[Admission | None, str, str]:
    """Count all slots, including those above a newly reduced limit.

    Return the admission, or the reason to wait and its cause without counts.
    """
    # Check the directory again on each try, because a wait can be long.
    queue = private_queue(directory)
    numbered = _numbered_slots(queue)
    active = 0
    free = None
    survivor = None
    starting = False
    primary = directory / "qrun.lock"
    try:
        for path in (primary, *numbered, *legacy):
            try:
                with _open_lock(path, create=path not in legacy) as fd:
                    occupied = _probe_slot(fd, budget)
                    if occupied is None:
                        if free is None and path not in legacy:
                            free = os.dup(fd)
                        continue
                    pid, reason = occupied
                    if pid is not None:
                        survivor = pid
                    active += 1
                    if reason == _UNRECORDED:
                        return None, reason, reason
                    starting |= reason == _STARTING
            except FileNotFoundError:
                if path not in legacy:
                    raise

        if starting:
            return None, _STARTING, _STARTING
        limit, reason, scope = stop.sample(budget)
        if active >= limit:
            # Drop diagnostic names so causes add up across cgroups.
            cause = reason.partition(" in ")[0]
            if limit == 0:
                place.scope = scope
            else:
                reason = f"{active} running, limit {limit} ({reason})"
            if survivor is not None:
                reason += f"; command {survivor} outlived its qrun"
            return None, reason, cause
        if place.blocker():
            return None, _EARLIER, _EARLIER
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
        self.place: Place | None = None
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
        # A competing scan normally lasts only milliseconds. Stagger the
        # retries instead of losing a full resource poll to each collision.
        delay = random.uniform(0.05, 0.1) if self.cause == _CONTENDED else 0.5
        time.sleep(self.cap_timeout(delay))


def reserve(directory: Path, stop: AdmissionStop, budget: WaitBudget) -> Admission:
    """Wait for a slot, and keep this command's place in the order meanwhile."""
    queue = private_queue(directory)
    try:
        return _wait_for_slot(directory, stop, budget, queue)
    finally:
        if budget.place is not None:
            budget.place.leave()


def _wait_for_slot(
    directory: Path,
    stop: AdmissionStop,
    budget: WaitBudget,
    queue: Path,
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
                    # Rank starts with the first locked check and survives spawn retries.
                    if budget.place is None:
                        budget.place = Place(
                            queue, time.clock_gettime_ns(time.CLOCK_MONOTONIC)
                        )
                    place = budget.place
                    place.scope = None
                    checked = False
                    try:
                        legacy, legacy_mtime, missing = _refresh_legacy(
                            directory, legacy, legacy_mtime, missing
                        )
                        admission, reason, cause = _try_reserve(
                            directory, legacy, stop, budget, place
                        )
                        checked = True
                    finally:
                        # An interrupted check must not leave a registered stop.
                        if checked and admission is None and not stop.pending:
                            place.renew()
                        else:
                            place.leave()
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
        if reason in (_CONTENDED, _STARTING, _EARLIER) and budget.charged < 1.5:
            reason = ""
        if reason and reason != previous:
            print(f"qrun: waiting: {reason}", file=sys.stderr, flush=True)
            previous = reason
        with stop.mask(budget):
            budget.sleep()
