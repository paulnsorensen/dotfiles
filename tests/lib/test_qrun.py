"""Run qrun and qjust on the noninteractive zsh path."""

from __future__ import annotations

import errno
import fcntl
import hashlib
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
BUSY = "qrun: waiting: admission lock is busy\n"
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
        path = home / path.relative_to("/")
    return read(path, *args, **kwargs)
Path.read_text = read_metric
read_bytes = Path.read_bytes
def read_cgroup(path):
    if path == Path("/proc/self/cgroup"):
        if "TEST_GROUP" in os.environ:
            return ("0::" + os.environ["TEST_GROUP"] + "\\n").encode()
        path = home / path.relative_to("/")
    return read_bytes(path)
Path.read_bytes = read_cgroup
os.cpu_count = lambda: int(read(home / "cpus"))
readlink = os.readlink
os.readlink = lambda path, *args, **kwargs: (
    "cgroup:[123]" if str(path) == "/proc/self/ns/cgroup"
    else readlink(path, *args, **kwargs)
)
if os.environ.get("TEST_PAUSE_POLL"):
    sleep = time.sleep
    def pause_poll(seconds):
        marker = home / "release-poll"
        if not marker.exists():
            print("between polls", flush=True)
            deadline = time.monotonic() + HANG
            while not marker.exists():
                assert time.monotonic() < deadline, "test did not release poll"
                sleep(0.01)
        sleep(seconds)
    time.sleep = pause_poll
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
if (home / "reject-history-access").exists():
    open_file = os.open
    def reject_history(path, *args, **kwargs):
        assert "history" not in Path(path).parts, "opened retired prediction storage"
        return open_file(path, *args, **kwargs)
    os.open = reject_history
waiter_reads = home / "waiter-reads"
if waiter_reads.exists():
    open_file = os.open
    def trace_waiter(path, flags, *args, **kwargs):
        if flags & os.O_ACCMODE == os.O_RDONLY and Path(path).name.startswith("wait."):
            with waiter_reads.open("a") as trace:
                trace.write(Path(path).name + "\\n")
        return open_file(path, flags, *args, **kwargs)
    os.open = trace_waiter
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
            if result == "paused":
                print("reaped", flush=True)
                deadline = time.monotonic() + HANG
                while not (home / "release-sample").exists():
                    assert time.monotonic() < deadline, "test did not release sample"
                    time.sleep(0.02)
                owner = "job" if os.tcgetpgrp(0) == os.getpgrp() else "other"
                print("terminal", owner, flush=True)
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
        # Twice the host CPU count keeps the lifecycle tests at one slot. There
        # are no host CPU or disk stall readings, so the load decides alone.
        metrics = {
            "load": "16",
            "cpus": "8",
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
        # Opt in to optional peak sampling only in tests that need it.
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
        self.assertEqual((late["qrun.admit.limit"], late["qrun.admit.active"]), (8, 1))
        self.assertIsNone(late["qrun.admit.overlap_bytes"])
        causes = cast(dict[str, float], late["qrun.wait.causes"])
        gap = causes["another command is starting"]
        self.assertGreaterEqual(gap, 0.5)
        self.assertGreaterEqual(cast(float, late["qrun.wait.seconds"]), gap)
        cpu = cast(dict[str, float], late["process.cpu.time"])
        self.assertEqual(set(cpu), {"user", "system"})
        self.assertGreaterEqual(min(cpu.values()), 0)
        # Sampling is off, so no memory peak is reported.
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

    def test_sampling_does_not_change_the_grant(self) -> None:
        _ = (self.home / "load").write_text("1")
        _ = self.seed_history("first repo", ["true"], 12 * 1024**3)
        for sampling in ("0", "1"):
            job = self.start("true", command="qrun", extra={"QRUN_HISTORY": sampling})
            self.assertEqual(job.communicate(timeout=HANG), ("", ""))
            self.assertEqual(job.returncode, 0)

        disabled, enabled = self.events()
        for event in (disabled, enabled):
            self.assertEqual(event["qrun.weight"], 1)
            self.assertIs(event["qrun.short"], False)
            self.assertIs(event["qrun.timed_out"], False)
            self.assertEqual(event["process.exit.code"], 0)
            self.assertEqual(event["qrun.admit.limit"], 8)
            self.assertEqual(event["qrun.admit.active"], 0)
            self.assertIsNone(event["qrun.admit.overlap_bytes"])
            causes = cast(dict[str, float], event["qrun.wait.causes"])
            waited = cast(float, event["qrun.wait.seconds"])
            self.assertGreaterEqual(waited, 0)
            self.assertAlmostEqual(sum(causes.values()), waited, places=2)
        self.assertIsNone(disabled["qrun.key"])
        self.assertIsNotNone(enabled["qrun.key"])

    def test_pending_sample_does_not_hold_the_grant(self) -> None:
        _ = (self.home / "late-snapshot").write_text("paused")
        job, master, _pid = self.job(
            "qrun",
            "sh",
            "-c",
            'echo "$$" > "$HOME/sample-pid.tmp"; '
            + 'mv "$HOME/sample-pid.tmp" "$HOME/sample-pid"; read -r line; exit 37',
            extra={"QRUN_HISTORY": "1"},
        )
        self.assertEqual(self.first_line(job.stdout), "final scan\n")
        _ = os.write(master, b"end\n")
        self.assertEqual(self.first_line(job.stdout), "reaped\n")
        try:
            next_job = self.start(
                "echo", "admitted", command="qrun", extra={"QRUN_MAX_WAIT": "5"}
            )
            out, err = next_job.communicate(timeout=HANG)
            self.assertEqual((next_job.returncode, out, err), (0, "admitted\n", ""))
            (granted,) = self.events()
            self.assertEqual(granted["qrun.admit.limit"], 1)
            self.assertEqual(granted["qrun.admit.active"], 0)
        finally:
            (self.home / "release-sample").touch()

        self.assertEqual(self.first_line(job.stdout), "terminal job\n")
        self.assertEqual(job.communicate(timeout=HANG), ("status 37\n", ""))
        _, sampled = self.events()
        self.assertEqual(sampled["process.exit.code"], 37)
        self.assertEqual(sampled["qrun.sample.count"], 2)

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
        _ = self.seed_history("second", [missing], 1024**2, 1)
        for repo, sampling in (("first repo", "0"), ("second", "1")):
            job = self.start(
                missing, repo=repo, command="qrun", extra={"QRUN_HISTORY": sampling}
            )
            out, err = job.communicate(timeout=HANG)
            self.assertEqual((out, job.returncode), ("", 1))
            self.assertIn("No such file or directory", err)

        for event in self.events():
            self.assertEqual(event["process.command"], missing)
            self.assertEqual(event["qrun.error"], "ENOENT")
            self.assertIsNone(event["process.exit.code"])
            self.assertIsNone(event["qrun.signal"])
            self.assertIsNone(event["process.cpu.time"])
            self.assertIsNone(event["qrun.run.seconds"])
            self.assertIs(event["qrun.timed_out"], False)
            self.assertEqual(event["qrun.weight"], 1)
            self.assertEqual(event["qrun.admit.limit"], 8)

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
            admission = qrun_slots.reserve(directory, stop, budget)
        os.close(admission.slot)
        # The sleep after the rejection is the system load wait. The scan that
        # follows it is admission work.
        self.assertLess(budget.causes["system load"], 0.75)
        self.assertGreaterEqual(budget.causes[qrun_slots.ADMISSION], 0.35)

    def seed_history(
        self, repo: str, argv: list[str], peak: int, seconds: float = 60.0
    ) -> Path:
        """Write the prediction record used before live-only admission."""
        cwd = str(self.home / repo)
        key = hashlib.sha256(json.dumps([[cwd], argv]).encode()).hexdigest()
        checkout = hashlib.sha256(json.dumps(cwd).encode()).hexdigest()[:8]
        folder = self.private_queue() / "history"
        folder.mkdir(mode=0o700, exist_ok=True)
        path = folder / f"{key[:3]}.json"
        _ = path.write_text(
            json.dumps(
                {
                    "key": key,
                    "runs": [[peak, seconds]] * 2,
                    "checkouts": [checkout],
                }
            )
        )
        path.chmod(0o600)
        return path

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

    def test_slot_records_reject_a_reused_pid(self) -> None:
        sys.path.insert(0, str(ROOT))
        try:
            from scripts.qrun_slots import live_pid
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

    def test_short_slot_record_blocks_overlap_until_release(self) -> None:
        _ = (self.home / "load").write_text("14")
        argv = ["sh", "-c", 'echo "$$"; read -r line; echo "$line"']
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

    def test_admission_counts_a_legacy_weight_as_one_slot(self) -> None:
        _ = (self.home / "load").write_text("1")
        _ = (self.home / "affinity").write_text("2")
        first = self.hold()
        slot = self.home / CACHE / "qrun.lock"
        deadline = time.monotonic() + HANG
        while not (record := slot.read_bytes()).endswith(b" r\n"):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)
        now = time.time()
        for metadata in (f"0 {now + 60} r\n", f"2 {now + 60}\n"):
            with self.subTest(metadata=metadata):
                _ = slot.write_bytes(record[:64] + metadata.encode())
                os.utime(slot, (now - 2, now - 2))
                other = self.start(
                    "enter", repo="second", extra={"QRUN_MAX_WAIT": ".2"}
                )
                out, err = other.communicate(timeout=HANG)
                self.assertEqual((out, other.returncode), ("", 75), err)
                self.assertIn("has not recorded its command", err)
                self.assertIsNone(first.poll())

        _ = slot.write_bytes(record[:64] + f"2 {now + 60} r\n".encode())
        os.utime(slot, (now - 2, now - 2))
        other = self.start("enter", repo="second", extra={"QRUN_MAX_WAIT": ".2"})
        self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(other.returncode, 0)
        self.assertIsNone(first.poll())
        event = self.events()[-1]
        self.assertEqual(
            (event["qrun.admit.limit"], event["qrun.admit.active"]), (2, 1)
        )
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

    def test_thread_start_failure_preserves_child_status(self) -> None:
        (self.home / "no-monitor").touch()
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
        for event in self.events():
            self.assertIsNone(event["qrun.memory.peak"])
            self.assertEqual(event["qrun.sample.count"], 0)

    def test_terminal_handoff_race_preserves_status(self) -> None:
        (self.home / "terminal-race").touch()
        for status in (23, 0):
            with self.subTest(status=status):
                proc, _, _ = self.job(
                    "qrun",
                    "sh",
                    "-c",
                    f"echo ran; exit {status}",
                    extra={"QRUN_HISTORY": "1"},
                )
                self.assertEqual(
                    proc.communicate(timeout=HANG + 5), (f"ran\nstatus {status}\n", "")
                )
                self.assertEqual(self.events()[-1]["process.exit.code"], status)

    def test_unsafe_history_record_does_not_disable_observed_sampling(self) -> None:
        argv = ["sh", "-c", "echo ready; read -r line"]
        bucket = self.seed_history("first repo", argv, 12, 1)
        bucket.unlink()
        os.mkfifo(bucket, 0o600)
        (self.home / "reject-history-access").touch()
        job = self.start(*argv, command="qrun", extra={"QRUN_HISTORY": "1"})
        self.assertEqual(self.first_line(job.stdout), "ready\n")
        time.sleep(0.7)
        self.assertEqual(job.communicate("end\n", timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        self.assertTrue(bucket.is_fifo())
        self.assertGreater(cast(int, self.events()[0]["qrun.sample.count"]), 0)

    def test_empty_process_snapshot_does_not_report_zero_peak(self) -> None:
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
        (event,) = self.events()
        self.assertIsNone(event["qrun.memory.peak"])
        self.assertEqual(event["qrun.sample.count"], 1)

    def test_sampling_checks_the_last_scan_after_the_command_exits(self) -> None:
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
                peak = self.events()[-1]["qrun.memory.peak"]
                if result == "real":
                    self.assertGreaterEqual(cast(int, peak), 32 * 1024**2)
                else:
                    self.assertIsNone(peak)

    def test_sampling_reports_the_peak_of_the_whole_command_tree(self) -> None:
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
        (event,) = self.events()
        # The child alone holds 300 MiB. A largest-child figure would miss
        # the parent's 100 MiB.
        self.assertGreater(cast(int, event["qrun.memory.peak"]), 380 * mib)
        self.assertGreaterEqual(cast(float, event["qrun.run.seconds"]), 2)
        log = (self.home / CACHE / "qrun" / "events.jsonl").read_text()
        self.assertNotIn(str(self.home), log)
        self.assertEqual(event["process.command"], argv[0])
        for arg in argv[1:]:
            self.assertNotIn(json.dumps(arg), log)
        self.assertGreaterEqual(cast(int, event["qrun.sample.count"]), 2)
        self.assertGreater(cast(float, event["qrun.sample.seconds"]), 0)

    def test_a_small_known_command_waits_for_its_slot(self) -> None:
        _ = (self.home / "load").write_text("0")
        _ = (self.home / "affinity").write_text("1")
        history = self.seed_history("second", ["/bin/echo", "second"], 8 * 1024**2, 1)
        before = history.read_bytes(), history.stat().st_mtime_ns
        holder = self.hold()
        extra = {"QRUN_HISTORY": "1", "QRUN_MAX_WAIT": "2"}
        job = self.start(
            "/bin/echo", "second", repo="second", command="qrun", extra=extra
        )
        out, err = job.communicate(timeout=HANG)
        self.assertEqual((out, job.returncode), ("", 75), err)
        self.assertIn("1 running, limit 1 (CPU affinity)", err)
        self.assertIsNone(holder.poll())
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        retry = self.start(
            "/bin/echo", "second", repo="second", command="qrun", extra=extra
        )
        self.assertEqual(retry.communicate(timeout=HANG), ("second\n", ""))
        self.assertEqual(retry.returncode, 0)
        timed_out, held, launched = self.events()
        for event in (timed_out, held, launched):
            self.assertEqual(event["qrun.weight"], 1)
            self.assertIs(event["qrun.short"], False)
            self.assertIsNone(event["qrun.admit.overlap_bytes"])
        self.assertIs(timed_out["qrun.timed_out"], True)
        self.assertIsNone(timed_out["qrun.run.seconds"])
        self.assertIsNone(timed_out["qrun.admit.limit"])
        causes = cast(dict[str, float], timed_out["qrun.wait.causes"])
        self.assertGreater(causes["CPU affinity"], 0)
        self.assertGreaterEqual(cast(float, timed_out["qrun.wait.seconds"]), 2)
        self.assertEqual(launched["qrun.admit.limit"], 1)
        self.assertEqual((history.read_bytes(), history.stat().st_mtime_ns), before)

    def test_cancellation_preserves_a_childs_zero_exit_status(self) -> None:
        wait = "trap 'exit 0' TERM; echo ready; while :; do sleep 0.05; done"
        job = self.start("sh", "-c", wait, command="qrun", extra={"QRUN_HISTORY": "1"})
        self.assertEqual(self.first_line(job.stdout), "ready\n")
        job.terminate()
        # The shell can report the end of its sleep on stderr.
        _ = job.communicate(timeout=HANG)
        self.assertEqual(job.returncode, 0)
        (event,) = self.events()
        self.assertEqual(event["process.exit.code"], 0)
        self.assertIsNone(event["qrun.signal"])
        self.assertIs(event["qrun.timed_out"], False)
        self.assertIsNotNone(event["qrun.run.seconds"])

    def git(self, repo: str, *args: str) -> None:
        # A Git hook can run this suite with GIT_DIR set for another repository.
        env = {key: val for key, val in os.environ.items() if key[:4] != "GIT_"}
        env.update(HOME=str(self.home), GIT_CONFIG_NOSYSTEM="1")
        identity = ("-c", "user.name=test", "-c", "user.email=test@example.invalid")
        command = ["git", "-C", str(self.home / repo), *identity, *args]
        _ = subprocess.run(command, env=env, check=True, capture_output=True)

    def test_worktrees_share_command_keys_but_not_with_other_repositories(self) -> None:
        for repo in ("first repo", "second"):
            self.git(repo, "init", "--quiet")
            self.git(repo, "commit", "--quiet", "--allow-empty", "-m", "start")
        self.git("first repo", "worktree", "add", "--quiet", "../linked")
        for path in ("first repo/sub", "linked/sub", "second/sub"):
            (self.home / path).mkdir()
        for repo in ("first repo/sub", "linked/sub", "linked", "second/sub"):
            job = self.start(
                "true", repo=repo, command="qrun", extra={"QRUN_HISTORY": "1"}
            )
            self.assertEqual(job.communicate(timeout=HANG), ("", ""))
            self.assertEqual(job.returncode, 0)
        first, linked, root, other = (event["qrun.key"] for event in self.events())
        self.assertIsNotNone(first)
        self.assertEqual(first, linked)
        self.assertEqual(len({first, root, other}), 3)

    def test_an_empty_git_directory_does_not_change_the_command_key(self) -> None:
        for git_exists in (False, True):
            if git_exists:
                (self.home / ".git").mkdir()
            job = self.start(
                "true", repo="second", command="qrun", extra={"QRUN_HISTORY": "1"}
            )
            self.assertEqual(job.communicate(timeout=HANG), ("", ""))
            self.assertEqual(job.returncode, 0)
        before, after = self.events()
        self.assertIsNotNone(before["qrun.key"])
        self.assertEqual(before["qrun.key"], after["qrun.key"])

    def test_command_key_survives_an_odd_git_marker(self) -> None:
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
        # Every run used the plain directory, so all of them share one key.
        keys = {event["qrun.key"] for event in self.events()}
        self.assertNotIn(None, keys)
        self.assertEqual(len(keys), 1)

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

    def test_first_lock_acquisition_sets_waiter_order(self) -> None:
        _ = (self.home / "load").write_text("1")
        outside = self.other_group()
        _ = (self.home / GROUP / "job" / "cpu.max").write_text("50000 100000")
        holder = self.start("hold", extra=outside)
        self.assertEqual(self.first_line(holder.stdout), "held\n")
        gate = self.private_queue().parent / "qrun.admit.lock"
        with gate.open("a") as locked:
            fcntl.flock(locked, fcntl.LOCK_EX | fcntl.LOCK_NB)
            delayed = self.start(
                "enter",
                extra={**outside, "TEST_PAUSE_POLL": "1", "QRUN_MAX_WAIT": "2.5"},
            )
            self.assertEqual(self.first_line(delayed.stdout), "between polls\n")
            self.assertEqual(self.waiting_files(), [])

        registered = self.start("enter", repo="second")
        self.assertIn(
            "1 running, limit 1 (CPU quota", self.first_line(registered.stderr)
        )
        self.assertIn(f".{registered.pid}.", self.wait_for_place().name)

        (self.home / "release-poll").touch()
        out, err = delayed.communicate(timeout=HANG)
        self.assertEqual((out, delayed.returncode), ("", 75), err)
        self.assertIn("an earlier command is waiting", err)
        self.assertIsNone(holder.poll())
        self.assertIsNone(registered.poll())
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(registered.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(registered.returncode, 0)
        self.assertEqual(self.waiting_files(), [])

    def test_a_later_command_does_not_overtake_after_ten_seconds(self) -> None:
        _ = (self.home / "load").write_text("1")
        outside = self.other_group()
        _ = (self.home / GROUP / "job" / "cpu.max").write_text("50000 100000")
        _ = self.seed_history("second", ["just", "enter"], 10 * 1024**3)
        holder = self.start("hold", extra=outside)
        self.assertEqual(self.first_line(holder.stdout), "held\n")
        older = self.start("enter", repo="second", extra={"QRUN_HISTORY": "1"})
        self.assertIn("1 running, limit 1 (CPU quota", self.first_line(older.stderr))
        _ = self.wait_for_place()

        late = self.start(
            "true", command="qrun", extra={**outside, "QRUN_MAX_WAIT": "12"}
        )
        reason = self.first_line(late.stderr)
        if reason == BUSY:
            # The older command held the admission lock at that moment.
            reason = self.first_line(late.stderr)
        self.assertEqual(reason, EARLIER)
        self.assertEqual(late.communicate(timeout=HANG)[0], "")
        self.assertEqual(late.returncode, 75)
        self.assertIsNone(older.poll())
        self.assertIsNone(holder.poll())
        causes = cast(dict[str, float], self.events()[0]["qrun.wait.causes"])
        self.assertGreaterEqual(causes["an earlier command is waiting"], 10)

        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(older.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(self.order(), ["released", "entered"])
        self.assertEqual(self.waiting_files(), [])

    def other_group(self) -> dict[str, str]:
        """Add a cgroup beside the usual one, and return what selects it."""
        _ = shutil.copytree(self.home / GROUP / "job", self.home / GROUP / "other")
        return {"TEST_GROUP": "/user.slice/other"}

    def test_group_stop_applies_to_its_subtree_only_until_the_next_check(self) -> None:
        _ = (self.home / "load").write_text("1")
        for path in ("a", "a/jobs", "a/jobs/child", "b", "b/jobs"):
            _ = shutil.copytree(
                self.home / GROUP / "job", self.home / "sys/fs/cgroup" / path
            )
        blocked = self.home / "sys/fs/cgroup/a/jobs"
        _ = (blocked / "cpu.max").write_text("50000 100000")
        pressure = blocked / "memory.pressure"
        _ = pressure.write_text(QUIET.replace("0.00", "5.00", 1))
        waiter = self.start(
            "enter", extra={"TEST_GROUP": "/a/jobs/child", "TEST_PAUSE_POLL": "1"}
        )
        self.assertIn("memory pressure in jobs", self.first_line(waiter.stderr))
        self.assertEqual(self.first_line(waiter.stdout), "between polls\n")
        place = self.wait_for_place()
        self.assertTrue(place.name.endswith(".long"))
        published = place.read_text()
        self.assertIn("/a/jobs", published)
        _ = pressure.write_text(QUIET)

        # Recovery has not yet been published. Same-group and descendant
        # callers still wait, but a group with the same basename can pass.
        for path in ("/a/jobs", "/a/jobs/child"):
            with self.subTest(path=path):
                other = self.start(
                    "true",
                    command="qrun",
                    extra={"TEST_GROUP": path, "QRUN_MAX_WAIT": ".2"},
                )
                out, err = other.communicate(timeout=HANG)
                self.assertEqual((out, other.returncode), ("", 75), err)
                self.assertIn("an earlier command is waiting", err)
        holder = self.start(
            "hold", extra={"TEST_GROUP": "/b/jobs", "QRUN_MAX_WAIT": "2"}
        )
        self.assertEqual(self.first_line(holder.stdout), "held\n")
        self.assertEqual(place.read_text(), published)

        (self.home / "release-poll").touch()
        reason = self.first_line(waiter.stderr)
        if reason == "qrun: waiting: another command is starting\n":
            self.assertNotIn("/a/jobs", place.read_text())
            reason = self.first_line(waiter.stderr)
        self.assertIn("1 running, limit 1 (CPU quota", reason)
        self.assertNotIn("/a/jobs", place.read_text())
        later = self.start(
            "true",
            command="qrun",
            extra={"TEST_GROUP": "/b/jobs", "QRUN_MAX_WAIT": "2"},
        )
        out, err = later.communicate(timeout=HANG)
        self.assertEqual((out, later.returncode), ("", 75), err)
        self.assertIn("an earlier command is waiting", err)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))
        self.assertEqual(waiter.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(self.order(), ["released", "entered"])

    def test_group_identity_with_carriage_return_prevents_overlap(self) -> None:
        _ = (self.home / "load").write_text("1")
        for path in ("a", "a/jobs"):
            _ = shutil.copytree(
                self.home / GROUP / "job", self.home / "sys/fs/cgroup" / path
            )
        holder = self.start("hold")
        self.assertEqual(self.first_line(holder.stdout), "held\n")

        _ = (self.home / "proc/self/cgroup").write_bytes(b"0::/a/jobs\rchild\n")
        job = self.start("true", command="qrun", extra={"QRUN_MAX_WAIT": "2"})
        out, err = job.communicate(timeout=HANG)
        self.assertEqual((out, job.returncode), ("", 75), err)
        self.assertIn("1 running, limit 1 (resource metrics unavailable)", err)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_group_stop_preserves_a_trailing_space(self) -> None:
        _ = (self.home / "proc/self/cgroup").write_bytes(
            b"1:name=systemd:/legacy\n0::/a/jobs \n"
        )
        for path in ("a", "a/jobs", "a/jobs "):
            _ = shutil.copytree(
                self.home / GROUP / "job", self.home / "sys/fs/cgroup" / path
            )
        pressure = self.home / "sys/fs/cgroup/a/jobs /memory.pressure"
        _ = pressure.write_text(QUIET.replace("0.00", "5.00", 1))
        waiter = self.start(
            "enter",
            extra={
                "TEST_PAUSE_POLL": "1",
                "QRUN_MAX_WAIT": "2",
            },
        )
        self.assertIn("memory pressure in jobs ", self.first_line(waiter.stderr))
        self.assertEqual(self.first_line(waiter.stdout), "between polls\n")
        self.assertEqual(self.wait_for_place().read_text(), "cgroup:[123]:/a/jobs \n")
        _ = pressure.write_text(QUIET)

        for group, code in (("/a/jobs ", 75), ("/a/jobs", 0)):
            with self.subTest(group=group):
                job = self.start(
                    "true",
                    command="qrun",
                    extra={"TEST_GROUP": group, "QRUN_MAX_WAIT": ".3"},
                )
                out, err = job.communicate(timeout=HANG)
                self.assertEqual((out, job.returncode), ("", code), err)
                if code == 75:
                    self.assertIn("an earlier command is waiting", err)
        (self.home / "release-poll").touch()
        self.assertEqual(waiter.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(waiter.returncode, 0)

    def test_host_stop_prevents_bypass_when_the_group_also_stops(self) -> None:
        outside = self.other_group()
        pressure = QUIET.replace("0.00", "5.00", 1)
        leaf = self.home / GROUP / "job/memory.pressure"
        _ = leaf.write_text(pressure)
        with self.metric("proc/pressure/memory", pressure):
            waiter = self.start("enter", extra={"TEST_PAUSE_POLL": "1"})
            self.assertIn("memory pressure in host", self.first_line(waiter.stderr))
            self.assertEqual(self.first_line(waiter.stdout), "between polls\n")
        # The host has recovered, but the earlier check still reported a host stop.
        other = self.start(
            "true", command="qrun", extra={**outside, "QRUN_MAX_WAIT": ".3"}
        )
        out, err = other.communicate(timeout=HANG)
        self.assertEqual((out, other.returncode), ("", 75), err)
        self.assertIn("an earlier command is waiting", err)
        _ = leaf.write_text(QUIET)
        (self.home / "release-poll").touch()
        self.assertEqual(waiter.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(waiter.returncode, 0)

    def test_a_definite_blocker_skips_other_scopes_but_sweeps_stale_files(self) -> None:
        queue = self.private_queue()
        for rank in range(1, 4):
            waiter = queue / f"wait.{rank}.{os.getpid()}.long"
            _ = waiter.write_text("\n")
            waiter.chmod(0o600)
        first, second, stale = queue.iterdir()
        old = time.time() - 4
        os.utime(stale, (old, old))
        trace = self.home / "waiter-reads"
        trace.touch()

        job = self.start("true", command="qrun", extra={"QRUN_MAX_WAIT": ".3"})
        out, err = job.communicate(timeout=HANG)
        self.assertEqual((out, job.returncode), ("", 75), err)
        self.assertIn("an earlier command is waiting", err)
        reads = trace.read_text().splitlines()
        self.assertEqual(len(reads), 1, reads)
        self.assertIn(reads[0], {first.name, second.name})
        self.assertCountEqual(self.waiting_files(), [first, second])

    def test_untrusted_waiter_scopes_do_not_allow_bypass(self) -> None:
        queue = self.private_queue()
        waiter = queue / f"wait.1.{os.getpid()}.short"
        for scope in (
            "host",
            "",
            "job",
            "cgroup:[345]:/a/jobs",
            "cgroup:[123]:/a/../b",
            "cgroup:[123]:/user.slice/job",
        ):
            with self.subTest(scope=scope):
                _ = waiter.write_text(f"{scope}\n")
                waiter.chmod(0o600)
                job = self.start("true", command="qrun", extra={"QRUN_MAX_WAIT": ".3"})
                out, err = job.communicate(timeout=HANG)
                self.assertEqual((out, job.returncode), ("", 75), err)
                self.assertIn("an earlier command is waiting", err)

        old = time.time() - 4
        os.utime(waiter, (old, old))
        job = self.start("true", command="qrun")
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        self.assertFalse(waiter.exists())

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
                qrun_slots.WaitBudget(0.7),
            )
        self.assertGreaterEqual(len(locked), 1)
        self.assertTrue(all(locked))
        self.assertEqual(self.waiting_files(), [])

    def test_a_stopped_or_killed_waiter_does_not_hold_up_others(self) -> None:
        holder = self.hold()
        older = self.start("enter", repo="second")
        self.assertEqual(self.first_line(older.stderr), WAITING)
        place = self.wait_for_place()
        _ = (self.home / GROUP / "job" / "cpu.max").write_text("50000 100000")
        _ = (self.home / "load").write_text("1")
        outside = self.other_group()
        _ = (self.home / GROUP / "other" / "cpu.max").write_text("max 100000")
        for signum in (signal.SIGSTOP, signal.SIGKILL):
            with self.subTest(signum=signum):
                os.killpg(older.pid, signum)
                other = self.start("true", command="qrun", extra=outside)
                _ = other.communicate(timeout=HANG)
                self.assertEqual(other.returncode, 0)
                self.assertEqual(self.waiting_files(), [])
                if signum == signal.SIGSTOP:
                    # The resumed command returns to its earlier place.
                    os.killpg(older.pid, signal.SIGCONT)
                    self.assertEqual(self.wait_for_place(), place)
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_cpu_profile_sets_the_healthy_ceiling(self) -> None:
        _ = (self.home / "cpus").write_text("24")
        # Load 23.9 is quiet on this host even when the caller has one CPU.
        _ = (self.home / "load").write_text("23.9")
        cases = (
            ("24", "max 100000", 24, "CPU count"),
            ("8", "450000 100000", 4, "CPU quota"),
            ("8", "50000 100000", 1, "CPU quota"),
        )
        for affinity, quota, slots, reason in cases:
            with self.subTest(affinity=affinity, quota=quota):
                _ = (self.home / "affinity").write_text(affinity)
                _ = (self.home / GROUP / "cpu.max").write_text(quota)
                job = self.start("true", command="qrun")
                self.assertEqual(job.communicate(timeout=HANG), ("", ""))
                self.assertEqual(job.returncode, 0)
                event = self.events()[-1]
                self.assertEqual(event["qrun.admit.limit"], slots)
                self.assertIn(reason, cast(str, event["qrun.admit.reason"]))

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

    def test_four_paced_starts_fit_with_two_gib_above_reserve(self) -> None:
        _ = (self.home / "load").write_text("8")
        _ = (self.home / "cpus").write_text("24")
        _ = (self.home / GROUP / "cpu.max").write_text("450000 100000")
        _ = (self.home / "proc/meminfo").write_text(
            "MemTotal: 16777216 kB\nMemAvailable: 4194304 kB\n"
        )
        launches = self.home / "launches"
        launches.mkdir()
        commands = [
            ["sh", "-c", 'echo ready; read -r line; echo "$line"', str(i)]
            for i in range(5)
        ]
        _ = self.seed_history("second", commands[0], 12 * 1024**3)
        _ = self.seed_history("second", commands[1], 1024**2, 1)
        _ = self.seed_history("second", commands[4], 16 * 1024**3)
        jobs = [
            self.start(
                *argv, command="qrun", repo="second", extra={"QRUN_HISTORY": "1"}
            )
            for argv in commands
        ]
        waiting = {job.stdout: job for job in jobs if job.stdout is not None}
        running: list[subprocess.Popen[str]] = []
        deadline = time.monotonic() + HANG
        while len(running) < 4:
            readable = select.select(
                list(waiting), [], [], max(0, deadline - time.monotonic())
            )[0]
            self.assertTrue(readable)
            for stream in readable:
                self.assertEqual(self.first_line(stream), "ready\n")
                running.append(waiting.pop(stream))
        self.assertEqual(len(running), 4)
        (waiter,) = waiting.values()
        while time.monotonic() < deadline:
            reason = self.first_line(waiter.stderr, deadline)
            if "4 running, limit 4 (CPU quota" in reason:
                break
            self.assertTrue(
                any(
                    text in reason
                    for text in ("starting", "admission lock", "earlier command")
                ),
                reason,
            )
        else:
            self.fail("waiter did not report the quota")
        assert waiter.stdout is not None
        self.assertFalse(select.select([waiter.stdout], [], [], 0)[0])
        waiter.terminate()
        self.assertEqual(waiter.wait(timeout=HANG), -signal.SIGTERM)

        for job in running:
            self.assertEqual(job.communicate("done\n", timeout=HANG)[0], "done\n")
            self.assertEqual(job.returncode, 0)
        self.assertEqual(
            {path.name for path in launches.iterdir()},
            {str(job.pid) for job in running},
        )
        starts = sorted(float((launches / str(job.pid)).read_text()) for job in running)
        # The macOS system Python 3.9 has no itertools.pairwise.
        for first, second in zip(starts, starts[1:]):  # noqa: RUF007
            self.assertGreaterEqual(second - first, 1)
        cancelled, *launched = self.events()
        self.assertIs(cancelled["qrun.cancelled"], True)
        self.assertIs(cancelled["qrun.timed_out"], False)
        self.assertIsNone(cancelled["qrun.admit.limit"])
        self.assertIsNone(cancelled["qrun.run.seconds"])
        active = sorted(cast(int, event["qrun.admit.active"]) for event in launched)
        self.assertEqual(active, [0, 1, 2, 3])
        for event in launched:
            self.assertEqual(event["qrun.admit.limit"], 4)
            self.assertEqual(event["qrun.weight"], 1)
            self.assertIs(event["qrun.short"], False)
            self.assertIsNone(event["qrun.admit.overlap_bytes"])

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
        _ = (self.home / "cpus").write_text("24")
        _ = (self.home / "load").write_text("1")
        cases = [
            ("affinity", "1", "CPU affinity"),
            (f"{GROUP}/cpu.max", "50000 100000", "CPU quota"),
            (f"{GROUP}/cpu.max", "bad", "unavailable"),
            ("load", "24", "system load"),
            (f"{GROUP}/job/cpu.pressure", QUIET.replace("0.00", "50.00", 1), "CPU"),
        ]
        for filename, value, reason in cases:
            with self.subTest(filename):
                other = None
                holder = None
                try:
                    with self.metric(filename, value):
                        holder = self.hold()
                        other = self.start("enter", repo="second")
                        self.assertIn(reason, self.first_line(other.stderr))
                        self.assertIsNone(other.poll())
                    self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
                    self.assertIsNone(holder.poll())
                    self.assertEqual(
                        holder.communicate("done\n", timeout=HANG), ("done\n", "")
                    )
                finally:
                    self.clear_entry(other)
                    if holder is not None:
                        self.stop(holder)

    def test_high_load_limits_overlap_only_while_tasks_stall(self) -> None:
        # The load average needs a minute to fall after a burst. Stalls show
        # whether tasks wait now. The load stays at twice the CPU count here.
        quiet = QUIET.replace("0.00", "19.99", 1)
        busy = QUIET.replace("0.00", "20.00", 1)
        stalls = {name: self.home / f"proc/pressure/{name}" for name in ("cpu", "io")}
        for path in stalls.values():
            _ = path.write_text(quiet)
        for name, path in stalls.items():
            for reading in (busy, None, "bad"):
                with self.subTest(name=name, reading=reading):
                    path.unlink()
                    if reading is not None:
                        _ = path.write_text(reading)
                    holder = self.hold()
                    other = self.start("enter", repo="second")
                    try:
                        self.assertEqual(self.first_line(other.stderr), WAITING)
                        self.assertIsNone(other.poll())
                        _ = path.write_text(quiet)
                        self.assertEqual(
                            other.communicate(timeout=HANG), ("entered\n", "")
                        )
                        self.assertIsNone(holder.poll())
                        event = self.events()[-1]
                        self.assertEqual(event["qrun.admit.active"], 1)
                        self.assertEqual(event["qrun.admit.limit"], 8)
                    finally:
                        _ = path.write_text(quiet)
                        self.clear_entry(other)
                        self.stop(holder)

    def test_quiet_stalls_keep_the_other_stops_at_high_load(self) -> None:
        # Quiet stalls release only the load limit. Other stops still apply.
        for name in ("cpu", "io"):
            _ = (self.home / f"proc/pressure/{name}").write_text(QUIET)
        busy_group = QUIET.replace("0.00", "50.00", 1)
        short_memory = QUIET.replace("0.00", "5.00", 1)
        with self.metric(f"{GROUP}/job/cpu.pressure", busy_group):
            with self.metric("proc/pressure/memory", short_memory):
                holder = self.start("hold")
                self.assertIn("memory pressure in host", self.first_line(holder.stderr))
            self.assertEqual(self.first_line(holder.stdout), "held\n")
            other = self.start("enter", repo="second")
            self.assertIn("limit 1 (CPU contention", self.first_line(other.stderr))
        self.assertEqual(other.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

    def test_idle_file_cache_puts_available_memory_above_the_reserve(self) -> None:
        # A 40 GiB slice uses 37.5 GiB. Half of 10 GiB of inactive file
        # cache puts effective usage below the 4 GiB reserve.
        gib = 1024**3
        group = self.home / GROUP
        _ = (self.home / "load").write_text("1")
        _ = (group / "memory.max").write_text(str(40 * gib))
        _ = (group / "memory.current").write_text(str(75 * gib // 2))
        job = self.start("enter", repo="second")
        self.assertIn("low memory in user.slice", self.first_line(job.stderr))
        _ = (group / "memory.stat").write_text(f"inactive_file {10 * gib}\n")
        self.assertEqual(job.communicate(timeout=HANG), ("entered\n", ""))
        self.assertEqual(job.returncode, 0)
        self.assertEqual(self.events()[0]["qrun.admit.limit"], 8)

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
        _ = self.seed_history("first repo", ["just", "enter"], 1024**2, 1)
        # An incomplete leaf reading must not hide a known host or parent stop.
        (self.home / GROUP / "job/cpu.pressure").unlink()
        _ = (self.home / GROUP / "memory.current").write_text(str(7 * 1024**3))
        cases = [
            (
                "proc/meminfo",
                "MemTotal: 8000000 kB\nMemAvailable: 1000000 kB",
                "low memory in host",
            ),
            (
                "proc/pressure/memory",
                QUIET.replace("0.00", "5.00", 1),
                "memory pressure in host",
            ),
            (f"{GROUP}/memory.high", str(8 * 1024**3), "low memory in user.slice"),
            (f"{GROUP}/memory.max", str(8 * 1024**3), "low memory in user.slice"),
            (
                f"{GROUP}/memory.pressure",
                QUIET.replace("0.00", "5.00", 1),
                "memory pressure in user.slice",
            ),
            (
                "sys/fs/cgroup/memory.pressure",
                QUIET.replace("0.00", "5.00", 1),
                "memory pressure in cgroup",
            ),
        ]
        for filename, value, reason in cases:
            with self.subTest(filename):
                path = self.home / filename
                normal = path.read_text() if path.exists() else QUIET
                order = self.home / "order"
                with self.metric(filename, value):
                    job = self.start("enter", extra={"QRUN_HISTORY": "1"})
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

    def test_cgroup_leaf_at_mount_root_requires_visible_limits(self) -> None:
        _ = (self.home / "load").write_text("1")
        root = (self.home / GROUP).parent
        _ = (root / "memory.pressure").write_text(QUIET)
        _ = (root / "cpu.pressure").write_text(QUIET)
        extra = {"TEST_GROUP": "/"}
        job = self.start("true", command="qrun", extra=extra)
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        self.assertEqual(self.events()[-1]["qrun.admit.limit"], 1)

        _ = (root / "cpu.max").write_text("450000 100000")
        _ = (root / "memory.high").write_text("max")
        _ = (root / "memory.max").write_text("max")
        job = self.start("true", command="qrun", extra=extra)
        self.assertEqual(job.communicate(timeout=HANG), ("", ""))
        self.assertEqual(job.returncode, 0)
        self.assertEqual(self.events()[-1]["qrun.admit.limit"], 4)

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
        _ = self.seed_history("first repo", ["just", "enter"], 1024**2, 1)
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
                job = self.start("enter", extra={"QRUN_HISTORY": "1"})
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
            clock = mock.patch.object(time, "monotonic", return_value=now)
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
        steady = "CPU count"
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
            with (
                mock.patch.object(qrun_capacity, "_swap", qrun_capacity.SwapGrowth()),
                mock.patch.object(sys, "platform", "darwin"),
                mock.patch.object(os, "getloadavg", return_value=(0, 0, 0)),
                mock.patch.object(os, "cpu_count", return_value=8),
            ):
                for now, level, expected in samples:
                    output = f"{level}\n50\n17179869184\nused = 1000.00M\n"
                    with (
                        self.subTest(between=between, now=now),
                        mock.patch.object(time, "monotonic", return_value=now),
                        mock.patch.object(
                            subprocess, "check_output", return_value=output
                        ),
                    ):
                        limit = qrun_capacity.capacity(lambda default: default)
                        self.assertEqual(limit.reason, expected)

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
        self.assertEqual(entered["qrun.admit.limit"], 8)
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

    def test_mac_memory_above_reserve_does_not_price_overlap(self) -> None:
        _ = (self.home / "load").write_text("1")
        # 25% of 16 GiB is free, 2 GiB beyond the reserve.
        _ = (self.home / "mac").write_text("1\n25\n17179869184\n")
        first = self.hold()
        second = self.hold()
        job = self.start("enter", repo="second", extra={"QRUN_MAX_WAIT": "3"})
        self.assertEqual(job.communicate(timeout=HANG)[0], "entered\n")
        self.assertEqual(job.returncode, 0)
        self.assertIsNone(first.poll())
        self.assertIsNone(second.poll())
        entered = self.events()[0]
        self.assertEqual(entered["qrun.admit.limit"], 8)
        self.assertEqual(entered["qrun.admit.active"], 2)
        for holder in (first, second):
            self.assertEqual(holder.communicate("done\n", timeout=HANG), ("done\n", ""))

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
            "limit = min(limits, key=lambda limit: limit.slots, default=None);"
            "print(f'{limit.slots} {limit.reason}' if limit else 'healthy');"
            "print(_swap_used(sys.argv[1]))"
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
            + r"|healthy)\n[0-9]+\n\Z",
        )


if __name__ == "__main__":
    _ = unittest.main()
