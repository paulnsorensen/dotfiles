"""The lab of a target that has one: the free checks that freeze runs before a PR opens."""

from __future__ import annotations

import re
import shlex
import subprocess
from pathlib import Path
from typing import Any

LAB_TIMEOUT_S = 3600
OUTPUT_TAIL_CHARS = 2000
REPLAY = "replay"
# The replay CLI prints one such list per replayed cell that has a candidate binary.
_REPLAY_ERRORS = re.compile(r"new_error_tools=\[([^\]]*)\]")


def replay_problem(stdout: str) -> str | None:
    """Why a replay that exits 0 still fails, or None.

    The replay CLI is diagnostic and exits 0 for every candidate. So the lab
    reads its report: no candidate comparison, or a tool with a new error, fails.
    """
    lists = _REPLAY_ERRORS.findall(stdout)
    if not lists:
        return "replay output holds no candidate comparison"
    tools = sorted(
        {t.strip(" '\"") for found in lists for t in found.split(",")} - {""}
    )
    return f"replay reports new tool errors: {', '.join(tools)}" if tools else None


def run_check(repo: Path, name: str, command: str) -> dict[str, Any]:
    """One lab check. The result holds `problem` and an output `tail` only when it fails."""
    result: dict[str, Any] = {"name": name, "command": command, "exit": None}
    try:
        proc = subprocess.run(
            shlex.split(command),
            cwd=repo,
            capture_output=True,
            text=True,
            errors="replace",
            check=False,
            timeout=LAB_TIMEOUT_S,
        )
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        return {**result, "problem": f"did not finish: {type(exc).__name__}"}
    result["exit"] = proc.returncode
    problem = f"exit {proc.returncode}" if proc.returncode else None
    if problem is None and name == REPLAY:
        problem = replay_problem(proc.stdout)
    if problem:
        result.update(
            problem=problem, tail=(proc.stdout + proc.stderr)[-OUTPUT_TAIL_CHARS:]
        )
    return result


def run_lab(repo: Path, checks: list[tuple[str, str]]) -> dict[str, Any]:
    """Run the checks in order and stop at the first failure. The verdict is `pass` or `fail`."""
    results = []
    for name, command in checks:
        results.append(run_check(repo, name, command))
        if "problem" in results[-1]:
            return {"verdict": "fail", "checks": results}
    return {"verdict": "pass", "checks": results}


def failure(lab: dict[str, Any]) -> str:
    """One line that names the failed check of a failed lab."""
    last = lab["checks"][-1]
    return f"lab failed: {last['name']}: {last['problem']}"
