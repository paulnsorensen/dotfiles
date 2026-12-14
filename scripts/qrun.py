"""Queue foreground commands for this user on Linux and macOS."""

import fcntl
import os
import signal
import stat
import subprocess
import sys
from pathlib import Path


def run(command: list[str]) -> int:
    # Stay in the foreground process group for terminal I/O. Also relay
    # cancellation sent to the wrapper PID alone, including during startup.
    child = None
    pending = None

    def forward(signum: int, _frame: object) -> None:
        nonlocal pending
        if child is None:
            pending = signum
        else:
            child.send_signal(signum)

    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM):
        _ = signal.signal(sig, forward)

    child = subprocess.Popen(command, close_fds=False)
    if pending is not None:
        child.send_signal(pending)
    status = child.wait()
    if status < 0:
        sig = -status
        if sig != signal.SIGKILL:
            _ = signal.signal(sig, signal.SIG_DFL)
        os.kill(os.getpid(), sig)
    return status


def main() -> int:
    if len(sys.argv) == 1:
        sys.exit("usage: qrun COMMAND [ARG ...]")
    if os.environ.get("QRUN_ACTIVE"):
        sys.exit("qrun: do not nest qrun or qjust; run the inner command directly")

    # This private directory is writable in agent sandboxes and ordinary shells.
    # TMPDIR and XDG_CACHE_HOME can differ between callers.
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
    flags = os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(lock, flags, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            sys.exit(f"qrun: unsafe lock file: {lock}")

        # Only this process holds the lock. Python opens fd close-on-exec, so
        # commands cannot release it early or pass it to persistent descendants.
        _ = signal.signal(signal.SIGINT, signal.SIG_DFL)
        fcntl.flock(fd, fcntl.LOCK_EX)
        os.environ["QRUN_ACTIVE"] = "1"
        return run(sys.argv[1:])
    finally:
        os.close(fd)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except OSError as error:
        sys.exit(f"qrun: {error}")
