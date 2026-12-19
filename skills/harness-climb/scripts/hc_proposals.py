"""The unattended proposal decision. Only the pre-measurement check can resume work."""

from __future__ import annotations

import argparse
import re
from collections import Counter
from pathlib import Path
from typing import Any

import hc_freeze
import hc_gate
import hc_git
import hc_ledger
import hc_policy
import hc_stats
from hc_core import InputError, emit, read_json, repo_root, round_dir, state_root

ACTIONS = ("proposal-check", "blocked")
BLOCKERS = ("privacy", "scope", "in-flight", "unmeasured", "unchanged", "no-eligible")


def _scope_cleared(repo: Path, base: str, record: Any) -> bool:
    """Recheck only pure scope failures. A mixed refusal needs separate evidence."""
    if not isinstance(record, dict) or record.get("passed") is not False:
        return False
    violations = record.get("violations")
    if not isinstance(violations, list) or not violations:
        return False
    paths, mismatches = set(), set()
    for item in violations:
        if not isinstance(item, dict):
            return False
        path = item.get("path")
        if not isinstance(path, str) or not path or ".." in path.split("/"):
            return False
        match item.get("check"), item.get("category"):
            case "scope", "outside-allowlist" | "vendored":
                paths.add(path)
            case "tag", "tag-mismatch":
                mismatches.add(path)
            case _:
                return False
    if not paths or not mismatches <= paths:
        return False
    listing = hc_git.git_out(repo, "ls-tree", "-d", "--name-only", base, "skills/")
    if hc_policy.check_scope(paths, hc_policy.local_skill_names(listing)):
        return False
    # The formerly excluded paths must fit one component, not just separate rounds.
    target = hc_policy.DOTFILES
    components = {target.classify(path) for path in paths if not target.is_test(path)}
    return len(components) == 1 and None not in components


def _cleared(
    repo: Path, root: Path, thread: str, base: str, row: dict[str, str]
) -> str | None:
    rnd = int(row["round"])
    if row.get("blocker") == "in-flight" and row.get("gates"):
        component = row.get("component")
        if component not in hc_policy.DOTFILES.components:
            return None
        for name in row["gates"].split(","):
            gate = hc_gate.parse_gate_path(name)
            if not gate or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", gate[0]):
                return None
            if str(gate[1]) not in hc_ledger.measured_rounds(root, gate[0]):
                return None
        if not hc_freeze.in_flight(repo, root, base, component, thread, rnd):
            return "field-check-complete"
    if row.get("blocker") not in (None, "scope"):
        return None
    if row.get("change", "").startswith("freeze refused:"):
        return None
    record = read_json(round_dir(root, thread, rnd) / "critic.json", {})
    if _scope_cleared(repo, base, record):
        return "scope-cleared"
    return None


def _record_block(
    args: argparse.Namespace,
    repo: Path,
    root: Path,
    rnd: int,
) -> None:
    if args.round != str(rnd) or not args.blocker:
        raise InputError("blocked needs the next --round and a --blocker")
    evidence = {"blocker": args.blocker}
    if args.blocker == "in-flight" and args.component:
        pending = hc_freeze.in_flight(
            repo, root, args.main_ref, args.component, args.thread, rnd
        )
        if pending:
            evidence.update(component=args.component, gates=",".join(pending))
    hc_ledger.append_note(
        repo,
        root,
        args.thread,
        rnd,
        f"no eligible proposal: {args.blocker}",
        "n/a",
        evidence=evidence,
    )


def _decision(args: argparse.Namespace) -> dict[str, Any]:
    if args.target != hc_policy.DOTFILES.name:
        raise InputError("the scheduled proposal check requires dotfiles")
    repo = repo_root(args.repo)
    root = state_root(args, repo)
    thread = args.thread
    rows = hc_ledger.read_ledger(root, thread)
    latest = hc_ledger.latest_rounds(rows)
    if any(
        n < 1 or row.get("candidate") not in hc_ledger.LEDGER_VERDICTS
        for n, row in latest.items()
    ):
        raise InputError("invalid round or candidate in the ledger")
    status = hc_ledger.stop_check(root, thread, args.target, rows)
    if status["stop"]:
        return status
    next_round = max(latest, default=0) + 1
    if args.action == "blocked":
        if status["status"] != "ok":
            raise InputError("cannot record a round while proposals are paused")
        _record_block(args, repo, root, next_round)
        rows = hc_ledger.read_ledger(root, thread)
        latest = hc_ledger.latest_rounds(rows)
        status = hc_ledger.stop_check(root, thread, args.target, rows)
    elif status.get("reason") == "no-eligible-proposal":
        for item in status["rounds"]:
            rnd = item["round"]
            reason = _cleared(repo, root, thread, args.main_ref, latest[rnd])
            if reason:
                after = next_round - 1
                hc_ledger.resume(root, thread, after, rnd, reason)
                status = {
                    "status": "ok",
                    "stop": False,
                    "resumed": {"after": after, "round": rnd, "reason": reason},
                }
                break
    counts = Counter(row["candidate"] for row in latest.values())
    return {
        **status,
        "next_round": max(latest, default=0) + 1,
        "outcomes": {
            "rounds": len(latest),
            "kept": counts[hc_stats.KEEP] + counts[hc_stats.KEEP_CHEAPER],
            "inconclusive": counts[hc_stats.INCONCLUSIVE],
            "reverted": counts[hc_stats.REVERT],
            "pending": counts["pending"],
            "blocked": counts["n/a"] + counts["rejected"],
        },
    }


def cmd_proposals(args: argparse.Namespace) -> int:
    try:
        result = _decision(args)
    except InputError as exc:
        emit({"status": "refused", "error": str(exc)})
        return 1
    emit(result)
    return 1 if result["status"] == "needs-human" else 0
