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
from collections.abc import Callable, Iterable
from concurrent.futures import Future, ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import hc_replay_arms

MAX_PARALLEL = 4
SEED_TIMEOUT_S = 120
GRADE_TIMEOUT_S = 60
KILL_GRACE_S = 5  # the time between SIGTERM and SIGKILL of a stopped session
DENIED = re.compile(r"permission|denied by|classifier|not allowed", re.IGNORECASE)
UNRUN = "unrun"
GRADER_ERROR = "grader-error"
FAILED_MCP = ("failed", "needs-auth")  # `pending` can still connect later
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
    """The init event, the result events, and the counts of one stream-json run."""
    out: dict[str, Any] = {"init": {}, "results": [], "text": "", "tools": []}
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
            out["results"].append(event)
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


def answer_text(stream: dict[str, Any]) -> str:
    """The text of every turn in order. A background task can start a turn after the answer."""
    texts: list[str] = []
    for event in stream["results"]:
        for item in [*(event.get("earlier_results") or []), event]:
            text = item.get("result") if isinstance(item, dict) else item
            if text:
                texts.append(str(text))
    return "\n".join(texts) or stream["text"]


def _failed_servers(init: dict[str, Any]) -> list[str]:
    servers = init.get("mcp_servers") or []
    failed = {
        str(s.get("name"))
        for s in servers
        if isinstance(s, dict) and s.get("status") in FAILED_MCP
    }
    for error in init.get("mcp_server_errors") or []:
        failed.add(str(error.get("name") if isinstance(error, dict) else error))
    return sorted(failed)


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
        "mcp_failed": _failed_servers(init),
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
) -> tuple[str, str]:
    """Run the grader with the answer on stdin. Returns the outcome and its stderr.

    Exit 0 is `correct` and exit 1 is `wrong`. All else is `error`: another exit,
    a timeout, a launch failure, and an exit 1 that a Python traceback explains.
    """
    try:
        done = subprocess.run(
            argv,
            cwd=round_dir,
            env=_fixture_env(fixture, scratch),
            input=answer.encode(errors="replace"),
            capture_output=True,
            timeout=GRADE_TIMEOUT_S,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return "error", f"{type(exc).__name__}: {exc}"
    stderr = done.stderr.decode(errors="replace")
    crashed = done.returncode == 1 and "Traceback (most recent call last)" in stderr
    if done.returncode not in (0, 1) or crashed:
        return "error", stderr
    return ("correct" if done.returncode == 0 else "wrong"), stderr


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


def _signal_group(pgid: int, sig: int) -> None:
    try:
        os.killpg(pgid, sig)
    except OSError:
        pass  # The group ended before the signal.


def _run_child(
    argv: list[str],
    env: dict[str, str],
    cwd: Path,
    wall: float,
    stderr: Path,
    on_start: Callable[[], None],
) -> tuple[dict[str, Any], bool, int]:
    """Run one child in its own process group. Stop the group at the wall-clock limit.

    Claude Code starts Bash commands in their own sessions, which a group signal
    does not reach. It ends them on SIGTERM, so SIGTERM comes first.
    """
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
            errors="replace",
            start_new_session=True,
        ) as child,
    ):
        on_start()

        def stop() -> None:
            killed.append(True)
            _signal_group(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=KILL_GRACE_S)
            except subprocess.TimeoutExpired:
                pass  # The group ignored SIGTERM. SIGKILL follows.
            _signal_group(child.pid, signal.SIGKILL)

        timer = threading.Timer(wall, stop)
        timer.start()
        try:
            assert child.stdout is not None
            stream = read_stream(child.stdout)
            child.wait()
        finally:
            timer.cancel()
            timer.join()
            if child.poll() is None:
                stop()
    return stream, bool(killed), child.returncode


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


def _short(text: str, home: Path) -> str:
    """The end of a text for the record, without the home path."""
    return text.replace(str(home), "~")[-ERROR_TAIL_CHARS:].strip()


def run_trial(rnd: Round, job: dict[str, Any]) -> dict[str, Any]:
    """One trial with reserved budget: seed, run, grade, and delete the work directory.

    A failure of one trial makes that trial lost. It never discards the round.
    """
    task, trial, spec = job["task"], _blank(job), rnd.spec
    # The session sees these paths, so they must not name the arm.
    tag = f"{job['index']:03}"
    trial_dir, scratch = rnd.work / tag, scratch_dir(f"{rnd.work.name}-{tag}")
    fixture, run_dir = trial_dir / "fixture", trial_dir / "run"
    cost = 0.0
    started = time.time()

    def charge() -> None:
        nonlocal cost
        cost = spec["per_run_budget_usd"]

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
            rnd.launcher, prompt, spec, rnd.arms[job["arm"]], run_dir, cwd, rnd.home
        )
        stderr = run_dir / "stderr.log"
        stream, killed, code = _run_child(
            argv, env, cwd, spec["wall_seconds"], stderr, charge
        )
        results = stream["results"]
        final = results[-1] if results else {}
        spent = final.get("total_cost_usd")
        # A killed run reports no cost: it stays at its budget.
        priced = isinstance(spent, (int, float)) and not isinstance(spent, bool)
        if priced and not killed:
            cost = float(spent)
        end = "killed" if killed else str(final.get("subtype", "eof"))
        # An API error, such as a failed sign-in, still has the subtype `success`.
        if end == "success" and (code or any(r.get("is_error") for r in results)):
            end = "api-error"
        answer = answer_text(stream)
        trial.update(
            blocks=stream["blocks"],
            denied=stream["denied"],
            tool_calls=len(stream["tools"]),
            turns=final.get("num_turns"),
            manifest=manifest(stream["init"]),
            hook_denies=_hook_denies(run_dir / "hooklog"),
        )
        if end != "success":
            text = answer if end == "api-error" else ""
            text = text or stderr.read_text(errors="replace")
            trial.update(end=end, error=_short(text, rnd.home))
            return trial
        outcome, detail = grade(task["grader"], rnd.round_dir, fixture, scratch, answer)
        if outcome == "error":
            trial.update(end=GRADER_ERROR, error=_short(detail, rnd.home))
            return trial
        trial.update(end=end, complete=True, ok=outcome == "correct")
        if not trial["ok"]:
            # The end of a wrong answer shows a weak grader or a hard task.
            trial["answer"] = _short(answer, rnd.home)
        return trial
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        detail = f"{type(exc).__name__}: {exc}"
        trial.update(end="launch-failed", error=_short(detail, rnd.home))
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
