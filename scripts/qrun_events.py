"""Record the wait, admission and observed outcome of each qrun command."""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import stat
import time
from contextlib import suppress
from pathlib import Path
from typing import NamedTuple

from scripts.qrun_monitor import Monitor
from scripts.qrun_slots import Admission, WaitBudget

EVENTS = "events.jsonl"
ROTATED = "events.1.jsonl"
# About 16,000 events. The line that passes the cap ends the old file.
ROTATE_BYTES = 8 * 1024**2
# One short write keeps the lines of concurrent wrappers whole.
LINE_BYTES = 4096
RECIPE = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*")


class Context(NamedTuple):
    """What qrun knows about a command before it waits."""

    argv: list[str]
    # A hash of the project directory and the command line.
    key: str | None
    started: float
    budget: WaitBudget


def _project(cwd: str) -> list[str]:
    """Name a directory by its Git repository and its path in the checkout."""
    path = Path(cwd)
    with suppress(OSError, ValueError):
        for root in (path, *path.parents):
            shared = root / ".git"
            if shared.is_file():
                marker = shared.read_text(encoding="utf-8").strip()
                kind, _, target = marker.partition("gitdir: ")
                if kind or not target:
                    continue
                # A submodule has no commondir file, and shares nothing.
                shared = root / target
                common = shared / "commondir"
                if common.is_file():
                    shared /= common.read_text(encoding="utf-8").strip()
            # A Codex sandbox can temporarily mount an empty .git.
            if (shared / "HEAD").is_file():
                return [os.path.realpath(shared), str(path.relative_to(root))]
    return [cwd]


def command_key(cwd: str, argv: list[str]) -> str:
    identity = json.dumps([_project(cwd), argv]).encode()
    return hashlib.sha256(identity).hexdigest()


def _seconds(value: float) -> float:
    return round(value, 3)


def describe(
    context: Context,
    admission: Admission | None,
    monitor: Monitor | None,
    status: int | None,
) -> dict[str, object]:
    """Describe one command.

    A missing monitor means that the wait timed out, or that a signal ended it
    if the status is negative. A missing status means the command could not start.
    """
    return {
        **_process(context, monitor, status),
        **_queue(context, admission),
        **_unstarted(monitor, status),
        **_supervision(monitor),
    }


def _process(
    context: Context, monitor: Monitor | None, status: int | None
) -> dict[str, object]:
    # OpenTelemetry semantic-convention names, where one exists.
    usage = monitor.usage if monitor is not None else None
    cpu = None
    if usage is not None:
        cpu = {"user": _seconds(usage.ru_utime), "system": _seconds(usage.ru_stime)}
    started = context.started
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(started))
    return {
        "process.creation.time": f"{stamp}.{int(started % 1 * 1000):03d}Z",
        "process.command": os.path.basename(context.argv[0]),
        "process.exit.code": status if status is not None and status >= 0 else None,
        "process.cpu.time": cpu,
        "qrun.signal": -status if status is not None and status < 0 else None,
        "qrun.error": monitor.error if monitor is not None else None,
    }


def _unstarted(monitor: Monitor | None, status: int | None) -> dict[str, object]:
    cancelled = monitor is None and status is not None and status < 0
    return {
        "qrun.timed_out": monitor is None and not cancelled,
        "qrun.cancelled": cancelled,
    }


def _queue(context: Context, admission: Admission | None) -> dict[str, object]:
    # Arguments and paths can hold secrets, so keep only the program and recipe.
    argv = context.argv
    recipe = argv[1] if os.path.basename(argv[0]) == "just" and argv[1:] else None
    if recipe is not None and not RECIPE.fullmatch(recipe):
        recipe = None
    budget = context.budget
    return {
        "qrun.recipe": recipe,
        "qrun.key": context.key,
        "qrun.weight": 1,
        "qrun.short": False,
        "qrun.wait.seconds": _seconds(budget.charged),
        "qrun.wait.causes": {
            cause: _seconds(spent) for cause, spent in budget.causes.items()
        },
        "qrun.admit.limit": admission.limit if admission is not None else None,
        "qrun.admit.active": admission.active if admission is not None else None,
        "qrun.admit.reason": admission.reason if admission is not None else None,
        "qrun.admit.overlap_bytes": None,
    }


def _supervision(monitor: Monitor | None) -> dict[str, object]:
    ran = monitor if monitor is not None and monitor.error is None else None
    return {
        "qrun.run.seconds": _seconds(ran.elapsed) if ran else None,
        "qrun.memory.peak": ran.peak if ran and ran.samples and not ran.blind else None,
        "qrun.sample.count": monitor.samples if monitor else 0,
        "qrun.sample.seconds": _seconds(monitor.sample_seconds) if monitor else 0.0,
    }


def rotate(directory: int, fd: int) -> None:
    """Rename the full log, unless another wrapper already renamed it."""
    # Two wrappers can open the same full file. The lock lets one rename it,
    # and the identity check stops the other from renaming a newer file. A
    # Ctrl-Z can stop the lock holder, so never wait for it: it is already
    # rotating this file, and this record lands in the rotated file.
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return
    try:
        named = os.stat(EVENTS, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        return
    opened = os.fstat(fd)
    if (named.st_dev, named.st_ino) == (opened.st_dev, opened.st_ino):
        os.replace(EVENTS, ROTATED, src_dir_fd=directory, dst_dir_fd=directory)


def record(queue: Path, event: dict[str, object]) -> None:
    """Append one line. A failed write never changes the command's result."""
    line = (json.dumps(event, separators=(",", ":")) + "\n").encode()
    if len(line) > LINE_BYTES:
        return
    with suppress(OSError):
        directory = os.open(queue, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            info = os.fstat(directory)
            if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
                return
            # Read access lets the write check how the last line ended.
            flags = os.O_RDWR | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW
            flags |= os.O_NONBLOCK | os.O_NOCTTY
            fd = os.open(EVENTS, flags, 0o600, dir_fd=directory)
            try:
                info = os.fstat(fd)
                if (
                    not stat.S_ISREG(info.st_mode)
                    or info.st_uid != os.getuid()
                    or info.st_nlink != 1
                    or stat.S_IMODE(info.st_mode) != 0o600
                ):
                    return
                size = info.st_size
                if size >= ROTATE_BYTES:
                    rotate(directory, fd)
                _ = os.write(fd, _after_cut(fd, size) + line)
            finally:
                os.close(fd)
        finally:
            os.close(directory)


def _after_cut(fd: int, size: int) -> bytes:
    # A full disk or a file-size limit can cut a write short. Start this line
    # on its own, so the cut line stays one bad line that readers can skip.
    if size and os.pread(fd, 1, size - 1) != b"\n":
        return b"\n"
    return b""
