"""Decide how many foreground jobs the current machine and user can admit."""

from __future__ import annotations

import math
import os
import re
import subprocess
import sys
import time
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import cast

# A missing input forbids overlap, but never cancels a known reason to wait.
Limit = tuple[int, str]
UNKNOWN = (1, "resource metrics unavailable")
GIB = 1024**3


# Growth of 256 MB in 20 seconds, the rate turnstile uses, checked over a window
# short enough for a waiting command.
SWAP_WINDOW = 2.0
SWAP_RATE = 256 / 20


def capacity(
    cap_timeout: Callable[[float], float] | None = None, floor: int = 1
) -> Limit:
    """Return the tightest limit. Do not stop or resize jobs already running.

    A busy CPU never lowers the limit below the floor. Memory still can.
    """
    return min(_limits(cap_timeout, floor), key=lambda limit: limit[0])


def _limits(
    cap_timeout: Callable[[float], float] | None, floor: int
) -> Iterator[Limit]:
    try:
        load = os.getloadavg()[0]
        cpus = os.cpu_count()
        if not cpus or not math.isfinite(load) or load < 0:
            yield UNKNOWN
        elif load > cpus:
            # A fully busy machine is fine. Count only excess runnable work
            # against the budget. Load alone never blocks the first command.
            yield max(floor, int(2 * cpus - load)), "system load"
        else:
            yield cpus, "CPU count"
    except OSError:
        yield UNKNOWN

    if sys.platform == "linux":
        yield from _linux_limits(floor)
    elif sys.platform == "darwin":
        yield _mac_memory(cap_timeout)
    else:
        yield UNKNOWN


class SwapGrowth:
    """Tell a machine that swaps now from one that only keeps old swap.

    The amount of swap in use says nothing about now, because idle pages stay
    there. Only growth shows that memory is short.
    """

    def __init__(self) -> None:
        self.mark: tuple[float, int] | None = None
        # None means that no complete window exists yet.
        self.growing: bool | None = None

    def update(self, used: int | None) -> bool | None:
        """Add a sample in MB and return the result of the last full window."""
        now = time.monotonic()
        if used is None:
            self.mark = self.growing = None
        elif self.mark is None:
            self.mark = (now, used)
        else:
            began, before = self.mark
            elapsed = now - began
            if elapsed >= SWAP_WINDOW:
                self.growing = used - before > SWAP_RATE * elapsed
                self.mark = (now, used)
        return self.growing


# One wrapper process polls while its command waits, so it keeps one window.
_swap = SwapGrowth()


def _mac_warning(fields: list[str]) -> Limit | None:
    """Forbid overlap during a warning until swap proves steady."""
    # macOS can hold a warning for long periods while a third of memory is free.
    match = re.search(r"\bused = ([0-9]+)", fields[3]) if len(fields) > 3 else None
    growing = _swap.update(int(match[1]) if match else None)
    if growing is None:
        return 1, "macOS memory warning"
    return (1, "macOS swap growth") if growing else None


def _mac_memory(cap_timeout: Callable[[float], float] | None = None) -> Limit:
    failed = False
    output: object
    try:
        output = subprocess.check_output(
            [
                "/usr/sbin/sysctl",
                "-n",
                "kern.memorystatus_vm_pressure_level",
                "kern.memorystatus_level",
                "hw.memsize",
                "vm.swapusage",
            ],
            text=True,
            stdin=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=cap_timeout(1) if cap_timeout is not None else 1,
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        failed = True
        output = cast(object, error.output)
    except (OSError, ValueError):
        return UNKNOWN
    if isinstance(output, bytes):
        output = output.decode("ascii", errors="replace")
    if not isinstance(output, str):
        return UNKNOWN
    fields = output.splitlines()
    # The pressure level uses dispatch flags: 1 normal, 2 warning, 4 critical.
    level = fields[0] if fields else ""
    if level == "4":
        return 0, "critical macOS memory pressure"
    warning = _mac_warning(fields) if level == "2" else None
    if level not in ("1", "2") or len(fields) < 2 or not fields[1].isdecimal():
        return warning or UNKNOWN
    free_percent = int(fields[1])
    if free_percent == 0:
        return 0, "low memory in macOS"
    if (
        failed
        or len(fields) < 3
        or free_percent > 100
        or not fields[2].isdecimal()
        or int(fields[2]) == 0
    ):
        return warning or UNKNOWN
    # The free percentage counts free and reclaimable pages, as memory_pressure
    # reports it. Apply the same reserve and per-command budget as Linux.
    total = int(fields[2])
    limit = _memory(total * free_percent // 100, total, "macOS")
    return min(warning, limit, key=lambda item: item[0]) if warning else limit


def _read(path: Path) -> str:
    try:
        return path.read_text().strip()
    except (OSError, UnicodeError):
        return ""


def _field(data: str, name: str) -> int | None:
    match = re.search(rf"^{name}\s+([0-9]+)\b", data, re.MULTILINE)
    return int(match[1]) if match else None


def _memory(available: int, total: int, scope: str) -> Limit:
    # Keep one eighth (up to 4 GiB) in reserve. Existing usage is already
    # charged, so budget another 3 GiB for each overlapping command.
    spare = available - min(total // 8, 4 * GIB)
    if spare <= 0:
        return 0, f"low memory in {scope}"
    return 1 + spare // (3 * GIB), f"memory headroom in {scope}"


def _pressure(
    path: Path, scope: str, *, optional: bool = False, floor: int = 1
) -> Iterator[Limit]:
    # PSI reports the percentage of time at least one task was stalled.
    data = _read(path)
    match = re.search(r"^some avg10=([0-9]+(?:\.[0-9]+)?)\b", data)
    if not match:
        if data or not optional:
            yield UNKNOWN
    elif path.name == "cpu.pressure":
        if float(match[1]) >= 50:
            yield floor, f"CPU contention in {scope}"
    elif float(match[1]) >= 5:
        yield 0, f"memory pressure in {scope}"


def _linux_limits(floor: int) -> Iterator[Limit]:
    yield from _host_limits()
    yield from _cgroup_limits(floor)


def _host_limits() -> Iterator[Limit]:
    try:
        yield len(os.sched_getaffinity(0)), "CPU affinity"
    except (AttributeError, OSError):
        yield UNKNOWN
    meminfo = _read(Path("/proc/meminfo"))
    total = _field(meminfo, "MemTotal:")
    available = _field(meminfo, "MemAvailable:")
    if total and available is not None and available <= total:
        yield _memory(available * 1024, total * 1024, "host")
    else:
        yield UNKNOWN
    yield from _pressure(Path("/proc/pressure/memory"), "host")


def _cgroup_limits(floor: int) -> Iterator[Limit]:
    # A leaf can be unlimited while an ancestor such as user-1000.slice is
    # nearly full. Inspect each group's own usage against its own limits.
    match = re.search(r"^0::/(.*)$", _read(Path("/proc/self/cgroup")), re.MULTILINE)
    if not match or ".." in Path(match[1]).parts:
        yield UNKNOWN
        return
    root = Path("/sys/fs/cgroup")
    group = leaf = root / match[1].lstrip("/")
    while True:
        host_root = group == root and group != leaf
        yield from _group_limits(group, floor, host_root=host_root)
        if group == root:
            break
        group = group.parent


def _group_limits(group: Path, floor: int, *, host_root: bool) -> Iterator[Limit]:
    high = _read(group / "memory.high")
    maximum = _read(group / "memory.max")
    cpu = _read(group / "cpu.max")
    # The host root has no limits. A namespace root can still report stalls.
    no_root_limits = host_root and not (high or maximum or cpu)
    yield from _pressure(group / "memory.pressure", group.name, optional=no_root_limits)
    if no_root_limits:
        return
    yield from _pressure(group / "cpu.pressure", group.name, floor=floor)
    quota = re.fullmatch(r"(max|[0-9]+) ([1-9][0-9]*)", cpu)
    if not quota:
        yield UNKNOWN
    elif quota[1] != "max":
        yield max(1, int(quota[1]) // int(quota[2])), f"CPU quota in {group.name}"
    used = None
    if high.isdecimal() or maximum.isdecimal():
        current = _read(group / "memory.current")
        if current.isdecimal():
            usage = int(current)
            # Credit only half of the inactive file cache, never active pages.
            inactive = _field(_read(group / "memory.stat"), "inactive_file") or 0
            used = usage - min(inactive, usage) // 2
    for limit in (high, maximum):
        if limit == "max":
            continue
        if not limit.isdecimal() or used is None:
            yield UNKNOWN
            continue
        yield _memory(int(limit) - used, int(limit), group.name)
