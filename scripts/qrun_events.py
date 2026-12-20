"""Append one JSON line per qrun command, so its queue cost can be analysed."""

from __future__ import annotations

import json
import os
import re
import stat
import time
from contextlib import suppress
from pathlib import Path

from scripts.qrun_monitor import Monitor, private_file
from scripts.qrun_slots import Admission, WaitBudget

EVENTS = "events.jsonl"
ROTATED = "events.1.jsonl"
# About 16,000 events. The line that passes the cap ends the old file.
ROTATE_BYTES = 8 * 1024**2
# One short write keeps the lines of concurrent wrappers whole.
LINE_BYTES = 4096
RECIPE = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*")


def _seconds(value: float) -> float:
    return round(value, 3)


def describe(
    argv: list[str],
    key: str | None,
    started: float,
    weight: int,
    budget: WaitBudget,
    admission: Admission | None,
    monitor: Monitor | None,
    status: int,
) -> dict[str, object]:
    """Describe one command. A missing monitor means it never started.

    Arguments and paths can hold secrets, so keep only the program and recipe.
    """
    program = os.path.basename(argv[0])
    recipe = argv[1] if program == "just" and argv[1:] else None
    if recipe is not None and not RECIPE.fullmatch(recipe):
        recipe = None
    usage = monitor.usage if monitor is not None else None
    cpu = None
    if usage is not None:
        cpu = {"user": _seconds(usage.ru_utime), "system": _seconds(usage.ru_stime)}
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(started))
    return {
        # OpenTelemetry semantic-convention names, where one exists.
        "process.creation.time": f"{stamp}.{int(started % 1 * 1000):03d}Z",
        "process.command": program,
        "process.exit.code": status if status >= 0 else None,
        "process.cpu.time": cpu,
        "qrun.signal": -status if status < 0 else None,
        "qrun.recipe": recipe,
        "qrun.key": key,
        "qrun.timed_out": monitor is None,
        "qrun.weight": weight,
        "qrun.wait.seconds": _seconds(budget.charged),
        "qrun.wait.causes": {
            cause: _seconds(spent) for cause, spent in budget.causes.items()
        },
        "qrun.admit.limit": admission.limit if admission is not None else None,
        "qrun.admit.active": admission.active if admission is not None else None,
        "qrun.admit.reason": admission.reason if admission is not None else None,
        "qrun.run.seconds": _seconds(monitor.elapsed) if monitor else None,
        "qrun.memory.peak": (
            monitor.peak if monitor and monitor.samples and not monitor.blind else None
        ),
        "qrun.sample.count": monitor.samples if monitor else 0,
        "qrun.sample.seconds": _seconds(monitor.sample_seconds) if monitor else 0.0,
        "qrun.suspend.count": monitor.suspensions if monitor else 0,
        "qrun.suspend.seconds": _seconds(monitor.suspended_seconds) if monitor else 0.0,
    }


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
            flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW
            flags |= os.O_NONBLOCK | os.O_NOCTTY
            fd = os.open(EVENTS, flags, 0o600, dir_fd=directory)
            try:
                private_file(fd)
                if os.fstat(fd).st_size >= ROTATE_BYTES:
                    os.replace(
                        EVENTS, ROTATED, src_dir_fd=directory, dst_dir_fd=directory
                    )
                _ = os.write(fd, line)
            finally:
                os.close(fd)
        finally:
            os.close(directory)
