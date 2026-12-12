"""Exercise Linux disk-guard commands on macOS using the same kernel operations."""

import fcntl
import os
import signal
import sys


def main(command, *args):
    if command == "flock":
        flag, target, *args = args
        operation = {"-n": fcntl.LOCK_EX | fcntl.LOCK_NB, "-u": fcntl.LOCK_UN}[flag]
        if args:
            fd = os.open(target, os.O_RDWR | os.O_CREAT, 0o600)
            os.set_inheritable(fd, True)
        else:
            fd = int(target)
        try:
            fcntl.flock(fd, operation)
        except BlockingIOError:
            return 1
        if not args:
            return 0
    elif command == "setsid":
        os.setsid()
    elif command == "timeout":
        seconds, *args = args
        signal.alarm(int(seconds))
    else:
        raise ValueError(command)
    os.execvp(args[0], args)


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
