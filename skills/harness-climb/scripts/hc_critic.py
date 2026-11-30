"""The critic: scope, tag, leakage, and budget checks on one round's branch."""

from __future__ import annotations

import argparse
import json
import shlex
import subprocess
import tempfile
from functools import partial
from pathlib import Path
from typing import Any

import hc_git
import hc_policy
from hc_core import emit, read_json, repo_root, round_dir, state_root
from hc_denylist import load_denylist
from hc_ledger import append_note

DENYLIST_ENV = "HARNESS_CLIMB_TEST_DENYLIST"  # test-only: enables critic --denylist
STDERR_TAIL_CHARS = 2000
MAX_CRITIC_FAILURES = 3  # the first attempt plus two repairs


def _branch_violations(args: argparse.Namespace, repo: Path) -> list[dict[str, Any]]:
    expected = f"harness-climb/{args.thread}/r{args.round}"
    branch = hc_git.git_out(repo, "rev-parse", "--abbrev-ref", "HEAD")
    if branch == expected:
        return []
    return [
        {
            "check": "branch",
            "category": "branch-name",
            "expected": expected,
            "actual": branch,
        }
    ]


def _repo_vocabulary(repo: Path, base: str, keys: set[str]) -> set[str]:
    """The single-word keys that occur as a whole token in the tracked text of `base`.

    A word the repository already holds cannot leak. Any git failure returns
    no words, so every key stays on the denylist.
    """
    words = sorted(key for key in keys if " " not in key)
    if not words:
        return set()
    with tempfile.NamedTemporaryFile("w", suffix=".keys") as keyfile:
        keyfile.write("\n".join(words) + "\n")
        keyfile.flush()
        proc = subprocess.run(
            ["git", "-C", str(repo), "grep", "-I", "-h", "-o", "-i", "-w", "-F"]
            + ["-f", keyfile.name, base, "--"],
            capture_output=True,
            text=True,
            errors="replace",
            check=False,
        )
    if proc.returncode not in (0, 1):  # 1 means no match
        return set()
    return {line.casefold() for line in proc.stdout.splitlines()} & set(words)


def _diff(repo: Path, span: str) -> str:
    return hc_git.git_out(
        repo,
        "-c",
        "core.quotepath=false",
        "diff",
        "-U0",
        "--no-color",
        "--no-renames",
        span,
    )


def _base_ngrams(repo: Path, base: str, paths: list[str]) -> set[str]:
    """The prompt n-grams that the changed files held at the merge base.

    The repository is public, so text that a file already holds cannot leak.
    A file that the diff adds has no base text.
    """
    start = hc_git.git_out(repo, "merge-base", base, "HEAD")
    held: set[str] = set()
    for path in paths:
        shown = subprocess.run(
            ["git", "-C", str(repo), "show", f"{start}:{path}"],
            capture_output=True,
            text=True,
            errors="replace",
            check=False,
        )
        if shown.returncode == 0:
            held |= hc_policy.ngrams(shown.stdout)
    return held


def _leakage_violations(
    args: argparse.Namespace, repo: Path, span: str
) -> list[dict[str, Any]]:
    diff = _diff(repo, span)
    deny, notes = load_denylist(args.denylist, repo)
    if deny is None:
        return [{"check": "leakage", "category": "denylist-unavailable"}]
    if not args.denylist:
        deny["project"] -= _repo_vocabulary(repo, args.base, deny["project"])
    added = hc_policy.parse_added_lines(diff)
    held: set[str] = set()
    if hc_policy.TARGETS[args.target].base_text_exempt:
        held = _base_ngrams(repo, args.base, list(added))
    return notes + hc_policy.check_leakage(added, deny, held)


def _budget_violations(command: str, repo: Path) -> list[dict[str, Any]]:
    budget = subprocess.run(
        shlex.split(command),
        cwd=repo,
        capture_output=True,
        text=True,
        check=False,
    )
    if budget.returncode == 0:
        return []
    violation: dict[str, Any] = {
        "check": "budget",
        "category": "budget-exit",
        "exit": budget.returncode,
    }
    stderr = budget.stderr.strip()
    if stderr:
        violation["stderr"] = stderr[-STDERR_TAIL_CHARS:]
    return [violation]


def _identity_violations(
    repo: Path, base: str, target: hc_policy.Target
) -> list[dict[str, Any]]:
    """A target with an identity mark applies only to the repository that holds the mark."""
    if target.identity is None:
        return []
    name, marked = target.identity
    shown = hc_git.git(repo, "show", f"{base}:{name}", check=False)
    if shown.returncode == 0 and marked(shown.stdout):
        return []
    return [{"check": "target", "category": "target-mismatch", "target": target.name}]


def run_critic_checks(
    args: argparse.Namespace, repo: Path, tags: dict[str, Any]
) -> tuple[list[dict[str, Any]], list[str]]:
    target = hc_policy.TARGETS[args.target]
    violations = _branch_violations(args, repo)
    violations += _identity_violations(repo, args.base, target)
    span = f"{args.base}...HEAD"
    changed = hc_git.changed_files(repo, span)
    paths = [path for _, path in changed]
    if not paths:
        violations.append({"check": "diff", "category": "empty-diff"})
    listing = hc_git.git_out(repo, "ls-tree", "-d", "--name-only", args.base, "skills/")
    scope = hc_policy.check_scope(paths, hc_policy.local_skill_names(listing), target)
    violations += scope + hc_policy.check_tags(paths, tags, target)
    if target.support:
        start = hc_git.git_out(repo, "merge-base", args.base, "HEAD")
        added, removed = hc_policy.parse_changed_lines(_diff(repo, span))
        violations += hc_policy.support_violations(
            paths,
            tags,
            lambda path: (
                partial(hc_git.file_at, repo, start, path),
                partial(hc_git.file_at, repo, "HEAD", path),
            ),
            added,
            removed,
            target,
        )
    violations += [
        {"check": "scope", "category": "symlink", "path": path}
        for mode, path in changed
        if mode == "120000"
    ]
    violations += _leakage_violations(args, repo, span)
    budget = args.budget_cmd if args.budget_cmd is not None else target.budget_cmd
    if not scope and budget:
        violations += _budget_violations(budget, repo)
    return violations, paths


def _warnings(
    args: argparse.Namespace, repo: Path, paths: list[str], head: str
) -> list[str]:
    """The changes that the PR body must show: executable code and existing tests.

    The span ends at `head`, the commit that the pass record names.
    """
    target = hc_policy.TARGETS[args.target]
    warnings = hc_policy.executable_warnings(paths, target)
    if not target.tests:
        return warnings
    span = f"{args.base}...{head}"
    start = hc_git.git_out(repo, "merge-base", args.base, head)
    statuses = {path: status for _, status, path in hc_git.changed_entries(repo, span)}
    added, removed = hc_policy.parse_changed_lines(_diff(repo, span))
    return warnings + hc_policy.test_warnings(
        statuses, added, removed, target, partial(hc_git.file_at, repo, start)
    )


def _record_failure(
    args: argparse.Namespace,
    repo: Path,
    state: dict[str, Any],
    violations: list[dict[str, Any]],
) -> str:
    """Count the failure in `state`; the third one rejects the round. Returns the status."""
    state.update(failures=state["failures"] + 1, passed=False, violations=violations)
    if state["failures"] < MAX_CRITIC_FAILURES:
        return "fail"
    state["rejected"] = True
    append_note(
        repo,
        state_root(args, repo),
        args.thread,
        args.round,
        "rejected by critic",
        "rejected",
    )
    return "rejected"


def cmd_critic(args: argparse.Namespace) -> int:
    repo = repo_root(args.repo)
    rdir = round_dir(state_root(args, repo), args.thread, args.round)
    state_file = rdir / "critic.json"
    state = read_json(state_file, {"failures": 0})
    if state.get("rejected"):
        emit(
            {
                "status": "rejected",
                "attempt": state["failures"],
                "violations": state.get("violations", []),
            }
        )
        return 1
    tags = read_json(Path(args.tags) if args.tags else rdir / "tags.json", {})
    violations, paths = run_critic_checks(args, repo, tags)
    head = hc_git.git_out(repo, "rev-parse", "HEAD")
    rdir.mkdir(parents=True, exist_ok=True)
    if violations:
        status = _record_failure(args, repo, state, violations)
        state_file.write_text(json.dumps(state, indent=2))
        emit({"status": status, "attempt": state["failures"], "violations": violations})
        return 1
    components = sorted({hc_policy.tag_of(tags, p)[0] for p in paths})
    warnings = _warnings(args, repo, paths, head)
    state.update(passed=True, head=head, components=components, warnings=warnings)
    state_file.write_text(json.dumps(state, indent=2))
    emit(
        {
            "status": "pass",
            "attempt": state["failures"] + 1,
            "head": head,
            "violations": [],
            "warnings": warnings,
        }
    )
    return 0
