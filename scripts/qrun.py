"""Queue foreground commands for this user on Linux and macOS."""

from __future__ import annotations

import errno
import math
import os
import signal
import stat
import sys
import time
from contextlib import suppress
from pathlib import Path

# -IS excludes both the caller's project and our scripts. Add only our checkout.
sys.path.append(str(Path(__file__).resolve().parents[1]))
from scripts.qrun_events import Context, describe, record
from scripts.qrun_monitor import History, Monitor
from scripts.qrun_slots import (
    Admission,
    AdmissionStop,
    Cost,
    QueueTimeout,
    WaitBudget,
    private_queue,
    reserve,
)

CANCEL = (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM)
# Exit like flock -w and sem with a negative timeout: the command did not run.
TIMEOUT_STATUS = os.EX_TEMPFAIL
DEFAULT_MAX_WAIT = 600.0
USAGE = f"""usage: qrun COMMAND [ARG ...]

Run a heavy command when this machine has room for it. The command keeps its
terminal, output and exit status. "qjust RECIPE" runs "qrun just RECIPE".

If qrun gives up waiting, it prints "qrun: gave up", returns {TIMEOUT_STATUS} and does not run
the command. A command can also return {TIMEOUT_STATUS}.

environment:
  QRUN_MAX_WAIT  seconds to wait before giving up (default {DEFAULT_MAX_WAIT:g}, 0 for no limit)
  QRUN_HISTORY   0 stops qrun from learning what each command needs
  QRUN_EVENTS    0 stops the event log"""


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

    def __init__(self, budget: WaitBudget) -> None:
        self.permits: list[int] = []
        self.budget: WaitBudget = budget

    def request(self, _signum: int, _frame: object) -> None:
        self.stale = True
        # Only this interrupted interval may contain native stopped time.
        self.budget.reset_clock()
        self.close()

    def close(self) -> None:
        # Take ownership before close so a second SIGCONT cannot close it twice.
        with suppress(IndexError):
            os.close(self.permits.pop())


class Cancelled(Exception):
    """A signal ended the wait before the command started."""

    def __init__(self, signum: int) -> None:
        super().__init__(signum)
        self.signum: int = signum


def signal_pipe() -> int:
    """Return a pipe that gets a byte for each caught signal and child change.

    Python runs a handler only between bytecodes. A signal that arrives just
    before a blocking wait4 would stay unhandled until the command ends. A byte
    in this pipe makes the next read return at once instead.
    """
    reader, writer = os.pipe()
    os.set_blocking(writer, False)
    _ = signal.set_wakeup_fd(writer, warn_on_full_buffer=False)
    _ = signal.signal(signal.SIGCHLD, lambda _signum, _frame: None)
    # A caller can pass on a mask that blocks SIGCHLD.
    _ = signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGCHLD})
    return reader


def run(
    command: list[str],
    lock: int | None,
    ignored: set[signal.Signals],
    stop: AdmissionStop,
    leader: bool,
    resume: ScriptResume | None,
    monitor: Monitor,
    budget: WaitBudget,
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
        monitor.cancelled = True
        if child is None:
            pending = signum
        elif leader or signum in (signal.SIGHUP, signal.SIGTERM) or terminal() is None:
            send(child, signum)
        # A terminal sends Ctrl-C and Ctrl-\ to its whole foreground group, so
        # the command in this group already has the signal.

    # A signal that the caller ignores stays ignored, so the command inherits it.
    waiting = {sig: signal.signal(sig, forward) for sig in CANCEL if sig not in ignored}

    # posix_spawnp sets the group atomically, including on macOS Python 3.9.
    args = (command[0], command, os.environ)
    defaults = (signal.SIGPIPE, signal.SIGXFSZ)
    if leader:
        budget.check()
        pid = os.posix_spawnp(*args, setpgroup=0, setsigdef=defaults)
    elif resume is None or lock is None:
        budget.check()
        pid = os.posix_spawnp(*args, setsigdef=defaults)
    else:
        # Require a live permit at spawn, not just at the preceding Python check.
        # The command inherits neither the permit nor the locked slot.
        pid = None
        try:
            with stop.mask(budget):
                permit = os.dup(lock)
                resume.permits.append(permit)
                actions = [
                    (os.POSIX_SPAWN_DUP2, permit, lock),
                    (os.POSIX_SPAWN_CLOSE, lock),
                ]
            if not resume.stale:
                try:
                    budget.check()
                    pid = os.posix_spawnp(
                        *args, setsigdef=defaults, file_actions=actions
                    )
                except OSError as error:
                    if not resume.stale or error.errno != errno.EBADF:
                        raise
        finally:
            resume.close()
        if pid is None:
            # There is no command to forward to. Restore waiting cancellation.
            for sig, handler in waiting.items():
                _ = signal.signal(sig, handler)
            if pending is not None:
                os.kill(os.getpid(), pending)
            return None
    child = pid
    # A SIGKILL can end this wrapper and free the lock while the command runs.
    # This record makes the next holder wait for the command. A SIGKILL between
    # the spawn and this write still frees the slot early.
    monitor.attach(pid, pid if leader else os.getpgrp(), lock, leader)

    def foreground() -> int | None:
        if tty is None:
            return None
        try:
            give_terminal(tty, pid)
            # An immediate read can stop the group with SIGTTIN before handoff.
            send(pid, signal.SIGCONT)
        except OSError as error:
            if error.errno not in (errno.EPERM, errno.ESRCH):
                raise
            exited, status, usage = os.wait4(pid, os.WNOHANG)
            if not exited:
                raise
            monitor.usage = usage
            return status
        return None

    completed = False
    try:
        result = foreground()
        if result is None:
            monitor.start_watching()
            if leader and signal.getsignal(signal.SIGTSTP) != signal.SIG_IGN:
                _ = signal.signal(signal.SIGTSTP, signal.SIG_DFL)
                if stop.pending:
                    send(pid, signal.SIGTSTP)
            if pending is not None:
                send(pid, pending)
        signals = signal_pipe()
        wait_options = os.WNOHANG | (os.WUNTRACED if leader else 0)
        while result is None:
            # wait4 also reports the CPU time of the command and the children
            # it waited for.
            changed, status, usage = os.wait4(pid, wait_options)
            if not changed:
                _ = os.read(signals, 512)
                continue
            if not os.WIFSTOPPED(status):
                result = status
                monitor.usage = usage
                break
            # Ctrl-Z or a background terminal read stopped the command. Stop this
            # wrapper too, so the shell sees the job stop and takes the terminal.
            give_terminal(tty, os.getpgrp())
            os.kill(os.getpid(), signal.SIGTSTP)
            # The shell continued the job. Resume the command in the same place.
            tty = terminal()
            result = foreground()
            if tty is None:
                send(pid, signal.SIGCONT)
        completed = True
    finally:
        monitor.finish()
        if lock is not None and completed:
            os.ftruncate(lock, 0)
        child = None
        give_terminal(tty, os.getpgrp())
    return os.waitstatus_to_exitcode(result)


def exit_status(status: int, monitor: Monitor) -> int:
    monitor.record(status)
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


def seconds(value: str | None, default: float) -> float:
    """Parse a wait limit. Zero means no limit; a bad value keeps the default."""
    try:
        parsed = float(value) if value else default
    except ValueError:
        return default
    return parsed if parsed >= 0 and math.isfinite(parsed) else default


def main() -> int:
    started = time.time()
    if len(sys.argv) == 1:
        sys.exit(USAGE.partition("\n")[0])
    if sys.argv[1] in ("-h", "--help"):
        print(USAGE)
        return 0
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

    command = sys.argv[1:]
    history = None
    if os.environ.get("QRUN_HISTORY", "1") != "0":
        with suppress(OSError):
            history = History(private_queue(directory), os.getcwd(), command)
    cost = history.cost() if history is not None else Cost()
    max_wait = seconds(os.environ.get("QRUN_MAX_WAIT"), DEFAULT_MAX_WAIT)
    budget = WaitBudget(0 if cost.weight == 0 else max_wait)
    key = history.key if history is not None else None
    context = Context(command, key, started, cost, budget)

    def report(
        status: int | None, admission: Admission | None, monitor: Monitor | None
    ) -> None:
        # Write after the slot and terminal are free, like the history.
        if os.environ.get("QRUN_EVENTS", "1") != "0":
            record(directory / "qrun", describe(context, admission, monitor, status))

    # Keep dispositions inherited from a background shell or nohup.
    ignored = {sig for sig in CANCEL if signal.getsignal(sig) == signal.SIG_IGN}
    if signal.SIGINT not in ignored:
        _ = signal.signal(signal.SIGINT, signal.SIG_DFL)
    leader = os.getpgrp() == os.getpid()
    stop_enabled = signal.getsignal(signal.SIGTSTP) != signal.SIG_IGN
    resume = ScriptResume(budget) if stop_enabled and not leader else None
    stop = AdmissionStop(native=resume is not None)
    if resume is not None:
        _ = signal.signal(signal.SIGCONT, resume.request)
    elif stop_enabled:
        _ = signal.signal(signal.SIGTSTP, stop.request)
    os.environ["QRUN_ACTIVE"] = str(os.getpid())

    def start(admission: Admission | None, monitor: Monitor) -> int | None:
        slot = admission.slot if admission is not None else None
        rerun = resume if admission is not None else None
        try:
            return run(command, slot, ignored, stop, leader, rerun, monitor, budget)
        except OSError as error:
            # Only a failed spawn leaves the monitor without a command. The
            # slot stays held for this one write.
            if monitor.pid == 0:
                monitor.error = errno.errorcode.get(error.errno, "OSError")
                report(None, admission, monitor)
            raise

    if cost.weight == 0:
        # Recent runs stayed small and short. Run at once without a slot.
        monitor = Monitor(history, 0)
        status = start(None, monitor)
        assert status is not None
        report(status, None, monitor)
        return exit_status(status, monitor)

    def stop_catching() -> None:
        for sig in CANCEL:
            if sig not in ignored:
                _ = signal.signal(sig, signal.SIG_DFL)

    def cancel(signum: int, _frame: object) -> None:
        # A second signal ends qrun at once, even during the log entry.
        stop_catching()
        raise Cancelled(signum)

    def queue() -> int:
        try:
            while True:
                if resume is not None:
                    resume.stale = False
                admission = reserve(directory, stop, cost, budget)
                try:
                    if resume is not None and resume.stale:
                        continue
                    if not stop.pending:
                        monitor = Monitor(history, cost.weight)
                        status = start(admission, monitor)
                        if status is not None:
                            break
                finally:
                    os.close(admission.slot)
                _ = stop.pause_if_pending(budget)
            report(status, admission, monitor)
            return exit_status(status, monitor)
        except QueueTimeout as error:
            # The wait is over, so a signal can no longer cancel it.
            stop_catching()
            reason = str(error) or "no free slot"
            print(
                f"qrun: gave up after {max_wait:g}s waiting: {reason}",
                file=sys.stderr,
                flush=True,
            )
            report(TIMEOUT_STATUS, None, None)
            return TIMEOUT_STATUS

    try:
        for sig in CANCEL:
            if sig not in ignored:
                _ = signal.signal(sig, cancel)
        return queue()
    except Cancelled as cancelled:
        budget.charge(time.monotonic())
        report(-cancelled.signum, None, None)
        # End by the same signal, so a shell loop stops as well.
        os.kill(os.getpid(), cancelled.signum)
        return 128 + cancelled.signum


if __name__ == "__main__":
    try:
        sys.exit(main())
    except OSError as error:
        sys.exit(f"qrun: {error}")
