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
CGROUPS = Path("/sys/fs/cgroup")


class Limit(NamedTuple):
    """The number of slots that one resource allows, and its name."""

    slots: int
    reason: str
    # Only a zero confined to a comparable cgroup carries a scope.
    scope: str | None = None


# A missing input forbids overlap, but never cancels a known reason to wait.
UNKNOWN = Limit(1, "resource metrics unavailable")

# Growth of 256 MB in 20 seconds, checked over a window short enough for a
# waiting command. The rate comes from turnstile, a similar queue for macOS. See
# .hallouminate/wiki/architecture/qrun.md.
SWAP_WINDOW = 2.0
SWAP_RATE = 256 / 20
# A longer window can hide a burst in its average, so it starts again.
SWAP_WINDOW_MAX = 3 * SWAP_WINDOW

# In two weeks of 30-second samples from a 24-CPU host, a high load with CPU
# stalls under 20% left 30% or more of the CPU idle in most cases. See
# .hallouminate/wiki/architecture/qrun.md.
LOAD_STALL = 20


def capacity(cap_timeout: Callable[[float], float]) -> Limit:
    """Return the tightest limit. A broad stop takes precedence over a local one."""
    return min(
        _limits(cap_timeout),
        key=lambda limit: (limit.slots, limit.scope.count("/") if limit.scope else 0),
    )


def _limits(cap_timeout: Callable[[float], float]) -> Iterator[Limit]:
    try:
        load = os.getloadavg()[0]
        cpus = os.cpu_count()
        if not cpus or not math.isfinite(load) or load < 0:
            yield UNKNOWN
        elif load >= cpus and _tasks_wait():
            # Load alone never blocks the first command.
            yield Limit(1, "system load")
        else:
            yield Limit(cpus, "CPU count")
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
        len(fields) < 3
        or free_percent > 100
        or not fields[2].isdecimal()
        or not (total := int(fields[2]))
    ):
        yield UNKNOWN
    else:
        # The free percentage counts free and reclaimable pages.
        yield from _memory(total * free_percent // 100, total, "macOS")
        if failed:
            yield UNKNOWN


def _read(path: Path) -> str:
    try:
        return path.read_text().strip()
    except (OSError, UnicodeError):
        return ""


def _field(data: str, name: str) -> int | None:
    match = re.search(rf"^{name}\s+([0-9]+)\b", data, re.MULTILINE)
    return int(match[1]) if match else None


def _memory(
    available: int, total: int, name: str, scope: str | None = None
) -> Iterator[Limit]:
    # Keep one eighth (up to 4 GiB) in reserve.
    if available <= min(total // 8, 4 * GIB):
        yield Limit(0, f"low memory in {name}", scope)


def _stall(data: str) -> float | None:
    # PSI reports the percentage of time at least one task was stalled.
    match = re.search(r"^some avg10=([0-9]+(?:\.[0-9]+)?)(?:\s|$)", data, re.MULTILINE)
    stall = float(match[1]) if match else math.inf
    return stall if stall <= 100 else None


def _tasks_wait() -> bool:
    """Tell a busy host from a load average that still falls after a burst."""
    # Tasks that wait for a disk raise the load too, so check both. Without a
    # reading, as on macOS, trust the load.
    stalls = [_stall(_read(Path("/proc/pressure", name))) for name in ("cpu", "io")]
    return any(stall is None or stall >= LOAD_STALL for stall in stalls)


def _pressure(
    path: Path,
    name: str,
    *,
    scope: str | None = None,
    optional: bool = False,
) -> Iterator[Limit]:
    data = _read(path)
    stall = _stall(data)
    if stall is None:
        if data or not optional:
            yield UNKNOWN
    elif path.name == "cpu.pressure":
        if stall >= 50:
            yield Limit(1, f"CPU contention in {name}")
    elif stall >= 5:
        yield Limit(0, f"memory pressure in {name}", scope)


def _linux_limits() -> Iterator[Limit]:
    yield from _host_limits()
    yield from _cgroup_limits()


def _host_limits() -> Iterator[Limit]:
    try:
        affinity = len(os.sched_getaffinity(0))
        yield Limit(affinity, "CPU affinity") if affinity else UNKNOWN
    except (AttributeError, OSError):
        yield UNKNOWN
    meminfo = _read(Path("/proc/meminfo"))
    total = _field(meminfo, "MemTotal:")
    available = _field(meminfo, "MemAvailable:")
    if total and available is not None and available <= total:
        yield from _memory(available * 1024, total * 1024, "host")
    else:
        yield UNKNOWN
    yield from _pressure(Path("/proc/pressure/memory"), "host")


def own_group() -> Path | None:
    """Return this process's cgroup directory, or None if it is not known."""
    if sys.platform != "linux":
        return None
    try:
        # A carriage return must not turn into a record separator.
        records = Path("/proc/self/cgroup").read_bytes().decode()
    except (OSError, UnicodeError):
        return None
    match = re.search(r"^0::(/[^\r\n\0]*)$", records, re.MULTILINE)
    if not match:
        return None
    relative = Path(match[1])
    if match[1] != str(relative) or match[1].startswith("//") or ".." in relative.parts:
        return None
    return CGROUPS.joinpath(*relative.parts[1:])


def group_namespace() -> str | None:
    """Paths from different cgroup namespaces are not comparable."""
    try:
        namespace = os.readlink("/proc/self/ns/cgroup")
    except OSError:
        return None
    return namespace if re.fullmatch(r"cgroup:\[[1-9][0-9]*\]", namespace) else None


def group_path(group: Path) -> Path:
    return Path("/", group.relative_to(CGROUPS))


def _cgroup_limits() -> Iterator[Limit]:
    # A leaf can be unlimited while an ancestor such as user-1000.slice is
    # nearly full. Inspect each group's own usage against its own limits.
    root = CGROUPS
    group = leaf = own_group()
    if group is None:
        yield UNKNOWN
        return
    namespace = group_namespace()
    while True:
        yield from _group_limits(
            group, namespace=namespace, host_root=group == root and group != leaf
        )
        if group == root:
            break
        group = group.parent


def _group_limits(
    group: Path, *, namespace: str | None, host_root: bool
) -> Iterator[Limit]:
    high = _read(group / "memory.high")
    maximum = _read(group / "memory.max")
    cpu = _read(group / "cpu.max")
    # If the mount root is the leaf, missing limits can hide a restriction.
    no_root_limits = host_root and not (high or maximum or cpu)
    scope = (
        f"{namespace}:{group_path(group)}" if namespace and group != CGROUPS else None
    )
    yield from _pressure(
        group / "memory.pressure", group.name, scope=scope, optional=no_root_limits
    )
    yield from _pressure(group / "cpu.pressure", group.name, optional=no_root_limits)
    if no_root_limits:
        return
    quota = re.fullmatch(r"(max|[0-9]+) ([1-9][0-9]*)", cpu)
    if not quota:
        yield UNKNOWN
    elif quota[1] != "max":
        count = max(1, int(quota[1]) // int(quota[2]))
        yield Limit(count, f"CPU quota in {group.name}")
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
        yield from _memory(int(limit) - used, int(limit), group.name, scope)
