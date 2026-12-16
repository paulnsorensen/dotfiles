"""Queue foreground commands for this user on Linux and macOS."""

from __future__ import annotations

import fcntl
import os
import re
import signal
import stat
import sys
import time
from collections.abc import Generator
from contextlib import contextmanager, suppress
from pathlib import Path

# -IS excludes both the caller's project and our scripts. Add only our checkout.
sys.path.append(str(Path(__file__).resolve().parents[1]))
from scripts.qrun_capacity import capacity

CANCEL = (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM)


def terminal() -> int | None:
    """Return a standard stream whose terminal has this group in the foreground."""
    for fd in range(3):
        with suppress(OSError):
            if os.tcgetpgrp(fd) == os.getpgrp():
                return fd
    return None


def give_terminal(tty: int | None, group: int) -> None:
    if tty is not None:
        previous = signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        try:
            os.tcsetpgrp(tty, group)
        finally:
            _ = signal.signal(signal.SIGTTOU, previous)


def orphan(lock: int) -> int | None:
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
def open_lock(path: Path, *, create: bool = True) -> Generator[int, None, None]:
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


class StopAdmission(Exception):
    """Interrupt an admission sample so the wrapper can stop without locks."""


class AdmissionStop:
    pending: bool = False
    sampling: bool = False

    def request(self, _signum: int, _frame: object) -> None:
        self.pending = True
        if self.sampling:
            raise StopAdmission

    def sample(self) -> tuple[int, str]:
        try:
            self.sampling = True
            if self.pending:
                raise StopAdmission
            return capacity()
        finally:
            self.sampling = False

    def pause(self) -> None:
        if self.pending:
            self.pending = False
            _ = signal.signal(signal.SIGTSTP, signal.SIG_DFL)
            os.kill(os.getpid(), signal.SIGTSTP)
            _ = signal.signal(signal.SIGTSTP, self.request)


def numbered_slots(directory: Path) -> set[Path]:
    return {
        path
        for path in directory.iterdir()
        if re.fullmatch(r"qrun\.\d+\.lock", path.name)
    }


def next_slot(directory: Path, numbered: set[Path]) -> Path:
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


def try_lock(fd: int) -> bool:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    return True


STARTING = "another command is starting"
CONTENDED = "admission lock is busy"


def try_reserve(
    directory: Path, queue: Path, legacy: set[Path], stop: AdmissionStop
) -> tuple[int | None, str]:
    """Count all slots, including those above a newly reduced limit."""
    numbered = numbered_slots(queue)
    active = 0
    free = None
    survivor = None
    starting = False
    try:
        for path in (directory / "qrun.lock", *numbered, *legacy):
            try:
                with open_lock(path, create=path not in legacy) as fd:
                    locked = try_lock(fd)
                    pid = orphan(fd) if locked else None
                    if locked and pid is None:
                        if free is None and path not in legacy:
                            free = os.dup(fd)
                        continue
                    if pid is not None:
                        survivor = pid
                    active += 1
                    # A command PID write timestamps the start, even after SIGKILL.
                    info = os.fstat(fd)
                    if 0 <= time.time() - info.st_mtime < 1:
                        starting = True
                    elif not info.st_size:
                        return None, "another wrapper has not recorded its command yet"
            except FileNotFoundError:
                if path not in legacy:
                    raise

        if starting:
            return None, STARTING
        limit, reason = stop.sample()
        if active >= limit:
            if limit:
                reason = f"{active} running, limit {limit} ({reason})"
            if survivor is not None:
                reason += f"; command {survivor} outlived its qrun"
            return None, reason
        if free is None:
            with open_lock(next_slot(queue, numbered)) as fd:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                free = os.dup(fd)
        os.ftruncate(free, 0)
        slot, free = free, None
        return slot, ""
    finally:
        if free is not None:
            os.close(free)


def reserve(directory: Path, stop: AdmissionStop) -> int:
    # Serialize the snapshot and claim, never the sleep or the command.
    legacy: set[Path] = set()
    legacy_mtime = None
    missing = next_slot(directory, legacy)
    previous = ""
    waiting_since = time.monotonic()
    while True:
        try:
            with open_lock(directory / "qrun.admit.lock") as gate:
                reason = CONTENDED
                if try_lock(gate):
                    mtime = directory.stat().st_mtime_ns
                    # An older checkout fills the first missing number. Check
                    # it even when creation can share a directory timestamp.
                    if mtime != legacy_mtime or os.path.lexists(missing):
                        legacy = numbered_slots(directory)
                        legacy_mtime = mtime
                        missing = next_slot(directory, legacy)
                    slot, reason = try_reserve(
                        directory, private_queue(directory), legacy, stop
                    )
                    if slot is not None:
                        return slot
        except StopAdmission:
            reason = ""
        if stop.pending:
            stop.pause()
            previous = ""
            waiting_since = time.monotonic()
            continue
        if reason in (CONTENDED, STARTING) and time.monotonic() - waiting_since < 1.5:
            reason = ""
        if reason and reason != previous:
            print(f"qrun: waiting: {reason}", file=sys.stderr, flush=True)
            previous = reason
        time.sleep(0.5)


def run(
    command: list[str], lock: int, ignored: set[signal.Signals], stop: AdmissionStop
) -> int:
    # A job leader gives the command its own group, so terminal signals reach
    # it only once and a cancellation sent to this PID alone reaches the whole
    # command. Inside another job, such as a script loop or a pipeline, the
    # command stays in the caller's group, so Ctrl-C also stops the caller.
    # Never take a terminal that belongs to another foreground job.
    leader = os.getpgrp() == os.getpid()
    tty = terminal() if leader else None
    child = None
    pending = None

    def send(pid: int, signum: int) -> None:
        with suppress(ProcessLookupError):
            if leader:
                os.killpg(pid, signum)
            else:
                os.kill(pid, signum)

    def forward(signum: int, _frame: object) -> None:
        nonlocal pending
        if child is None:
            pending = signum
        elif leader or signum in (signal.SIGHUP, signal.SIGTERM) or terminal() is None:
            send(child, signum)
        # A terminal sends Ctrl-C and Ctrl-\ to its whole foreground group, so
        # the command in this group already has the signal.

    # A signal that the caller ignores stays ignored, so the command inherits it.
    for sig in CANCEL:
        if sig not in ignored:
            _ = signal.signal(sig, forward)

    # posix_spawnp sets the group atomically, including on macOS Python 3.9.
    args = (command[0], command, os.environ)
    defaults = (signal.SIGPIPE, signal.SIGXFSZ)
    if leader:
        pid = os.posix_spawnp(*args, setpgroup=0, setsigdef=defaults)
    else:
        pid = os.posix_spawnp(*args, setsigdef=defaults)
    child = pid
    # A SIGKILL can end this wrapper and free the lock while the command runs.
    # This record makes the next holder wait for the command. A SIGKILL between
    # the spawn and this write still frees the slot early.
    _ = os.pwrite(
        lock, f"{pid} {pid if leader else os.getpgrp()} {os.getsid(0)}\n".encode(), 0
    )
    try:
        if tty is not None:
            give_terminal(tty, pid)
            # An immediate read before the handoff can stop the group with SIGTTIN.
            send(pid, signal.SIGCONT)
        if signal.getsignal(signal.SIGTSTP) != signal.SIG_IGN:
            _ = signal.signal(signal.SIGTSTP, signal.SIG_DFL)
            if stop.pending:
                if leader:
                    send(pid, signal.SIGTSTP)
                else:
                    os.kill(os.getpid(), signal.SIGTSTP)
        if pending is not None:
            send(pid, pending)
        while True:
            _, result = os.waitpid(pid, os.WUNTRACED if leader else 0)
            if not os.WIFSTOPPED(result):
                break
            # Ctrl-Z or a background terminal read stopped the command. Stop this
            # wrapper too, so the shell sees the job stop and takes the terminal.
            give_terminal(tty, os.getpgrp())
            os.kill(os.getpid(), signal.SIGTSTP)
            # The shell continued the job. Resume the command in the same place.
            tty = terminal()
            give_terminal(tty, pid)
            send(pid, signal.SIGCONT)
        os.ftruncate(lock, 0)
    finally:
        child = None
        give_terminal(tty, os.getpgrp())
    status = os.waitstatus_to_exitcode(result)
    if status < 0:
        sig = -status
        if sig != signal.SIGKILL:
            _ = signal.signal(sig, signal.SIG_DFL)
        os.kill(os.getpid(), sig)
    return status


def nested() -> bool:
    """Report whether a live qrun runs this process tree."""
    # A persistent process keeps QRUN_ACTIVE after its qrun exits, so check the PID.
    try:
        holder = int(os.environ.get("QRUN_ACTIVE", "0"))
        if holder > 0:
            os.kill(holder, 0)
            return True
    except (ValueError, OSError):
        # A malformed value or an ended holder means no qrun runs this tree.
        return False
    return False


def main() -> int:
    if len(sys.argv) == 1:
        sys.exit("usage: qrun COMMAND [ARG ...]")
    if nested():
        sys.exit("qrun: do not nest qrun or qjust; run the inner command directly")

    # This private directory is writable in agent sandboxes and ordinary shells.
    # TMPDIR and XDG_CACHE_HOME can differ between callers. Codex grants the
    # write access in chezmoi/.chezmoidata/codex.yaml (writable_roots), and
    # tests/qrun.bats fails when the two paths differ.
    home = Path(os.environ.get("HOME", ""))
    if not home.is_absolute():
        sys.exit("qrun: HOME must be an absolute path")
    directory = home / ".cache" / "codex-tmp"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = directory.lstat()
    if (
        not stat.S_ISDIR(info.st_mode)
        or info.st_uid != os.getuid()
        or info.st_mode & 0o022
    ):
        sys.exit(f"qrun: unsafe lock directory: {directory}")

    # Keep dispositions inherited from a background shell or nohup.
    ignored = {sig for sig in CANCEL if signal.getsignal(sig) == signal.SIG_IGN}
    if signal.SIGINT not in ignored:
        _ = signal.signal(signal.SIGINT, signal.SIG_DFL)
    stop = AdmissionStop()
    if signal.getsignal(signal.SIGTSTP) != signal.SIG_IGN:
        _ = signal.signal(signal.SIGTSTP, stop.request)
    os.environ["QRUN_ACTIVE"] = str(os.getpid())
    while True:
        slot = reserve(directory, stop)
        try:
            # After this check, run hands any stop to the starting command.
            if not stop.pending:
                return run(sys.argv[1:], slot, ignored, stop)
        finally:
            os.close(slot)
        stop.pause()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except OSError as error:
        sys.exit(f"qrun: {error}")
