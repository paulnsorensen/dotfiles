"""Queue foreground commands for this user on Linux and macOS."""

from __future__ import annotations

import fcntl
import os
import signal
import stat
import sys
import time
from contextlib import suppress
from pathlib import Path

CANCEL = (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM)
WAITING = "qrun: waiting for the shared command slot"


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


def wait_for_orphan(lock: int) -> None:
    """Wait for a command that kept running after a SIGKILL ended its wrapper."""
    try:
        pid, group, session = map(int, os.pread(lock, 64, 0).split())
    except ValueError:
        return
    told = False
    while True:
        try:
            # The group and session reject a process that reuses the ID.
            if os.getpgid(pid) != group:
                return
            with suppress(PermissionError):
                if os.getsid(pid) != session:
                    return
        except OSError:
            return
        if not told:
            print(
                f"qrun: waiting for command {pid}, which outlived its qrun",
                file=sys.stderr,
                flush=True,
            )
            told = True
        time.sleep(0.2)


def run(command: list[str], lock: int, ignored: set[int]) -> int:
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
    pid = os.posix_spawnp(
        command[0],
        command,
        os.environ,
        setpgroup=0 if leader else None,
        setsigdef=(signal.SIGPIPE, signal.SIGXFSZ),
    )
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

    lock = directory / "qrun.lock"
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(lock, flags, 0o600)
    try:
        info = os.fstat(fd)
        # qrun writes to this file, so a hard link to another file is unsafe.
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_nlink != 1
        ):
            sys.exit(f"qrun: unsafe lock file: {lock}")

        # Only this process holds the lock. Python opens fd close-on-exec, so
        # commands cannot release it early or pass it to persistent descendants.
        # A shell makes a background command ignore SIGINT and SIGQUIT, and
        # nohup makes it ignore SIGHUP. Keep that for the command.
        ignored = {sig for sig in CANCEL if signal.getsignal(sig) == signal.SIG_IGN}
        if signal.SIGINT not in ignored:
            _ = signal.signal(signal.SIGINT, signal.SIG_DFL)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(WAITING, file=sys.stderr, flush=True)
            fcntl.flock(fd, fcntl.LOCK_EX)
        wait_for_orphan(fd)
        os.ftruncate(fd, 0)
        os.environ["QRUN_ACTIVE"] = str(os.getpid())
        return run(sys.argv[1:], fd, ignored)
    finally:
        os.close(fd)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except OSError as error:
        sys.exit(f"qrun: {error}")
