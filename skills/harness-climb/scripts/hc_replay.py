"""The replay round: fresh headless sessions with and without one harness change.

The caller writes one round directory with a spec file and its task files.
The runner proves the graders, freezes the inputs, runs the base arm, then
runs both arms interleaved. It decides by task family with the rule in the
spec, and it appends one record to `<state>/<thread>/replay.jsonl`.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import random
import re
import subprocess
import tarfile
import tempfile
from pathlib import Path
from typing import Any

import hc_critic
import hc_git
import hc_policy
import hc_replay_arms
import hc_replay_run
from hc_core import InputError, emit, read_json, repo_root, state_root
from hc_db import DbError
from hc_denylist import load_denylist

LAUNCHER_ENV = "HARNESS_CLIMB_TEST_LAUNCHER"  # test-only: enables replay --launcher
RECORD_NAME = "replay.jsonl"
MAX_ROUND_FILES = 50
MAX_PUBLIC_BYTES = 2_000_000
MAX_BUDGET_USD = 10_000
MAX_WALL_SECONDS = 86_400
MAX_REVISIT_DAYS = 3650
EPS = 1e-9
LOST_TRIALS = "lost-trials"
FINDINGS = ("adopt", "reject", "inconclusive", "saturated", "not-reproduced", "unrun")
# Each metric scores one started trial as 1 (good) or 0. The best rate is 1.
METRICS = {
    "hook-block-free": lambda t: (
        t["complete"] and not (t["blocks"] or t["hook_denies"])
    ),
    "answer-correct": lambda t: t["ok"],
}
REQUIRED = ("id", "claim", "component", "model", "effort", "repeats", "budget_usd")
REQUIRED += ("tasks", "arms", "metric", "rule")
DEFAULTS: dict[str, Any] = {
    "baseline_repeats": None,  # the value of `repeats`
    "per_run_budget_usd": 0.5,
    "wall_seconds": 240,
    "mcp_servers": None,  # the live servers
    "disallowed_tools": [],
    "seed": None,
    "cwd": ".",
}
RULE_DEFAULTS = {"worse_margin": 0.0, "guard_margin": 0.0, "ceiling": 0.9}
RULE_DEFAULTS["revisit_days"] = 90
TASK_KEYS = {"id", "family", "prompt", "seed", "cwd", "grader", "reference"}


# --- spec --------------------------------------------------------------------


def _argv(value: Any, what: str) -> list[str]:
    if (
        not isinstance(value, list)
        or not value
        or not all(isinstance(v, str) for v in value)
    ):
        raise InputError(f"{what} must be a command: a list of strings")
    return value


def _task(raw: Any, spec: dict[str, Any]) -> dict[str, Any]:
    if not isinstance(raw, dict) or set(raw) - TASK_KEYS:
        raise InputError(f"a task allows only {', '.join(sorted(TASK_KEYS))}")
    task = {"seed": spec["seed"], "cwd": spec["cwd"], **raw}
    for key in ("id", "family", "prompt", "reference", "cwd"):
        if not isinstance(task.get(key), str) or not task[key].strip():
            raise InputError(f"a task needs a text value for {key}")
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", task["id"]):
        raise InputError("a task id must match ^[a-z0-9][a-z0-9-]*$")
    if Path(task["cwd"]).is_absolute() or ".." in Path(task["cwd"]).parts:
        raise InputError("a task cwd must stay inside the fixture")
    _argv(task["seed"], f"the seed of task {task['id']}")
    _argv(task.get("grader"), f"the grader of task {task['id']}")
    return task


def _number(
    value: Any, what: str, low: float, high: float, *, above: bool = False
) -> None:
    """A real number in the range. NaN and infinity are outside every range."""
    real = isinstance(value, (int, float)) and not isinstance(value, bool)
    if not real or not low <= value <= high or (above and value == low):
        start = "above" if above else "from"
        raise InputError(f"{what} must be a number {start} {low} to {high}")


def load_spec(path: Path) -> dict[str, Any]:
    """The spec with defaults. Every unknown key is an error, so a typo cannot hide a default."""
    raw = json.loads(path.read_text())
    if not isinstance(raw, dict):
        raise InputError("the spec must be an object")
    unknown = set(raw) - set(REQUIRED) - set(DEFAULTS)
    missing = [key for key in REQUIRED if key not in raw]
    if unknown or missing:
        raise InputError(
            f"spec keys: unknown {sorted(unknown) or 'none'}, missing {missing or 'none'}"
        )
    spec = {**DEFAULTS, **raw}
    if spec["baseline_repeats"] is None:
        spec["baseline_repeats"] = spec["repeats"]
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", str(spec["id"])):
        raise InputError("the spec id must match ^[a-z0-9][a-z0-9-]*$")
    for key in ("claim", "component", "model", "effort"):
        if not isinstance(spec[key], str) or not spec[key].strip():
            raise InputError(f"the spec needs a text value for {key}")
    for key in ("repeats", "baseline_repeats"):
        if (
            not isinstance(spec[key], int)
            or isinstance(spec[key], bool)
            or spec[key] < 1
        ):
            raise InputError(f"{key} must be a positive integer")
    for key in ("budget_usd", "per_run_budget_usd"):
        _number(spec[key], key, 0, MAX_BUDGET_USD, above=True)
    _number(spec["wall_seconds"], "wall_seconds", 0, MAX_WALL_SECONDS, above=True)
    if spec["metric"] not in METRICS:
        raise InputError(f"metric must be one of {', '.join(METRICS)}")
    for key in ("mcp_servers", "disallowed_tools"):
        names = spec[key]
        optional = key == "mcp_servers" and names is None
        if not optional and not (
            isinstance(names, list) and all(isinstance(n, str) for n in names)
        ):
            raise InputError(f"{key} must be a list of names")
    rule = spec["rule"]
    if not isinstance(rule, dict) or set(rule) - {
        "min_families_improved",
        *RULE_DEFAULTS,
    }:
        raise InputError(
            "rule allows min_families_improved and " + ", ".join(RULE_DEFAULTS)
        )
    need = rule.get("min_families_improved")
    if not isinstance(need, int) or isinstance(need, bool) or need < 1:
        raise InputError("rule needs a positive integer min_families_improved")
    spec["rule"] = {**RULE_DEFAULTS, **rule}
    for key in ("worse_margin", "guard_margin", "ceiling"):
        _number(spec["rule"][key], key, 0, 1)
    days = spec["rule"]["revisit_days"]
    _number(days, "revisit_days", 1, MAX_REVISIT_DAYS)
    if not isinstance(days, int):
        raise InputError("revisit_days must be a positive integer")
    if not isinstance(spec["tasks"], list) or not spec["tasks"]:
        raise InputError("the spec needs at least one task")
    spec["tasks"] = [_task(raw_task, spec) for raw_task in spec["tasks"]]
    ids = [task["id"] for task in spec["tasks"]]
    if len(set(ids)) != len(ids):
        raise InputError("task ids must be unique")
    families = len({task["family"] for task in spec["tasks"]})
    if need > families:
        raise InputError(
            f"min_families_improved is above the {families} families of the tasks"
        )
    return spec


def round_files(round_dir: Path) -> dict[str, bytes]:
    """Every file of the round directory. The freeze and the leak check cover all of them."""
    paths = sorted(
        p for p in round_dir.rglob("*") if p.is_file() and "__pycache__" not in p.parts
    )
    if len(paths) > MAX_ROUND_FILES:
        raise InputError(
            "a round needs its own directory: too many files beside the spec"
        )
    return {p.relative_to(round_dir).as_posix(): p.read_bytes() for p in paths}


def freeze_hash(files: dict[str, bytes]) -> str:
    """One hash over the spec and the task files: tasks, graders, arms and rule."""
    digest = hashlib.sha256()
    for name, data in sorted(files.items()):
        digest.update(f"{name}\0{hashlib.sha256(data).hexdigest()}\n".encode())
    return digest.hexdigest()


# --- checks before any model call ----------------------------------------------


def _public_ngrams(repo: Path, ref: str, wanted: set[str]) -> set[str]:
    """The wanted n-grams that a file on `ref` already holds. Public text cannot leak.

    Any Git failure returns what was read up to it, so the rest stays on the denylist.
    """
    held: set[str] = set()
    if not wanted:
        return held
    archive = ["git", "-C", str(repo), "archive", "--format=tar", ref]
    with subprocess.Popen(
        archive, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
    ) as proc:
        try:
            with tarfile.open(fileobj=proc.stdout, mode="r|") as tar:
                for member in tar:
                    blob = tar.extractfile(member) if member.isfile() else None
                    if blob is not None and member.size <= MAX_PUBLIC_BYTES:
                        text = blob.read().decode(errors="replace")
                        held |= hc_policy.ngrams(text) & wanted
        except (tarfile.TarError, OSError):
            proc.kill()
    return held


def leak_violations(
    args: argparse.Namespace, repo: Path, files: dict[str, bytes]
) -> list[dict[str, Any]]:
    """Run the leakage denylist over every line of the round. A violation never holds text."""
    try:
        deny, notes = load_denylist(args.denylist, repo)
    except DbError:
        deny, notes = None, []
    if deny is None:
        return [{"check": "leakage", "category": "denylist-unavailable"}]
    main = hc_git.resolve_main(repo, "origin/main")
    if not args.denylist:
        deny["project"] -= hc_critic._repo_vocabulary(repo, main, deny["project"])
    texts = {name: data.decode(errors="replace") for name, data in files.items()}
    # A task file is code, and common code lines also occur in pasted prompts.
    hits = {gram for text in texts.values() for gram in hc_policy.ngrams(text)}
    held = _public_ngrams(repo, main, hits & deny["prompt"])
    lines = {
        name: list(enumerate(text.splitlines(), 1)) for name, text in texts.items()
    }
    return notes + hc_policy.check_leakage(lines, deny, held)


def _proof_problem(
    task: dict[str, Any], round_dir: Path, fixture: Path, scratch: Path
) -> str | None:
    if not hc_replay_run.seed(task["seed"], round_dir, fixture, scratch):
        return "seed-failed"
    if not (fixture / task["cwd"]).is_dir():
        return "cwd-missing"
    args = (task["grader"], round_dir, fixture, scratch)
    untouched, _ = hc_replay_run.grade(*args, "")
    if untouched != "wrong":
        return "seed-passes" if untouched == "correct" else hc_replay_run.GRADER_ERROR
    answered, _ = hc_replay_run.grade(*args, task["reference"])
    if answered != "correct":
        return "reference-fails" if answered == "wrong" else hc_replay_run.GRADER_ERROR
    return None


def grader_proof(
    spec: dict[str, Any], round_dir: Path, work: Path
) -> list[dict[str, str]]:
    """For each task: the untouched seed must fail and the reference answer must pass."""
    problems = []
    for task in spec["tasks"]:
        tag = f"proof-{task['id']}"
        fixture, scratch = work / tag, hc_replay_run.scratch_dir(f"{work.name}-{tag}")
        hc_replay_run.remove(fixture, scratch)
        try:
            problem = _proof_problem(task, round_dir, fixture, scratch)
            if problem:
                problems.append({"task": task["id"], "problem": problem})
        finally:
            hc_replay_run.remove(fixture, scratch)
    return problems


def harness_version(launcher: Path) -> str:
    """The version that `claude --version` prints through the launcher."""
    env = hc_replay_arms.child_env(os.environ, Path(os.devnull))
    shown = subprocess.run(
        [str(launcher), "--version"],
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )
    match = re.search(r"\d+\.\d+\.\d+\S*", shown.stdout)
    if shown.returncode or not match:
        raise InputError("the launcher did not print a harness version")
    return match.group(0)


# --- measurement and decision ---------------------------------------------------


def _lost(trial: dict[str, Any]) -> bool:
    """A trial that started and did not give a graded result."""
    return trial["end"] != hc_replay_run.UNRUN and not trial["complete"]


def family_rates(trials: list[dict[str, Any]], metric: str) -> dict[str, float]:
    """The rate of each family over its started trials. An incomplete trial scores 0."""
    scores: dict[str, list[int]] = {}
    for trial in trials:
        if trial["end"] != hc_replay_run.UNRUN:
            scores.setdefault(trial["family"], []).append(
                int(bool(METRICS[metric](trial)))
            )
    return {family: round(sum(s) / len(s), 4) for family, s in sorted(scores.items())}


def lost_counts(trials: list[dict[str, Any]]) -> dict[str, int]:
    """The count of lost trials of each family with a started trial."""
    counts: dict[str, int] = {}
    for trial in trials:
        if trial["end"] != hc_replay_run.UNRUN:
            family = trial["family"]
            counts[family] = counts.get(family, 0) + _lost(trial)
    return dict(sorted(counts.items()))


def failing_families(trials: list[dict[str, Any]], metric: str) -> set[str]:
    """The families where a complete trial shows the failure. A lost run proves nothing."""
    return {t["family"] for t in trials if t["complete"] and not METRICS[metric](t)}


def baseline_stop(
    rule: dict[str, Any],
    rates: dict[str, float],
    failing: set[str],
    lost: set[str] = frozenset(),
) -> str | None:
    """`saturated`, `not-reproduced` or `lost-trials` from the base arm alone, else None."""
    if rates and sum(rates.values()) / len(rates) >= rule["ceiling"] - EPS:
        return "saturated"
    need = rule["min_families_improved"]
    if len(failing) < need:
        return LOST_TRIALS if len(failing | lost) >= need else "not-reproduced"
    return None


def guard(trials: list[dict[str, Any]]) -> dict[str, int]:
    """Correct answers of the started trials. A grader error judges no answer."""
    skip = (hc_replay_run.UNRUN, hc_replay_run.GRADER_ERROR)
    graded = [t for t in trials if t["end"] not in skip]
    return {"correct": sum(t["ok"] for t in graded), "trials": len(graded)}


def _paired(trials: list[dict[str, Any]], metric: str) -> dict[str, Any]:
    """The family rates and the guard counts of the paired trials."""
    by_side = {s: [t for t in trials if t["arm"] == s] for s in ("base", "candidate")}
    rates = {side: family_rates(rows, metric) for side, rows in by_side.items()}
    return {
        "families": {
            family: {s: rates[s][family] for s in rates if family in rates[s]}
            for family in sorted({t["family"] for t in trials})
        },
        "guard": {side: guard(rows) for side, rows in by_side.items()},
    }


def _assume(trials: list[dict[str, Any]], side: str) -> list[dict[str, Any]]:
    """The trials if each lost trial of `side` had passed.

    A grader error of the other arm then counts as a wrong answer in the guard.
    """
    passed = {"end": "success", "complete": True, "ok": True}
    passed.update(blocks=0, hook_denies=0)
    out = []
    for trial in trials:
        if trial["arm"] == side and _lost(trial):
            trial = {**trial, **passed}
        elif trial["end"] == hc_replay_run.GRADER_ERROR:
            trial = {**trial, "end": "assumed-wrong"}
        out.append(trial)
    return out


def _verdict(rule: dict[str, Any], measured: dict[str, Any]) -> dict[str, Any]:
    families = measured["families"]
    improved = sorted(
        f for f, m in families.items() if m["candidate"] - m["base"] > EPS
    )
    worse = sorted(
        f
        for f, m in families.items()
        if m["base"] - m["candidate"] > rule["worse_margin"] + EPS
    )
    correct = {
        side: g["correct"] / g["trials"] if g["trials"] else 0.0
        for side, g in measured["guard"].items()
    }
    need = rule["min_families_improved"]
    if correct["candidate"] < correct["base"] - rule["guard_margin"] - EPS:
        finding, reason = "reject", "guard: correct answers fell beyond the margin"
    elif len(improved) >= need and not worse:
        finding, reason = "adopt", f"{len(improved)} families improved, none worse"
    elif len(worse) >= need and not improved:
        finding, reason = "reject", f"{len(worse)} families worse, none improved"
    elif not improved and not worse:
        finding, reason = "inconclusive", "no detected difference"
    else:
        finding = "inconclusive"
        reason = f"{len(improved)} families improved, {len(worse)} worse; the rule needs {need}"
    return {"finding": finding, "reason": reason, "improved": improved, "worse": worse}


def _stopped(finding: str, reason: str) -> dict[str, Any]:
    """A decision that compares no family."""
    return {"finding": finding, "reason": reason, "improved": [], "worse": []}


def decide(
    rule: dict[str, Any],
    measured: dict[str, Any],
    unrun: int,
    layers_match: bool,
    doubts: dict[str, dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Apply the frozen rule to the family rates. Trials repeat tasks, so the unit is the family.

    `doubts` holds, for `adopt` and for `reject`, the numbers if the lost trials
    had gone against that finding. The finding must hold on them too.
    """
    if unrun:
        return _stopped("unrun", f"the budget cap left {unrun} trials unrun")
    verdict = _verdict(rule, measured)
    finding = verdict["finding"]
    if not layers_match:
        verdict.update(finding="inconclusive", reason="layers-differ")
    elif (
        doubts
        and finding in doubts
        and _verdict(rule, doubts[finding])["finding"] != finding
    ):
        verdict.update(finding="inconclusive", reason=LOST_TRIALS)
    return verdict


def _layers_broken(trials: list[dict[str, Any]]) -> bool:
    """A failed server, a complete trial with no version, or two different manifests.

    A trial that never reached its session has no manifest or no version. It is
    lost, and it is not a difference of layers.
    """
    ran = [trial for trial in trials if "manifest" in trial]
    seen = [t["manifest"] for t in ran]
    return (
        any(m["mcp_failed"] for m in seen)
        or any(t["complete"] and not t["manifest"]["version"] for t in ran)
        or len({json.dumps(m, sort_keys=True) for m in seen if m["version"]}) > 1
    )


def _layers(
    trials: list[dict[str, Any]], spec: dict[str, Any], launcher: Path, override: bool
) -> dict[str, Any]:
    """What the sessions loaded, and whether every trial of both arms loaded the same."""
    broken = _layers_broken(trials)
    seen = [trial.pop("manifest") for trial in trials if "manifest" in trial]
    failed = sorted({name for m in seen for name in m["mcp_failed"]})
    distinct = {json.dumps(m, sort_keys=True) for m in seen if m["version"]}
    first = json.loads(min(distinct)) if distinct else {}
    first = json.loads(min(distinct)) if distinct else {}
    return {
        "launcher": "override" if override else launcher.name,
        "settings": ["claudeMdExcludes", "disableClaudeAiConnectors"],
        "global_doc": "live",
        "hooks": "live",
        "mcp_servers": first.get("mcp_servers", []),
        "mcp_failed": failed,
        "strict_mcp": spec["mcp_servers"] is not None,
        "disallowed_tools": spec["disallowed_tools"],
        "permission_mode": first.get("permission_mode"),
        "tools": len(first.get("tools", [])),
        "agents": len(first.get("agents", [])),
        "skills": len(first.get("skills", [])),
        "match": bool(distinct) and not broken,
    }


# --- command ------------------------------------------------------------------


def _refuse(reason: str, **detail: Any) -> int:
    emit({"status": "refused", "reason": reason, **detail})
    return 1


def _jobs(
    spec: dict[str, Any], phase: str, sides: tuple[str, ...], reps: int
) -> list[dict[str, Any]]:
    return [
        {"phase": phase, "arm": side, "task": task, "rep": rep}
        for rep in range(reps)
        for task in spec["tasks"]
        for side in sides
    ]


def _run_round(
    rnd: hc_replay_run.Round, digest: str
) -> tuple[
    list[dict[str, Any]], dict[str, Any], dict[str, Any] | None, int, dict[str, Any]
]:
    """Baseline first, then both arms interleaved.

    Returns the trials, the measured numbers, the decision of a baseline stop,
    the count of paired trials that the budget cap left unrun, and the numbers
    that each finding must also hold on when trials are lost.
    """
    spec, rule, metric = rnd.spec, rnd.spec["rule"], rnd.spec["metric"]
    jobs = _jobs(spec, "baseline", ("base",), spec["baseline_repeats"])
    paired = _jobs(spec, "paired", ("base", "candidate"), spec["repeats"])
    # The order is fixed by the frozen inputs, so nobody can choose it after a result.
    random.Random(digest).shuffle(paired)
    for index, job in enumerate(jobs + paired):
        job["index"] = index
    trials = hc_replay_run.run_trials(rnd, jobs)
    lost = lost_counts(trials)
    measured: dict[str, Any] = {
        "metric": metric,
        "baseline": family_rates(trials, metric),
        "lost": {"baseline": lost},
    }
    measured.update(families={}, guard={"base": guard(trials)})
    unrun = sum(t["end"] == hc_replay_run.UNRUN for t in trials)
    stop = None
    if not unrun:
        # Broken layers void the round, so stop before the paired arms spend.
        stop = (
            "layers-differ"
            if _layers_broken(trials)
            else baseline_stop(
                rule,
                measured["baseline"],
                failing_families(trials, metric),
                {family for family, count in lost.items() if count},
            )
        )
    if unrun or stop:
        finding = stop or "unrun"
        reasons = {
            "saturated": "the base arm already meets the ceiling",
            "not-reproduced": "the base arm does not show the failure in enough families",
            "layers-differ": "layers-differ",
            LOST_TRIALS: LOST_TRIALS,
            "unrun": f"the budget cap left {unrun} baseline trials unrun",
        }
        reason = reasons[finding]
        if finding in ("layers-differ", LOST_TRIALS):
            finding = "inconclusive"
        return trials, measured, _stopped(finding, reason), 0, {}
    pairs = hc_replay_run.run_trials(rnd, paired)
    measured.update(_paired(pairs, metric))
    for side in ("base", "candidate"):
        measured["lost"][side] = lost_counts([t for t in pairs if t["arm"] == side])
    doubts = {
        "adopt": _paired(_assume(pairs, "base"), metric),
        "reject": _paired(_assume(pairs, "candidate"), metric),
    }
    unrun = sum(t["end"] == hc_replay_run.UNRUN for t in pairs)
    return trials + pairs, measured, None, unrun, doubts


def _head(repo: Path) -> str | None:
    head = hc_git.git(repo, "rev-parse", "HEAD", check=False)
    return head.stdout.strip() if head.returncode == 0 else None


def _conditions(
    rnd: hc_replay_run.Round, version: str, digest: str, commit: str | None
) -> dict[str, Any]:
    """The identity of the round and the conditions of its trials."""
    spec = rnd.spec
    sides = {}
    for side, arm in rnd.arms.items():
        sides[side] = {
            "lever": arm["lever"],
            "sha256": hashlib.sha256(arm["content"].encode()).hexdigest(),
        }
        if arm["lever"] != "append":
            sides[side]["op"] = arm["op"]
        if arm["name"]:
            sides[side]["name"] = arm["name"]
        if arm.get("neutral"):
            sides[side]["neutral"] = True
    return {
        "claim": spec["claim"],
        "component": spec["component"],
        **sides,
        "commit": commit,
        "freeze_hash": digest,
        "harness": "claude-code",
        "harness_version": version,
        "model": spec["model"],
        "effort": spec["effort"],
    }


def _validity(
    spec: dict[str, Any], version: str, now: datetime.datetime
) -> dict[str, Any]:
    """Where the finding holds, and what makes it expire."""
    due = now + datetime.timedelta(days=spec["rule"]["revisit_days"])
    return {
        "scope": {
            "harness": "claude-code",
            "harness_version": version,
            "model": spec["model"],
            "effort": spec["effort"],
            "tasks": "short synthetic tasks, one-shot prompts",
        },
        "revisit": {
            "when_model_is_not": spec["model"],
            "when_harness_minor_is_not": ".".join(version.split(".")[:2]),
            "when_base_rate_reaches": spec["rule"]["ceiling"],
            "on_or_after": due.date().isoformat(),
        },
    }


def _freeze(freeze_file: Path, frozen: dict[str, Any]) -> dict[str, Any]:
    """The stored freeze, or `frozen` after it is stored. The first writer wins."""
    stored = read_json(freeze_file, None)
    if stored is not None:
        return stored
    freeze_file.parent.mkdir(parents=True, exist_ok=True)
    handle, temp = tempfile.mkstemp(dir=freeze_file.parent, prefix=".freeze-")
    try:
        with os.fdopen(handle, "w") as out:
            out.write(json.dumps(frozen, indent=2) + "\n")
        os.chmod(temp, 0o644)
        # A link is atomic, and unlike a rename it never replaces another freeze.
        os.link(temp, freeze_file)
    except FileExistsError:
        return read_json(freeze_file, {})
    finally:
        os.unlink(temp)
    return frozen


def _round_unchanged(round_dir: Path, digest: str) -> bool:
    """The seeds and graders run from the live round directory. Check it again."""
    try:
        return freeze_hash(round_files(round_dir)) == digest
    except (OSError, InputError):
        return False


def cmd_replay(args: argparse.Namespace) -> int:
    repo = repo_root(args.repo)
    thread_dir = state_root(args, repo) / args.thread
    spec_path = Path(args.spec).resolve()
    round_dir = spec_path.parent
    files = round_files(round_dir)
    spec = load_spec(spec_path)
    arms = hc_replay_arms.resolve_arms(spec["arms"], round_dir, files)
    work_root = thread_dir / "replay-work"
    if hc_replay_arms.below_scratch(work_root):
        return _refuse("scratch-cwd", work=str(work_root))
    violations = leak_violations(args, repo, files)
    if violations:
        return _refuse("leakage", violations=violations)
    work_root.mkdir(parents=True, exist_ok=True)
    # Each run has its own directory, so two runs never delete each other's files.
    work = Path(tempfile.mkdtemp(dir=work_root))
    try:
        return _replay(args, repo, thread_dir, round_dir, spec, arms, files, work)
    finally:
        hc_replay_run.remove(work)


def _replay(
    args: argparse.Namespace,
    repo: Path,
    thread_dir: Path,
    round_dir: Path,
    spec: dict[str, Any],
    arms: dict[str, dict[str, Any]],
    files: dict[str, bytes],
    work: Path,
) -> int:
    problems = grader_proof(spec, round_dir, work)
    if problems:
        return _refuse("grader-proof", tasks=problems)
    digest = freeze_hash(files)
    # A seed or grader that writes here would void the round after it was paid for.
    if not _round_unchanged(round_dir, digest):
        return _refuse("round-changed")
    now = datetime.datetime.now(datetime.UTC)
    frozen = _freeze(
        thread_dir / "replay" / f"{spec['id']}.json",
        {
            "id": spec["id"],
            "freeze_hash": digest,
            "date": now.isoformat(timespec="seconds"),
        },
    )
    if frozen.get("freeze_hash") != digest:
        return _refuse(
            "freeze-mismatch", frozen=frozen.get("freeze_hash"), current=digest
        )
    if args.freeze:
        emit({"status": "frozen", "id": spec["id"], "freeze_hash": digest})
        return 0
    launcher = Path(args.launcher or repo / "bin" / "dotsclaude").resolve()
    if not os.access(launcher, os.X_OK):
        raise InputError(f"no launcher at {launcher}")
    version = harness_version(launcher)
    hc_replay_arms.snapshot(arms, spec["mcp_servers"], Path.home(), repo)
    commit = _head(repo)
    budget = hc_replay_run.Budget(spec["budget_usd"], spec["per_run_budget_usd"])
    rnd = hc_replay_run.Round(
        spec, arms, round_dir, work, launcher, Path.home(), repo, budget
    )
    trials, measured, decision, unrun, doubts = _run_round(rnd, digest)
    layers = _layers(trials, spec, launcher, bool(args.launcher))
    if decision is None:
        decision = decide(spec["rule"], measured, unrun, layers["match"], doubts)
    if decision["finding"] != "unrun" and not _round_unchanged(round_dir, digest):
        decision = _stopped("inconclusive", "round-changed")
    record = {
        "id": spec["id"],
        "date": now.isoformat(timespec="seconds"),
        **_conditions(rnd, version, digest, commit),
        "layers": layers,
        "families": sorted({task["family"] for task in spec["tasks"]}),
        "trials": trials,
        "cost_usd": round(budget.spent, 4),
        "measured": measured,
        "decision": {**decision, "rule": spec["rule"]},
        **_validity(spec, version, now),
    }
    record_file = thread_dir / RECORD_NAME
    with record_file.open("a") as handle:
        handle.write(json.dumps(record, sort_keys=True) + "\n")
    emit(
        {
            "status": "recorded",
            "finding": decision["finding"],
            "reason": decision["reason"],
            "record": str(record_file),
            "freeze_hash": digest,
            "cost_usd": record["cost_usd"],
            "measured": measured,
        }
    )
    return 1 if decision["finding"] == "unrun" else 0
