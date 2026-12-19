"""The append-only round ledger: lines, verdict checks, pending rounds, and the command."""

from __future__ import annotations

import argparse
import re
from pathlib import Path
from typing import Any

import hc_gate
import hc_git
import hc_policy
import hc_stats
from hc_core import InputError, emit, repo_root, state_root

LEDGER_KEYS = ("round", "change", "pr", "lab", "claude", "codex", "candidate", "merge")
LEDGER_VERDICTS = (*hc_stats.VERDICTS, "pending", "rejected", "n/a")
STOP_STREAK = 3
STOP_REASON = "diminishing-returns"
# Older freeze records have a reason but no completion flag.
_INCOMPLETE_FREEZES = (
    "freeze refused: session database unavailable:",
    "freeze refused: session database query failed; leakage denylist unavailable",
    "freeze refused: leakage denylist unavailable",
)
# The outcomes of the decision rule of a powered comparison. `blocked` is its accuracy guard.
COMPARISON_VERDICTS = ("costs-less", "parity", "costs-more", "inconclusive", "blocked")


def _clean(value: Any) -> str:
    return re.sub(r"\s+", " ", str(value).replace("|", "/")).strip()


def parse_ledger_line(line: str) -> dict[str, str]:
    return dict(part.split("=", 1) for part in line.split(" | ") if "=" in part)


def ledger_path(root: Path, thread: str) -> Path:
    return root / thread / "ledger.md"


def read_ledger(root: Path, thread: str) -> list[dict[str, str]]:
    """Every ledger line of the thread, parsed, in file order."""
    path = ledger_path(root, thread)
    if not path.is_file():
        return []
    return [parse_ledger_line(line) for line in path.read_text().splitlines()]


def verify_merge_tree(repo: Path, merge: str, thread: str, rnd: int) -> None:
    """A keep line must name a merge commit whose tree holds the edit and its gate file."""
    gate = hc_gate.gate_path(thread, rnd)
    if (
        hc_git.git(repo, "cat-file", "-e", f"{merge}:{gate}", check=False).returncode
        != 0
    ):
        raise InputError(f"merge {merge} does not hold {gate}")
    parents = hc_git.git_out(repo, "rev-list", "--parents", "-n", "1", merge).split()[
        1:
    ]
    base = [f"{merge}^1"] if parents else []
    names = hc_git.git_out(
        repo, "diff-tree", "--no-commit-id", "--name-only", "-r", "--root", *base, merge
    ).splitlines()
    if not [n for n in names if n and n != gate]:
        raise InputError(f"merge {merge} changes nothing besides {gate}")


def ledger_append(
    repo: Path,
    root: Path,
    thread: str,
    fields: dict[str, Any],
    *,
    evidence: dict[str, str] | None = None,
) -> dict[str, Any]:
    missing = [k for k in LEDGER_KEYS if fields.get(k) in (None, "")]
    if missing:
        raise InputError(f"ledger line lacks {', '.join(missing)}")
    for key in ("claude", "codex", "candidate"):
        if fields[key] not in LEDGER_VERDICTS:
            raise InputError(
                f"ledger {key} must be one of {', '.join(LEDGER_VERDICTS)}"
            )
    if fields["candidate"] in hc_stats.VERDICTS:
        expected = hc_stats.combine([fields["claude"], fields["codex"]])
        if fields["candidate"] != expected:
            raise InputError(
                f"ledger candidate {fields['candidate']} does not match the "
                f"harness verdicts, which combine to {expected}"
            )
    if fields["candidate"] in (hc_stats.KEEP, hc_stats.KEEP_CHEAPER):
        verify_merge_tree(repo, str(fields["merge"]), thread, int(fields["round"]))
    line = " | ".join(f"{k}={_clean(fields[k])}" for k in LEDGER_KEYS)
    for key, value in (evidence or {}).items():
        line += f" | {key}={_clean(value)}"
    return _append_line(root, thread, line)


def _append_line(root: Path, thread: str, line: str) -> dict[str, Any]:
    path = ledger_path(root, thread)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as fh:
        fh.write(line + "\n")
    return {"status": "appended", "ledger": str(path), "line": line}


def append_note(
    repo: Path,
    root: Path,
    thread: str,
    rnd: int,
    change: str,
    candidate: str,
    *,
    evidence: dict[str, str] | None = None,
) -> None:
    """Record a round that never reached the field gate."""
    fields = dict.fromkeys(("lab", "claude", "codex"), "n/a")
    fields.update(pr="none", merge="none", change=change, candidate=candidate)
    if candidate == "n/a" and change.startswith(_INCOMPLETE_FREEZES):
        evidence = {"complete": "false"}
    ledger_append(repo, root, thread, {**fields, "round": rnd}, evidence=evidence)


def pending_rounds(root: Path, thread: str) -> list[dict[str, str]]:
    """Rounds whose latest ledger line is `pending`. The ledger is append-only: the last line wins."""
    latest = latest_rounds(read_ledger(root, thread))
    return [
        fields
        for _, fields in sorted(latest.items())
        if fields.get("candidate") == "pending"
    ]


def measured_rounds(root: Path, thread: str) -> set[str]:
    """Round numbers, as written, that hold a field verdict in the ledger."""
    return {
        fields["round"]
        for fields in read_ledger(root, thread)
        if "round" in fields and fields.get("candidate") in hc_stats.VERDICTS
    }


def resolve_merge(repo: Path, main_ref: str, thread: str, rnd: int) -> str | None:
    """The first-parent commit on `main_ref` that brought the round's gate file in.

    Only history reachable from `main_ref` counts, so an unmerged branch commit never resolves.
    """
    added = hc_gate.gate_merge(repo, main_ref, hc_gate.gate_path(thread, rnd))
    return added[0] if added else None


def latest_rounds(rows: list[dict[str, str]]) -> dict[int, dict[str, str]]:
    """A transient freeze refusal is an audit record, not a completed round."""
    latest = {}
    for row in rows:
        if not row.get("round", "").isdigit():
            continue
        if row.get("candidate") == "n/a" and (
            row.get("complete") == "false"
            or row.get("change", "").startswith(_INCOMPLETE_FREEZES)
        ):
            continue
        latest[int(row["round"])] = row
    return latest


def _candidates(rows: list[dict[str, str]]) -> dict[int, str]:
    return {rnd: row.get("candidate", "") for rnd, row in latest_rounds(rows).items()}


def proposal_pause(rows: list[dict[str, str]], target: str) -> dict[str, Any] | None:
    """Pause proposals, not field checks, after three consecutive unshipped rounds."""
    if target != hc_policy.DOTFILES.name:
        return None
    latest = _candidates(rows)
    last = max(latest, default=0)
    first = last - STOP_STREAK + 1
    rounds = range(first, last + 1)
    if not all(latest.get(n) in ("n/a", "rejected") for n in rounds):
        return None
    if any(
        int(row["resume_after"]) >= first
        for row in rows
        if row.get("resume_after", "").isdigit()
    ):
        return None
    return {
        "status": "needs-human",
        "reason": "no-eligible-proposal",
        "rounds": [{"round": n, "candidate": latest[n]} for n in rounds],
    }


def resume(
    root: Path,
    thread: str,
    after: int,
    cleared: int | None = None,
    reason: str | None = None,
) -> dict[str, Any]:
    line = f"resume_after={after}"
    if cleared is not None:
        line += f" | round_cleared={cleared} | reason={reason}"
    return _append_line(root, thread, line)


def stop_check(
    root: Path, thread: str, target: str, rows: list[dict[str, str]]
) -> dict[str, Any]:
    """Only three field verdicts without a keep can write STOP."""
    latest = _candidates(rows)
    verdicts = [v for _, v in sorted(latest.items()) if v in hc_stats.VERDICTS]
    recent = verdicts[-STOP_STREAK:]
    keeps = (hc_stats.KEEP, hc_stats.KEEP_CHEAPER)
    if len(recent) < STOP_STREAK or any(v in keeps for v in recent):
        pause = proposal_pause(rows, target)
        return {"stop": False, **(pause or {"status": "ok"})}
    stop = root / thread / "STOP"
    stop.parent.mkdir(parents=True, exist_ok=True)
    stop.write_text(f"{STOP_REASON}\n")
    return {"status": "ok", "stop": True, "reason": STOP_REASON}


def comparison_append(
    repo: Path, root: Path, thread: str, verdict: str | None, commit: str | None
) -> dict[str, Any]:
    """Record the verdict of a powered comparison that a human ran on the build `commit`.

    The line has no `round` key, so no round reader counts it.
    """
    if verdict not in COMPARISON_VERDICTS:
        raise InputError(
            f"comparison --verdict must be one of {', '.join(COMPARISON_VERDICTS)}"
        )
    if not re.fullmatch(r"[0-9a-f]{7,40}", commit or ""):
        raise InputError(
            "comparison --commit must be a commit sha of 7 to 40 hex digits"
        )
    probe = hc_git.git(
        repo, "rev-parse", "--verify", "--quiet", f"{commit}^{{commit}}", check=False
    )
    if probe.returncode != 0:
        raise InputError(
            f"comparison --commit {commit} is not a commit of this repository"
        )
    line = f"comparison={verdict} | commit={probe.stdout.strip()}"
    return _append_line(root, thread, line)


def comparison_status(
    repo: Path, root: Path, main_ref: str, every: int | None
) -> dict[str, Any]:
    """Whether a powered comparison is due: `every` merged rounds have no recorded verdict.

    A merged round is a gate file that `main_ref` ever added, so a reverted
    round still counts. A comparison covers a round when its commit contains
    the round's merge commit. Every ledger under `root` counts, so the rounds
    of two threads share one comparison.
    """
    if every is None:
        return {"status": "ok", "due": False}
    compared = [
        fields["commit"]
        for ledger in sorted(root.glob("*/ledger.md"))
        for fields in map(parse_ledger_line, ledger.read_text().splitlines())
        if "comparison" in fields and "commit" in fields
    ]
    uncovered = [
        {"gate": name, "merge": merge}
        for name, merge in hc_gate.merged_gates(repo, main_ref).items()
        if not any(hc_git.is_ancestor(repo, merge, commit) for commit in compared)
    ]
    out: dict[str, Any] = {"status": "ok", "due": False, "every": every}
    if len(uncovered) >= every:
        gates = ", ".join(row["gate"] for row in uncovered)
        out.update(
            status="needs-human",
            due=True,
            reason=f"powered comparison due: {len(uncovered)} merged rounds have no recorded verdict ({gates})",
        )
    return {**out, "uncovered": uncovered}


def _pending_payload(
    repo: Path, root: Path, args: argparse.Namespace
) -> dict[str, Any]:
    rounds = []
    for fields in pending_rounds(root, args.thread):
        rnd = int(fields["round"])
        rounds.append(
            {
                "round": rnd,
                "change": fields.get("change", ""),
                "pr": fields.get("pr", ""),
                "lab": fields.get("lab", ""),
                "gate": hc_gate.gate_path(args.thread, rnd),
                "merge": resolve_merge(repo, args.main_ref, args.thread, rnd),
            }
        )
    return {"status": "ok", "pending": rounds}


def cmd_ledger(args: argparse.Namespace) -> int:
    repo = repo_root(args.repo)
    root = state_root(args, repo)
    if args.action == "tail":
        path = ledger_path(root, args.thread)
        lines = path.read_text().splitlines()[-args.last :] if path.is_file() else []
        emit({"status": "ok", "lines": lines})
        return 0
    if args.action == "pending":
        emit(_pending_payload(repo, root, args))
        return 0
    if args.action == "stop-check":
        status = stop_check(
            root, args.thread, args.target, read_ledger(root, args.thread)
        )
        emit(status)
        return 1 if status["status"] == "needs-human" else 0
    if args.action == "comparison-check":
        every = hc_policy.TARGETS[args.target].comparison_every
        status = comparison_status(repo, root, args.main_ref, every)
        emit(status)
        return 1 if status["due"] else 0
    try:
        if args.action == "resume":
            pause = proposal_pause(read_ledger(root, args.thread), args.target)
            if not pause or args.round != str(pause["rounds"][-1]["round"]):
                raise InputError("resume needs --round matching the last paused round")
            emit(resume(root, args.thread, int(args.round)))
            return 0
        if args.action == "comparison":
            emit(comparison_append(repo, root, args.thread, args.verdict, args.commit))
            return 0
        fields = {k: getattr(args, k) for k in LEDGER_KEYS}
        emit(ledger_append(repo, root, args.thread, fields))
    except (InputError, hc_git.GitError) as exc:
        emit({"status": "refused", "error": str(exc)})
        return 1
    return 0
