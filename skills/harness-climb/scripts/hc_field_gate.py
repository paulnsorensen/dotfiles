"""The field gate: a verdict for a merged round, read from its merge commit."""

from __future__ import annotations

import argparse
import json
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

import hc_deploy
import hc_gate
import hc_git
import hc_policy
import hc_stats
from hc_core import emit, repo_root
from hc_db import (
    RefreshFailed,
    SchemaOutdated,
    VersionUnavailable,
    load_rows,
    resolve_db,
)


def _both(reason: str, **extra: Any) -> dict[str, Any]:
    inconclusive = {"verdict": hc_stats.INCONCLUSIVE, "reason": reason}
    return {
        "harnesses": {h: dict(inconclusive) for h in hc_stats.HARNESSES},
        "candidate": hc_stats.INCONCLUSIVE,
        **extra,
    }


def _early_verdict(
    out: dict[str, Any],
    gate: dict[str, Any],
    sync: tuple[int, str] | None,
    grace_end: float,
    now: float,
    late: str = "sync-late",
) -> dict[str, Any] | None:
    """A verdict that timing alone settles, or None when the soak window is over."""
    if sync is None:
        if now <= grace_end:
            return {**out, "status": "not-due", "due": grace_end}
        return {**out, **_both(late)}
    after_start = float(sync[0])
    if after_start > grace_end:
        return {**out, **_both(late)}
    due = after_start + gate["soak_days"] * hc_stats.DAY
    if now < due:
        return {**out, "status": "not-due", "due": due}
    return None


def _deploy_verdict(
    out: dict[str, Any],
    gate: dict[str, Any],
    repo: Path,
    anchor: str,
    merge: str,
    history_text: str,
    now: float,
) -> tuple[dict[str, Any] | None, float]:
    """The verdict that the deploy log settles, or None with the start of the after window.

    The log names the build that the host ran. A build that git cannot
    resolve, a log that starts inside the before window, a build without the
    change, and another change to the same component each give `inconclusive`.
    """
    target = hc_policy.TARGETS[gate["target"]]
    builds = hc_deploy.resolve(repo, hc_deploy.parse(history_text))
    soak = gate["soak_days"] * hc_stats.DAY
    grace_end = (
        hc_git.commit_time(repo, anchor) + gate["sync_grace_days"] * hc_stats.DAY
    )
    try:
        sync = hc_deploy.first_containing(repo, anchor, builds)
    except hc_deploy.UnknownBuild:
        # A fetch can still resolve the build, so the grace decides when to give up.
        if now <= grace_end:
            return {**out, "status": "not-due", "due": grace_end}, 0.0
        return {**out, **_both("deploy-unknown")}, 0.0
    if sync is not None:
        out["sync"] = {"epoch": sync[0], "sha": sync[1]}
    early = _early_verdict(out, gate, sync, grace_end, now, late="deploy-late")
    if early is not None:
        return early, 0.0
    after_start = float(sync[0])
    try:
        baseline, inside = hc_deploy.window_builds(
            builds, after_start - soak, after_start + soak
        )
    except hc_deploy.UnknownBuild:
        return {**out, **_both("deploy-unknown")}, 0.0
    if baseline is None:
        return {**out, **_both("deploy-history-short")}, 0.0
    # Read every entry after the first containing one, in log order. Two
    # entries of one second have the same epoch, so the epoch cannot order them.
    position = builds.index((sync[0], sync[1]))
    later = {
        sha for epoch, sha in builds[position + 1 :] if epoch <= after_start + soak
    }
    if any(not hc_git.is_ancestor(repo, anchor, str(sha)) for sha in later):
        return {**out, **_both("deploy-regressed")}, 0.0
    own = hc_deploy.own_commits(repo, anchor) | hc_deploy.own_commits(repo, merge)
    others = hc_deploy.confounders(
        repo,
        baseline,
        [sha for _, sha in inside],
        own,
        lambda commit, path: (
            target.classify(path) == gate["component"]
            and hc_deploy.production_change(repo, commit, path, target)
        ),
    )
    if others:
        return {**out, **_both("confounded", confounders=others)}, 0.0
    return None, after_start


def _judge_rows(
    out: dict[str, Any],
    gate: dict[str, Any],
    query: str,
    rows: list[dict[str, Any]] | None,
    db: Callable[[], Path],
    after_start: float,
) -> dict[str, Any]:
    if rows is None:
        try:
            path = db()
        except RefreshFailed:
            return {**out, **_both("db-stale")}
        if not path.is_file():
            return {**out, "status": "no-db"}
        soak = gate["soak_days"] * hc_stats.DAY
        try:
            rows = load_rows(path, query, after_start - 2 * soak, after_start + soak)
        except VersionUnavailable:
            return {**out, **_both("version-unavailable")}
        except SchemaOutdated:
            return {**out, **_both("schema-outdated")}
    per = {
        h: hc_stats.evaluate_harness(h, gate, rows, after_start)
        for h in hc_stats.HARNESSES
    }
    candidate = hc_stats.combine(r["verdict"] for r in per.values())
    action = "open-revert-pr" if candidate == hc_stats.REVERT else out["action"]
    return {**out, "harnesses": per, "candidate": candidate, "action": action}


def _anchor(repo: Path, gate: dict[str, Any], merge: str) -> str:
    """The commit that the windows measure: the gate's intervention, else the merge.

    An intervention lets a gate measure a change that an earlier PR merged.
    It must be an ancestor of the merge commit.
    """
    intervention = gate.get("intervention")
    if intervention is None:
        return merge
    if not hc_git.is_ancestor(repo, intervention, merge):
        raise hc_git.GitError(
            f"gate intervention {intervention} is not an ancestor of {merge}"
        )
    return intervention


def field_gate(
    repo: Path,
    thread: str,
    rnd: int,
    merge: str,
    history_text: str,
    rows: list[dict[str, Any]] | Path | None,
    now: float,
    db: Callable[[], Path] = resolve_db,
    *,
    target_name: str = hc_policy.DOTFILES.name,
) -> dict[str, Any]:
    """Verdict dict. Reads settings from the merge commit and mutates nothing.

    `db` resolves the database only when the verdict needs rows.
    """
    gate = hc_gate.normalize_gate(
        hc_gate.read_gate_at(repo, merge, hc_gate.gate_path(thread, rnd))
    )
    if "targeted_metric" in gate:
        if (
            target_name != hc_policy.DOTFILES.name
            or gate["component"] not in hc_policy.DOTFILES.components
            or rows is not None
        ):
            raise ValueError("reviewed metric requires dotfiles and database rows")
        query = hc_gate.lone_read_sql(repo, merge)
    else:
        query = gate["targeted_query"].strip().rstrip(";")
        if isinstance(rows, Path):
            rows = json.loads(rows.read_text())
    out: dict[str, Any] = {
        "status": "ok",
        "thread": thread,
        "round": rnd,
        "merge": merge,
        "gate": gate,
        "action": "none",
    }
    if gate["guard_composite_version"] not in hc_stats.GUARD_COMPOSITE:
        return {**out, **_both("guard-version-unknown")}
    target = hc_policy.TARGETS.get(gate.get("target", hc_policy.DOTFILES.name))
    if target is None:
        return {**out, **_both("target-unknown")}
    anchor = _anchor(repo, gate, merge)
    if target.build_log:
        # The gate is a frozen record. A tag that the policy no longer has gives a verdict, not an error.
        if gate["component"] not in target.components:
            return {**out, **_both("component-unknown")}
        lab = gate.get("lab")
        if isinstance(lab, dict) and lab.get("override"):
            return {**out, **_both("lab-override")}
        settled, after_start = _deploy_verdict(
            out, gate, repo, anchor, merge, history_text, now
        )
        if settled is not None:
            return settled
        return _judge_rows(out, gate, query, rows, db, after_start)
    history = hc_git.parse_sync_history(history_text)
    sync = hc_git.first_sync_containing(repo, anchor, history)
    if sync is not None:
        out["sync"] = {"epoch": sync[0], "sha": sync[1]}
    grace = gate["sync_grace_days"] * hc_stats.DAY
    grace_end = hc_git.commit_time(repo, anchor) + grace
    early = _early_verdict(out, gate, sync, grace_end, now)
    if early is not None:
        return early
    after_start = float(sync[0])
    soak = gate["soak_days"] * hc_stats.DAY
    if hc_git.has_regressing_sync(
        repo, anchor, history, after_start, after_start + soak
    ):
        return {**out, **_both("sync-regressed")}
    return _judge_rows(out, gate, query, rows, db, after_start)


def _history_path(repo: Path, args: argparse.Namespace) -> Path:
    """The deploy log of the gate's target, unless `--history` names one."""
    if args.history:
        return Path(args.history)
    raw = hc_gate.read_gate_at(
        repo, args.merge, hc_gate.gate_path(args.thread, args.round)
    )
    named = raw.get("target", hc_policy.DOTFILES.name)
    target = hc_policy.TARGETS.get(named) if isinstance(named, str) else None
    return hc_git.default_history_path(name=(target or hc_policy.DOTFILES).deploy_log)


def cmd_field_gate(args: argparse.Namespace) -> int:
    repo = repo_root(args.repo)
    history = _history_path(repo, args)
    history_text = history.read_text() if history.is_file() else ""
    rows = Path(args.rows) if args.rows is not None else None
    now = args.now if args.now is not None else time.time()
    result = field_gate(
        repo,
        args.thread,
        args.round,
        args.merge,
        history_text,
        rows,
        now,
        resolve_db,
        target_name=args.target,
    )
    emit(result)
    return 0 if result["status"] in ("ok", "not-due") else 1
