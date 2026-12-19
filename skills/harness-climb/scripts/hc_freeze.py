"""The freeze: refuse or commit the gate file for a critic-approved round."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

import hc_gate
import hc_git
import hc_lab
import hc_policy
import hc_stats
from hc_core import (
    InputError,
    emit,
    read_json,
    repo_root,
    round_dir,
    state_root,
)
from hc_db import DbError, duck, resolve_db
from hc_denylist import load_denylist
from hc_ledger import append_note, comparison_status, measured_rounds

LAB_ENV = "HARNESS_CLIMB_TEST_LAB"  # test-only: enables freeze --lab-cmd


def touched_skills(repo: Path, base: str) -> set[str]:
    """Names of the skills that the diff from `base` to HEAD touches."""
    names = set()
    for _, path in hc_git.changed_files(repo, f"{base}...HEAD"):
        parts = path.split("/")
        if parts[0] == "skills" and len(parts) > 2:
            names.add(parts[1])
    return names


def has_contract(repo: Path, base: str, names: set[str]) -> bool:
    """True when any touched skill has `evals/autoimprove.json` at `base`."""
    return any(
        hc_git.git(
            repo,
            "cat-file",
            "-e",
            f"{base}:skills/{name}/evals/autoimprove.json",
            check=False,
        ).returncode
        == 0
        for name in names
    )


def leakage_problem(text: str, repo: Path, what: str = "targeted query") -> str | None:
    """Why `text` cannot go to the public repo, or None. It never echoes the text."""
    try:
        deny, _ = load_denylist(None, repo)
    except DbError as exc:
        return f"session database unavailable: {exc}"
    except InputError:
        return "session database query failed; leakage denylist unavailable"
    if deny is None:
        return "leakage denylist unavailable"
    added = {what: list(enumerate(text.splitlines(), 1))}
    hits = hc_policy.check_leakage(added, deny)
    if not hits:
        return None
    return f"{what} leaks denylisted text: " + ", ".join(
        sorted({hit["category"] for hit in hits})
    )


def query_problem(query: str) -> str | None:
    """Why the targeted query cannot freeze, or None. It dry-runs against the session database."""
    if ";" in query:
        return "targeted query must not contain ';'"
    try:
        duck(
            resolve_db(),
            f"SELECT harness, sessionId, value FROM ({query}) AS q LIMIT 0",
        )
    except DbError as exc:
        return f"session database unavailable: {exc}"
    except InputError as exc:
        return f"targeted query failed the dry run on harness, sessionId, value: {exc}"
    return None


def lab_result(component: str, contract: bool, verdict: str | None) -> dict[str, str]:
    if component == "skill" and contract:
        if verdict != "promote":
            raise InputError(f"autoimprove verdict {verdict!r} is not promote")
        return {"verdict": "promote"}
    reason = "no-contract" if component == "skill" else "isolation-preflight"
    return {"verdict": "held", "reason": reason}


def in_flight(
    repo: Path, root: Path, base: str, component: str, thread: str, rnd: int
) -> list[str]:
    """Merged gate files of this component that have no field verdict yet."""
    names = hc_git.git_out(
        repo, "ls-tree", "-r", "--name-only", base, "--", hc_gate.GATE_DIR
    ).splitlines()
    measured: dict[str, set[str]] = {}
    pending = []
    for name in names:
        parsed = hc_gate.parse_gate_path(name)
        if not parsed or parsed == (thread, rnd):
            continue
        gate_thread, gate_round = parsed[0], str(parsed[1])
        if gate_thread not in measured:
            measured[gate_thread] = measured_rounds(root, gate_thread)
        gate = hc_gate.read_gate_at(repo, base, name)
        if (
            gate.get("component") == component
            and gate_round not in measured[gate_thread]
        ):
            pending.append(name)
    return pending


def _refusal(
    args: argparse.Namespace, repo: Path, root: Path, target: hc_policy.Target
) -> tuple[str | None, dict[str, str]]:
    """Return a refusal and its evidence, or None and the lab result.

    A target with its own lab gets an empty lab here; `_target_lab` runs it later.
    """
    if args.targeted_metric is not None and (
        target != hc_policy.DOTFILES or args.replay_cmd is not None or args.lab_cmd
    ):
        return "the reviewed metric requires dotfiles and accepts no commands", {}
    state = read_json(round_dir(root, args.thread, args.round) / "critic.json", {})
    if not state.get("passed") or state.get("head") != hc_git.git_out(
        repo, "rev-parse", "HEAD"
    ):
        return "no passing critic verdict for this HEAD", {}
    if state.get("components") != [args.component]:
        return (
            f"critic tags {state.get('components')} do not match component {args.component}",
            {},
        )
    pending = in_flight(repo, root, args.base, args.component, args.thread, args.round)
    if pending:
        return (
            f"component {args.component} has a merged unmeasured candidate: {', '.join(pending)}",
            {
                "blocker": "in-flight",
                "component": args.component,
                "gates": ",".join(pending),
            },
        )
    due = comparison_status(repo, root, args.base, target.comparison_every)
    if due["due"]:
        return f"needs-human: {due['reason']}", {}
    if target.lab:
        if args.component in target.replay_components and not args.replay_cmd:
            return (
                f"component {args.component} changes tool output; the lab needs --replay-cmd",
                {},
            )
        return None, {}
    names = touched_skills(repo, args.base)
    if args.component == "skill" and len(names) > 1:
        return (
            f"a skill round must touch one skill, not {len(names)}: {', '.join(sorted(names))}",
            {},
        )
    contract = has_contract(repo, args.base, names)
    try:
        return None, lab_result(args.component, contract, args.autoimprove_verdict)
    except InputError as exc:
        return str(exc), {}


def _replays(args: argparse.Namespace, target: hc_policy.Target) -> bool:
    return bool(target.lab) and args.component in target.replay_components


def _target_lab(
    args: argparse.Namespace, repo: Path, root: Path, target: hc_policy.Target
) -> dict[str, Any]:
    """Run the target's lab checks, and replay for a component that changes tool output.

    The caller writes the replay command, so the lab records it in `commands`
    and the gate file shows it to the reviewer. A test override of a check is
    recorded in `override`. The full result goes to `lab.json` in the round state.
    """
    checks = dict(target.lab)
    overridden = []
    for override in args.lab_cmd or []:
        name, _, command = override.partition("=")
        checks[name] = command
        overridden.append(name)
    if _replays(args, target):
        checks[hc_lab.REPLAY] = args.replay_cmd
    lab = hc_lab.run_lab(repo, list(checks.items()))
    if _replays(args, target):
        lab["commands"] = {hc_lab.REPLAY: args.replay_cmd}
    if overridden:
        lab["override"] = sorted(overridden)
    rdir = round_dir(root, args.thread, args.round)
    rdir.mkdir(parents=True, exist_ok=True)
    (rdir / "lab.json").write_text(json.dumps(lab, indent=2))
    return lab


def _measurement(
    args: argparse.Namespace, repo: Path
) -> tuple[dict[str, Any], str | None]:
    """Return only public gate fields and a refusal reason, never the resolved metric SQL."""
    if args.targeted_metric is not None:
        try:
            query = hc_gate.lone_read_sql(repo, args.base, "HEAD")
        except ValueError as exc:
            return {}, str(exc)
        return {"targeted_metric": hc_gate.lone_read_reference()}, query_problem(query)

    query = (
        Path(args.targeted_query_file).read_text()
        if args.targeted_query_file
        else args.targeted_query
    ).strip()
    if not query:
        raise InputError("freeze needs a targeted query")
    problem = leakage_problem(query, repo) or query_problem(query)
    return {"targeted_query": query}, problem


def _gate_from_args(
    args: argparse.Namespace, measurement: dict[str, Any], lab: dict[str, Any]
) -> dict[str, Any]:
    gate = {
        "thread": args.thread,
        "round": args.round,
        "component": args.component,
        **measurement,
        "direction": args.direction,
        "guard_composite_version": hc_stats.GUARD_COMPOSITE_VERSION,
        "min_sessions": args.min_sessions,
        "soak_days": args.soak_days,
        "sync_grace_days": args.sync_grace_days,
        "token_per_gain": args.token_per_gain,
    }
    if args.target != hc_policy.DOTFILES.name:
        # A dotfiles gate keeps its old keys. Another target names itself.
        gate["target"] = args.target
    if "checks" in lab:
        # A lab that freeze ran: exit codes, the caller-written commands, and any override.
        record = {
            "verdict": lab["verdict"],
            "checks": {check["name"]: check["exit"] for check in lab["checks"]},
        }
        record.update({k: lab[k] for k in ("commands", "override") if k in lab})
        gate["lab"] = record
    return hc_gate.normalize_gate(gate)


def cmd_freeze(args: argparse.Namespace) -> int:
    repo = repo_root(args.repo)
    root = state_root(args, repo)
    target = hc_policy.TARGETS[args.target]
    refusal, details = _refusal(args, repo, root, target)
    lab = {} if refusal else details
    evidence = details if refusal else None
    measurement: dict[str, Any] = {}
    if not refusal:
        measurement, refusal = _measurement(args, repo)
    if not refusal and _replays(args, target):
        # The gate file shows the replay command, so it gets the same leakage check.
        refusal = leakage_problem(args.replay_cmd, repo, "replay command")
    if not refusal and target.lab:
        lab = _target_lab(args, repo, root, target)
        if lab["verdict"] != "pass":
            refusal = hc_lab.failure(lab)
    if refusal:
        append_note(
            repo,
            root,
            args.thread,
            args.round,
            f"freeze refused: {refusal}",
            "n/a",
            evidence=evidence,
        )
        out: dict[str, Any] = {"status": "refused", "reason": refusal}
        if target.lab and lab:
            out["lab"] = lab
        emit(out)
        return 1
    gate = _gate_from_args(args, measurement, lab)
    rel = hc_gate.write_gate(repo, gate)
    hc_git.git(repo, "add", "--", rel)
    message = f"chore(harness-climb): freeze gate {args.thread}-r{args.round}"
    hc_git.git(repo, "commit", "-m", message, "--", rel)
    commit = hc_git.git_out(repo, "rev-parse", "HEAD")
    emit(
        {
            "status": "frozen",
            "gate_file": rel,
            "commit": commit,
            "lab": lab,
            "gate": gate,
        }
    )
    return 0
