"""Run qrun and qjust on the noninteractive zsh path."""

from __future__ import annotations

import errno
import fcntl
import io
import json
import os
import resource
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unittest
from collections.abc import Generator
from contextlib import contextmanager, redirect_stderr, suppress
from functools import cached_property
from pathlib import Path
from typing import IO, cast
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
WAITING = "qrun: waiting: 1 running, limit 1 (system load)\n"
EARLIER = "qrun: waiting: an earlier command is waiting\n"
CACHE = Path(".cache/codex-tmp")
MAC_NORMAL = "1\n50\n17179869184\n"
# A hang guard, not an expected duration. A first launch can take seconds on
# macOS. Keep it below the 30 s sleeps that the tests must not wait for.
HANG = 20
# Feed only kernel inputs to the real wrapper. CI load must not decide whether
# the process and terminal tests can run. There is no production test switch.
KERNEL = """#!/usr/bin/python3 -BIS
import os, runpy, signal, subprocess, sys, time
from pathlib import Path
if len(sys.argv) < 3 or not sys.argv[2].endswith("/scripts/qrun.py"):
    os.execv("/usr/bin/python3", sys.argv)
sys.argv = sys.argv[2:]
home = Path.home()
read = Path.read_text
def read_metric(path, *args, **kwargs):
    if path.is_absolute() and path.parts[1] in ("proc", "sys"):
        if (home / "reads").exists():
            with (home / "reads").open("a") as trace:
                trace.write(str(path) + "\\n")
        if path == Path("/proc/pressure/memory") and (home / "pause-probe").exists():
            (home / "pause-probe").unlink()
            assert signal.SIGTSTP in signal.pthread_sigmask(signal.SIG_BLOCK, set())
            print("probing", flush=True)
            deadline = time.monotonic() + HANG
            while not (home / "release-probe").exists():
                assert time.monotonic() < deadline, "test did not release capacity probe"
                time.sleep(0.02)
        if path == Path("/proc/self/cgroup") and "TEST_GROUP" in os.environ:
            return "0::" + os.environ["TEST_GROUP"] + "\\n"
        path = home / path.relative_to("/")
    return read(path, *args, **kwargs)
Path.read_text = read_metric
os.cpu_count = lambda: 8
os.sched_getaffinity = lambda pid: set(range(int(read(home / "affinity"))))
os.getloadavg = lambda: (float(read(home / "load")), 0, 0)
launches = home / "launches"
if launches.is_dir():
    spawn = os.posix_spawnp
    def trace_spawn(*args, **kwargs):
        def pause(marker, event):
            barrier = launches / marker
            if Path.cwd() == home / "first repo" and barrier.exists():
                barrier.unlink()
                print(event, os.getpid(), flush=True)
                deadline = time.monotonic() + 2 * HANG
                while not (launches / "release").exists():
                    assert time.monotonic() < deadline, "test did not release spawn"
                    time.sleep(0.02)

        pause("pause", "spawning")
        pid = spawn(*args, **kwargs)
        # The OS clock is shared across processes on Linux and macOS.
        stamp = time.clock_gettime(time.CLOCK_MONOTONIC)
        pause("pause-after", "spawned")
        (launches / str(os.getpid())).write_text(str(stamp))
        return pid
    os.posix_spawnp = trace_spawn
if (home / "short-record").exists():
    pwrite = os.pwrite
    def short_record(fd, record, offset):
        return pwrite(fd, record[:64], offset)
    os.pwrite = short_record
if (home / "pause-record").exists() or (home / "delay-record").exists():
    pwrite = os.pwrite
    def trace_record(*args):
        if (home / "delay-record").exists():
            time.sleep(0.5)
            return pwrite(*args)
        print("recording", os.getpid(), flush=True)
        deadline = time.monotonic() + HANG
        while not (home / "release-record").exists():
            assert time.monotonic() < deadline, "test did not release record write"
            time.sleep(0.02)
        return pwrite(*args)
    os.pwrite = trace_record
if (home / "pause-history-lock").exists():
    import fcntl
    flock = fcntl.flock
    def trace_history_lock(fd, operation):
        try:
            return flock(fd, operation)
        except BlockingIOError:
            release = home / "release-history-lock"
            if not release.exists() and os.path.samestat(
                os.fstat(fd), (home / "history-lock").stat()
            ):
                print("writing history", flush=True)
                deadline = time.monotonic() + HANG
                while not release.exists():
                    assert time.monotonic() < deadline, "test did not release history lock wait"
                    time.sleep(0.02)
            raise
    fcntl.flock = trace_history_lock
if (home / "pause-claim").exists():
    sigmask = signal.pthread_sigmask
    def trace_claim(how, mask):
        result = sigmask(how, mask)
        marker = home / "pause-claim"
        if how == signal.SIG_SETMASK and Path.cwd() == home / "first repo" and marker.exists():
            marker.unlink()
            print("claimed", os.getpid(), flush=True)
            deadline = time.monotonic() + HANG
            while not (home / "release-claim").exists():
                assert time.monotonic() < deadline, "test did not release claim"
                time.sleep(0.02)
        return result
    signal.pthread_sigmask = trace_claim
if (home / "pause-event").exists():
    open_file = os.open
    def trace_event(path, *args, **kwargs):
        marker = home / "pause-event"
        if path == "events.jsonl" and marker.exists():
            marker.unlink()
            print("logging", flush=True)
            time.sleep(HANG)
        return open_file(path, *args, **kwargs)
    os.open = trace_event
if (home / "no-monitor").exists():
    import threading
    def fail_start(thread):
        raise RuntimeError("cannot start new thread")
    threading.Thread.start = fail_start
if (home / "slow-permit").exists():
    dup = os.dup
    claimed = False
    def slow_permit(fd):
        global claimed
        marker = home / "slow-permit"
        if claimed and marker.exists():
            marker.unlink()
            print("preparing", os.getpid(), flush=True)
            time.sleep(1.2)
        claimed = True
        return dup(fd)
    os.dup = slow_permit
if (home / "slow-terminal").exists():
    tcgetpgrp = os.tcgetpgrp
    def slow_terminal(fd):
        marker = home / "slow-terminal"
        if marker.exists():
            marker.unlink()
            time.sleep(0.6)
        return tcgetpgrp(fd)
    os.tcgetpgrp = slow_terminal
if (home / "terminal-race").exists():
    import errno
    tcsetpgrp = os.tcsetpgrp
    def late_handoff(tty, group):
        if group != os.getpgrp():
            deadline = time.monotonic() + HANG
            while time.monotonic() < deadline:
                result = subprocess.run(
                    ["/bin/ps", "-o", "state=", "-p", str(group)],
                    capture_output=True, text=True,
                )
                if result.stdout.strip().startswith("Z"):
                    raise PermissionError(errno.EPERM, "child exited before handoff")
                time.sleep(0.02)
            raise AssertionError("child did not exit before handoff")
        tcsetpgrp(tty, group)
    os.tcsetpgrp = late_handoff
if (home / "race-history").exists():
    replace = os.replace
    def race_replace(*args, **kwargs):
        if str(args[1]).endswith(".json"):
            try:
                (home / "first-replace").touch(exist_ok=False)
            except FileExistsError:
                (home / "second-replace").touch()
            else:
                deadline = time.monotonic() + HANG
                while not (home / "release-replace").exists():
                    assert time.monotonic() < deadline, "test did not release history write"
                    time.sleep(0.02)
        return replace(*args, **kwargs)
    os.replace = race_replace
if (home / "trace-sampling").exists():
    check_output = subprocess.check_output
    def trace_ps(command, *args, **kwargs):
        if command[0] == "/bin/ps":
            (home / "sampled").touch()
            return b""
        return check_output(command, *args, **kwargs)
    subprocess.check_output = trace_ps
if (home / "late-snapshot").exists():
    check_output = subprocess.check_output
    scans = 0
    def late_ps(command, *args, **kwargs):
        global scans
        if command[0] != "/bin/ps":
            return check_output(command, *args, **kwargs)
        scans += 1
        pid_file = home / "sample-pid"
        deadline = time.monotonic() + HANG
        if scans == 1:
            while not pid_file.exists():
                assert time.monotonic() < deadline, "command did not allocate memory"
                time.sleep(0.02)
        elif scans == 2:
            print("final scan", flush=True)
            pid = int(read(pid_file))
            while True:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                assert time.monotonic() < deadline, "command was not reaped"
                time.sleep(0.02)
            result = read(home / "late-snapshot")
            if result == "broken":
                raise subprocess.CalledProcessError(1, command)
            if result == "empty":
                return b""
            if result == "malformed":
                return b"not a process table"
            if result == "mixed":
                return b"1 0 1 1024\\nnot a process table\\n"
        return check_output(command, *args, **kwargs)
    subprocess.check_output = late_ps
if (home / "mac").exists():
    sys.platform = "darwin"
    def sysctl(command, **kwargs):
        assert command == [
            "/usr/sbin/sysctl",
            "-n",
            "kern.memorystatus_vm_pressure_level",
            "kern.memorystatus_level",
            "hw.memsize",
            "vm.swapusage",
        ]
        output = read(home / "mac")
        output = output.replace("SWAP", f"{time.monotonic() * 100:.2f}")
        if (home / "reads").exists():
            with (home / "reads").open("a") as trace:
                trace.write("sysctl\\n")
        status_path = home / "mac-status"
        if status_path.exists():
            raise subprocess.CalledProcessError(int(read(status_path)), command, output)
        return output
    subprocess.check_output = sysctl
else:
    sys.platform = "linux"
if (home / "slow-admission-probe").exists():
    check_output = subprocess.check_output
    def slow_probe(command, *args, **kwargs):
        if command[0] in ("/usr/sbin/sysctl", "/bin/ps"):
            try:
                return subprocess.run(
                    ["/bin/sleep", "3"], *args, stdout=subprocess.PIPE, check=True, **kwargs
                ).stdout
            except subprocess.TimeoutExpired as error:
                (home / "probe-timeout").write_text(str(error.timeout))
                raise
        return check_output(command, *args, **kwargs)
    subprocess.check_output = slow_probe
if (home / "signal-before-block").exists():
    # Python runs a handler only between bytecodes. The map runs both calls inside
    # one bytecode, so the signal arrives after the last check before the call.
    import ctypes, threading
    from functools import partial
    kill = ctypes.CDLL(None).kill
    wait4, read_fd = os.wait4, os.read
    def signal_first(call, *args):
        (home / "signal-before-block").unlink()
        calls = (partial(kill, os.getpid(), int(signal.SIGTERM)), partial(call, *args))
        return tuple(map(partial.__call__, calls))[1]
    def armed():
        main = threading.current_thread() is threading.main_thread()
        return main and (home / "signal-before-block").exists()
    def blocking_wait(pid, options):
        if options & os.WNOHANG or not armed():
            return wait4(pid, options)
        return signal_first(wait4, pid, options)
    def blocking_read(fd, size):
        return signal_first(read_fd, fd, size) if armed() else read_fd(fd, size)
    os.wait4 = blocking_wait
    os.read = blocking_read
runpy.run_path(sys.argv[0], run_name="__main__")
"""
QUIET = "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"
GROUP = "sys/fs/cgroup/user.slice"
RECIPES = """
set positional-arguments

hold:
    @echo held; read answer; echo "$answer"; echo released >> "$HOME/order"

enter:
    @echo entered; echo entered >> "$HOME/order"

nested:
    @just enter

recursive:
    @qjust enter

report arg:
    @printf '%s\\n' "$PWD" "$1" "$VALUE"; echo error >&2; exit 37

linger:
    @sleep 30 </dev/null >/dev/null 2>&1 & echo $!

later:
    @(while kill -0 "$QRUN_ACTIVE" 2>/dev/null; do sleep 0.05; done; qjust enter >"$HOME/later" 2>&1) </dev/null >/dev/null 2>&1 &
"""
# A minimal job-control shell. It runs its arguments as one foreground job,
# reports job stops, and resumes the job when the test sends a line.
SHELL = """import contextlib, fcntl, os, signal, sys, termios
from pathlib import Path
JOB = (signal.SIGINT, signal.SIGQUIT, signal.SIGTSTP, signal.SIGTTIN, signal.SIGTTOU)
fcntl.ioctl(0, termios.TIOCSCTTY, 0)
for sig in JOB:
    signal.signal(sig, signal.SIG_IGN)
pid = os.fork()
if pid == 0:
    # macOS can deny this call while the parent makes the same change.
    with contextlib.suppress(PermissionError):
        os.setpgid(0, 0)
    assert os.getpgrp() == os.getpid()
    os.tcsetpgrp(0, os.getpid())
    for sig in JOB:
        signal.signal(sig, signal.SIG_DFL)
    os.execvp(sys.argv[1], sys.argv[1:])
with contextlib.suppress(OSError):
    os.setpgid(pid, pid)
print("job", pid, flush=True)
while True:
    _, status = os.waitpid(pid, os.WUNTRACED)
    if not os.WIFSTOPPED(status):
        break
    owner = "job" if os.tcgetpgrp(0) == pid else "other"
    os.tcsetpgrp(0, os.getpgrp())
    print("stopped", owner, flush=True)
    input()
    os.tcsetpgrp(0, pid)
    os.killpg(pid, signal.SIGCONT)
    if (Path.home() / "report-resume").exists():
        print("resumed job", flush=True)
os.tcsetpgrp(0, os.getpgrp())
print("status", os.waitstatus_to_exitcode(status), flush=True)
"""
COUNT_STOPS = f"""import os, signal, time
from pathlib import Path

def report_stop(signum, frame):
    os.write(1, b"command received stop\\n")

signal.signal(signal.SIGTSTP, report_stop)
print("ready", flush=True)
deadline = time.monotonic() + {2 * HANG}
while not Path("done").exists():
    assert time.monotonic() < deadline
    time.sleep(0.02)
"""
# A command that reports its parent, which is the qrun wrapper.
SLEEPER = """import os, signal, time
signal.signal(signal.SIGINT, signal.SIG_DFL)
print("ready", os.getppid(), flush=True)
time.sleep(30)
"""
# Report which cancellation signals the process ignores.
PROBE = """import signal
signals = (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT)
print(*(signal.getsignal(sig) == signal.SIG_IGN for sig in signals))
"""


def setUpModule() -> None:
    # A test runner can start this file as a background job, which ignores
    # SIGINT and SIGQUIT. qrun keeps ignored signals, so give the callers the
    # dispositions of a foreground shell.
    _ = signal.signal(signal.SIGINT, signal.default_int_handler)
    for sig in (signal.SIGHUP, signal.SIGQUIT):
        _ = signal.signal(sig, signal.SIG_DFL)


class QueueTest(unittest.TestCase):
    @cached_property
    def home(self) -> Path:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name).resolve()
        (home / ".zshenv").symlink_to(ROOT / "zshenv")
        shims = home / ".local/share/mise/shims"
        shims.mkdir(parents=True)
        (shims / "just").symlink_to(os.environ["JUST_BIN"])
        python = shims / "python3"
        _ = python.write_text(KERNEL.replace("\nhome = ", f"\nHANG = {HANG}\nhome = "))
        python.chmod(0o700)
        # Twice the host CPU count keeps the lifecycle tests at one slot.
        metrics = {
            "load": "16",
            "affinity": "8",
            "proc/meminfo": "MemTotal: 16000000 kB\nMemAvailable: 12000000 kB\n",
            "proc/pressure/memory": QUIET,
            "proc/self/cgroup": "0::/user.slice/job\n",
        }
        for group in (GROUP, f"{GROUP}/job"):
            metrics[f"{group}/memory.max"] = "max"
            metrics[f"{group}/memory.high"] = "max"
            metrics[f"{group}/memory.current"] = "1073741824"
            metrics[f"{group}/memory.pressure"] = QUIET
            metrics[f"{group}/cpu.max"] = "max 100000"
            metrics[f"{group}/cpu.pressure"] = QUIET
        for filename, value in metrics.items():
            path = home / filename
            path.parent.mkdir(parents=True, exist_ok=True)
            _ = path.write_text(value)
        for name in ("first repo", "second"):
            repo = home / name
            repo.mkdir()
            _ = (repo / "justfile").write_text(RECIPES)
        _ = (home / "first repo" / "shell.py").write_text(SHELL)
        _ = (home / "first repo" / "sleeper.py").write_text(SLEEPER)
        _ = (home / "first repo" / "probe.py").write_text(PROBE)
        return home

    def start(
        self,
        *args: str,
        repo: str = "first repo",
        command: str = "qjust",
        tty: int | None = None,
        extra: dict[str, str] | None = None,
    ):
        cwd = self.home / repo
        env = dict(os.environ, HOME=str(self.home), TMPDIR=str(cwd), VALUE="x y")
        for key in ("DOTFILES_DIR", "ZDOTDIR", "XDG_DATA_HOME", "QRUN_ACTIVE"):
            _ = env.pop(key, None)
        for key in ("QRUN_MAX_WAIT", "QRUN_EVENTS"):
            _ = env.pop(key, None)
        # Learned weights would let a repeated probe skip the queue. Tests of
        # the queue itself use one slot per command unless they opt in.
        env["QRUN_HISTORY"] = "0"
        env.update(extra or {})
        env["PATH"] = "/usr/bin:/bin"
        env["XDG_CACHE_HOME"] = str(cwd)
        proc = subprocess.Popen(
            ["zsh", "-c", 'exec "$@"', "zsh", command, *args],
            cwd=cwd,
            env=env,
            text=True,
            stdin=subprocess.PIPE if tty is None else tty,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        self.addCleanup(self.stop, proc)
        return proc

    @staticmethod
    def stop(proc: subprocess.Popen[str]) -> None:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
        _ = proc.communicate(timeout=HANG)

    def first_line(self, stream: IO[str] | None, deadline: float | None = None) -> str:
        assert stream is not None
        # Do not read ahead: communicate() and select() also use this pipe.
        line = bytearray()
        if deadline is None:
            deadline = time.monotonic() + HANG
        while True:
            self.assertTrue(
                select.select([stream], [], [], max(0, deadline - time.monotonic()))[0]
            )
            char = os.read(stream.fileno(), 1)
            line.extend(char)
            if not char or char == b"\n":
                return line.decode()

    @contextmanager
    def metric(self, filename: str, value: str) -> Generator[Path, None, None]:
        path = self.home / filename
        normal = path.read_text() if path.exists() else None
        _ = path.write_text(value)
        try:
            yield path
        finally:
            if normal is None:
                path.unlink(missing_ok=True)
            else:
                _ = path.write_text(normal)

    def order(self) -> list[str]:
        return (self.home / "order").read_text().splitlines()

    def hold(self):
        proc = self.start("hold")
        self.assertEqual(self.first_line(proc.stdout), "held\n")
        return proc

    def extend_start_gap(self, waiter: subprocess.Popen[str]) -> None:
        """Keep the first slot's record fresh until the waiter reports it.

        The gap lasts one second, and a launch on macOS can take longer.
        """
        assert waiter.stderr is not None
        deadline = time.monotonic() + HANG
        while not select.select([waiter.stderr], [], [], 0.05)[0]:
            self.assertLess(time.monotonic(), deadline)
            os.utime(self.home / CACHE / "qrun.lock")
        self.assertEqual(
            self.first_line(waiter.stderr),
            "qrun: waiting: another command is starting\n",
        )

    def job(
        self, *command: str, extra: dict[str, str] | None = None
    ) -> tuple[subprocess.Popen[str], int, int]:
        """Run a command as a foreground job of a shell on a new terminal."""
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        # We read stdout, not the PTY. Unread echo blocks session exit on macOS.
        attrs = termios.tcgetattr(slave)
        attrs[3] &= ~(termios.ECHO | termios.ECHONL)
        termios.tcsetattr(slave, termios.TCSANOW, attrs)
        proc = self.start(
            "-IS", "shell.py", *command, command="python3", tty=slave, extra=extra
        )
        word, pid = self.first_line(proc.stdout).split()
        self.assertEqual(word, "job")
        self.addCleanup(self.kill_group, int(pid))
        return proc, master, int(pid)

    @staticmethod
    def kill_group(group: int) -> None:
        with suppress(ProcessLookupError):
            os.killpg(group, signal.SIGKILL)

    def test_lock_path(self) -> None:
        job = self.start("true", command="qrun")
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        self.assertEqual(
            list(self.home.rglob("qrun.lock")), [self.home / CACHE / "qrun.lock"]
        )

    def private_queue(self) -> Path:
        """Create the queue directory and its parent with mode 0700."""
        queue = self.home / CACHE / "qrun"
        # mkdir applies its mode only to the last directory. With umask 002 the
        # parent would become group-writable, and qrun refuses such a parent.
        for directory in (queue.parent, queue):
            directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        return queue

    def events(self) -> list[dict[str, object]]:
        path = self.home / CACHE / "qrun" / "events.jsonl"
        return [
            cast(dict[str, object], json.loads(line))
            for line in path.read_text().splitlines()
        ]

    def test_events_record_each_command_and_its_start_gap_wait(self) -> None:
        _ = (self.home / "load").write_text("1")
        first = self.start("sh", "-c", "echo ready; read -r line", command="qrun")
        self.assertEqual(self.first_line(first.stdout), "ready\n")
        second = self.start("true", repo="second", command="qrun")
        self.extend_start_gap(second)
        self.assertEqual(second.communicate(timeout=HANG), ("", ""))
        self.assertEqual(second.returncode, 0)
        self.assertEqual(first.communicate("end\n", timeout=HANG), ("", ""))
        self.assertEqual(first.returncode, 0)

        late, early = self.events()
        self.assertEqual(late["process.command"], "true")
        self.assertEqual(late["process.exit.code"], 0)
        self.assertIs(late["qrun.timed_out"], False)
        self.assertEqual(late["qrun.weight"], 1)
        self.assertIs(late["qrun.short"], False)
        self.assertEqual((late["qrun.admit.limit"], late["qrun.admit.active"]), (4, 1))
        self.assertEqual(late["qrun.admit.reason"], "memory headroom in host")
        causes = cast(dict[str, float], late["qrun.wait.causes"])
        gap = causes["another command is starting"]
        self.assertGreaterEqual(gap, 0.5)
        self.assertGreaterEqual(cast(float, late["qrun.wait.seconds"]), gap)
        cpu = cast(dict[str, float], late["process.cpu.time"])
        self.assertEqual(set(cpu), {"user", "system"})
        self.assertGreaterEqual(min(cpu.values()), 0)
        # Learning is off, so nothing sampled the command's memory.
        self.assertIsNone(late["qrun.memory.peak"])
        self.assertEqual(late["qrun.sample.count"], 0)

        self.assertEqual(early["process.command"], "sh")
        self.assertEqual(early["qrun.admit.active"], 0)
        early_causes = cast(dict[str, float], early["qrun.wait.causes"])
        self.assertNotIn("another command is starting", early_causes)
        self.assertLess(cast(float, early["qrun.wait.seconds"]), 0.5)
        self.assertGreaterEqual(cast(float, early["qrun.run.seconds"]), gap)
        # Arguments and paths can hold secrets, so the log keeps neither.
        text = (self.home / CACHE / "qrun" / "events.jsonl").read_text()
        self.assertNotIn("read -r line", text)
        self.assertNotIn(str(self.home), text)

    def test_unwritable_or_disabled_events_keep_the_exit_status(self) -> None:
        queue = self.private_queue()
        events = queue / "events.jsonl"
        events.symlink_to(self.home / "elsewhere")
        job = self.start("sh", "-c", "exit 23", command="qrun")
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 23)
        self.assertFalse((self.home / "elsewhere").exists())

        events.unlink()
        job = self.start("true", command="qrun", extra={"QRUN_EVENTS": "0"})
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        self.assertFalse(events.exists())

    def test_events_start_a_new_file_past_the_size_cap(self) -> None:
        queue = self.private_queue()
        events = queue / "events.jsonl"
        fd = os.open(events, os.O_WRONLY | os.O_CREAT, 0o600)
        try:
            os.ftruncate(fd, 8 * 1024**2)
        finally:
            os.close(fd)
        for _ in range(2):
            job = self.start("true", command="qrun")
            self.assertEqual(job.communicate(timeout=HANG), ("", ""))
            self.assertEqual(job.returncode, 0)
        rotated = (queue / "events.1.jsonl").read_bytes()
        self.assertGreater(len(rotated), 8 * 1024**2)
        self.assertTrue(rotated.endswith(b"}\n"))
        self.assertEqual(len(self.events()), 1)

    def test_events_keep_a_signal_death_apart_from_an_exit_code(self) -> None:
        job = self.start("sh", "-c", "kill -TERM $$", command="qrun")
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, -signal.SIGTERM)
        (event,) = self.events()
        self.assertEqual(event["qrun.signal"], signal.SIGTERM)
        self.assertIsNone(event["process.exit.code"])
        self.assertIs(event["qrun.timed_out"], False)

    def test_events_drop_a_recipe_that_is_a_flag_or_has_odd_characters(self) -> None:
        for argument in ("--version", "no such;recipe"):
            job = self.start(argument)
            _ = job.communicate(timeout=HANG)
        flag, odd = self.events()
        self.assertEqual(flag["process.command"], "just")
        self.assertEqual(odd["process.command"], "just")
        self.assertIsNone(flag["qrun.recipe"])
        self.assertIsNone(odd["qrun.recipe"])
        self.assertEqual(flag["process.exit.code"], 0)
        self.assertNotEqual(odd["process.exit.code"], 0)
        text = (self.home / CACHE / "qrun" / "events.jsonl").read_text()
        self.assertNotIn("no such", text)

    def test_events_record_a_command_that_skipped_the_queue(self) -> None:
        _ = (self.home / "load").write_text("1")
        for _ in range(2):
            self.seed_history("first repo", ["true"], 1024**2, 1.0)
        job = self.start("true", command="qrun", extra={"QRUN_HISTORY": "1"})
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        (event,) = self.events()
        self.assertEqual(event["qrun.weight"], 0)
        self.assertIs(event["qrun.timed_out"], False)
        self.assertEqual(event["process.exit.code"], 0)
        for field in ("limit", "active", "reason"):
            self.assertIsNone(event[f"qrun.admit.{field}"])
        causes = cast(dict[str, float], event["qrun.wait.causes"])
        waited = cast(float, event["qrun.wait.seconds"])
        # Only the checks before the spawn count, so the wait stays small.
        self.assertGreaterEqual(waited, 0)
        self.assertLess(waited, 0.5)
        self.assertAlmostEqual(sum(causes.values()), waited, places=2)
        self.assertIsNotNone(event["qrun.key"])

    def test_events_skip_an_unsafe_file_and_keep_the_status(self) -> None:
        queue = self.private_queue()
        events = queue / "events.jsonl"
        _ = events.write_text("")
        events.chmod(0o644)
        job = self.start("sh", "-c", "exit 7", command="qrun")
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 7)
        self.assertEqual(events.read_text(), "")

    def test_events_drop_an_oversized_line_or_an_open_directory(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_events import LINE_BYTES, record
        finally:
            _ = sys.path.pop(0)
        queue = self.private_queue()
        record(queue, {"qrun.key": "x" * LINE_BYTES})
        self.assertFalse((queue / "events.jsonl").exists())
        queue.chmod(0o755)
        record(queue, {"qrun.key": "x"})
        self.assertFalse((queue / "events.jsonl").exists())
        queue.chmod(0o700)
        record(queue, {"qrun.key": "x"})
        self.assertEqual(self.events(), [{"qrun.key": "x"}])

    def test_events_start_a_new_line_after_a_cut_write(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_events import record
        finally:
            _ = sys.path.pop(0)
        queue = self.private_queue()
        events = queue / "events.jsonl"
        # A full disk or a file-size limit can cut a line short.
        fd = os.open(events, os.O_WRONLY | os.O_CREAT, 0o600)
        try:
            _ = os.write(fd, b'{"qrun.key":"cut')
        finally:
            os.close(fd)
        record(queue, {"qrun.key": "x"})
        record(queue, {"qrun.key": "y"})
        self.assertEqual(
            events.read_bytes(),
            b'{"qrun.key":"cut\n{"qrun.key":"x"}\n{"qrun.key":"y"}\n',
        )

    def test_events_rotation_keeps_a_newer_file(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_events import record, rotate
        finally:
            _ = sys.path.pop(0)
        queue = self.private_queue()
        # A late wrapper opened the full file before another one rotated it.
        late = os.open(queue / "events.jsonl", os.O_WRONLY | os.O_CREAT, 0o600)
        directory = os.open(queue, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.ftruncate(late, 8 * 1024**2)
            record(queue, {"qrun.key": "rotated"})
            record(queue, {"qrun.key": "newer"})
            rotate(directory, late)
        finally:
            os.close(directory)
            os.close(late)
        self.assertEqual(self.events(), [{"qrun.key": "newer"}])
        rotated = (queue / "events.1.jsonl").read_bytes()
        self.assertTrue(rotated.endswith(b'{"qrun.key":"rotated"}\n'))

    def test_events_rotation_never_waits_for_a_stopped_lock_holder(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_events import rotate
        finally:
            _ = sys.path.pop(0)
        queue = self.private_queue()
        events = queue / "events.jsonl"
        late = os.open(events, os.O_WRONLY | os.O_CREAT, 0o600)
        # A Ctrl-Z can stop the wrapper that holds the rotation lock.
        holder = os.open(events, os.O_WRONLY)
        directory = os.open(queue, os.O_RDONLY | os.O_DIRECTORY)
        waiter = threading.Thread(target=rotate, args=(directory, late))
        try:
            fcntl.flock(holder, fcntl.LOCK_EX)
            waiter.start()
            waiter.join(timeout=2)
            self.assertFalse(waiter.is_alive())
            self.assertTrue(events.exists())
        finally:
            os.close(holder)
            if waiter.ident is not None:
                waiter.join(timeout=HANG)
            os.close(directory)
            os.close(late)

    def test_events_record_a_command_that_could_not_start(self) -> None:
        _ = (self.home / "load").write_text("1")
        missing = "qrun-no-such-command"
        for _ in range(2):
            self.seed_history("second", [missing], 1024**2, 1.0)
        queued = self.start(missing, command="qrun")
        _, error = queued.communicate(timeout=HANG)
        self.assertEqual(queued.returncode, 1)
        self.assertIn("No such file or directory", error)
        # Learned history lets the same command skip the queue.
        extra = {"QRUN_HISTORY": "1"}
        bypassed = self.start(missing, repo="second", command="qrun", extra=extra)
        _ = bypassed.communicate(timeout=HANG)
        self.assertEqual(bypassed.returncode, 1)

        slot, fast = self.events()
        for event in (slot, fast):
            self.assertEqual(event["process.command"], missing)
            self.assertEqual(event["qrun.error"], "ENOENT")
            self.assertIsNone(event["process.exit.code"])
            self.assertIsNone(event["qrun.signal"])
            self.assertIsNone(event["process.cpu.time"])
            self.assertIsNone(event["qrun.run.seconds"])
            self.assertIs(event["qrun.timed_out"], False)
        self.assertEqual(slot["qrun.weight"], 1)
        self.assertIsNotNone(slot["qrun.admit.limit"])
        self.assertEqual(fast["qrun.weight"], 0)

    def test_busy_admission_lock_retries_before_a_resource_poll(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_slots import WaitBudget
        finally:
            _ = sys.path.pop(0)
        budget = WaitBudget(0)
        with mock.patch("time.sleep") as sleep:
            budget.check(cause="admission lock is busy")
            budget.sleep()
            delay = cast(float, sleep.call_args.args[0])
            self.assertGreater(delay, 0)
            self.assertLess(delay, 0.2)
            budget.check(cause="memory headroom")
            budget.sleep()
            sleep.assert_called_with(0.5)

    def test_wait_charges_each_scan_to_admission_checks(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts import qrun_slots
        finally:
            _ = sys.path.pop(0)
        directory = self.home / CACHE
        directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        scans: list[float] = []

        def scan(*_args: object) -> tuple[qrun_slots.Admission | None, str, str]:
            scans.append(time.monotonic())
            if len(scans) == 1:
                return None, "1 running, limit 1 (system load)", "system load"
            # A slow second scan, such as a slow capacity probe.
            time.sleep(0.4)
            slot = os.open(os.devnull, os.O_RDONLY)
            return qrun_slots.Admission(slot, 1, 0, "system load"), "", ""

        budget = qrun_slots.WaitBudget(0)
        stop = qrun_slots.AdmissionStop()
        quiet = redirect_stderr(io.StringIO())
        with mock.patch.object(qrun_slots, "_try_reserve", scan), quiet:
            admission = qrun_slots.reserve(directory, stop, qrun_slots.Cost(), budget)
        os.close(admission.slot)
        # The sleep after the rejection is the system load wait. The scan that
        # follows it is admission work.
        self.assertLess(budget.causes["system load"], 0.75)
        self.assertGreaterEqual(budget.causes[qrun_slots.ADMISSION], 0.35)

    def seed_history(
        self, repo: str, argv: list[str], peak: int, seconds: float = 60.0
    ) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_monitor import History
        finally:
            _ = sys.path.pop(0)
        queue = self.private_queue()
        History(queue, str(self.home / repo), argv).record(peak, seconds)

    def command_states(self, wrapper: int) -> tuple[str, str]:
        """Return the process states of a wrapper and of its command."""
        table = subprocess.check_output(
            ["/bin/ps", "-A", "-o", "pid=,ppid=,state=,comm="], text=True
        )
        states: dict[int, str] = {}
        children: list[int] = []
        for line in table.splitlines():
            pid, parent, state, name = line.split(None, 3)
            states[int(pid)] = state
            # The wrapper also starts short ps samples, which can linger as
            # zombies named (ps). Skip those.
            sample = Path(name.strip("()")).name == "ps" or state.startswith("Z")
            if int(parent) == wrapper and not sample:
                children.append(int(pid))
        self.assertEqual(len(children), 1, table)
        return states[wrapper], states[children[0]]

    def test_slot_records_reject_a_reused_pid_and_bad_weights(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_slots import RECORD_PREFIX, _record_weight, live_pid
        finally:
            _ = sys.path.pop(0)
        pid, group, session = os.getpid(), os.getpgrp(), os.getsid(0)
        for case, expected in (
            ((pid, group, session), pid),
            ((pid, group + 1, session), None),
            ((pid, group, session + 1), None),
        ):
            with self.subTest(case=case):
                fields = [str(number).encode() for number in case]
                self.assertEqual(live_pid(fields), expected)
        prefix = f"{pid} {group} {session}".encode().ljust(RECORD_PREFIX)
        for metadata, weight in (
            (b"2 1.5 r\n", 2),
            (b"0 1.5 r\n", None),
            (b"2 1.5 r", None),
            (b"2 1.5\n", None),
        ):
            with self.subTest(metadata=metadata):
                self.assertEqual(_record_weight(prefix + metadata), weight)

    def test_short_slot_record_blocks_overlap_until_release(self) -> None:
        _ = (self.home / "load").write_text("14")
        argv = ["sh", "-c", 'echo "$$"; read -r line; echo "$line"']
        self.seed_history("first repo", argv, 7 * 1024**3)
        with self.metric("short-record", ""):
            first = self.start(*argv, command="qrun", extra={"QRUN_HISTORY": "1"})
            child = int(self.first_line(first.stdout))
            self.addCleanup(self.kill_group, child)
            slot = self.home / CACHE / "qrun.lock"
            deadline = time.monotonic() + HANG
            while slot.stat().st_size != 64:
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.02)
        time.sleep(1.1)  # The start gap alone must not block the contender.
        other = self.start("enter", repo="second", extra={"QRUN_MAX_WAIT": ".2"})
        out, err = other.communicate(timeout=HANG)
        self.assertEqual(out, "")
        self.assertIn("has not recorded its command", err)
        self.assertEqual(other.returncode, 75)
        self.assertEqual(
            first.communicate("done\n", timeout=HANG),
            ("done\n", "qrun: could not publish command slot\n"),
        )
        self.assertEqual(first.returncode, 0)
        self.assertEqual(
            self.start("enter").communicate(timeout=HANG), ("entered\n", "")
        )

    def test_admission_counts_weight_with_future_start(self) -> None:
        _ = (self.home / "load").write_text("14")
        first = self.hold()
        slot = self.home / CACHE / "qrun.lock"
        deadline = time.monotonic() + HANG
        while not (record := slot.read_bytes()).endswith(b" r\n"):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)
        now = time.time()
        _ = slot.write_bytes(record[:64] + f"2 {now + 60} r\n".encode())
        os.utime(slot, (now - 2, now - 2))
        other = self.start("enter", repo="second", extra={"QRUN_MAX_WAIT": ".2"})
        out, err = other.communicate(timeout=HANG)
        self.assertEqual(out, "")
        self.assertIn("2 running, limit 2", err)
        self.assertEqual(other.returncode, 75)
        self.assertEqual(first.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_max_wait_gives_up_with_the_last_reason(self) -> None:
        holder = self.hold()
        job = self.start("enter", repo="second", extra={"QRUN_MAX_WAIT": "5"})
        self.extend_start_gap(job)
        self.assertEqual(self.first_line(job.stderr), WAITING)
        out, err = job.communicate(timeout=HANG)
        self.assertEqual(out, "")
        self.assertEqual(
            err, "qrun: gave up after 5s waiting: 1 running, limit 1 (system load)\n"
        )
        self.assertEqual(job.returncode, 75)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(self.order(), ["released"])
        waiter, held = self.events()
        self.assertEqual(
            (waiter["process.command"], waiter["qrun.recipe"]), ("just", "enter")
        )
        self.assertIs(waiter["qrun.timed_out"], True)
        self.assertEqual(waiter["process.exit.code"], 75)
        self.assertIsNone(waiter["qrun.run.seconds"])
        self.assertIsNone(waiter["qrun.admit.limit"])
        self.assertGreaterEqual(cast(float, waiter["qrun.wait.seconds"]), 5)
        causes = cast(dict[str, float], waiter["qrun.wait.causes"])
        self.assertGreater(causes["another command is starting"], 0.5)
        self.assertGreater(causes["system load"], 0.5)
        total = cast(float, waiter["qrun.wait.seconds"])
        self.assertAlmostEqual(sum(causes.values()), total, delta=0.01)
        self.assertEqual((held["qrun.recipe"], held["process.exit.code"]), ("hold", 0))
        self.assertIs(held["qrun.timed_out"], False)

    def test_events_record_a_cancelled_wait(self) -> None:
        holder = self.hold()
        for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM):
            with self.subTest(sig=sig):
                waiter = self.start("enter", repo="second")
                self.assertEqual(self.first_line(waiter.stderr), WAITING)
                time.sleep(0.6)
                waiter.send_signal(sig)
                # The caller still sees a death by signal, and no extra output.
                self.assertEqual(waiter.communicate(timeout=HANG), ("", ""))
                self.assertEqual(waiter.returncode, -sig)
                # A later command does not wait for the place to become stale.
                self.assertEqual(self.waiting_files(), [])
                event = self.events()[-1]
                self.assertEqual(event["qrun.recipe"], "enter")
                self.assertIs(event["qrun.cancelled"], True)
                self.assertIs(event["qrun.timed_out"], False)
                self.assertEqual(event["qrun.signal"], sig)
                self.assertIsNone(event["process.exit.code"])
                self.assertIsNone(event["qrun.run.seconds"])
                causes = cast(dict[str, float], event["qrun.wait.causes"])
                self.assertGreater(causes["system load"], 0.5)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(self.order(), ["released"])
        self.assertEqual(len(self.events()), 5)
        self.assertIs(self.events()[-1]["qrun.cancelled"], False)

    def test_a_signal_after_giving_up_does_not_add_a_cancelled_wait(self) -> None:
        holder = self.hold()
        (self.home / "pause-event").touch()
        job = self.start("enter", repo="second", extra={"QRUN_MAX_WAIT": ".1"})
        self.assertEqual(self.first_line(job.stdout), "logging\n")
        job.terminate()
        out, err = job.communicate(timeout=HANG)
        self.assertEqual(job.returncode, -signal.SIGTERM)
        self.assertEqual(out, "")
        self.assertEqual(err.count("\n"), 1, err)
        self.assertIn("gave up after 0.1s", err)
        self.assertFalse((self.home / CACHE / "qrun" / "events.jsonl").exists())
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_a_cancelled_wait_excludes_the_stopped_time(self) -> None:
        pressure = QUIET.replace("0.00", "12.00", 1)
        # A job leader stops itself. In a script, the terminal stops qrun.
        for command in (("qrun", "true"), ("sh", "-c", "qrun true; exit 7")):
            with (
                self.subTest(command=command),
                self.metric("proc/pressure/memory", pressure),
            ):
                began = time.monotonic()
                proc, master, _ = self.job(*command)
                self.assertIn("memory pressure", self.first_line(proc.stderr))
                wrapper = self.wait_for_place().name.split(".")[2]
                _ = os.write(master, b"\x1a")
                self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
                self.wait_until_stopped(time.monotonic() + HANG, wrapper)
                active = time.monotonic() - began
                time.sleep(3)
                os.kill(int(wrapper), signal.SIGTERM)
                resumed = time.monotonic()
                _ = os.write(master, b"fg\n")
                out, _ = proc.communicate(timeout=HANG)
                active += time.monotonic() - resumed
                status = -signal.SIGTERM if command[0] == "qrun" else 7
                self.assertEqual(out, f"status {status}\n")
                event = self.events()[-1]
                self.assertIs(event["qrun.cancelled"], True)
                self.assertLessEqual(cast(float, event["qrun.wait.seconds"]), active)

    def test_a_signal_before_a_spawn_retry_records_a_cancelled_wait(self) -> None:
        launches = self.home / "launches"
        launches.mkdir()
        (launches / "pause").touch()
        proc, master, wrapper = self.pause_script_at("spawning")
        self.wait_until_stopped(time.monotonic() + HANG, wrapper)
        os.kill(int(wrapper), signal.SIGTERM)
        self.resume_script(proc, master)
        (launches / "release").touch()
        out, _ = proc.communicate(timeout=HANG)
        self.assertEqual(out, "after\nstatus 0\n")
        self.assertFalse((launches / wrapper).exists())
        (event,) = self.events()
        self.assertIs(event["qrun.cancelled"], True)
        self.assertEqual(event["qrun.signal"], signal.SIGTERM)

    def test_deadline_rejects_late_capacity(self) -> None:
        pressure = self.home / "proc/pressure/memory"
        quiet = pressure.read_text()
        _ = pressure.write_text(quiet.replace("0.00", "12.00", 1))
        job = self.start("enter", extra={"QRUN_MAX_WAIT": ".1"})
        self.assertIn("memory pressure", self.first_line(job.stderr))
        _ = pressure.write_text(quiet)
        out, err = job.communicate(timeout=HANG)
        self.assertEqual(out, "")
        self.assertIn("gave up after 0.1s waiting: memory pressure", err)
        self.assertEqual(job.returncode, 75)

    def test_deadline_expires_during_terminal_probe(self) -> None:
        (self.home / "slow-terminal").touch()
        job = self.start("enter", extra={"QRUN_MAX_WAIT": ".3"})
        self.assertEqual(
            job.communicate(timeout=HANG),
            ("", "qrun: gave up after 0.3s waiting: no free slot\n"),
        )
        self.assertEqual(job.returncode, 75)

    def test_deadline_expires_during_capacity_probe(self) -> None:
        metric = self.home / "proc/pressure/memory"
        metric.unlink()
        os.mkfifo(metric)
        job = self.start("enter", extra={"QRUN_MAX_WAIT": ".1"})
        deadline = time.monotonic() + HANG
        while True:
            try:
                writer = os.open(metric, os.O_WRONLY | os.O_NONBLOCK)
            except OSError as error:
                if error.errno != errno.ENXIO:
                    raise
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.02)
            else:
                break
        try:
            time.sleep(0.2)
            _ = os.write(writer, QUIET.encode())
        finally:
            os.close(writer)
        self.assertEqual(
            job.communicate(timeout=HANG),
            ("", "qrun: gave up after 0.1s waiting: no free slot\n"),
        )
        self.assertEqual(job.returncode, 75)
        metric.unlink()
        _ = metric.write_text(QUIET)
        self.assertEqual(
            self.start("enter").communicate(timeout=HANG), ("entered\n", "")
        )

    def test_subprocess_probes_use_remaining_admission_budget(self) -> None:
        _ = (self.home / "slow-admission-probe").touch()
        trace = self.home / "probe-timeout"
        for probe in ("sysctl", "ps"):
            with self.subTest(probe=probe):
                if probe == "sysctl":
                    _ = (self.home / "mac").write_text(MAC_NORMAL)
                else:
                    (self.home / "mac").unlink()
                path = self.home / CACHE / "qrun.lock"
                path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
                path.touch(mode=0o600, exist_ok=True)
                with path.open("r+b") as slot:
                    if probe == "ps":
                        fcntl.flock(slot, fcntl.LOCK_EX)
                        _ = os.pwrite(
                            slot.fileno(), b"\x00" + os.getpid().to_bytes(4, "big"), 0
                        )
                        old = time.time() - 2
                        os.utime(path, (old, old))
                    job = self.start("enter", extra={"QRUN_MAX_WAIT": ".1"})
                    out, err = job.communicate(timeout=HANG)
                    self.assertEqual(out, "")
                    self.assertIn("gave up after 0.1s waiting", err)
                    self.assertEqual(job.returncode, 75)
                self.assertLess(float(trace.read_text()), 0.1)
                trace.unlink()

    def test_stopped_time_does_not_reset_or_consume_wait(self) -> None:
        pressure = QUIET.replace("0.00", "12.00", 1)
        with self.metric("proc/pressure/memory", pressure):
            proc, master, _ = self.job("env", "QRUN_MAX_WAIT=3", "qrun", "echo", "ran")
            self.assertIn("memory pressure", self.first_line(proc.stderr))
            time.sleep(1.7)
            _ = os.write(master, b"\x1a")
            self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
            time.sleep(3.1)
            _ = os.write(master, b"fg\n")
            # A fresh probe proves the stopped interval did not consume the budget.
            self.assertIn(
                "qrun: waiting: memory pressure", self.first_line(proc.stderr)
            )
            # A reset budget takes another three seconds, not the time left here.
            out, err = proc.communicate(timeout=2.4)
            self.assertEqual(out, "status 75\n")
            self.assertIn("gave up after 3s waiting: memory pressure", err)

    def test_native_stop_charges_polling_sleep(self) -> None:
        pressure = QUIET.replace("0.00", "12.00", 1)
        with self.metric("proc/pressure/memory", pressure) as metric:
            proc, master, shell = self.job(
                "env",
                "QRUN_MAX_WAIT=.45",
                "sh",
                "-c",
                'qrun echo ran; code=$?; echo after; exit "$code"',
            )
            waiting = self.first_line(proc.stderr)
            self.assertTrue(waiting.startswith("qrun: waiting: memory pressure"))
            reason = waiting.removeprefix("qrun: waiting: ")
            time.sleep(0.1)
            _ = os.write(master, b"\x1a")
            self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
            deadline = time.monotonic() + HANG
            while not self.command_states(shell)[1].startswith("T"):
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.02)
            time.sleep(0.6)
            _ = metric.write_text(QUIET)
            _ = os.write(master, b"fg\n")
            self.assertEqual(
                proc.communicate(timeout=HANG),
                (
                    "after\nstatus 75\n",
                    f"qrun: gave up after 0.45s waiting: {reason}",
                ),
            )

    def test_native_stop_charges_masked_capacity_probe(self) -> None:
        (self.home / "pause-probe").touch()
        proc, master, shell = self.job(
            "env",
            "QRUN_MAX_WAIT=1",
            "sh",
            "-c",
            'qrun echo ran; code=$?; echo after; exit "$code"',
        )
        self.assertEqual(self.first_line(proc.stdout), "probing\n")
        try:
            _ = os.write(master, b"\x1a")
            time.sleep(1.2)
        finally:
            (self.home / "release-probe").touch()
        self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
        deadline = time.monotonic() + HANG
        while not self.command_states(shell)[1].startswith("T"):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)
        _ = os.write(master, b"fg\n")
        self.assertEqual(
            proc.communicate(timeout=HANG),
            ("after\nstatus 75\n", "qrun: gave up after 1s waiting: no free slot\n"),
        )

    def test_native_stop_charges_spawn_preparation(self) -> None:
        (self.home / "slow-permit").touch()
        proc, master, _ = self.job(
            "env",
            "QRUN_MAX_WAIT=1",
            "sh",
            "-c",
            'qrun echo ran; code=$?; echo after; exit "$code"',
        )
        event, wrapper = self.first_line(proc.stdout).split()
        self.assertEqual(event, "preparing")
        _ = os.write(master, b"\x1a")
        self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
        self.wait_until_stopped(time.monotonic() + HANG, wrapper)
        time.sleep(1.2)
        _ = os.write(master, b"fg\n")
        self.assertEqual(
            proc.communicate(timeout=HANG),
            ("after\nstatus 75\n", "qrun: gave up after 1s waiting: no free slot\n"),
        )

    def test_native_spawn_retry_keeps_the_previous_wait(self) -> None:
        launches = self.home / "launches"
        launches.mkdir()
        (launches / "pause").touch()
        (self.home / "report-resume").touch()
        pressure = QUIET.replace("0.00", "12.00", 1)
        with self.metric("proc/pressure/memory", pressure) as metric:
            proc, master, _ = self.job(
                "env",
                "QRUN_MAX_WAIT=4",
                "sh",
                "-c",
                'qrun echo ran; code=$?; echo after; exit "$code"',
            )
            self.assertIn("memory pressure", self.first_line(proc.stderr))
            place = self.wait_for_place()
            time.sleep(1.7)
            _ = metric.write_text(QUIET)
            event, wrapper = self.first_line(proc.stdout).split()
            self.assertEqual(event, "spawning")
            _ = os.write(master, b"\x1a")
            self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
            _ = metric.write_text(pressure)
            self.resume_script(proc, master)
            (launches / "release").touch()
            # The retry keeps its place in the order as well.
            self.assertEqual(self.wait_for_place(), place)
            out, err = proc.communicate(timeout=3.2)
            self.assertEqual(out, "after\nstatus 75\n")
            self.assertIn("gave up after 4s waiting: memory pressure", err)
            self.assertFalse((launches / wrapper).exists())

    def test_wait_requires_finite_value(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun import seconds
        finally:
            _ = sys.path.pop(0)
        for value in ("nan", "-1", "inf", "1e999"):
            with self.subTest(value=value):
                self.assertEqual(seconds(value, 600), 600)
        self.assertEqual(seconds("0", 600), 0)

    def test_history_retains_both_concurrent_completions(self) -> None:
        _ = (self.home / "load").write_text("1")
        (self.home / "race-history").touch()
        command = ["sh", "-c", "echo ready; read -r line"]
        learn = {"QRUN_HISTORY": "1"}
        first = self.start(*command, command="qrun", extra=learn)
        second = self.start(*command, command="qrun", extra=learn)
        for job in (first, second):
            self.assertEqual(self.first_line(job.stdout), "ready\n")
        assert first.stdin is not None and second.stdin is not None
        try:
            _ = first.stdin.write("end\n")
            first.stdin.flush()
            deadline = time.monotonic() + HANG
            while not (self.home / "first-replace").exists():
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.02)
            _ = second.stdin.write("end\n")
            second.stdin.flush()
            deadline = time.monotonic() + 0.5
            while (
                not (self.home / "second-replace").exists()
                and time.monotonic() < deadline
            ):
                time.sleep(0.02)
        finally:
            (self.home / "release-replace").touch()
        for job in (first, second):
            self.assertEqual(job.communicate(timeout=HANG), ("", ""))
            self.assertEqual(job.returncode, 0)
        records = list((self.home / CACHE / "qrun" / "history").glob("*.json"))
        self.assertEqual(len(records), 1)
        data = cast(
            dict[str, list[tuple[int, float]]], json.loads(records[0].read_text())
        )
        self.assertEqual(len(data["runs"]), 2)

    def test_busy_history_does_not_hold_queue_slot(self) -> None:
        (self.home / "pause-history-lock").touch()
        job = self.start(
            "sh",
            "-c",
            "echo ready; read -r line",
            command="qrun",
            extra={"QRUN_HISTORY": "1"},
        )
        self.assertEqual(self.first_line(job.stdout), "ready\n")
        history = self.home / CACHE / "qrun" / "history"
        lock = history / ".lock"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT, 0o600)
        (self.home / "history-lock").symlink_to(lock)
        assert job.stdin is not None
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            _ = job.stdin.write("end\n")
            job.stdin.flush()
            self.assertEqual(self.first_line(job.stdout), "writing history\n")
            other = self.start("enter", extra={"QRUN_MAX_WAIT": "1"})
            self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
            self.assertEqual(other.returncode, 0)
            self.assertIsNone(job.poll())
        finally:
            (self.home / "release-history-lock").touch()
            try:
                self.assertEqual(job.communicate(timeout=HANG), ("", ""))
            finally:
                os.close(fd)
        self.assertEqual(job.returncode, 0)
        self.assertFalse(list(history.glob("*.json")))

    def test_thread_start_failure_preserves_child_status(self) -> None:
        (self.home / "no-monitor").touch()
        history = self.home / CACHE / "qrun" / "history"
        # Only a successful run shows that a missing monitor teaches nothing.
        for status in (23, 0):
            with self.subTest(status=status):
                job = self.start(
                    "sh",
                    "-c",
                    f"echo ran; exit {status}",
                    command="qrun",
                    extra={"QRUN_HISTORY": "1"},
                )
                self.assertEqual(job.communicate(timeout=HANG), ("ran\n", ""))
                self.assertEqual(job.returncode, status)
                self.assertFalse(list(history.glob("*.json")))

    def test_terminal_handoff_race_preserves_status_and_teaches_bypass(self) -> None:
        (self.home / "terminal-race").touch()
        command = ("qrun", "sh", "-c", "echo ran")
        learn = {"QRUN_HISTORY": "1"}
        proc, _, _ = self.job("qrun", "sh", "-c", "echo ran; exit 23", extra=learn)
        self.assertEqual(proc.communicate(timeout=HANG + 5), ("ran\nstatus 23\n", ""))
        for _ in range(2):
            proc, _, _ = self.job(*command, extra=learn)
            self.assertEqual(
                proc.communicate(timeout=HANG + 5), ("ran\nstatus 0\n", "")
            )
        records = list((self.home / CACHE / "qrun" / "history").glob("*.json"))
        self.assertEqual(len(records), 1)
        data = cast(
            dict[str, list[tuple[int, float]]], json.loads(records[0].read_text())
        )
        self.assertEqual([peak for peak, _ in data["runs"]], [0, 0])

        holder = self.hold()
        proc, _, _ = self.job(*command, extra={**learn, "QRUN_MAX_WAIT": "1"})
        self.assertEqual(proc.communicate(timeout=HANG + 5), ("ran\nstatus 0\n", ""))
        self.assertIsNone(holder.poll())
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_history_rejects_bad_samples_and_digest_collisions(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_monitor import History
        finally:
            _ = sys.path.pop(0)
        history = History(self.home, "/private/cwd", ["token"])
        history.record(12, 1)
        history.record(13, 1)
        self.assertEqual(history.cost(), (0, True, None))
        path = next((self.home / "history").glob("*.json"))
        self.assertRegex(path.name, r"^[a-f0-9]{3}\.json$")
        good = cast(dict[str, object], json.loads(path.read_text()))
        cases: list[dict[str, object]] = [
            {**good, "key": "different full digest"},
            {**good, "runs": [[12, 1], [0, -1]]},
            {**good, "runs": [[12, 1], [-1, 1]]},
            {**good, "runs": [[12, 1], [0, float("inf")]]},
            {**good, "runs": [[12, 1], [0, float("nan")]]},
            {**good, "runs": [[12, 1], [2**64, 1]]},
            {**good, "runs": [[12, 1], [1]]},
            {**good, "runs": [[6 * 1024**3, 1], *([[12, 1]] * 5)]},
        ]
        for data in cases:
            with self.subTest(data=data):
                _ = path.write_text(json.dumps(data))
                self.assertEqual(history.cost(), (1, False, None))
        _ = path.write_text(json.dumps(cases[0]))
        history.record(15, 3)
        self.assertEqual(history.cost(), (1, False, None))
        history.record(16, 3)
        self.assertEqual(history.cost(), (0, True, None))
        self.assertEqual(list(path.parent.glob("*.json")), [path])

    def test_unusable_history_does_not_sample(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_monitor import History
        finally:
            _ = sys.path.pop(0)
        queue = self.home / CACHE / "qrun"
        queue.parent.mkdir(parents=True, mode=0o700)
        queue.mkdir(mode=0o700)
        argv = ["sh", "-c", "echo ready; read -r line"]
        history = History(queue, str(self.home / "first repo"), argv)
        history.record(12, 1)
        bucket = next((queue / "history").glob("*.json"))
        bucket.unlink()
        os.mkfifo(bucket, 0o600)
        (self.home / "trace-sampling").touch()
        job = self.start(*argv, command="qrun", extra={"QRUN_HISTORY": "1"})
        self.assertEqual(self.first_line(job.stdout), "ready\n")
        time.sleep(0.7)
        self.assertEqual(job.communicate("end\n", timeout=HANG), ("", ""))
        self.assertFalse((self.home / "sampled").exists())
        self.assertTrue(bucket.is_fifo())
        bucket.unlink()
        outside = self.home / "unrelated"
        _ = outside.write_text("untouched")
        outside.chmod(0o600)
        os.link(outside, bucket)
        self.assertEqual(history.cost(), (1, False, None))
        history.record(15, 1)
        self.assertEqual(outside.read_text(), "untouched")
        self.assertEqual(bucket.stat().st_ino, outside.stat().st_ino)

    def test_empty_process_snapshot_does_not_teach_zero(self) -> None:
        (self.home / "trace-sampling").touch()
        job = self.start(
            "sh",
            "-c",
            "echo ready; read -r line",
            command="qrun",
            extra={"QRUN_HISTORY": "1"},
        )
        self.assertEqual(self.first_line(job.stdout), "ready\n")
        deadline = time.monotonic() + HANG
        while not (self.home / "sampled").exists():
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)
        self.assertEqual(job.communicate("end\n", timeout=HANG), ("", ""))
        self.assertFalse(list((self.home / CACHE / "qrun" / "history").glob("*.json")))

    def test_history_checks_the_last_scan_after_the_command_exits(self) -> None:
        grow = """import os
from pathlib import Path

block = bytearray(32 * 1024**2)
block[::4096] = b"x" * len(block[::4096])
pid = Path.home() / "sample-pid.tmp"
pid.write_text(str(os.getpid()))
pid.rename(Path.home() / "sample-pid")
input()
"""
        for result in ("broken", "empty", "malformed", "mixed", "real"):
            with self.subTest(result=result):
                (self.home / "sample-pid").unlink(missing_ok=True)
                _ = (self.home / "late-snapshot").write_text(result)
                job = self.start(
                    "python3",
                    "-IS",
                    "-c",
                    grow,
                    command="qrun",
                    extra={"QRUN_HISTORY": "1"},
                )
                self.assertEqual(self.first_line(job.stdout), "final scan\n")
                self.assertEqual(job.communicate("end\n", timeout=HANG + 5), ("", ""))
                self.assertEqual(job.returncode, 0)
                records = list((self.home / CACHE / "qrun" / "history").glob("*.json"))
                if result == "real":
                    self.assertEqual(len(records), 1)
                    data = cast(
                        dict[str, list[tuple[int, float]]],
                        json.loads(records[0].read_text()),
                    )
                    ((peak, _),) = data["runs"]
                    self.assertGreaterEqual(peak, 32 * 1024**2)
                else:
                    self.assertEqual(records, [])

    def test_history_records_the_peak_of_the_whole_command_tree(self) -> None:
        # macOS compresses idle pages when memory is short, and resident memory
        # then drops. Both processes keep writing so that their pages stay resident.
        grow = """import subprocess, sys, time
size = int(sys.argv[1])
block = bytearray(size)
child = None
if len(sys.argv) > 2:
    child = subprocess.Popen([sys.executable, "-IS", sys.argv[0], sys.argv[2]])
end = time.monotonic() + 2
while child.poll() is None if child else time.monotonic() < end:
    block[::4096] = b"x" * len(block[::4096])
    time.sleep(0.05)
sys.exit(child.returncode if child else 0)
"""
        _ = (self.home / "first repo" / "grow.py").write_text(grow)
        mib = 1024 * 1024
        argv = ["python3", "-IS", "grow.py", str(100 * mib), str(300 * mib)]
        job = self.start(*argv, command="qrun", extra={"QRUN_HISTORY": "1"})
        # The first start on a busy Mac can take more than 15 seconds.
        self.assertEqual(job.communicate(timeout=30), ("", ""))
        self.assertEqual(job.returncode, 0)
        records = list((self.home / CACHE / "qrun" / "history").glob("*.json"))
        self.assertEqual(len(records), 1)
        data = cast(
            dict[str, list[tuple[int, float]]], json.loads(records[0].read_text())
        )
        self.assertEqual(set(data), {"key", "runs", "checkouts"})
        self.assertNotIn(str(self.home), records[0].read_text())
        for arg in argv:
            self.assertNotIn(json.dumps(arg), records[0].read_text())
        ((peak, duration),) = data["runs"]
        # The child alone holds 300 MiB. A largest-child figure would miss
        # the parent's 100 MiB.
        self.assertGreater(peak, 380 * 1024 * 1024)
        self.assertGreaterEqual(duration, 2)
        (event,) = self.events()
        self.assertEqual(event["qrun.memory.peak"], peak)
        self.assertEqual(event["qrun.key"], cast(dict[str, object], data)["key"])
        self.assertGreaterEqual(cast(int, event["qrun.sample.count"]), 2)
        self.assertGreater(cast(float, event["qrun.sample.seconds"]), 0)

    def test_a_small_known_command_skips_the_queue(self) -> None:
        learn = {"QRUN_HISTORY": "1"}
        history = self.home / CACHE / "qrun" / "history"
        deadline = time.monotonic() + HANG
        starts = learned = 0
        # A run whose memory sample fails teaches nothing, so count what qrun learned.
        while learned < 2:
            self.assertLess(time.monotonic(), deadline)
            job = self.start("enter", repo="second", extra=learn)
            self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
            starts += 1
            for record in history.glob("*.json"):
                data = cast(dict[str, list[object]], json.loads(record.read_text()))
                learned = len(data["runs"])
        holder = self.hold()
        (self.home / "slow-terminal").touch()
        job = self.start("enter", repo="second", extra={**learn, "QRUN_MAX_WAIT": ".3"})
        # The learned command skips the full queue even after a slow terminal probe.
        self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(job.returncode, 0)
        self.assertFalse((self.home / "slow-terminal").exists())
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(self.order(), ["entered"] * (starts + 1) + ["released"])

    def test_quick_failures_do_not_make_a_command_look_small(self) -> None:
        # A gate that fails at its first step says nothing about a full run.
        argv = ("sh", "-c", 'exit "$(cat "$HOME/status")"')
        learn = {"QRUN_HISTORY": "1"}
        for status, weight in ((1, 1), (0, 0)):
            with self.subTest(status=status):
                _ = (self.home / "status").write_text(str(status))
                for _ in range(2):
                    job = self.start(*argv, command="qrun", extra=learn)
                    self.assertEqual(job.communicate(timeout=HANG), ("", ""))
                    self.assertEqual(job.returncode, status)
                holder = self.hold()
                limited = {**learn, "QRUN_MAX_WAIT": ".3"}
                job = self.start(*argv, command="qrun", extra=limited)
                _ = job.communicate(timeout=HANG)
                self.assertEqual(job.returncode, 75 if weight else 0)
                self.assertEqual(self.events()[-1]["qrun.weight"], weight)
                self.assertEqual(
                    holder.communicate("done\n", timeout=HANG), ("done\n", "")
                )

    def test_a_cancelled_run_that_exits_0_does_not_look_small(self) -> None:
        wait = "trap 'exit 0' TERM; echo ready; while :; do sleep 0.05; done"
        for _ in range(2):
            job = self.start(
                "sh", "-c", wait, command="qrun", extra={"QRUN_HISTORY": "1"}
            )
            self.assertEqual(self.first_line(job.stdout), "ready\n")
            job.terminate()
            # The shell can report the end of its sleep on stderr.
            _ = job.communicate(timeout=HANG)
            self.assertEqual(job.returncode, 0)
        self.assertFalse(list((self.home / CACHE / "qrun" / "history").glob("*.json")))

    def test_a_failed_run_can_only_raise_the_learned_cost(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_monitor import History
        finally:
            _ = sys.path.pop(0)
        light, heavy = 200 * 1024**2, 7 * 1024**3
        good, bad = False, True
        cases = {
            "quick failures keep a heavy command heavy": (
                [(heavy, 200, good), *[(light, 2, bad)] * 5],
                (3, False),
            ),
            "a heavy failure adds slots": (
                [*[(light, 2, good)] * 2, (heavy, 20, bad)],
                (3, False),
            ),
            "a heavy first failure counts": ([(heavy, 20, bad)], (3, False)),
            "a long first failure counts": (
                [(light, 90, bad), *[(light, 2, good)] * 2],
                (1, False),
            ),
            "a long failure ends the short status": (
                [*[(light, 30, good)] * 2, (light, 90, bad)],
                (1, False),
            ),
            "failures alone never make a command short": (
                [(light, 30, bad)] * 5,
                (1, False),
            ),
            "a small command stays small after a failure": (
                [*[(light, 2, good)] * 2, (light, 2, bad)],
                (0, True),
            ),
            "a larger failure ends the queue bypass": (
                [*[(light, 2, good)] * 2, (heavy // 3, 50, bad)],
                (1, True),
            ),
            "a long failure does not push out the heaviest run": (
                [(heavy, 20, good), *[(light, 2, good)] * 4, (light, 90, bad)],
                (3, False),
            ),
            "a repeated heavy failure renews the heavy cost": (
                [
                    (heavy, 20, good),
                    *[(light, 2, good)] * 4,
                    (heavy, 20, bad),
                    *[(light, 2, good)] * 4,
                ],
                (3, False),
            ),
            "a failure does not count as one of two runs": (
                [(light, 2, bad), (light, 2, good)],
                (1, False),
            ),
        }
        for number, (name, (runs, cost)) in enumerate(cases.items()):
            with self.subTest(name):
                history = History(self.home, "/private/cwd", [str(number)])
                for peak, seconds, failed in runs:
                    history.record(peak, seconds, failed)
                self.assertEqual(history.cost(), (*cost, None))

    def git(self, repo: str, *args: str) -> None:
        # A Git hook can run this suite with GIT_DIR set for another repository.
        env = {key: val for key, val in os.environ.items() if key[:4] != "GIT_"}
        env.update(HOME=str(self.home), GIT_CONFIG_NOSYSTEM="1")
        identity = ("-c", "user.name=test", "-c", "user.email=test@example.invalid")
        command = ["git", "-C", str(self.home / repo), *identity, *args]
        _ = subprocess.run(command, env=env, check=True, capture_output=True)

    def test_worktrees_of_one_repository_share_what_qrun_learned(self) -> None:
        for repo in ("first repo", "second"):
            self.git(repo, "init", "--quiet")
            self.git(repo, "commit", "--quiet", "--allow-empty", "-m", "start")
        for name in ("linked", "third"):
            self.git("first repo", "worktree", "add", "--quiet", f"../{name}")
        for path in ("first repo/sub", "linked/sub"):
            (self.home / path).mkdir()
        for _ in range(2):
            self.seed_history("first repo/sub", ["true"], 1024**2, 1.0)
        holder = self.hold()
        # The known small command skips the full queue. In a new worktree its
        # first run takes a slot, because an empty cache can make it heavy.
        extra = {"QRUN_HISTORY": "1"}
        for repo, weight in (
            ("first repo/sub", 0),
            ("linked/sub", 1),
            ("linked/sub", 0),
            ("first repo/sub", 0),
        ):
            with self.subTest(repo=repo, weight=weight):
                if repo == "first repo/sub":
                    # Many runs elsewhere do not make this checkout new again.
                    for _ in range(5):
                        self.seed_history("third/sub", ["true"], 1024**2, 1.0)
                job = self.start("true", repo=repo, command="qrun", extra=extra)
                _ = job.communicate(timeout=HANG)
                self.assertEqual(job.returncode, 0)
                event = self.events()[-1]
                self.assertEqual(event["qrun.weight"], weight)
                self.assertIs(event["qrun.short"], True)
        # Other directories and repositories do not share it. They give up.
        for repo in ("linked", "second"):
            with self.subTest(repo=repo):
                limited = {**extra, "QRUN_MAX_WAIT": ".3"}
                job = self.start("true", repo=repo, command="qrun", extra=limited)
                _ = job.communicate(timeout=HANG)
                self.assertEqual(job.returncode, 75)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_an_empty_git_directory_does_not_change_the_history(self) -> None:
        # A Codex sandbox creates one for a moment, above unrelated directories.
        for _ in range(2):
            self.seed_history("second", ["true"], 1024**2, 1.0)
        (self.home / ".git").mkdir()
        holder = self.hold()
        extra = {"QRUN_HISTORY": "1", "QRUN_MAX_WAIT": ".3"}
        job = self.start("true", repo="second", command="qrun", extra=extra)
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_history_survives_an_odd_git_marker(self) -> None:
        repo = self.home / "second"
        marker = repo / ".git"
        for kind in ("garbage", "missing target", "binary", "fifo"):
            with self.subTest(kind=kind):
                if kind == "fifo":
                    os.mkfifo(marker)
                elif kind == "binary":
                    _ = marker.write_bytes(b"gitdir: \xff\x00")
                else:
                    text = "garbage" if kind == "garbage" else "gitdir: ../gone\n"
                    _ = marker.write_text(text)
                extra = {"QRUN_HISTORY": "1"}
                job = self.start("true", repo="second", command="qrun", extra=extra)
                self.assertEqual(job.communicate(timeout=HANG), ("", ""))
                self.assertEqual(job.returncode, 0)
                marker.unlink()
        # Every run used the plain directory, so all of them share one record.
        (record,) = (self.home / CACHE / "qrun" / "history").glob("*.json")
        data = cast(dict[str, list[object]], json.loads(record.read_text()))
        self.assertEqual(len(data["runs"]), 4)

    def heavy_waiter(self) -> tuple[subprocess.Popen[str], subprocess.Popen[str]]:
        """Start a holder, and a command that needs all four slots behind it."""
        _ = (self.home / "load").write_text("1")
        self.seed_history("second", ["just", "enter"], 10 * 1024**3)
        holder = self.hold()
        extra = {"QRUN_HISTORY": "1"}
        heavy = self.start("enter", repo="second", extra=extra)
        self.assertIn("1 running, needs 4, limit 4", self.first_line(heavy.stderr))
        return holder, heavy

    def waiting_files(self) -> list[Path]:
        return list((self.home / CACHE / "qrun").glob("wait.*"))

    def wait_for_place(self) -> Path:
        """Return the file of the only waiting command."""
        deadline = time.monotonic() + HANG
        while not (files := self.waiting_files()):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)
        (place,) = files
        return place

    def test_a_later_command_does_not_overtake_a_waiting_one(self) -> None:
        holder, heavy = self.heavy_waiter()
        later = 'echo later >> "$HOME/order"'
        # Three slots are free, but they are kept for the earlier command.
        light = self.start("sh", "-c", later, command="qrun")
        self.assertEqual(self.first_line(light.stderr), EARLIER)
        limited = {"QRUN_MAX_WAIT": "1"}
        late = self.start("true", command="qrun", extra=limited)
        self.assertIn(
            "an earlier command is waiting", late.communicate(timeout=HANG)[1]
        )
        self.assertEqual(late.returncode, 75)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(heavy.communicate(timeout=HANG)[0], "entered\n")
        _ = light.communicate(timeout=HANG)
        self.assertEqual(light.returncode, 0)
        self.assertEqual(self.order(), ["released", "entered", "later"])
        self.assertEqual(self.waiting_files(), [])
        causes = [event["qrun.wait.causes"] for event in self.events()]
        self.assertIn(
            "an earlier command is waiting", cast(dict[str, float], causes[0])
        )

    def test_a_short_known_command_passes_a_waiting_one(self) -> None:
        for _ in range(2):
            self.seed_history("first repo", ["just", "enter"], 1024**3, 20)
        holder, heavy = self.heavy_waiter()
        short = self.start("enter", extra={"QRUN_HISTORY": "1"})
        self.assertEqual(short.communicate(timeout=HANG)[0], "entered\n")
        self.assertIsNone(heavy.poll())
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(heavy.communicate(timeout=HANG)[0], "entered\n")

    def test_a_free_full_slot_does_not_stay_idle_behind_a_build(self) -> None:
        holder, heavy = self.heavy_waiter()
        # No history: this job must fit at full cost and give the older job
        # first refusal. It cannot wait for a four-slot build to finish.
        later = self.start("enter", extra={"QRUN_MAX_WAIT": "16"})
        out, err = later.communicate(timeout=HANG)
        self.assertEqual((out, later.returncode), ("entered\n", 0), err)
        self.assertIn("an earlier command is waiting", err)
        self.assertIsNone(heavy.poll())
        (event,) = self.events()
        self.assertIsNone(event["qrun.admit.overlap_bytes"])
        self.assertEqual(event["qrun.admit.limit"], 4)
        self.assertEqual(event["qrun.admit.active"], 1)
        causes = cast(dict[str, float], event["qrun.wait.causes"])
        self.assertGreaterEqual(causes["an earlier command is waiting"], 10)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(heavy.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(self.order(), ["entered", "released", "entered"])

    def test_measured_overlap_keeps_cpu_and_memory_limits(self) -> None:
        gib = 1024**3
        for seconds in (71, 7, 1, 1, 1):
            self.seed_history("second", ["just", "enter"], 3 * gib // 4, seconds)
        holder = self.hold()
        extra = {"QRUN_HISTORY": "1", "QRUN_MAX_WAIT": "2"}
        _ = (self.home / GROUP / "memory.high").write_text(str(8 * gib))
        _ = (self.home / GROUP / "memory.current").write_text(str(5 * gib))
        _ = (self.home / "load").write_text("1")
        pressure = QUIET.replace("0.00", "12.00", 1)
        for filename, value, reason in (
            ("load", "16", "system load"),
            (f"{GROUP}/memory.current", "bad", "resource metrics unavailable"),
            (f"{GROUP}/memory.pressure", pressure, "memory pressure in user.slice"),
            (f"{GROUP}/memory.current", str(7 * gib), "low memory in user.slice"),
        ):
            with self.subTest(filename, value=value), self.metric(filename, value):
                job = self.start("enter", repo="second", extra=extra)
                out, err = job.communicate(timeout=HANG)
                self.assertEqual((out, job.returncode), ("", 75), err)
                self.assertIn(reason, err)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_measured_job_uses_spare_memory_while_a_build_waits(self) -> None:
        gib = 1024**3
        self.git("first repo", "init", "--quiet")
        self.git("first repo", "add", "justfile")
        self.git("first repo", "commit", "--quiet", "-m", "start")
        self.git("first repo", "worktree", "add", "--quiet", "../linked")
        for seconds in (71, 7, 1, 1, 1):
            self.seed_history("first repo", ["just", "enter"], 3 * gib // 4, seconds)
        holder, heavy = self.heavy_waiter()
        # The parent has 2 GiB after reserve. The child is one byte short of
        # twice the measured peak. Neither the host nor the parent can overrule it.
        _ = (self.home / GROUP / "memory.high").write_text(str(8 * gib))
        _ = (self.home / GROUP / "memory.current").write_text(str(5 * gib))
        _ = (self.home / GROUP / "job/memory.max").write_text(str(8 * gib))
        current = self.home / GROUP / "job/memory.current"
        _ = current.write_text(str(11 * gib // 2 + 1))
        extra = {"QRUN_HISTORY": "1", "QRUN_MAX_WAIT": "5"}
        job = self.start("enter", repo="linked", extra=extra)
        self.assertIn("limit 1 (memory headroom in job)", self.first_line(job.stderr))
        _ = current.write_text(str(11 * gib // 2))
        out, err = job.communicate(timeout=HANG)
        self.assertEqual((out, job.returncode), ("entered\n", 0), err)
        self.assertIsNone(heavy.poll())
        (event,) = self.events()
        self.assertIs(event["qrun.short"], False)
        self.assertEqual(event["qrun.weight"], 1)
        self.assertEqual(event["qrun.admit.active"], 1)
        self.assertEqual(event["qrun.admit.limit"], 2)
        self.assertEqual(event["qrun.admit.overlap_bytes"], 3 * gib // 2)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(heavy.communicate(timeout=HANG)[0], "entered\n")

    def test_backfill_does_not_take_the_released_primary_slot(self) -> None:
        holder, heavy = self.heavy_waiter()
        argv = ["sh", "-c", "echo ready; read -r line"]
        for _ in range(2):
            self.seed_history("first repo", argv, 1024**3, 20)
            self.seed_history("first repo", ["just", "enter"], 1024**3, 20)
        extra = {"QRUN_HISTORY": "1"}
        short = self.start(*argv, command="qrun", extra=extra)
        self.assertEqual(self.first_line(short.stdout), "ready\n")
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        # The build needs all four slots. Another short job could keep it
        # waiting indefinitely by replacing the holder before the queue drains.
        later = self.start("enter", extra={**extra, "QRUN_MAX_WAIT": "3"})
        out, err = later.communicate(timeout=HANG)
        self.assertEqual((out, later.returncode), ("", 75))
        self.assertIn("an earlier command is waiting", err)
        self.assertEqual(short.communicate("end\n", timeout=HANG), ("", ""))
        self.assertEqual(heavy.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(self.order(), ["released", "entered"])

    def other_group(self) -> dict[str, str]:
        """Add a cgroup beside the usual one, and return what selects it."""
        shutil.copytree(self.home / GROUP / "job", self.home / GROUP / "other")
        return {"TEST_GROUP": "/user.slice/other"}

    def test_a_group_that_admits_nothing_holds_up_only_itself(self) -> None:
        outside = self.other_group()
        pressure = QUIET.replace("0.00", "12.00", 1)
        with self.metric(f"{GROUP}/job/memory.pressure", pressure):
            waiter = self.start("enter")
            self.assertIn("memory pressure in job", self.first_line(waiter.stderr))
            _ = self.wait_for_place()
            other = self.start("true", command="qrun", extra=outside)
            self.assertEqual(other.communicate(timeout=HANG), ("", ""))
            self.assertEqual(other.returncode, 0)
            self.assertIsNone(waiter.poll())
        self.assertEqual(waiter.communicate(timeout=HANG)[0], "entered\n")

    def test_commands_outside_a_full_group_do_not_overtake_it(self) -> None:
        _ = (self.home / "load").write_text("1")
        outside = self.other_group()
        # Room for one command. Every running command counts against it.
        _ = (self.home / GROUP / "job" / "memory.max").write_text(str(4 * 1024**3))
        holder = self.start("hold", extra=outside)
        self.assertEqual(self.first_line(holder.stdout), "held\n")
        waiter = self.start("enter")
        self.assertIn(
            "1 running, limit 1 (memory headroom in job)",
            self.first_line(waiter.stderr),
        )
        _ = self.wait_for_place()
        extra = {**outside, "QRUN_MAX_WAIT": "1"}
        other = self.start("true", command="qrun", extra=extra)
        self.assertIn(
            "an earlier command is waiting", other.communicate(timeout=HANG)[1]
        )
        self.assertEqual(other.returncode, 75)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(waiter.communicate(timeout=HANG)[0], "entered\n")

    def test_which_waiting_commands_hold_up_another(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_order import STALE_SECONDS, Place
        finally:
            _ = sys.path.pop(0)
        queue = self.private_queue()
        # A stray entry must not stop the queue.
        stray = queue / "wait.1.1.long"
        stray.mkdir()
        old = time.time() - 2 * STALE_SECONDS
        os.utime(stray, (old, old))
        group = Path("/sys/fs/cgroup/user.slice/job")
        for known, arrived, earlier_short, short, scope, expected in (
            (group, 1, False, False, "", ""),
            (group, 1, True, False, "", ""),
            (group, 1, True, True, "", ""),
            (group, 1, False, True, "", None),
            (group, 3, False, False, "", None),
            (group, 1, False, False, "host", "host"),
            (group, 1, False, False, "user.slice", "user.slice"),
            (group, 1, False, False, "other", None),
            (None, 1, False, False, "other", "other"),
        ):
            case = (known, arrived, earlier_short, short, scope)
            own_group = mock.patch("scripts.qrun_order.own_group", return_value=known)
            with self.subTest(case=case), own_group:
                waiter = Place(queue, arrived, earlier_short)
                waiter.scope = scope
                waiter.renew()
                mine = Place(queue, 2, short)
                self.assertEqual(mine.blocker(pass_long=short), expected)
                # A renewed file counts again. A stale one is removed.
                os.utime(waiter.path, (old, old))
                waiter.renew()
                self.assertEqual(mine.blocker(pass_long=short), expected)
                os.utime(waiter.path, (old, old))
                self.assertIsNone(mine.blocker(pass_long=short))
                self.assertFalse(waiter.path.exists())

    def test_a_waiter_takes_its_place_under_the_admission_lock(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts import qrun_slots
            from scripts.qrun_order import Place
        finally:
            _ = sys.path.pop(0)
        directory = self.private_queue().parent
        renew = Place.renew
        locked: list[bool] = []

        def check(place: Place) -> None:
            with (directory / "qrun.admit.lock").open() as gate:
                try:
                    fcntl.flock(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    locked.append(True)
                else:
                    locked.append(False)
            renew(place)
            self.assertTrue(place.path.exists())

        busy = (None, "no room", "no room")
        with (
            mock.patch.object(Place, "renew", check),
            mock.patch.object(qrun_slots, "_try_reserve", return_value=busy),
            redirect_stderr(io.StringIO()),
            self.assertRaises(qrun_slots.QueueTimeout),
        ):
            _ = qrun_slots.reserve(
                directory,
                qrun_slots.AdmissionStop(),
                qrun_slots.Cost(),
                qrun_slots.WaitBudget(0.7),
            )
        self.assertGreaterEqual(len(locked), 1)
        self.assertTrue(all(locked))
        self.assertEqual(self.waiting_files(), [])

    def test_a_stopped_or_killed_waiter_does_not_hold_up_others(self) -> None:
        holder, heavy = self.heavy_waiter()
        place = self.wait_for_place()
        for signum in (signal.SIGSTOP, signal.SIGKILL):
            with self.subTest(signum=signum):
                os.killpg(heavy.pid, signum)
                other = self.start("true", command="qrun")
                _ = other.communicate(timeout=HANG)
                self.assertEqual(other.returncode, 0)
                self.assertEqual(self.waiting_files(), [])
                if signum == signal.SIGSTOP:
                    # The resumed command returns to its earlier place.
                    os.killpg(heavy.pid, signal.SIGCONT)
                    self.assertEqual(self.wait_for_place(), place)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_a_heavy_command_takes_one_slot_per_3_gib(self) -> None:
        _ = (self.home / "load").write_text("1")
        learn = {"QRUN_HISTORY": "1"}
        # About 9.5 GiB above the reserve admits four 3 GiB slots.
        self.seed_history("second", ["just", "enter"], 10 * 1024**3)
        holder = self.hold()
        job = self.start("enter", repo="second", extra=learn)
        self.assertEqual(
            self.first_line(job.stderr),
            "qrun: waiting: 1 running, needs 4, limit 4 (memory headroom in host)\n",
        )
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(job.communicate(timeout=HANG)[0], "entered\n")

        # Alone, a command above the whole limit still starts.
        self.seed_history("first repo", ["just", "enter"], 13 * 1024**3)
        job = self.start("enter", extra=learn)
        self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))

    def test_one_short_known_command_starts_beside_a_long_one_under_load(self) -> None:
        learn = {"QRUN_HISTORY": "1"}
        argv = ["sh", "-c", "echo ready; read -r line"]
        gib = 1024**3
        for _ in range(2):
            self.seed_history("second", argv, gib, 20)
            self.seed_history("second", ["just", "enter"], gib, 20)
        # The long command takes two slots, so load must count commands, not slots.
        self.seed_history("first repo", ["just", "hold"], 5 * gib, 600)
        long = self.start("hold", extra=learn)
        self.assertEqual(self.first_line(long.stdout), "held\n")
        short = self.start(*argv, repo="second", command="qrun", extra=learn)
        self.assertEqual(self.first_line(short.stdout), "ready\n")

        # A second short command would add to the overload, so it waits.
        limited = {**learn, "QRUN_MAX_WAIT": "2"}
        third = self.start("enter", repo="second", extra=limited)
        out, err = third.communicate(timeout=HANG)
        self.assertEqual((out, third.returncode), ("", 75))
        self.assertIn("3 running, limit 1 (system load)", err)
        self.assertEqual(short.communicate("end\n", timeout=HANG), ("", ""))
        self.assertEqual(long.communicate("done\n", timeout=HANG), ("done\n", ""))
        events = [event["qrun.short"] for event in self.events()]
        self.assertEqual(events, [True, True, False])

    def test_no_cpu_limit_holds_one_short_command(self) -> None:
        learn = {"QRUN_HISTORY": "1"}
        gib = 1024**3
        _ = (self.home / "load").write_text("1")
        for _ in range(2):
            self.seed_history("second", ["just", "enter"], gib, 20)
        # The long command alone fills all eight CPUs, and memory is plentiful.
        self.seed_history("first repo", ["just", "hold"], 24 * gib, 600)
        memory = "MemTotal: 64000000 kB\nMemAvailable: 48000000 kB\n"
        _ = (self.home / "proc/meminfo").write_text(memory)
        long = self.start("hold", extra=learn)
        self.assertEqual(self.first_line(long.stdout), "held\n")
        for filename, value in (
            ("load", "1"),
            ("load", "16"),
            ("affinity", "1"),
            (f"{GROUP}/cpu.max", "50000 100000"),
            (f"{GROUP}/job/cpu.pressure", QUIET.replace("0.00", "85.00")),
        ):
            with self.subTest(filename, value=value), self.metric(filename, value):
                extra = {**learn, "QRUN_MAX_WAIT": "5"}
                job = self.start("enter", repo="second", extra=extra)
                self.assertEqual(job.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(long.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_a_short_command_still_waits_for_memory(self) -> None:
        for _ in range(2):
            self.seed_history("second", ["just", "enter"], 1024**3, 20)
        holder = self.hold()
        # 3 GB available less a 2 GB reserve leaves no room for overlap.
        memory = "MemTotal: 16000000 kB\nMemAvailable: 3000000 kB\n"
        with self.metric("proc/meminfo", memory):
            extra = {"QRUN_HISTORY": "1", "QRUN_MAX_WAIT": "2"}
            job = self.start("enter", repo="second", extra=extra)
            out, err = job.communicate(timeout=HANG)
        self.assertEqual((out, job.returncode), ("", 75))
        self.assertIn("1 running, limit 1 (memory headroom in host)", err)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_a_long_or_unknown_command_waits_for_load(self) -> None:
        holder = self.hold()
        gib = 1024**3
        history = self.private_queue() / "history"
        for runs, seconds, peak in (
            (0, 0, 0),
            (1, 20, gib),
            (2, 90, gib),
            (2, 20, 5 * gib),
        ):
            with self.subTest(runs=runs, seconds=seconds, peak=peak):
                for path in history.glob("*.json"):
                    path.unlink()
                for _ in range(runs):
                    self.seed_history("second", ["just", "enter"], peak, seconds)
                extra = {"QRUN_HISTORY": "1", "QRUN_MAX_WAIT": "1.5"}
                job = self.start("enter", repo="second", extra=extra)
                out, err = job.communicate(timeout=HANG)
                self.assertEqual((out, job.returncode), ("", 75))
                self.assertIn("limit 1 (system load)", err)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_many_idle_slots_fit_a_low_file_limit(self) -> None:
        legacy = self.home / CACHE
        queue = legacy / "qrun"
        legacy.mkdir(parents=True, mode=0o700)
        queue.mkdir(mode=0o700)
        for directory in (legacy, queue):
            for number in range(2, 49):
                (directory / f"qrun.{number}.lock").touch(mode=0o600)
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        try:
            resource.setrlimit(resource.RLIMIT_NOFILE, (24, hard))
            job = self.start("enter", repo="second")
        finally:
            resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard))
        self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(job.returncode, 0)

    @staticmethod
    @contextmanager
    def legacy_slot(directory: Path) -> Generator[None, None, None]:
        with (directory / "qrun.2.lock").open("x+") as slot:
            os.fchmod(slot.fileno(), 0o600)
            _ = slot.write(f"{os.getpid()} {os.getpgrp()} {os.getsid(0)}\n")
            slot.flush()
            os.utime(slot.fileno(), (0, 0))
            fcntl.flock(slot, fcntl.LOCK_EX)
            try:
                yield
            finally:
                _ = slot.truncate(0)

    def lock_admission_gate(self, gate: IO[str]) -> None:
        deadline = time.monotonic() + HANG
        while True:
            try:
                fcntl.flock(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.01)
            else:
                return

    def test_legacy_numbered_slot_still_counts(self) -> None:
        legacy = self.home / CACHE
        legacy.mkdir(parents=True, mode=0o700)
        with self.legacy_slot(legacy):
            job = self.start("enter", repo="second")
            self.assertEqual(self.first_line(job.stderr), WAITING)
            self.assertFalse((self.home / "order").exists())
        self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(job.returncode, 0)

    def test_legacy_numbered_slot_created_while_waiting_counts(self) -> None:
        legacy = self.home / CACHE
        legacy.mkdir(parents=True, mode=0o700)
        (legacy / "qrun").mkdir(mode=0o700)
        (legacy / "qrun.lock").touch(mode=0o600)
        pressure = QUIET.replace("0.00", "12.00")
        with self.metric("proc/pressure/memory", pressure) as metric:
            job = self.start("enter", repo="second")
            self.assertEqual(
                self.first_line(job.stderr), "qrun: waiting: memory pressure in host\n"
            )
            with (legacy / "qrun.admit.lock").open("r+") as gate:
                self.lock_admission_gate(gate)
                directory = legacy.stat()
                with self.legacy_slot(legacy):
                    # A filesystem can record both snapshots at the same time.
                    os.utime(legacy, ns=(directory.st_atime_ns, directory.st_mtime_ns))
                    _ = metric.write_text(QUIET)
                    fcntl.flock(gate, fcntl.LOCK_UN)
                    self.assertEqual(self.first_line(job.stderr), WAITING)
                    self.assertFalse((self.home / "order").exists())
            self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
            self.assertEqual(job.returncode, 0)

    def test_probe_finishes_while_other_repo_holds_just(self):
        _ = (self.home / "load").write_text("1")
        holder = self.hold()
        probe = self.start("printf", "probe", command="qrun", repo="second")
        self.assertEqual(probe.communicate(timeout=HANG), ("probe", ""))
        self.assertEqual(probe.returncode, 0)
        self.assertIsNone(holder.poll())
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def collect_arrivals(
        self, jobs: list[subprocess.Popen[str]]
    ) -> tuple[list[subprocess.Popen[str]], list[subprocess.Popen[str]]]:
        waiting = {job.stdout: job for job in jobs if job.stdout is not None}
        running: list[subprocess.Popen[str]] = []
        deadline = time.monotonic() + HANG
        while len(running) < 3:
            readable = select.select(
                list(waiting), [], [], max(0, deadline - time.monotonic())
            )[0]
            self.assertTrue(readable)
            for stream in readable:
                self.assertEqual(self.first_line(stream), "ready\n")
                running.append(waiting.pop(stream))
        self.assertEqual(len(running), 3)
        return running, list(waiting.values())

    def cancel_quota_waiter(self, job: subprocess.Popen[str]) -> None:
        deadline = time.monotonic() + HANG
        while time.monotonic() < deadline:
            reason = self.first_line(job.stderr, deadline)
            if "3 running, limit 3 (CPU quota" in reason:
                break
            known = ("starting", "admission lock", "earlier command")
            self.assertTrue(any(text in reason for text in known), reason)
        else:
            self.fail("waiter did not report the quota")
        assert job.stdout is not None
        self.assertFalse(select.select([job.stdout], [], [], 0)[0])
        job.terminate()
        self.assertEqual(job.wait(timeout=HANG), -signal.SIGTERM)

    def test_simultaneous_arrivals_at_the_cpu_quota(self) -> None:
        # A busy host is not a stalled one. The parent quota allows three jobs.
        _ = (self.home / "load").write_text("8")
        _ = (self.home / GROUP / "cpu.max").write_text("350000 100000")
        launches = self.home / "launches"
        launches.mkdir()
        jobs = [
            self.start(
                "python3",
                "-IS",
                "-c",
                'print("ready", flush=True); print(input())',
                command="qrun",
                repo="second",
            )
            for _ in range(5)
        ]
        running, waiting = self.collect_arrivals(jobs)
        self.assertEqual(len(waiting), 2)
        for job in waiting:
            self.cancel_quota_waiter(job)
        for job in running:
            self.assertEqual(job.communicate("done\n", timeout=HANG)[0], "done\n")
            self.assertEqual(job.returncode, 0)

        # Read after the wrappers exit, so even an instant child cannot race the trace.
        self.assertEqual(
            {path.name for path in launches.iterdir()},
            {str(job.pid) for job in running},
        )
        first, second, third = sorted(
            float((launches / str(job.pid)).read_text()) for job in running
        )
        self.assertGreaterEqual(second - first, 0.9)
        self.assertGreaterEqual(third - second, 0.9)

    def test_shrinking_capacity_counts_the_higher_live_slot(self) -> None:
        _ = (self.home / "load").write_text("1")
        first = self.hold()
        second = self.hold()
        self.assertTrue((self.home / CACHE / "qrun/qrun.2.lock").is_file())
        self.assertEqual(first.communicate("done\n", timeout=HANG), ("done\n", ""))
        _ = (self.home / "load").write_text("16")
        waiter = self.start("enter", repo="second")
        self.assertEqual(self.first_line(waiter.stderr), WAITING)
        self.assertEqual(self.order(), ["released"])
        self.assertEqual(second.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(waiter.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(self.order(), ["released", "released", "entered"])

    def clear_entry(self, job: subprocess.Popen[str] | None) -> None:
        if job is not None:
            self.stop(job)
        (self.home / "order").unlink(missing_ok=True)

    def test_recover_capacity_without_waiting_for_the_first_job_to_exit(self):
        _ = (self.home / "load").write_text("1")
        holder = self.hold()
        cases = [
            ("affinity", "1", "CPU affinity"),
            (f"{GROUP}/cpu.max", "50000 100000", "CPU quota"),
            (f"{GROUP}/cpu.max", "bad", "unavailable"),
            (f"{GROUP}/job/cpu.pressure", QUIET.replace("0.00", "85.00"), "CPU"),
            (f"{GROUP}/memory.high", "4294967296", "memory"),
        ]
        for filename, value, reason in cases:
            with self.subTest(filename):
                other = None
                try:
                    with self.metric(filename, value):
                        other = self.start("enter", repo="second")
                        self.assertIn(reason, self.first_line(other.stderr))
                        self.assertIsNone(other.poll())
                    self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
                    self.assertIsNone(holder.poll())
                finally:
                    self.clear_entry(other)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_idle_file_cache_leaves_room_for_one_more_job_not_a_burst(self):
        # A 40 GiB slice uses 37.5 GiB, including 10 GiB of inactive files.
        # After the reserve and half-cache credit, 3.5 GiB remains for growth.
        gib = 1024**3
        group = self.home / GROUP
        _ = (self.home / "load").write_text("1")
        _ = (group / "memory.max").write_text(str(40 * gib))
        _ = (group / "memory.current").write_text(str(75 * gib // 2))
        _ = (group / "memory.stat").write_text(f"inactive_file {10 * gib}\n")
        first = self.hold()
        second = self.hold()
        other = self.start("enter", repo="second")
        self.assertIn("2 running, limit 2 (memory", self.first_line(other.stderr))
        self.assertEqual(first.communicate("done\n", timeout=HANG)[0], "done\n")
        self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
        self.assertIsNone(second.poll())
        self.assertEqual(second.communicate("done\n", timeout=HANG)[0], "done\n")

    def test_second_slot_counts_an_orphan_after_the_first_exits(self):
        _ = (self.home / "load").write_text("1")
        first = self.hold()
        second = self.hold()
        os.killpg(second.pid, signal.SIGKILL)
        self.assertEqual(second.wait(timeout=HANG), -signal.SIGKILL)
        _ = (self.home / "load").write_text("16")
        self.assertEqual(first.communicate("done\n", timeout=HANG)[0], "done\n")
        waiter = self.start("enter", repo="second")
        self.assertIn("outlived its qrun", self.first_line(waiter.stderr))
        assert second.stdin is not None
        _ = second.stdin.write("done\n")
        second.stdin.flush()
        self.assertEqual(waiter.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(self.order(), ["released", "released", "entered"])

    def test_pressure_holds_even_the_first_job_then_recovers(self):
        cases = [
            ("proc/meminfo", "MemTotal: 8000000 kB\nMemAvailable: 80000 kB", "memory"),
            ("proc/pressure/memory", QUIET.replace("0.00", "12.00"), "memory"),
            (f"{GROUP}/memory.high", "1073741824", "user.slice"),
            (f"{GROUP}/memory.max", "1150000000", "user.slice"),
            (f"{GROUP}/memory.pressure", QUIET.replace("0.00", "12.00"), "user.slice"),
            ("sys/fs/cgroup/memory.pressure", QUIET.replace("0.00", "12.00"), "cgroup"),
        ]
        for filename, value, reason in cases:
            with self.subTest(filename):
                path = self.home / filename
                normal = path.read_text() if path.exists() else QUIET
                order = self.home / "order"
                with self.metric(filename, value):
                    job = self.start("enter")
                    try:
                        self.assertIn(reason, self.first_line(job.stderr))
                        self.assertFalse(order.exists())
                        _ = path.write_text(normal)
                        self.assertEqual(
                            job.communicate(timeout=HANG), ("entered\n", "")
                        )
                        self.assertEqual(job.returncode, 0)
                    finally:
                        self.clear_entry(job)

    def test_memory_limits_share_one_usage_sample(self) -> None:
        group = self.home / GROUP
        for name in ("memory.high", "memory.max"):
            _ = (group / name).write_text(str(8 * 1024**3))
        trace = self.home / "reads"
        trace.touch()
        job = self.start("true", command="qrun")
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        samples = [
            line
            for line in trace.read_text().splitlines()
            if line.endswith(("/memory.stat", "/memory.current"))
        ]
        self.assertCountEqual(
            samples, [f"/{GROUP}/memory.stat", f"/{GROUP}/memory.current"]
        )

    def test_cgroup_namespace_root_can_limit_an_unrestricted_child(self):
        # A container can expose a limited group as the root of its mount.
        root = (self.home / GROUP).parent
        _ = (root / "memory.current").write_text("1000000000")
        _ = (root / "memory.max").write_text("1050000000")
        job = self.start("enter")
        self.assertIn("low memory", self.first_line(job.stderr))
        _ = (root / "memory.max").write_text("max")
        self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))

    def test_missing_metrics_limit_overlap_without_hiding_known_pressure(self):
        _ = (self.home / "load").write_text("1")
        (self.home / GROUP / "job/memory.pressure").unlink()
        _ = (self.home / GROUP / "memory.high").write_text("1073741824")
        job = self.start("hold")
        self.assertIn("user.slice", self.first_line(job.stderr))
        _ = (self.home / GROUP / "memory.high").write_text("max")
        self.assertEqual(self.first_line(job.stdout), "held\n")
        other = self.start("enter", repo="second")
        self.assertIn("unavailable", self.first_line(other.stderr))
        self.assertEqual(job.communicate("done\n", timeout=HANG)[0], "done\n")
        self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(self.order(), ["released", "entered"])

    def test_mac_critical_or_low_memory_blocks_despite_failed_probes(self) -> None:
        cases = [
            ("4\n50\n17179869184\n", 0, "critical macOS memory pressure"),
            ("4\n", 0, "critical macOS memory pressure"),
            ("4\n", 1, "critical macOS memory pressure"),
            ("1\n10\n17179869184\n", 0, "low memory in macOS"),
            ("2\n10\n17179869184\n", 0, "low memory in macOS"),
            ("1\n0\n", 0, "low memory in macOS"),
            ("1\n0\n", 1, "low memory in macOS"),
            ("2\n0\n", 0, "low memory in macOS"),
            ("2\n0\n", 1, "low memory in macOS"),
        ]
        for response, status, reason in cases:
            with (
                self.subTest(response=response, status=status),
                self.metric("mac", response),
            ):
                if status:
                    _ = (self.home / "mac-status").write_text(str(status))
                order = self.home / "order"
                job = self.start("enter")
                try:
                    self.assertIn(reason, self.first_line(job.stderr))
                    self.assertFalse(order.exists())
                    _ = (self.home / "mac").write_text(MAC_NORMAL)
                    (self.home / "mac-status").unlink(missing_ok=True)
                    self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
                    self.assertEqual(job.returncode, 0)
                finally:
                    self.stop(job)
                    order.unlink(missing_ok=True)
                    (self.home / "mac-status").unlink(missing_ok=True)

    def _assert_mac_one_command_limit(self, reason: str, status: int) -> None:
        if status:
            _ = (self.home / "mac-status").write_text(str(status))
        first = self.hold()
        job = self.start("enter", repo="second")
        try:
            self.assertIn(f"1 running, limit 1 ({reason})", self.first_line(job.stderr))
            self.assertEqual(first.communicate("done\n", timeout=HANG), ("done\n", ""))
            self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
        finally:
            self.stop(first)
            self.stop(job)
            (self.home / "order").unlink(missing_ok=True)
            (self.home / "mac-status").unlink(missing_ok=True)

    def test_mac_memory_warning_permits_one_command(self) -> None:
        # macOS can hold a warning for long periods while a third of memory is free.
        _ = (self.home / "load").write_text("1")
        for response, status in [
            ("2\n50\n17179869184\n", 0),
            ("2\n", 0),
            ("2\n", 1),
        ]:
            with (
                self.subTest(response=response, status=status),
                self.metric("mac", response),
            ):
                self._assert_mac_one_command_limit("macOS memory warning", status)

    def test_mac_memory_warning_with_unreadable_swap_never_permits_overlap(
        self,
    ) -> None:
        _ = (self.home / "load").write_text("1")
        _ = (self.home / "mac").write_text("2\n50\n17179869184\nunreadable\n")
        first = self.hold()
        # Wait past the swap window, because the first sample is always unknown.
        job = self.start("enter", repo="second", extra={"QRUN_MAX_WAIT": "5"})
        out, err = job.communicate(timeout=HANG)
        self.assertEqual((out, job.returncode), ("", 75))
        self.assertIn("1 running, limit 1 (macOS memory warning)", err)
        self.assertEqual(first.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_swap_growth_needs_a_recent_full_window(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts import qrun_capacity
        finally:
            _ = sys.path.pop(0)
        growth = qrun_capacity.SwapGrowth()
        # At 256 MB in 20 seconds, 25.6 MB is the limit for two seconds.
        samples: list[tuple[float, int | None, bool | None]] = [
            (0, 1000, None),
            (1.5, 1000, None),
            (2, 1025, False),
            (4, 1051, True),
            (4.5, 1051, True),
            (6, 1051, False),
            # An average over a long gap would hide this burst.
            (300, 3000, None),
            (302, 4000, True),
            (302.5, None, None),
            (303, 4000, None),
            (305, 4000, False),
        ]
        for now, used, growing in samples:
            clock = mock.patch.object(qrun_capacity.time, "monotonic", return_value=now)
            with self.subTest(now=now):
                with clock:
                    result = growth.update(used)
                self.assertIs(result, growing)

    def test_each_mac_memory_warning_needs_its_own_swap_window(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts import qrun_capacity
        finally:
            _ = sys.path.pop(0)
        warning = "macOS memory warning"
        steady = "memory headroom in macOS"
        critical = "critical macOS memory pressure"
        for between, reason in (("1", steady), ("4", critical)):
            samples = [
                (0, "2", warning),
                (2, "2", steady),
                (2.5, between, reason),
                # The steady result belongs to the warning that ended.
                (3, "2", warning),
                (5, "2", steady),
            ]
            swap = mock.patch.object(qrun_capacity, "_swap", qrun_capacity.SwapGrowth())
            with swap:
                for now, level, expected in samples:
                    output = f"{level}\n50\n17179869184\nused = 1000.00M\n"
                    with (
                        self.subTest(between=between, now=now),
                        mock.patch.object(
                            qrun_capacity.time, "monotonic", return_value=now
                        ),
                        mock.patch.object(
                            qrun_capacity.subprocess,
                            "check_output",
                            return_value=output,
                        ),
                    ):
                        limits = qrun_capacity._mac_memory(lambda default: default)
                        lowest = min(limits, key=lambda limit: limit.slots)
                        self.assertEqual(lowest.reason, expected)

    def test_mac_memory_warning_permits_overlap_while_swap_is_steady(self) -> None:
        _ = (self.home / "load").write_text("1")
        # Old swap can stay full all day. Only growth shows a shortage now.
        swap = "total = 34816.00M  used = 33577.19M  free = 1238.81M  (encrypted)"
        _ = (self.home / "mac").write_text(f"2\n50\n17179869184\n{swap}\n")
        first = self.hold()
        job = self.start("enter", repo="second")
        self.assertEqual(job.communicate(timeout=HANG)[0], "entered\n")
        self.assertIsNone(first.poll())
        self.assertEqual(first.communicate("done\n", timeout=HANG), ("done\n", ""))
        entered, _ = self.events()
        self.assertEqual(entered["qrun.admit.reason"], "memory headroom in macOS")
        self.assertEqual(entered["qrun.admit.active"], 1)

    def test_mac_memory_warning_blocks_overlap_while_swap_grows(self) -> None:
        _ = (self.home / "load").write_text("1")
        # The fixture replaces SWAP with a figure that grows by 100 MB a second.
        _ = (self.home / "mac").write_text("2\n50\n17179869184\nused = SWAPM\n")
        first = self.hold()
        job = self.start("enter", repo="second", extra={"QRUN_MAX_WAIT": "5"})
        out, err = job.communicate(timeout=HANG)
        self.assertEqual((out, job.returncode), ("", 75))
        self.assertIn("1 running, limit 1 (macOS swap growth)", err)
        # A lone command still starts, because waiting cannot free any memory.
        self.assertEqual(first.communicate("done\n", timeout=HANG), ("done\n", ""))
        alone = self.start("enter", repo="second")
        self.assertEqual(alone.communicate(timeout=HANG), ("entered\n", ""))

    def test_mac_free_memory_limits_overlap(self) -> None:
        _ = (self.home / "load").write_text("1")
        # 4 GiB free of 8 GiB, less a 1 GiB reserve, admits two commands.
        _ = (self.home / "mac").write_text("1\n50\n8589934592\n")
        first = self.hold()
        second = self.hold()
        job = self.start("enter", repo="second")
        self.assertIn(
            "2 running, limit 2 (memory headroom in macOS)",
            self.first_line(job.stderr),
        )
        self.assertEqual(first.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
        self.assertIsNone(second.poll())
        self.assertEqual(second.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_mac_unavailable_metrics_permit_only_one_command(self) -> None:
        _ = (self.home / "load").write_text("1")
        for response, status in [
            ("", 1),
            ("1\n50\n", 1),
            ("invalid\n50\n17179869184\n", 0),
            ("1\ninvalid\n17179869184\n", 0),
            ("1\n50\ninvalid\n", 0),
            ("1\n101\n17179869184\n", 0),
            ("1\n50\n0\n", 0),
        ]:
            with (
                self.subTest(response=response, status=status),
                self.metric("mac", response),
            ):
                self._assert_mac_one_command_limit(
                    "resource metrics unavailable", status
                )

    def test_mac_waiter_samples_again_after_a_prolonged_start(self) -> None:
        _ = (self.home / "load").write_text("1")
        _ = (self.home / "mac").write_text("4\n50\n8589934592\n")
        trace = self.home / "reads"
        trace.touch()
        directory = self.home / CACHE
        directory.mkdir(parents=True, mode=0o700)
        with (directory / "qrun.lock").open("x+") as slot:
            os.fchmod(slot.fileno(), 0o600)
            _ = slot.write("0\n")
            slot.flush()
            fcntl.flock(slot, fcntl.LOCK_EX)
            job = self.start("enter", repo="second")
            assert job.stderr is not None
            deadline = time.monotonic() + HANG
            while time.monotonic() < deadline:
                os.utime(slot.fileno(), None)
                if select.select([job.stderr], [], [], 0.05)[0]:
                    break
            else:
                self.fail("waiter did not report the prolonged start")
            self.assertIn("starting", self.first_line(job.stderr))
            self.assertEqual(trace.read_text(), "")
        self.assertIn("macOS memory pressure", self.first_line(job.stderr))
        self.assertFalse((self.home / "order").exists())
        _ = (self.home / "mac").write_text(MAC_NORMAL)
        self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))

    def test_second_command_can_prompt_on_its_controlling_terminal(self):
        # Like an interactive sudo prompt, but no privileges or credentials.
        _ = (self.home / "load").write_text("1")
        _ = (self.home / "mac").write_text(MAC_NORMAL)
        holder = self.hold()
        prompt = self.home / "first repo" / "prompt.py"
        _ = prompt.write_text(
            """import os
with open("/dev/tty") as tty:
    assert os.tcgetpgrp(tty.fileno()) == os.getpgrp()
    print("confirm", flush=True)
    assert tty.readline().strip() == "yes"
"""
        )
        proc, master, _ = self.job("qrun", "python3", "-IS", prompt.name)
        self.assertEqual(self.first_line(proc.stdout), "confirm\n")
        _ = os.write(master, b"yes\n")
        self.assertEqual(proc.communicate(timeout=HANG), ("status 0\n", ""))
        self.assertIsNone(holder.poll())
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_other_repo_waits_until_stdin_releases_holder(self):
        holder = self.hold()
        other = self.start("enter", repo="second")
        self.assertEqual(self.first_line(other.stderr), WAITING)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(holder.returncode, 0)
        self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(other.returncode, 0)
        self.assertEqual(self.order(), ["released", "entered"])

    def test_other_commands_share_the_slot_even_if_they_close_extra_fds(self):
        script = self.home / "first repo" / "large job.py"
        _ = script.write_text(
            """import os, signal, sys
os.closerange(3, 256)
def release(*_):
    with open(os.path.join(os.environ["HOME"], "order"), "a") as order:
        order.write("released\\n")
    sys.exit(23)
signal.signal(signal.SIGTERM, release)
print(sys.argv[1], flush=True)
input()
"""
        )
        arg = "a b; $(exit 1) *"
        holder = self.start("python3", "-IS", script.name, arg, command="qrun")
        self.assertEqual(self.first_line(holder.stdout), arg + "\n")
        other = self.start("enter", repo="second")
        self.assertEqual(self.first_line(other.stderr), WAITING)
        holder.terminate()
        self.assertEqual(holder.wait(timeout=HANG), 23)
        self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(self.order(), ["released", "entered"])

    def test_cancel_waiter_and_holder(self):
        holder = self.hold()
        waiter = self.start("printf", "unexpected", command="qrun")
        self.assertEqual(self.first_line(waiter.stderr), WAITING)
        waiter.terminate()
        self.assertEqual(waiter.wait(timeout=HANG), -signal.SIGTERM)
        os.killpg(holder.pid, signal.SIGTERM)
        # Just ends with 128 + SIGTERM when its recipe gets the forwarded SIGTERM.
        self.assertEqual(holder.wait(timeout=HANG), 128 + signal.SIGTERM)
        self.assertEqual(self.start("enter").communicate(timeout=HANG)[0], "entered\n")

    def test_cancel_reaches_the_shell_worker_and_waits_for_cleanup(self):
        worker = self.home / "first repo" / "worker.py"
        _ = worker.write_text(
            """import os, signal
# Block before announcing readiness so a signal cannot interrupt the flush.
term = {signal.SIGTERM}
signal.pthread_sigmask(signal.SIG_BLOCK, term)
print("ready", flush=True)
signal.sigwait(term)
signal.pthread_sigmask(signal.SIG_UNBLOCK, term)
print("cleanup", flush=True)
input()
with open(os.path.join(os.environ["HOME"], "order"), "a") as order:
    order.write("released\\n")
"""
        )
        shell = self.start(
            "sh", "-c", 'trap "exit 23" TERM; python3 -IS worker.py', command="qrun"
        )
        self.assertEqual(self.first_line(shell.stdout), "ready\n")
        shell.terminate()
        self.assertEqual(self.first_line(shell.stdout), "cleanup\n")
        other = self.start("enter", repo="second")
        self.assertEqual(self.first_line(other.stderr), WAITING)
        self.assertEqual(shell.communicate("done\n", timeout=HANG), ("", ""))
        self.assertEqual(shell.returncode, 23)
        self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(self.order(), ["released", "entered"])

    def test_legacy_reader_can_read_the_live_slot(self) -> None:
        _ = (self.home / "delay-record").touch()
        job = self.hold()
        path = self.home / CACHE / "qrun.lock"
        fd = os.open(path, os.O_RDONLY)
        try:
            deadline = time.monotonic() + HANG
            while not (prefix := os.pread(fd, 64, 0)):
                self.assertLess(
                    time.monotonic(), deadline, "slot prefix was not published"
                )
                time.sleep(0.02)
            pid, group, session = map(int, prefix.split())
        finally:
            os.close(fd)
        self.assertEqual(os.getpgid(pid), group)
        self.assertEqual(session, job.pid)
        self.assertEqual(job.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_slot_stays_locked_when_a_sigkill_ends_the_wrapper(self):
        holder = self.hold()
        # A harness timeout can kill the caller's process group with SIGKILL.
        os.killpg(holder.pid, signal.SIGKILL)
        self.assertEqual(holder.wait(timeout=HANG), -signal.SIGKILL)
        other = self.start("enter", repo="second")
        self.assertIn("outlived its qrun", self.first_line(other.stderr))
        assert holder.stdin is not None
        _ = holder.stdin.write("done\n")
        holder.stdin.flush()
        self.assertEqual(other.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(self.order(), ["released", "entered"])

    def test_a_signal_just_before_the_wrapper_blocks_reaches_the_command(self) -> None:
        (self.home / "signal-before-block").touch()
        job = self.start("python3", "-IS", "sleeper.py", command="qrun")
        _ = job.communicate(timeout=HANG)
        self.assertEqual(job.returncode, -signal.SIGTERM)
        self.assertFalse((self.home / "signal-before-block").exists())
        # The signal reached a command that ran. It did not cancel the wait.
        self.assertIs(self.events()[-1]["qrun.cancelled"], False)

    def test_a_caller_that_blocks_sigchld_does_not_hang_the_wrapper(self) -> None:
        block = """import os, signal
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGCHLD})
os.execvp("qrun", ["qrun", "sleep", "0.3"])
"""
        job = self.start("-IS", "-c", block, command="python3")
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)

    def test_foreground_input_and_one_interrupt_per_cancellation(self):
        reader = self.home / "first repo" / "reader.py"
        _ = reader.write_text(
            """import os, select, signal
assert os.tcgetpgrp(0) == os.getpgrp()
# A shared group can receive Ctrl-C both directly and via qrun.
assert os.getpgrp() != os.getpgid(os.getppid())
# Read one byte per delivered signal, without blocking SIGINT or printing in a handler.
events, writer = os.pipe()
os.set_blocking(writer, False)
signal.set_wakeup_fd(writer)
signal.signal(signal.SIGINT, lambda *_: None)
for _ in range(3):
    while events in select.select([events, 0], [], [])[0]:
        assert os.read(events, 1)[0] == signal.SIGINT
        print("interrupt", flush=True)
    print(input(), flush=True)
"""
        )
        proc, master, wrapper = self.job("qrun", "python3", "-IS", reader.name)
        _ = os.write(master, b"first\n")
        self.assertEqual(self.first_line(proc.stdout), "first\n")
        _ = os.write(master, b"\x03")
        self.assertEqual(self.first_line(proc.stdout), "interrupt\n")
        _ = os.write(master, b"second\n")
        self.assertEqual(self.first_line(proc.stdout), "second\n")
        os.kill(wrapper, signal.SIGINT)
        self.assertEqual(self.first_line(proc.stdout), "interrupt\n")
        _ = os.write(master, b"third\n")
        self.assertEqual(proc.communicate(timeout=HANG), ("third\nstatus 0\n", ""))
        self.assertEqual(proc.returncode, 0)

    def test_ctrl_z_stops_the_job_and_fg_resumes_it(self):
        proc, master, _ = self.job(
            "qrun", "python3", "-IS", "-c", "print('ready', flush=True); print(input())"
        )
        self.assertEqual(self.first_line(proc.stdout), "ready\n")
        _ = os.write(master, b"\x1a")
        # The shell regains control, and qrun gave the terminal back to its job.
        self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
        _ = os.write(master, b"fg\n")
        _ = os.write(master, b"resumed\n")
        self.assertEqual(proc.communicate(timeout=HANG), ("resumed\nstatus 0\n", ""))

    def test_ctrl_z_during_admission_releases_gate_and_rechecks_pressure(self) -> None:
        metric = self.home / "proc/pressure/memory"
        metric.unlink()
        os.mkfifo(metric)
        proc, master, _ = self.job("qrun", "printf", "resumed\\n")
        deadline = time.monotonic() + HANG
        while True:
            if time.monotonic() >= deadline:
                raise AssertionError(
                    "foreground job did not open memory pressure input"
                )
            try:
                writer = os.open(metric, os.O_WRONLY | os.O_NONBLOCK)
            except OSError as exc:
                if exc.errno != errno.ENXIO:
                    raise
                time.sleep(0.02)
            else:
                break
        try:
            other = self.start("enter", repo="second")
            self.assertIn("admission lock", self.first_line(other.stderr))
            metric.unlink()
            _ = metric.write_text(QUIET)
            _ = os.write(master, b"\x1a")
            self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
        finally:
            os.close(writer)
        self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(other.returncode, 0)
        _ = metric.write_text(QUIET.replace("0.00", "12.00"))
        _ = os.write(master, b"fg\n")
        self.assertIn("memory pressure", self.first_line(proc.stderr))
        assert proc.stdout is not None
        self.assertFalse(select.select([proc.stdout], [], [], 0)[0])
        _ = metric.write_text(QUIET)
        self.assertEqual(proc.communicate(timeout=HANG), ("resumed\nstatus 0\n", ""))

    def test_ctrl_z_before_spawn_stops_script_and_leaves_spare_slot(self) -> None:
        _ = (self.home / "load").write_text("0")
        launches = self.home / "launches"
        launches.mkdir()
        (launches / "pause").touch()
        proc, master, group = self.job("sh", "-c", "qrun echo started; echo after")
        event, wrapper = self.first_line(proc.stdout).split()
        self.assertEqual(event, "spawning")
        self.assertNotEqual(int(wrapper), group)
        self.assertEqual(os.getpgid(int(wrapper)), group)
        _ = os.write(master, b"\x1a")
        self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
        other = self.start("enter", repo="second")
        # The probe runs normally, even though the first wrapper is still stopped.
        self.assertEqual(other.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(other.returncode, 0)
        (launches / "release").touch()
        self.wait_until_stopped(time.monotonic() + HANG, wrapper)
        self.assertFalse((launches / wrapper).exists())

        _ = os.write(master, b"fg\n")
        self.assertEqual(
            proc.communicate(timeout=HANG), ("started\nafter\nstatus 0\n", "")
        )

    def test_runnable_script_delayed_before_spawn_keeps_start_gap(self) -> None:
        _ = (self.home / "load").write_text("1")
        launches = self.home / "launches"
        launches.mkdir()
        (launches / "pause").touch()
        proc, master, _ = self.job(
            "sh", "-c", "qrun sh -c 'echo held; read input'; echo after"
        )
        event, wrapper = self.first_line(proc.stdout).split()
        self.assertEqual(event, "spawning")
        time.sleep(1.1)
        other = self.start("enter", repo="second")
        assert other.stdout is not None and other.stderr is not None
        ready, _, _ = select.select([other.stdout, other.stderr], [], [], HANG)
        self.assertNotIn(
            other.stdout, ready, "another command launched during admission"
        )
        self.assertIn(other.stderr, ready, "waiter did not report admission")
        self.assertIn("has not recorded its command yet", self.first_line(other.stderr))
        (launches / "release").touch()
        self.assertEqual(self.first_line(proc.stdout), "held\n")
        self.assertEqual(other.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(other.returncode, 0)
        gap = float((launches / str(other.pid)).read_text()) - float(
            (launches / wrapper).read_text()
        )
        self.assertGreaterEqual(gap, 0.9)
        _ = os.write(master, b"done\n")
        self.assertEqual(proc.communicate(timeout=HANG), ("after\nstatus 0\n", ""))

    def test_ctrl_z_before_spawn_accepts_fg_before_releasing_the_pause(self) -> None:
        launches = self.home / "launches"
        launches.mkdir()
        (launches / "pause").touch()
        (self.home / "report-resume").touch()
        proc, master, _ = self.job("sh", "-c", "qrun echo started; echo after")
        self.assertEqual(self.first_line(proc.stdout).split()[0], "spawning")
        _ = os.write(master, b"\x1a")
        self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
        _ = os.write(master, b"fg\n")
        self.assertEqual(self.first_line(proc.stdout), "resumed job\n")
        (launches / "release").touch()
        self.assertEqual(
            proc.communicate(timeout=HANG), ("started\nafter\nstatus 0\n", "")
        )

    def test_ctrl_z_during_claim_accepts_fg_before_releasing_the_pause(self) -> None:
        (self.home / "pause-claim").touch()
        proc, master, _ = self.pause_script_at("claimed")
        self.resume_script(proc, master)
        (self.home / "release-claim").touch()
        self.assertEqual(
            proc.communicate(timeout=HANG), ("started\nafter\nstatus 0\n", "")
        )

    def test_ctrl_z_before_spawn_rechecks_pressure(self) -> None:
        launches = self.home / "launches"
        launches.mkdir()
        (launches / "pause").touch()
        proc, master, wrapper = self.pause_script_at("spawning")
        pressure = self.home / "proc/pressure/memory"
        _ = pressure.write_text(QUIET.replace("0.00", "12.00"))
        self.resume_script(proc, master)
        (launches / "release").touch()
        self.assertIn("memory pressure", self.first_line(proc.stderr))
        self.assertFalse((launches / wrapper).exists())
        _ = pressure.write_text(QUIET)
        self.assertEqual(
            proc.communicate(timeout=HANG), ("started\nafter\nstatus 0\n", "")
        )

    def test_ctrl_z_before_spawn_waits_for_the_start_gap(self) -> None:
        _ = (self.home / "load").write_text("1")
        launches = self.home / "launches"
        launches.mkdir()
        (launches / "pause").touch()
        proc, master, wrapper = self.pause_script_at("spawning")
        other = self.start("hold", repo="second")
        self.assertEqual(self.first_line(other.stdout), "held\n")
        self.resume_script(proc, master)
        (launches / "release").touch()
        self.assertEqual(
            proc.communicate(timeout=HANG), ("started\nafter\nstatus 0\n", "")
        )
        gap = float((launches / wrapper).read_text()) - float(
            (launches / str(other.pid)).read_text()
        )
        self.assertGreaterEqual(gap, 0.9)
        self.assertEqual(other.communicate("done\n", timeout=3), ("done\n", ""))

    def pause_script_at(self, phase: str) -> tuple[subprocess.Popen[str], int, str]:
        (self.home / "report-resume").touch()
        proc, master, group = self.job("sh", "-c", "qrun echo started; echo after")
        event, wrapper = self.first_line(proc.stdout).split()
        self.assertEqual(event, phase)
        self.assertEqual(os.getpgid(int(wrapper)), group)
        _ = os.write(master, b"\x1a")
        self.assertEqual(self.first_line(proc.stdout), "stopped job\n")
        return proc, master, wrapper

    def resume_script(self, proc: subprocess.Popen[str], master: int) -> None:
        _ = os.write(master, b"fg\n")
        self.assertEqual(self.first_line(proc.stdout), "resumed job\n")

    def wait_until_stopped(self, deadline: float, *pids: str) -> None:
        while True:
            states = subprocess.check_output(
                ["ps", "-o", "state=", "-p", ",".join(pids)], text=True, timeout=HANG
            ).split()
            if len(states) == len(pids) and all(
                state.startswith("T") for state in states
            ):
                return
            self.assertLess(time.monotonic(), deadline, f"process states: {states}")
            time.sleep(0.02)

    def test_ctrl_z_after_spawn_reaches_the_command_once(self) -> None:
        launches = self.home / "launches"
        launches.mkdir()
        (launches / "pause-after").touch()
        self.check_one_stop("spawned", launches / "release")

    def test_ctrl_z_during_record_write_reaches_the_command_once(self) -> None:
        (self.home / "pause-record").touch()
        self.check_one_stop("recording", self.home / "release-record")

    def check_one_stop(self, phase: str, release: Path) -> None:
        _ = (self.home / "first repo" / "count_stops.py").write_text(COUNT_STOPS)
        proc, master, group = self.job(
            "sh", "-c", "qrun python3 -IS count_stops.py; echo after"
        )
        events = sorted(self.first_line(proc.stdout) for _ in range(2))
        self.assertIn("ready\n", events)
        event, wrapper = next(line for line in events if line != "ready\n").split()
        self.assertEqual(event, phase)
        self.assertEqual(os.getpgid(int(wrapper)), group)
        _ = os.write(master, b"\x1a")
        self.assertEqual(
            sorted(self.first_line(proc.stdout) for _ in range(2)),
            ["command received stop\n", "stopped job\n"],
        )
        release.touch()
        self.wait_until_stopped(time.monotonic() + HANG, wrapper)

        _ = os.write(master, b"fg\n")
        (self.home / "first repo" / "done").touch()
        self.assertEqual(proc.communicate(timeout=HANG), ("after\nstatus 0\n", ""))

    def test_ctrl_c_also_stops_a_calling_script(self):
        loop = "for i in 1 2; do qrun python3 -IS sleeper.py; echo after-$i; done; echo end"
        proc, master, _ = self.job("sh", "-c", loop)
        self.assertEqual(self.first_line(proc.stdout).split()[0], "ready")
        _ = os.write(master, b"\x03")
        self.assertEqual(
            proc.communicate(timeout=HANG)[0], f"status {-signal.SIGINT}\n"
        )

    def test_interrupt_sent_only_to_a_script_wrapper_reaches_the_command(self):
        # Without a terminal, nothing else sends SIGINT to the shared group.
        script = 'qrun python3 -IS sleeper.py; echo "after $?"'
        proc = self.start("-c", script, command="sh")
        word, wrapper = self.first_line(proc.stdout).split()
        self.assertEqual(word, "ready")
        os.kill(int(wrapper), signal.SIGINT)
        self.assertEqual(
            proc.communicate(timeout=HANG), (f"after {128 + signal.SIGINT}\n", "")
        )

    def test_command_keeps_the_signals_its_caller_ignores(self):
        # The first line is the baseline without qrun.
        script = (
            "python3 -IS probe.py & wait; qrun python3 -IS probe.py & wait; "
            "nohup qrun python3 -IS probe.py"
        )
        out, _ = self.start("-c", script, command="sh").communicate(timeout=HANG)
        self.assertEqual(
            out.splitlines(), ["False True True", "False True True", "True False False"]
        )

    def test_wrapper_dies_by_the_signal_that_killed_the_command(self):
        for sig in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(sig.name):
                name = sig.name.removeprefix("SIG")
                proc = self.start("sh", "-c", f"kill -{name} $$", command="qrun")
                self.assertEqual(proc.wait(timeout=HANG), -sig)

    def test_help_prints_usage_without_queueing(self) -> None:
        for flag in ("-h", "--help"):
            with self.subTest(flag):
                proc = self.start(flag, command="qrun")
                out, err = proc.communicate(timeout=HANG)
                self.assertEqual((proc.returncode, err), (0, ""))
                self.assertIn("usage: qrun COMMAND [ARG ...]", out)
                self.assertIn("QRUN_MAX_WAIT", out)
                self.assertIn("A command can also return 75.", out)
        self.assertFalse((self.home / CACHE).exists())

    def test_flags_argv_cwd_environment_streams_and_failure_release(self):
        arg = "two words; $(exit 1) ' *"
        proc = self.start("--color", "never", "report", arg)
        out, err = proc.communicate(timeout=HANG)
        self.assertEqual(out.splitlines(), [str(self.home / "first repo"), arg, "x y"])
        self.assertIn("error\n", err)
        self.assertEqual(proc.returncode, 37)
        self.assertEqual(self.start("enter").wait(timeout=HANG), 0)

    def test_nested_just_runs_but_nested_qjust_fails_without_waiting(self):
        self.assertEqual(
            self.start("nested").communicate(timeout=HANG), ("entered\n", "")
        )
        proc = self.start("recursive")
        self.assertIn("qrun:", proc.communicate(timeout=HANG)[1])
        self.assertNotEqual(proc.returncode, 0)

    def test_descendant_can_queue_after_its_qrun_exits(self):
        self.assertEqual(self.start("later").wait(timeout=HANG), 0)
        later = self.home / "later"
        deadline = time.monotonic() + HANG
        while time.monotonic() < deadline:
            if later.exists() and later.read_text().endswith("\n"):
                break
            time.sleep(0.05)
        self.assertEqual(later.read_text(), "entered\n")

    def test_surviving_descendant_does_not_hold_slot(self):
        pid = int(self.start("linger").communicate(timeout=HANG)[0])
        self.addCleanup(os.kill, pid, signal.SIGTERM)
        self.assertEqual(self.start("enter").wait(timeout=HANG), 0)
        os.kill(pid, 0)

    def test_unusable_lock_directory_never_runs_just(self):
        (self.home / ".cache").mkdir()
        (self.home / ".cache/codex-tmp").symlink_to(self.home / "second")
        proc = self.start("enter")
        out, err = proc.communicate(timeout=HANG)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("qrun:", err)
        self.assertEqual(out, "")

    @staticmethod
    def make_invalid_lock(lock: Path, kind: str, target: Path) -> None:
        if kind == "symlink":
            lock.symlink_to(target)
        elif kind == "fifo":
            os.mkfifo(lock)
        elif kind == "hard link":
            os.link(target, lock)
        else:
            lock.touch()
            lock.chmod(0o644)

    def test_unusable_lock_file_never_runs_just(self):
        directory = self.home / CACHE
        queue = directory / "qrun"
        directory.mkdir(parents=True, mode=0o700)
        queue.mkdir(mode=0o700)
        target = self.home / "target"
        _ = target.write_text("keep\n")
        for lock in (
            directory / "qrun.lock",
            queue / "qrun.2.lock",
            directory / "qrun.admit.lock",
        ):
            # Earlier cases can leave a valid lock in this disposable home.
            lock.unlink(missing_ok=True)
            for kind in ("symlink", "fifo", "hard link", "permissive"):
                with self.subTest(name=lock.name, kind=kind):
                    self.make_invalid_lock(lock, kind, target)
                    try:
                        proc = self.start("enter")
                        out, err = proc.communicate(timeout=HANG)
                        self.assertNotEqual(proc.returncode, 0)
                        self.assertIn("qrun:", err)
                        self.assertIn(str(lock), err)
                        self.assertEqual(out, "")
                    finally:
                        lock.unlink()
        self.assertEqual(target.read_text(), "keep\n")


@unittest.skipUnless(sys.platform == "darwin", "native macOS memory probe")
class NativeMacTest(unittest.TestCase):
    def test_native_mac_memory(self) -> None:
        swap = subprocess.check_output(
            ["/usr/sbin/sysctl", "-n", "vm.swapusage"], text=True
        )
        program = (
            "import sys; from scripts.qrun_capacity import _mac_memory, _swap_used;"
            "limits = _mac_memory(lambda default: default);"
            "limit = min(limits, key=lambda limit: limit.slots);"
            "print(limit.slots, limit.reason); print(_swap_used(sys.argv[1]))"
        )
        result = subprocess.run(
            [sys.executable, "-Bc", program, swap],
            cwd=ROOT,
            capture_output=True,
            check=True,
            text=True,
            timeout=HANG,
        )
        # One sample cannot show growth, so only these results are possible.
        self.assertRegex(
            result.stdout,
            r"\A(?:0 critical macOS memory pressure|0 low memory in macOS"
            + r"|1 macOS memory warning"
            + r"|[1-9][0-9]* memory headroom in macOS)\n[0-9]+\n\Z",
        )


if __name__ == "__main__":
    _ = unittest.main()
