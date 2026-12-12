"""Serialize foreground agent jobs on crabbot. Only the supervisor holds the lock."""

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


def ancestor_holds_lock(fd: int) -> bool:
    # Linux 64-bit struct flock. Ask the kernel, not an inherited environment
    # flag: env -i can drop a flag and an unrelated job can copy one.
    record = struct.Struct("hhqqi4x")
    request = record.pack(fcntl.F_WRLCK, os.SEEK_SET, 0, 0, 0)
    reply = fcntl.fcntl(fd, fcntl.F_GETLK, request)
    kind, _, _, _, owner = cast(tuple[int, int, int, int, int], record.unpack(reply))
    if kind == fcntl.F_UNLCK:
        return False  # Released since the nonblocking attempt.

    pid = os.getppid()
    while pid > 0:
        if pid == owner:
            return True
        # The command in parentheses may itself contain spaces or parentheses.
        fields = Path(f"/proc/{pid}/stat").read_bytes().rsplit(b")", 1)[1].split()
        pid = int(fields[1])
    return False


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
        if ancestor_holds_lock(fd):
            return False
        print("heavy-run: waiting for the active build or test", file=sys.stderr)
        fcntl.lockf(fd, fcntl.LOCK_EX)
    return True


def run(fd: int, command: list[str]) -> int:
    outer = acquire(fd)
    try:
        if not outer:
            os.execvp(command[0], command)
        # Do not pass the lock to long-lived children such as compiler caches.
        child = subprocess.Popen(command, start_new_session=True)
    except OSError as error:
        print(f"heavy-run: {error}", file=sys.stderr)
        return 127 if isinstance(error, FileNotFoundError) else 126

    def forward(signum: int, _frame: FrameType | None) -> None:
        try:
            os.killpg(child.pid, signum)
        except ProcessLookupError:
            pass  # Already exited.

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT):
        _ = signal.signal(sig, forward)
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
