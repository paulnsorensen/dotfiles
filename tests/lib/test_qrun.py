"""Run qrun and qjust on the noninteractive zsh path."""

from __future__ import annotations

import os
import select
import signal
import subprocess
import tempfile
import termios
import time
import unittest
from contextlib import suppress
from functools import cached_property
from pathlib import Path
from typing import IO

ROOT = Path(__file__).resolve().parents[2]
WAITING = "qrun: waiting: 1 running, limit 1 (system load)\n"
# Feed only kernel inputs to the real wrapper. CI load must not decide whether
# the process and terminal tests can run. There is no production test switch.
KERNEL = """#!/usr/bin/python3 -BIS
import os, runpy, subprocess, sys
from pathlib import Path
if len(sys.argv) < 3 or not sys.argv[2].endswith("/scripts/qrun.py"):
    os.execv("/usr/bin/python3", sys.argv)
sys.argv = sys.argv[2:]
home = Path.home()
read = Path.read_text
def read_metric(path, *args, **kwargs):
    if path.is_absolute() and path.parts[1] in ("proc", "sys"):
        path = home / path.relative_to("/")
    return read(path, *args, **kwargs)
Path.read_text = read_metric
os.cpu_count = lambda: 8
os.sched_getaffinity = lambda pid: set(range(int(read(home / "affinity"))))
os.getloadavg = lambda: (float(read(home / "load")), 0, 0)
if (home / "mac").exists():
    sys.platform = "darwin"
    def sysctl(command, **kwargs):
        assert command == ["/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level", "hw.memsize"]
        return read(home / "mac") + "17179869184\\n"
    subprocess.check_output = sysctl
else:
    sys.platform = "linux"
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
JOB = (signal.SIGINT, signal.SIGQUIT, signal.SIGTSTP, signal.SIGTTIN, signal.SIGTTOU)
fcntl.ioctl(0, termios.TIOCSCTTY, 0)
for sig in JOB:
    signal.signal(sig, signal.SIG_IGN)
pid = os.fork()
if pid == 0:
    os.setpgid(0, 0)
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
os.tcsetpgrp(0, os.getpgrp())
print("status", os.waitstatus_to_exitcode(status), flush=True)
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
        _ = python.write_text(KERNEL)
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
    ):
        cwd = self.home / repo
        env = dict(os.environ, HOME=str(self.home), TMPDIR=str(cwd), VALUE="x y")
        for key in ("DOTFILES_DIR", "ZDOTDIR", "XDG_DATA_HOME", "QRUN_ACTIVE"):
            _ = env.pop(key, None)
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
        _ = proc.communicate(timeout=5)

    def first_line(self, stream: IO[str] | None) -> str:
        assert stream is not None
        self.assertTrue(select.select([stream], [], [], 5)[0])
        return stream.readline()

    def order(self) -> list[str]:
        return (self.home / "order").read_text().splitlines()

    def hold(self):
        proc = self.start("hold")
        self.assertEqual(self.first_line(proc.stdout), "held\n")
        return proc

    def job(self, *command: str) -> tuple[subprocess.Popen[str], int, int]:
        """Run a command as a foreground job of a shell on a new terminal."""
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        # We read stdout, not the PTY. Unread echo blocks session exit on macOS.
        attrs = termios.tcgetattr(slave)
        attrs[3] &= ~(termios.ECHO | termios.ECHONL)
        termios.tcsetattr(slave, termios.TCSANOW, attrs)
        proc = self.start("-IS", "shell.py", *command, command="python3", tty=slave)
        word, pid = self.first_line(proc.stdout).split()
        self.assertEqual(word, "job")
        self.addCleanup(self.kill_group, int(pid))
        return proc, master, int(pid)

    @staticmethod
    def kill_group(group: int) -> None:
        with suppress(ProcessLookupError):
            os.killpg(group, signal.SIGKILL)

    def test_probe_finishes_while_other_repo_holds_just(self):
        _ = (self.home / "load").write_text("1")
        holder = self.hold()
        probe = self.start("printf", "probe", command="qrun", repo="second")
        self.assertEqual(probe.communicate(timeout=4), ("probe", ""))
        self.assertEqual(probe.returncode, 0)
        self.assertIsNone(holder.poll())
        self.assertEqual(holder.communicate("done\n", timeout=5), ("done\n", ""))

    def test_simultaneous_arrivals_and_shrinking_capacity(self):
        # A busy host is not a stalled one. The parent quota allows three jobs.
        _ = (self.home / "load").write_text("8")
        _ = (self.home / GROUP / "cpu.max").write_text("350000 100000")
        started = time.monotonic()
        jobs = [self.start("hold", repo="second") for _ in range(5)]
        running: list[subprocess.Popen[str]] = []
        for job in jobs:
            assert job.stdout is not None and job.stderr is not None
            readable = select.select([job.stdout, job.stderr], [], [], 5)[0]
            self.assertTrue(readable)
            if job.stdout in readable:
                self.assertEqual(self.first_line(job.stdout), "held\n")
                running.append(job)
        self.assertEqual(len(running), 3)
        self.assertGreaterEqual(time.monotonic() - started, 1.9)
        for job in jobs:
            if job not in running:
                self.assertIn(
                    "3 running, limit 3 (CPU quota", self.first_line(job.stderr)
                )
                job.terminate()
                self.assertEqual(job.wait(timeout=5), -signal.SIGTERM)

        # Drop to one slot. Every job still counts, even in a higher slot.
        _ = (self.home / "load").write_text("16")
        for job in running[:2]:
            self.assertEqual(job.communicate("done\n", timeout=5)[0], "done\n")
        waiter = self.start("enter")
        self.assertEqual(self.first_line(waiter.stderr), WAITING)
        self.assertEqual(running[2].communicate("done\n", timeout=5)[0], "done\n")
        self.assertEqual(waiter.communicate(timeout=5), ("entered\n", ""))
        self.assertEqual(self.order(), ["released"] * 3 + ["entered"])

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
                path = self.home / filename
                normal = path.read_text()
                _ = path.write_text(value)
                other = self.start("enter", repo="second")
                self.assertIn(reason, self.first_line(other.stderr))
                self.assertIsNone(other.poll())
                _ = path.write_text(normal)
                self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))
                self.assertIsNone(holder.poll())
        self.assertEqual(holder.communicate("done\n", timeout=5), ("done\n", ""))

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
        self.assertEqual(first.communicate("done\n", timeout=5)[0], "done\n")
        self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))
        self.assertIsNone(second.poll())
        self.assertEqual(second.communicate("done\n", timeout=5)[0], "done\n")

    def test_second_slot_counts_an_orphan_after_the_first_exits(self):
        _ = (self.home / "load").write_text("1")
        first = self.hold()
        second = self.hold()
        os.killpg(second.pid, signal.SIGKILL)
        self.assertEqual(second.wait(timeout=5), -signal.SIGKILL)
        _ = (self.home / "load").write_text("16")
        self.assertEqual(first.communicate("done\n", timeout=5)[0], "done\n")
        waiter = self.start("enter", repo="second")
        self.assertIn("outlived its qrun", self.first_line(waiter.stderr))
        assert second.stdin is not None
        _ = second.stdin.write("done\n")
        second.stdin.flush()
        self.assertEqual(waiter.communicate(timeout=5)[0], "entered\n")
        self.assertEqual(self.order(), ["released", "released", "entered"])

    def test_pressure_holds_even_the_first_job_then_recovers(self):
        cases = [
            ("proc/meminfo", "MemTotal: 8000000 kB\nMemAvailable: 80000 kB", "memory"),
            ("proc/pressure/memory", QUIET.replace("0.00", "12.00"), "memory"),
            (f"{GROUP}/memory.high", "1073741824", "user.slice"),
            (f"{GROUP}/memory.max", "1150000000", "user.slice"),
            (f"{GROUP}/memory.pressure", QUIET.replace("0.00", "12.00"), "user.slice"),
        ]
        for filename, value, reason in cases:
            with self.subTest(filename):
                path = self.home / filename
                normal = path.read_text()
                _ = path.write_text(value)
                job = self.start("enter")
                self.assertIn(reason, self.first_line(job.stderr))
                self.assertFalse((self.home / "order").exists())
                _ = path.write_text(normal)
                self.assertEqual(job.communicate(timeout=5), ("entered\n", ""))
                self.assertEqual(job.returncode, 0)
                (self.home / "order").unlink()

    def test_cgroup_namespace_root_can_limit_an_unrestricted_child(self):
        # A container can expose a limited group as the root of its mount.
        root = (self.home / GROUP).parent
        _ = (root / "memory.current").write_text("1000000000")
        _ = (root / "memory.max").write_text("1050000000")
        job = self.start("enter")
        self.assertIn("low memory", self.first_line(job.stderr))
        _ = (root / "memory.max").write_text("max")
        self.assertEqual(job.communicate(timeout=5), ("entered\n", ""))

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
        self.assertEqual(job.communicate("done\n", timeout=5)[0], "done\n")
        self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))
        self.assertEqual(self.order(), ["released", "entered"])

    def test_mac_memory_warning_blocks_until_normal(self):
        _ = (self.home / "mac").write_text("2\n")
        job = self.start("enter")
        self.assertIn("memory", self.first_line(job.stderr))
        _ = (self.home / "mac").write_text("1\n")
        self.assertEqual(job.communicate(timeout=5), ("entered\n", ""))

    def test_second_command_can_prompt_on_its_controlling_terminal(self):
        # Like an interactive sudo prompt, but no privileges or credentials.
        _ = (self.home / "load").write_text("1")
        _ = (self.home / "mac").write_text("1\n")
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
        self.assertEqual(proc.communicate(timeout=5), ("status 0\n", ""))
        self.assertIsNone(holder.poll())
        self.assertEqual(holder.communicate("done\n", timeout=5), ("done\n", ""))

    def test_other_repo_waits_until_stdin_releases_holder(self):
        holder = self.hold()
        other = self.start("enter", repo="second")
        self.assertEqual(self.first_line(other.stderr), WAITING)
        self.assertEqual(holder.communicate("done\n", timeout=5), ("done\n", ""))
        self.assertEqual(holder.returncode, 0)
        self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))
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
        self.assertEqual(holder.wait(timeout=5), 23)
        self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))
        self.assertEqual(self.order(), ["released", "entered"])

    def test_cancel_waiter_and_holder(self):
        holder = self.hold()
        waiter = self.start("printf", "unexpected", command="qrun")
        self.assertEqual(self.first_line(waiter.stderr), WAITING)
        waiter.terminate()
        self.assertEqual(waiter.wait(timeout=5), -signal.SIGTERM)
        os.killpg(holder.pid, signal.SIGTERM)
        # Just ends with 128 + SIGTERM when its recipe gets the forwarded SIGTERM.
        self.assertEqual(holder.wait(timeout=5), 128 + signal.SIGTERM)
        self.assertEqual(self.start("enter").communicate(timeout=5)[0], "entered\n")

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
        self.assertEqual(shell.communicate("done\n", timeout=5), ("", ""))
        self.assertEqual(shell.returncode, 23)
        self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))
        self.assertEqual(self.order(), ["released", "entered"])

    def test_slot_stays_locked_when_a_sigkill_ends_the_wrapper(self):
        holder = self.hold()
        # A harness timeout can kill the caller's process group with SIGKILL.
        os.killpg(holder.pid, signal.SIGKILL)
        self.assertEqual(holder.wait(timeout=5), -signal.SIGKILL)
        other = self.start("enter", repo="second")
        self.assertIn("outlived its qrun", self.first_line(other.stderr))
        assert holder.stdin is not None
        _ = holder.stdin.write("done\n")
        holder.stdin.flush()
        self.assertEqual(other.communicate(timeout=5)[0], "entered\n")
        self.assertEqual(self.order(), ["released", "entered"])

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
        self.assertEqual(proc.communicate(timeout=5), ("third\nstatus 0\n", ""))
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
        self.assertEqual(proc.communicate(timeout=5), ("resumed\nstatus 0\n", ""))

    def test_ctrl_c_also_stops_a_calling_script(self):
        loop = "for i in 1 2; do qrun python3 -IS sleeper.py; echo after-$i; done; echo end"
        proc, master, _ = self.job("sh", "-c", loop)
        self.assertEqual(self.first_line(proc.stdout).split()[0], "ready")
        _ = os.write(master, b"\x03")
        self.assertEqual(proc.communicate(timeout=5)[0], f"status {-signal.SIGINT}\n")

    def test_interrupt_sent_only_to_a_script_wrapper_reaches_the_command(self):
        # Without a terminal, nothing else sends SIGINT to the shared group.
        script = 'qrun python3 -IS sleeper.py; echo "after $?"'
        proc = self.start("-c", script, command="sh")
        word, wrapper = self.first_line(proc.stdout).split()
        self.assertEqual(word, "ready")
        os.kill(int(wrapper), signal.SIGINT)
        self.assertEqual(
            proc.communicate(timeout=5), (f"after {128 + signal.SIGINT}\n", "")
        )

    def test_command_keeps_the_signals_its_caller_ignores(self):
        # The first line is the baseline without qrun.
        script = (
            "python3 -IS probe.py & wait; qrun python3 -IS probe.py & wait; "
            "nohup qrun python3 -IS probe.py"
        )
        out, _ = self.start("-c", script, command="sh").communicate(timeout=5)
        self.assertEqual(
            out.splitlines(), ["False True True", "False True True", "True False False"]
        )

    def test_wrapper_dies_by_the_signal_that_killed_the_command(self):
        for sig in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(sig.name):
                name = sig.name.removeprefix("SIG")
                proc = self.start("sh", "-c", f"kill -{name} $$", command="qrun")
                self.assertEqual(proc.wait(timeout=5), -sig)

    def test_flags_argv_cwd_environment_streams_and_failure_release(self):
        arg = "two words; $(exit 1) ' *"
        proc = self.start("--color", "never", "report", arg)
        out, err = proc.communicate(timeout=5)
        self.assertEqual(out.splitlines(), [str(self.home / "first repo"), arg, "x y"])
        self.assertIn("error\n", err)
        self.assertEqual(proc.returncode, 37)
        self.assertEqual(self.start("enter").wait(timeout=5), 0)

    def test_nested_just_runs_but_nested_qjust_fails_without_waiting(self):
        self.assertEqual(self.start("nested").communicate(timeout=5), ("entered\n", ""))
        proc = self.start("recursive")
        self.assertIn("qrun:", proc.communicate(timeout=5)[1])
        self.assertNotEqual(proc.returncode, 0)

    def test_descendant_can_queue_after_its_qrun_exits(self):
        self.assertEqual(self.start("later").wait(timeout=5), 0)
        later = self.home / "later"
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if later.exists() and later.read_text().endswith("\n"):
                break
            time.sleep(0.05)
        self.assertEqual(later.read_text(), "entered\n")

    def test_surviving_descendant_does_not_hold_slot(self):
        pid = int(self.start("linger").communicate(timeout=5)[0])
        self.addCleanup(os.kill, pid, signal.SIGTERM)
        self.assertEqual(self.start("enter").wait(timeout=5), 0)
        os.kill(pid, 0)

    def test_unusable_lock_directory_never_runs_just(self):
        (self.home / ".cache").mkdir()
        (self.home / ".cache/codex-tmp").symlink_to(self.home / "second")
        proc = self.start("enter")
        out, err = proc.communicate(timeout=5)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("qrun:", err)
        self.assertEqual(out, "")

    def test_unusable_lock_file_never_runs_just(self):
        directory = self.home / ".cache/codex-tmp"
        directory.mkdir(parents=True, mode=0o700)
        target = self.home / "target"
        _ = target.write_text("keep\n")
        for name in ("qrun.lock", "qrun.2.lock", "qrun.admit.lock"):
            lock = directory / name
            # Earlier cases can leave a valid lock in this disposable home.
            lock.unlink(missing_ok=True)
            for kind in ("symlink", "fifo", "hard link"):
                with self.subTest(name, kind=kind):
                    if kind == "symlink":
                        lock.symlink_to(target)
                    elif kind == "fifo":
                        os.mkfifo(lock)
                    else:
                        os.link(target, lock)
                    proc = self.start("enter")
                    out, err = proc.communicate(timeout=5)
                    self.assertNotEqual(proc.returncode, 0)
                    self.assertIn("qrun:", err)
                    self.assertEqual(out, "")
                    lock.unlink()
        self.assertEqual(target.read_text(), "keep\n")


if __name__ == "__main__":
    _ = unittest.main()
