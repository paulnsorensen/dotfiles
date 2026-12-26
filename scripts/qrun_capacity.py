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
from typing import NamedTuple, cast

GIB = 1024**3
SLOT_BYTES = 3 * GIB
CGROUPS = Path("/sys/fs/cgroup")


class Limit(NamedTuple):
    """The number of slots that one resource allows, and its name."""

    slots: int
    reason: str
    # A CPU limit only slows commands down, so it can yield to a short command.
    cpu: bool = False
    # Only memory readings can prove that a fraction of a slot is free.
    spare: int = 0

    def slots_for(self, floor: int, overlap_bytes: int | None) -> int:
        if self.cpu:
            return max(floor, self.slots)
        if (
            self.slots == 1
            and overlap_bytes is not None
            and self.spare >= overlap_bytes
        ):
            return 2
        return self.slots


# A missing input forbids overlap, but never cancels a known reason to wait.
UNKNOWN = Limit(1, "resource metrics unavailable")

# Growth of 256 MB in 20 seconds, checked over a window short enough for a
# waiting command. The rate comes from turnstile, a similar queue for macOS. See
# .hallouminate/wiki/architecture/qrun.md.
SWAP_WINDOW = 2.0
SWAP_RATE = 256 / 20
# A longer window can hide a burst in its average, so it starts again.
SWAP_WINDOW_MAX = 3 * SWAP_WINDOW


def capacity(
    cap_timeout: Callable[[float], float], floor: int, overlap_bytes: int | None = None
) -> tuple[int, str]:
    """Return the tightest limit. Do not stop or resize jobs already running.

    A CPU limit never falls below the floor. A memory limit still can.
    """
    return min(
        (
            (limit.slots_for(floor, overlap_bytes), limit.reason)
            for limit in _limits(cap_timeout)
        ),
        key=lambda result: result[0],
    )


def _limits(cap_timeout: Callable[[float], float]) -> Iterator[Limit]:
    try:
        load = os.getloadavg()[0]
        cpus = os.cpu_count()
        if not cpus or not math.isfinite(load) or load < 0:
            yield UNKNOWN
        elif load > cpus:
            # A fully busy machine is fine. Count only excess runnable work
            # against the budget. Load alone never blocks the first command.
            yield Limit(max(1, int(2 * cpus - load)), "system load", cpu=True)
        else:
            yield Limit(cpus, "CPU count", cpu=True)
    except OSError:
        yield UNKNOWN

    if sys.platform == "linux":
        yield from _linux_limits()
    elif sys.platform == "darwin":
        yield from _mac_memory(cap_timeout)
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
            return None
        began, before = self.mark or (now, used)
        elapsed = now - began
        if self.mark is None or elapsed > SWAP_WINDOW_MAX:
            self.mark, self.growing = (now, used), None
        elif elapsed >= SWAP_WINDOW:
            self.mark, self.growing = (now, used), used - before > SWAP_RATE * elapsed
        return self.growing


# One wrapper process polls while its command waits, so it keeps one window.
_swap = SwapGrowth()


def _swap_used(line: str) -> int | None:
    match = re.search(r"\bused = ([0-9]+)", line)
    return int(match[1]) if match else None


def _mac_warning(fields: list[str]) -> Iterator[Limit]:
    """Forbid overlap during a warning until swap proves steady."""
    # macOS can hold a warning for long periods while a third of memory is free.
    growing = _swap.update(_swap_used(fields[3]) if len(fields) > 3 else None)
    if growing is None:
        yield Limit(1, "macOS memory warning")
    elif growing:
        yield Limit(1, "macOS swap growth")


def _mac_memory(cap_timeout: Callable[[float], float]) -> Iterator[Limit]:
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
            timeout=cap_timeout(1),
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        failed = True
        output = cast(object, error.output)
    except (OSError, ValueError):
        output = None
    if isinstance(output, bytes):
        output = output.decode("ascii", errors="replace")
    fields = output.splitlines() if isinstance(output, str) else []
    # The pressure level uses dispatch flags: 1 normal, 2 warning, 4 critical.
    level = fields[0] if fields else ""
    if level != "2":
        # A new warning needs its own window, or it could reuse an old result.
        _ = _swap.update(None)
    if level == "4":
        yield Limit(0, "critical macOS memory pressure")
        return
    if level == "2":
        yield from _mac_warning(fields)
    if level not in ("1", "2") or len(fields) < 2 or not fields[1].isdecimal():
        yield UNKNOWN
        return
    free_percent = int(fields[1])
    if free_percent == 0:
        yield Limit(0, "low memory in macOS")
    elif (
        failed
        or len(fields) < 3
        or free_percent > 100
        or not fields[2].isdecimal()
        or int(fields[2]) == 0
    ):
        yield UNKNOWN
    else:
        # The free percentage counts free and reclaimable pages, as
        # memory_pressure reports it. Apply the same reserve and per-command
        # budget as Linux.
        total = int(fields[2])
        yield _memory(total * free_percent // 100, total, "macOS")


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
        return Limit(0, f"low memory in {scope}")
    return Limit(1 + spare // SLOT_BYTES, f"memory headroom in {scope}", spare=spare)


def _pressure(path: Path, scope: str, *, optional: bool = False) -> Iterator[Limit]:
    # PSI reports the percentage of time at least one task was stalled.
    data = _read(path)
    match = re.search(r"^some avg10=([0-9]+(?:\.[0-9]+)?)\b", data)
    if not match:
        if data or not optional:
            yield UNKNOWN
    elif path.name == "cpu.pressure":
        if float(match[1]) >= 50:
            yield Limit(1, f"CPU contention in {scope}", cpu=True)
    elif float(match[1]) >= 5:
        yield Limit(0, f"memory pressure in {scope}")


def _linux_limits() -> Iterator[Limit]:
    yield from _host_limits()
    yield from _cgroup_limits()


def _host_limits() -> Iterator[Limit]:
    try:
        yield Limit(len(os.sched_getaffinity(0)), "CPU affinity", cpu=True)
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


def own_group() -> Path | None:
    """Return this process's cgroup directory, or None if it is not known."""
    if sys.platform != "linux":
        return None
    match = re.search(r"^0::/(.*)$", _read(Path("/proc/self/cgroup")), re.MULTILINE)
    if not match or ".." in Path(match[1]).parts:
        return None
    return CGROUPS / match[1].lstrip("/")


def _cgroup_limits() -> Iterator[Limit]:
    # A leaf can be unlimited while an ancestor such as user-1000.slice is
    # nearly full. Inspect each group's own usage against its own limits.
    root = CGROUPS
    group = leaf = own_group()
    if group is None:
        yield UNKNOWN
        return
    while True:
        yield from _group_limits(group, host_root=group == root and group != leaf)
        if group == root:
            break
        group = group.parent


def _group_limits(group: Path, *, host_root: bool) -> Iterator[Limit]:
    high = _read(group / "memory.high")
    maximum = _read(group / "memory.max")
    cpu = _read(group / "cpu.max")
    # The host root has no limits. A namespace root can still report stalls.
    no_root_limits = host_root and not (high or maximum or cpu)
    yield from _pressure(group / "memory.pressure", group.name, optional=no_root_limits)
    if no_root_limits:
        return
    yield from _pressure(group / "cpu.pressure", group.name)
    quota = re.fullmatch(r"(max|[0-9]+) ([1-9][0-9]*)", cpu)
    if not quota:
        yield UNKNOWN
    elif quota[1] != "max":
        count = max(1, int(quota[1]) // int(quota[2]))
        yield Limit(count, f"CPU quota in {group.name}", cpu=True)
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
