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
WAITING = "qrun: waiting for the shared command slot\n"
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
        lock = directory / "qrun.lock"
        target = self.home / "target"
        _ = target.write_text("keep\n")
        makers = {
            "symlink": lambda: lock.symlink_to(target),
            "fifo": lambda: os.mkfifo(lock),
            "hard link": lambda: os.link(target, lock),
        }
        for name, make in makers.items():
            with self.subTest(name):
                make()
                proc = self.start("enter")
                out, err = proc.communicate(timeout=5)
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn("qrun:", err)
                self.assertEqual(out, "")
                lock.unlink()
        self.assertEqual(target.read_text(), "keep\n")


if __name__ == "__main__":
    _ = unittest.main()
