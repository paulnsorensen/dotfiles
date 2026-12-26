"""Run a bounded checklist in the foreground. Only the caller makes fixes."""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import re
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from decimal import Decimal, InvalidOperation
from pathlib import Path


@dataclass
class Options(argparse.Namespace):
    rounds: int = 0
    monitor: int | None = None
    next: str | None = None
    interval: int | None = None
    timeout: int = 120
    check: list[list[str]] = field(default_factory=list)
    min: list[list[str]] = field(default_factory=list)
    max: list[list[str]] = field(default_factory=list)


def number(value: str) -> Decimal:
    if "_" in value:
        raise ValueError("expected one number")
    try:
        result = Decimal(value)
    except InvalidOperation as exc:
        raise ValueError("expected one number") from exc
    if not result.is_finite():
        raise ValueError("expected a finite number")
    return result


@dataclass(frozen=True)
class Goal:
    name: str
    argv: list[str]
    bound: str
    target: Decimal | None

    def measure(self, timeout: int) -> dict[str, object]:
        # Do not put arbitrary test output in the agent's control channel.
        with tempfile.TemporaryFile() as output:
            destination = subprocess.DEVNULL if self.target is None else output
            with subprocess.Popen(
                self.argv,
                stdin=subprocess.DEVNULL,
                stdout=destination,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            ) as process:
                try:
                    code = process.wait(timeout)
                except BaseException:
                    os.killpg(process.pid, signal.SIGKILL)
                    raise
            if self.target is None:
                if code not in (0, 1):
                    raise ValueError(f"unexpected exit {code}")
                return {"passed": code == 0, "exit": code}
            if code:
                raise ValueError(f"unexpected exit {code}")
            if output.tell() > 256:
                raise ValueError("metric output exceeds 256 bytes")
            _ = output.seek(0)
            value = number(output.read(256).decode("ascii").strip())
            passed = (
                value <= self.target if self.bound == "max" else value >= self.target
            )
            return {"passed": passed, "value": str(value), self.bound: str(self.target)}


def goals_from(args: Options) -> list[Goal]:
    goals: list[Goal] = []
    for kind, group in (("check", args.check), ("min", args.min), ("max", args.max)):
        for name, *limit, command in group:
            if not name.strip() or any(g.name == name for g in goals):
                raise ValueError("each goal needs a distinct nonempty name")
            argv = shlex.split(command)
            if not argv or not argv[0]:
                raise ValueError(f"empty command for {name}")
            goals.append(Goal(name, argv, kind, number(limit[0]) if limit else None))
    if not goals:
        raise ValueError("supply at least one --check, --min or --max")
    return goals


def probe(goals: list[Goal], timeout: int, index: int, last: int) -> dict[str, object]:
    items: dict[str, dict[str, object]] = {}
    status = "passed"
    for goal in goals:
        item: dict[str, object]
        try:
            item = goal.measure(timeout)
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            item = {"passed": False, "error": str(exc)}
            status = "blocked"
        if not item["passed"] and status != "blocked":
            status = "limit" if index == last else "needs-fix"
        items[goal.name] = item
    return {"status": status, "round": index, "items": items}


def repair(args: Options, goals: list[Goal]) -> dict[str, object]:
    # Bind the budget to this directory and exact CLI. Never execute saved input.
    spec = json.dumps(
        [os.getcwd(), args.rounds, args.timeout, args.check, args.min, args.max]
    )
    digest = hashlib.sha256(spec.encode()).hexdigest()
    token = args.next if args.next is not None else os.urandom(16).hex()
    if not re.fullmatch("[0-9a-f]{32}", token):
        raise ValueError("invalid run ID")
    path = Path(tempfile.gettempdir()) / f"climb-{token}"
    if args.next is None:
        path.mkdir(mode=0o700)
        (path / digest).touch()
    info = path.lstat()
    if info.st_uid != os.getuid() or info.st_mode != (stat.S_IFDIR | 0o700):
        raise ValueError("expected a private run directory")
    with (path / digest).open("r+") as state:
        fcntl.flock(state, fcntl.LOCK_EX | fcntl.LOCK_NB)
        saved = state.read()
        if args.next is not None and not saved.isdigit():
            raise ValueError("run already stopped or interrupted")
        index = int(saved) if saved else 0
        # An interruption must not grant a retry or turn a missing result green.
        _ = state.seek(0)
        _ = state.truncate()
        result = probe(goals, args.timeout, index, args.rounds)
        if result["status"] == "needs-fix":
            _ = state.write(str(index + 1))
            result["next"] = token
        return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    _ = mode.add_argument("--rounds", type=int, help="fix budget after the baseline")
    _ = mode.add_argument("--monitor", type=int, help="total read-only probes")
    _ = parser.add_argument("--next", metavar="ID", help="verify the next fix")
    _ = parser.add_argument("--interval", type=int, help="seconds between probes")
    _ = parser.add_argument(
        "--timeout", type=int, help="seconds per command (default: 120)"
    )
    _ = parser.add_argument(
        "--check", nargs=2, action="append", metavar=("NAME", "COMMAND")
    )
    for bound in ("min", "max"):
        _ = parser.add_argument(
            f"--{bound}",
            nargs=3,
            action="append",
            metavar=("NAME", "TARGET", "COMMAND"),
        )
    args = parser.parse_args(namespace=Options())
    try:
        goals = goals_from(args)
        if args.timeout < 1:
            raise ValueError("timeout must be positive")
        if args.monitor is not None:
            if (
                args.monitor < 1
                or not args.interval
                or args.interval < 1
                or args.next is not None
            ):
                raise ValueError(
                    "monitor needs positive count and interval, without --next"
                )
            index = 1
            result = probe(goals, args.timeout, index, args.monitor)
            while result["status"] == "needs-fix":
                time.sleep(args.interval)
                index += 1
                result = probe(goals, args.timeout, index, args.monitor)
        else:
            if args.rounds < 1 or args.interval is not None:
                raise ValueError("use positive rounds without --interval")
            result = repair(args, goals)
    except (OSError, ValueError, OverflowError) as exc:
        parser.error(str(exc))
    print(json.dumps(result))
    return {"passed": 0, "blocked": 2}.get(str(result["status"]), 1)


if __name__ == "__main__":
    sys.exit(main())
