"""Replay trials: seed a fixture, run one headless Claude, score it, and delete the work."""

from __future__ import annotations

import json
import os
import re
import shutil
import signal
import subprocess
import threading
import time
from collections.abc import Iterable
from concurrent.futures import Future, ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import hc_replay_arms

MAX_PARALLEL = 4
SEED_TIMEOUT_S = 120
GRADE_TIMEOUT_S = 60
DENIED = re.compile(r"permission|denied by|classifier|not allowed", re.IGNORECASE)
UNRUN = "unrun"
ERROR_TAIL_CHARS = 300


class Budget:
    """A hard cap on spend. A run starts only when every run in flight can end at its own cap."""

    def __init__(self, total: float, per_run: float) -> None:
        self.total, self.per_run = total, per_run
        self.spent = 0.0
        self._flying = 0
        self._cond = threading.Condition()

    def reserve(self) -> bool:
        """Wait for room for one more run. False when the cap leaves no room."""
        with self._cond:
            while self.spent + (self._flying + 1) * self.per_run > self.total + 1e-9:
                if not self._flying:
                    return False
                self._cond.wait()
            self._flying += 1
            return True

    def settle(self, cost: float) -> None:
        with self._cond:
            self._flying -= 1
            self.spent = round(self.spent + cost, 6)
            self._cond.notify_all()


@dataclass(frozen=True)
class Round:
    """What every trial of one round shares."""

    spec: dict[str, Any]
    arms: dict[str, dict[str, Any]]
    round_dir: Path
    work: Path
    launcher: Path
    home: Path
    repo: Path
    budget: Budget


def _result_text(content: Any) -> str:
    if isinstance(content, list):
        return " ".join(str(b.get("text", "")) for b in content if isinstance(b, dict))
    return str(content)


def read_stream(lines: Iterable[str]) -> dict[str, Any]:
    """The init event, the result event, and the counts of one stream-json run."""
    out: dict[str, Any] = {"init": {}, "final": {}, "text": "", "tools": []}
    out.update(blocks=0, denied=0)
    for line in lines:
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        kind = event.get("type")
        if kind == "system" and event.get("subtype") == "init":
            out["init"] = event
        elif kind == "result":
            out["final"] = event
        message = event.get("message") if kind in ("assistant", "user") else None
        content = message.get("content") if isinstance(message, dict) else None
        for block in content if isinstance(content, list) else []:
            if not isinstance(block, dict):
                continue
            if block.get("type") == "tool_use":
                out["tools"].append(str(block.get("name", "")))
            elif block.get("type") == "text" and kind == "assistant":
                if not event.get("parent_tool_use_id"):
                    out["text"] = str(block.get("text", ""))
            elif block.get("type") == "tool_result" and block.get("is_error"):
                text = _result_text(block.get("content"))
                if "Blocked: " in text and "tilth" in text:  # the tool-reroute deny
                    out["blocks"] += 1
                elif DENIED.search(text):
                    out["denied"] += 1
    return out


def manifest(init: dict[str, Any]) -> dict[str, Any]:
    """The layers that one run loaded. MCP tools load late, so only their servers count."""
    servers = init.get("mcp_servers") or []
    tools = [t for t in init.get("tools") or [] if not str(t).startswith("mcp__")]
    return {
        "version": init.get("claude_code_version"),
        "model": init.get("model"),
        "permission_mode": init.get("permissionMode"),
        "mcp_servers": sorted(
            str(s.get("name")) for s in servers if isinstance(s, dict)
        ),
        "tools": sorted(map(str, tools)),
        "agents": sorted(map(str, init.get("agents") or [])),
        "skills": sorted(map(str, init.get("skills") or [])),
    }


def _fixture_env(fixture: Path, scratch: Path) -> dict[str, str]:
    return {
        **os.environ,
        "REPLAY_FIXTURE": str(fixture),
        "REPLAY_SCRATCH": str(scratch),
    }


def seed(argv: list[str], round_dir: Path, fixture: Path, scratch: Path) -> bool:
    """Run the seed command of a task. It builds the fixture from nothing."""
    try:
        done = subprocess.run(
            argv,
            cwd=round_dir,
            env=_fixture_env(fixture, scratch),
            capture_output=True,
            timeout=SEED_TIMEOUT_S,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return done.returncode == 0


def grade(
    argv: list[str], round_dir: Path, fixture: Path, scratch: Path, answer: str
) -> bool:
    """Run the grader of a task with the answer on stdin. Exit 0 means correct."""
    try:
        done = subprocess.run(
            argv,
            cwd=round_dir,
            env=_fixture_env(fixture, scratch),
            input=answer,
            capture_output=True,
            text=True,
            timeout=GRADE_TIMEOUT_S,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return done.returncode == 0


def scratch_dir(tag: str) -> Path:
    """A directory in the harness scratch root, where real logs and saved output are."""
    root = hc_replay_arms.scratch_roots({})[0]
    return root / f"harness-climb-replay-{os.getpid()}-{tag}"


def session_scratch(cwd: Path) -> Path:
    """The scratch directory that the harness makes for a session in `cwd`."""
    root = hc_replay_arms.scratch_roots({})[0]
    return root / re.sub(r"[^A-Za-z0-9]", "-", str(cwd))


def remove(*paths: Path) -> None:
    for path in paths:
        shutil.rmtree(path, ignore_errors=True)


def _run_child(
    argv: list[str], env: dict[str, str], cwd: Path, wall: float, stderr: Path
) -> tuple[dict[str, Any], bool]:
    """Run one child in its own process group. Kill the group at the wall-clock limit."""
    killed: list[bool] = []
    with (
        stderr.open("w") as errors,
        subprocess.Popen(
            argv,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=errors,
            text=True,
            start_new_session=True,
        ) as child,
    ):

        def stop() -> None:
            killed.append(True)
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass  # The child exited before the timer fired.

        timer = threading.Timer(wall, stop)
        timer.start()
        try:
            assert child.stdout is not None
            stream = read_stream(child.stdout)
            child.wait()
        finally:
            timer.cancel()
    return stream, bool(killed)


def _hook_denies(log_dir: Path) -> int:
    log = log_dir / "decisions.jsonl"
    if not log.is_file():
        return 0
    return sum('"action":"deny"' in line for line in log.read_text().splitlines())


def _blank(job: dict[str, Any]) -> dict[str, Any]:
    """The trial of a job before it starts. A job that the budget cap stops stays like this."""
    task = job["task"]
    return {
        "phase": job["phase"],
        "arm": job["arm"],
        "task": task["id"],
        "family": task["family"],
        "rep": job["rep"],
        "end": UNRUN,
        "complete": False,
        "ok": False,
        "blocks": 0,
        "hook_denies": 0,
        "denied": 0,
        "tool_calls": 0,
        "cost_usd": 0.0,
    }


def run_trial(rnd: Round, job: dict[str, Any]) -> dict[str, Any]:
    """One trial with reserved budget: seed, run, grade, and delete the work directory."""
    task, trial, spec = job["task"], _blank(job), rnd.spec
    tag = f"{job['index']:03}-{job['phase']}-{job['arm']}-{task['id']}-{job['rep']}"
    trial_dir, scratch = rnd.work / tag, scratch_dir(tag)
    fixture, run_dir = trial_dir / "fixture", trial_dir / "run"
    cost = 0.0
    started = time.time()
    try:
        remove(trial_dir, scratch)
        run_dir.mkdir(parents=True)
        if not seed(task["seed"], rnd.round_dir, fixture, scratch):
            trial["end"] = "seed-failed"
            return trial
        cwd = fixture / task["cwd"]
        prompt = task["prompt"].replace("{fixture}", str(fixture))
        prompt = prompt.replace("{scratch}", str(scratch))
        argv, env = hc_replay_arms.launch(
            rnd.launcher, prompt, spec, rnd.arms[job["arm"]], run_dir, cwd, rnd.home, rnd.repo
        )  # fmt: skip
        stderr = run_dir / "stderr.log"
        stream, killed = _run_child(argv, env, cwd, spec["wall_seconds"], stderr)
        final = stream["final"]
        spent = final.get("total_cost_usd")
        # A killed run reports no cost: count it at its budget.
        priced = isinstance(spent, (int, float)) and not isinstance(spent, bool)
        cost = float(spent) if priced and not killed else spec["per_run_budget_usd"]
        end = "killed" if killed else str(final.get("subtype", "eof"))
        answer = str(final.get("result") or stream["text"])
        trial.update(
            end=end,
            complete=end == "success",
            ok=end == "success"
            and grade(task["grader"], rnd.round_dir, fixture, scratch, answer),
            blocks=stream["blocks"],
            hook_denies=_hook_denies(run_dir / "hooklog"),
            denied=stream["denied"],
            tool_calls=len(stream["tools"]),
            turns=final.get("num_turns"),
            manifest=manifest(stream["init"]),
        )
        if end != "success":
            # The reason of a lost run, without the home path.
            tail = stderr.read_text(errors="replace")[-ERROR_TAIL_CHARS:]
            trial["error"] = tail.replace(str(rnd.home), "~").strip()
        elif not trial["ok"]:
            # The end of a wrong answer shows a weak grader or a hard task.
            trial["answer"] = answer[-ERROR_TAIL_CHARS:].replace(str(rnd.home), "~")
        return trial
    finally:
        # The run directory holds copies of live settings. It never outlives the run.
        remove(trial_dir, scratch, session_scratch(fixture / task["cwd"]))
        trial.update(cost_usd=round(cost, 6), seconds=round(time.time() - started, 1))
        rnd.budget.settle(cost)


def run_trials(rnd: Round, jobs: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Start the jobs in order, at most `MAX_PARALLEL` at once, while the budget has room."""
    slots = threading.Semaphore(MAX_PARALLEL)

    def one(job: dict[str, Any]) -> dict[str, Any]:
        try:
            return run_trial(rnd, job)
        finally:
            slots.release()

    futures: list[Future[dict[str, Any]] | None] = []
    with ThreadPoolExecutor(MAX_PARALLEL) as pool:
        for job in jobs:
            slots.acquire()
            if rnd.budget.reserve():
                futures.append(pool.submit(one, job))
            else:
                slots.release()
                futures.append(None)
    return [f.result() if f else _blank(job) for f, job in zip(futures, jobs)]
