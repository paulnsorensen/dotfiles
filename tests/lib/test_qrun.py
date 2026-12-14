"""Run qrun and qjust on the noninteractive zsh path."""

from __future__ import annotations

import os
import select
import signal
import subprocess
import tempfile
import termios
import unittest
from functools import cached_property
from pathlib import Path
from typing import IO

ROOT = Path(__file__).resolve().parents[2]
RECIPES = """
set positional-arguments

hold:
    @echo held; read answer; echo "$answer"

enter:
    @echo entered

nested:
    @just enter

recursive:
    @qjust enter

report arg:
    @printf '%s\\n' "$PWD" "$1" "$VALUE"; echo error >&2; exit 37

linger:
    @sleep 30 </dev/null >/dev/null 2>&1 & echo $!
"""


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

    def hold(self):
        proc = self.start("hold")
        self.assertEqual(self.first_line(proc.stdout), "held\n")
        return proc

    def test_other_repo_waits_until_stdin_releases_holder(self):
        holder = self.hold()
        other = self.start("enter", repo="second")
        with self.assertRaises(subprocess.TimeoutExpired):
            _ = other.wait(timeout=0.5)
        self.assertEqual(holder.communicate("done\n", timeout=5), ("done\n", ""))
        self.assertEqual(holder.returncode, 0)
        self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))
        self.assertEqual(other.returncode, 0)

    def test_other_commands_share_the_slot_even_if_they_close_extra_fds(self):
        script = self.home / "first repo" / "large job.py"
        _ = script.write_text(
            """import os, signal, sys
os.closerange(3, 256)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(23))
print(sys.argv[1], flush=True)
input()
"""
        )
        arg = "a b; $(exit 1) *"
        holder = self.start("python3", "-IS", script.name, arg, command="qrun")
        self.assertEqual(self.first_line(holder.stdout), arg + "\n")
        other = self.start("enter", repo="second")
        with self.assertRaises(subprocess.TimeoutExpired):
            _ = other.wait(timeout=0.5)
        holder.terminate()
        self.assertEqual(holder.wait(timeout=5), 23)
        self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))

    def test_cancel_waiter_and_holder(self):
        holder = self.hold()
        waiter = self.start("printf", "unexpected", command="qrun")
        with self.assertRaises(subprocess.TimeoutExpired):
            _ = waiter.wait(timeout=0.5)
        waiter.terminate()
        self.assertEqual(waiter.wait(timeout=5), -signal.SIGTERM)
        os.killpg(holder.pid, signal.SIGTERM)
        self.assertNotEqual(holder.wait(timeout=5), 0)
        self.assertEqual(self.start("enter").communicate(timeout=5)[0], "entered\n")

    def test_cancel_reaches_the_shell_worker_and_waits_for_cleanup(self):
        worker = self.home / "first repo" / "worker.py"
        _ = worker.write_text(
            """import signal
# Block before announcing readiness so a signal cannot interrupt the flush.
term = {signal.SIGTERM}
signal.pthread_sigmask(signal.SIG_BLOCK, term)
print("ready", flush=True)
signal.sigwait(term)
signal.pthread_sigmask(signal.SIG_UNBLOCK, term)
print("cleanup", flush=True)
input()
"""
        )
        shell = self.start(
            "sh", "-c", 'trap "exit 23" TERM; python3 -IS worker.py', command="qrun"
        )
        self.assertEqual(self.first_line(shell.stdout), "ready\n")
        shell.terminate()
        self.assertEqual(self.first_line(shell.stdout), "cleanup\n")
        other = self.start("enter", repo="second")
        with self.assertRaises(subprocess.TimeoutExpired):
            _ = other.wait(timeout=0.5)
        self.assertEqual(shell.communicate("done\n", timeout=5), ("", ""))
        self.assertEqual(shell.returncode, 23)
        self.assertEqual(other.communicate(timeout=5), ("entered\n", ""))

    def test_foreground_input_and_one_interrupt_per_cancellation(self):
        worker = self.home / "first repo" / "terminal.py"
        _ = worker.write_text(
            """import fcntl, os, select, signal, subprocess, sys, termios
if len(sys.argv) == 1:
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    subprocess.run(["qrun", sys.executable, "-IS", __file__, "read"], check=True)
    assert os.tcgetpgrp(0) == os.getpgrp()
    sys.exit()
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
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        # We read stdout, not the PTY. Unread echo blocks session exit on macOS.
        attrs = termios.tcgetattr(slave)
        attrs[3] &= ~(termios.ECHO | termios.ECHONL)
        termios.tcsetattr(slave, termios.TCSANOW, attrs)
        proc = self.start("-IS", worker.name, command="python3", tty=slave)
        _ = os.write(master, b"first\n")
        self.assertEqual(self.first_line(proc.stdout), "first\n")
        _ = os.write(master, b"\x03")
        self.assertEqual(self.first_line(proc.stdout), "interrupt\n")
        _ = os.write(master, b"second\n")
        self.assertEqual(self.first_line(proc.stdout), "second\n")
        os.killpg(proc.pid, signal.SIGINT)
        self.assertEqual(self.first_line(proc.stdout), "interrupt\n")
        _ = os.write(master, b"third\n")
        self.assertEqual(proc.communicate(timeout=5), ("third\n", ""))
        self.assertEqual(proc.returncode, 0)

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


if __name__ == "__main__":
    _ = unittest.main()
