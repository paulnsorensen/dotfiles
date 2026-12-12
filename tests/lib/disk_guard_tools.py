"""Exercise Linux disk-guard commands on macOS using the same kernel operations."""

import fcntl
import os
import signal
import sys


def _flock(fd: int, operation: int, argv: list[str]) -> int:
    try:
        fcntl.flock(fd, operation)
    except BlockingIOError:
        return 1
    if not argv:
        return 0
    os.set_inheritable(fd, True)
    return os.execvp(argv[0], argv)


def main(command: str, *args: str) -> int:
    if command == "flock":
        flag, target, *argv = args
        operation = {"-n": fcntl.LOCK_EX | fcntl.LOCK_NB, "-u": fcntl.LOCK_UN}[flag]
        if not argv:
            return _flock(int(target), operation, argv)
        fd = os.open(target, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            return _flock(fd, operation, argv)
        finally:
            # A successful exec inherits the lock and never returns here.
            os.close(fd)
    if command == "setsid":
        os.setsid()
    elif command == "timeout":
        _ = signal.alarm(int(args[0]))
        args = args[1:]
    else:
        raise ValueError(command)
    return os.execvp(args[0], args)


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
