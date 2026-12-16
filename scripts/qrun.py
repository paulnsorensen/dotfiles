"""Queue foreground commands for this user on Linux and macOS."""

from __future__ import annotations

import os
import signal
import stat
import sys
from contextlib import suppress
from pathlib import Path

# -IS excludes both the caller's project and our scripts. Add only our checkout.
sys.path.append(str(Path(__file__).resolve().parents[1]))
from scripts.qrun_slots import AdmissionStop, reserve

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


class ScriptResume:
    """Invalidate admission when the caller resumes before the command starts."""

    stale: bool = False

    def __init__(self) -> None:
        self.permits: list[int] = []

    def request(self, _signum: int, _frame: object) -> None:
        self.stale = True
        self.close()

    def close(self) -> None:
        # Take ownership before close so a second SIGCONT cannot close it twice.
        with suppress(IndexError):
            os.close(self.permits.pop())


def run(
    command: list[str],
    lock: int,
    ignored: set[signal.Signals],
    stop: AdmissionStop,
    leader: bool,
    resume: ScriptResume | None,
) -> int | None:
    # A job leader gives the command its own group, so terminal signals reach
    # it only once and a cancellation sent to this PID alone reaches the whole
    # command. Inside another job, such as a script loop or a pipeline, the
    # command stays in the caller's group, so Ctrl-C also stops the caller.
    # Never take a terminal that belongs to another foreground job.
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
    elif resume is None:
        pid = os.posix_spawnp(*args, setsigdef=defaults)
    else:
        from errno import EBADF

        # Require a live permit at spawn, not just at the preceding Python check.
        # The command inherits neither the permit nor the locked slot.
        permit = os.dup(lock)
        resume.permits.append(permit)
        try:
            pid = None
            if not resume.stale:
                actions = [
                    (os.POSIX_SPAWN_DUP2, permit, lock),
                    (os.POSIX_SPAWN_CLOSE, lock),
                ]
                try:
                    pid = os.posix_spawnp(
                        *args, setsigdef=defaults, file_actions=actions
                    )
                except OSError as error:
                    if not resume.stale or error.errno != EBADF:
                        raise
        finally:
            resume.close()
        if pid is None:
            # There is no command to forward to. Restore waiting cancellation.
            for sig in CANCEL:
                if sig not in ignored:
                    _ = signal.signal(sig, signal.SIG_DFL)
            if pending is not None:
                os.kill(os.getpid(), pending)
            return None
    child = pid
    # A SIGKILL can end this wrapper and free the lock while the command runs.
    # This record makes the next holder wait for the command. A SIGKILL between
    # the spawn and this write still frees the slot early.
    _ = os.pwrite(
        lock,
        f"{pid} {pid if leader else os.getpgrp()} {os.getsid(0)}\n".encode(),
        0,
    )

    try:
        if tty is not None:
            give_terminal(tty, pid)
            # An immediate read before the handoff can stop the group with SIGTTIN.
            send(pid, signal.SIGCONT)
        if leader and signal.getsignal(signal.SIGTSTP) != signal.SIG_IGN:
            _ = signal.signal(signal.SIGTSTP, signal.SIG_DFL)
            if stop.pending:
                send(pid, signal.SIGTSTP)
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
    leader = os.getpgrp() == os.getpid()
    stop_enabled = signal.getsignal(signal.SIGTSTP) != signal.SIG_IGN
    resume = ScriptResume() if stop_enabled and not leader else None
    stop = AdmissionStop(native=resume is not None)
    if resume is not None:
        _ = signal.signal(signal.SIGCONT, resume.request)
    elif stop_enabled:
        _ = signal.signal(signal.SIGTSTP, stop.request)
    os.environ["QRUN_ACTIVE"] = str(os.getpid())
    while True:
        if resume is not None:
            resume.stale = False
        slot = reserve(directory, stop)
        try:
            if resume is not None and resume.stale:
                continue
            if not stop.pending:
                status = run(sys.argv[1:], slot, ignored, stop, leader, resume)
                if status is not None:
                    return status
        finally:
            os.close(slot)
        _ = stop.pause_if_pending()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except OSError as error:
        sys.exit(f"qrun: {error}")
