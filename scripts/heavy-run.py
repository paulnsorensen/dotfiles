"""Serialize foreground agent jobs on crabbot. Only the supervisor holds the lock."""

import ctypes
import fcntl
import os
import signal
import stat
import struct
import subprocess
import sys
from pathlib import Path
from types import FrameType
from typing import cast

FORWARDED = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT)
PR_SET_PDEATHSIG = 1  # From <linux/prctl.h>.


def lock_owner(fd: int) -> int | None:
    """Return the pid that holds the lock, or None when the lock is free.

    The kernel reports pid 0 for an owner in another PID namespace.
    """
    # Linux 64-bit struct flock. Ask the kernel, not an inherited environment
    # flag: env -i can drop a flag and an unrelated job can copy one.
    record = struct.Struct("hhqqi4x")
    request = record.pack(fcntl.F_WRLCK, os.SEEK_SET, 0, 0, 0)
    reply = fcntl.fcntl(fd, fcntl.F_GETLK, request)
    kind, _, _, _, owner = cast(tuple[int, int, int, int, int], record.unpack(reply))
    return None if kind == fcntl.F_UNLCK else owner


def is_ancestor(owner: int) -> bool:
    pid = os.getppid()
    while pid > 0:
        if pid == owner:
            return True
        try:
            # The command in parentheses may itself contain spaces or parentheses.
            fields = Path(f"/proc/{pid}/stat").read_bytes().rsplit(b")", 1)[1].split()
        except (FileNotFoundError, ProcessLookupError):
            return False  # A parent exited during the walk. Wait for the slot.
        pid = int(fields[1])
    return False


def describe(owner: int) -> str:
    """Name the job that holds the slot, for the wait line."""
    if owner <= 0:
        return "a job in another PID namespace"
    try:
        argv = Path(f"/proc/{owner}/cmdline").read_bytes().split(b"\0")[:-1]
    except OSError:
        return f"pid {owner}"
    # The supervisor runs as: python3 -I heavy-run.py LOCK -- COMMAND [ARG ...]
    job = argv[argv.index(b"--") + 1 :] if b"--" in argv else argv
    return f"pid {owner}: {' '.join(os.fsdecode(b' '.join(job)).split())}"


def acquire(fd: int) -> bool:
    """Return False when an ancestor already holds this slot."""
    info = os.fstat(fd)
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_uid != os.getuid()
        or info.st_nlink != 1
    ):
        raise OSError("unsafe admission lock")
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        owner = lock_owner(fd)
        # None means that the lock was released since the nonblocking attempt.
        if owner is not None:
            if is_ancestor(owner):
                return False
            print(
                f"heavy-run: waiting for the active build or test ({describe(owner)})",
                file=sys.stderr,
            )
        fcntl.lockf(fd, fcntl.LOCK_EX)
    return True


def run(fd: int, command: list[str]) -> int:
    outer = acquire(fd)
    supervisor = os.getpid()
    libc = ctypes.CDLL(None)

    def tie_to_supervisor() -> None:
        """Run in the job before exec."""
        _ = signal.pthread_sigmask(signal.SIG_UNBLOCK, FORWARDED)
        # A killed supervisor forwards nothing, and the kernel releases its lock.
        # Ask the kernel to end the job in that case.
        _ = libc.prctl(PR_SET_PDEATHSIG, signal.SIGTERM)
        if os.getppid() != supervisor:  # The supervisor died before prctl.
            os.kill(os.getpid(), signal.SIGTERM)

    try:
        if not outer:
            # Python ignores these two signals at startup. Popen restores the
            # default action for the outer job. Do the same for a nested job.
            for sig in (signal.SIGPIPE, signal.SIGXFSZ):
                _ = signal.signal(sig, signal.SIG_DFL)
            os.execvp(command[0], command)
        # Hold a cancellation that arrives before the handlers exist.
        _ = signal.pthread_sigmask(signal.SIG_BLOCK, FORWARDED)
        # Do not pass the lock to long-lived children such as compiler caches.
        # preexec_fn is safe here because the supervisor has one thread.
        child = subprocess.Popen(
            command, start_new_session=True, preexec_fn=tie_to_supervisor
        )
    except OSError as error:
        print(f"heavy-run: {error}", file=sys.stderr)
        return 127 if isinstance(error, FileNotFoundError) else 126

    def forward(signum: int, _frame: FrameType | None) -> None:
        try:
            os.killpg(child.pid, signum)
        except ProcessLookupError:
            pass  # Already exited.

    for sig in FORWARDED:
        _ = signal.signal(sig, forward)
    _ = signal.pthread_sigmask(signal.SIG_UNBLOCK, FORWARDED)
    status = child.wait()
    return status if status >= 0 else 128 - status


def main(args: list[str]) -> int:
    if len(args) < 3 or args[1] != "--":
        print("usage: heavy-run -- COMMAND [ARG ...]", file=sys.stderr)
        return 2
    if sys.platform != "linux" or struct.calcsize("P") != 8:
        print("heavy-run: requires 64-bit Linux", file=sys.stderr)
        return 125
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
    try:
        fd = os.open(args[0], flags, 0o600)
        try:
            return run(fd, args[2:])
        finally:
            os.close(fd)
    except KeyboardInterrupt:
        return 130
    except OSError as error:
        print(f"heavy-run: {error}", file=sys.stderr)
        return 125


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
