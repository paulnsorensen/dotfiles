"""The deploy log of a target whose binary the host installs: builds, windows, confounders.

`dots sync` appends `<epoch> <commit>` to the log. The commit is the short
SHA that the installed binary reports. Every rule here refuses to guess: a
build that git cannot resolve stops the gate.
"""

from __future__ import annotations

import re
from collections.abc import Callable
from functools import partial
from pathlib import Path

import hc_git
import hc_policy

UNKNOWN = "unknown"  # the sync installed a build that reports no commit
DEPLOY_LINE = re.compile(rf"^(\d+) ([0-9a-f]{{7,40}}|{UNKNOWN})$")

Build = tuple[
    int, str | None
]  # (epoch, full commit sha or None when git cannot resolve it)


class UnknownBuild(Exception):
    """The log holds a build that git cannot resolve to one commit."""


def parse(text: str) -> list[tuple[int, str]]:
    """(epoch, sha as written) per well-formed log line. An unknown build keeps its line."""
    entries = []
    for line in text.splitlines():
        match = DEPLOY_LINE.match(line.strip())
        if match:
            entries.append((int(match.group(1)), match.group(2)))
    return entries


def resolve(repo: str | Path, entries: list[tuple[int, str]]) -> list[Build]:
    """Each entry with its full commit SHA. An unknown or ambiguous SHA resolves to None."""
    known: dict[str, str | None] = {UNKNOWN: None}
    for _, sha in entries:
        if sha not in known:
            probe = hc_git.git(
                repo, "rev-parse", "--verify", "--quiet", f"{sha}^{{commit}}",
                check=False,
            )  # fmt: skip
            known[sha] = probe.stdout.strip() if probe.returncode == 0 else None
    return [(epoch, known[sha]) for epoch, sha in entries]


def first_containing(
    repo: str | Path, commit: str, builds: list[Build]
) -> tuple[int, str] | None:
    """First build that has `commit` as an ancestor, or None.

    A build older than the commit cannot contain it. An unresolved build that
    comes before the first containing build raises `UnknownBuild`.
    """
    merged_at = hc_git.commit_time(repo, commit)
    holds: dict[str, bool] = {}
    for epoch, sha in builds:
        if epoch < merged_at - hc_git.CLOCK_SKEW_S:
            continue
        if sha is None:
            raise UnknownBuild
        if sha not in holds:
            holds[sha] = hc_git.is_ancestor(repo, commit, sha)
        if holds[sha]:
            return epoch, sha
    return None


def window_builds(
    builds: list[Build], start: float, end: float
) -> tuple[str | None, list[Build]]:
    """The build that ran at `start`, and the builds deployed after `start` and up to `end`.

    The first item is None when the log has no line at or before `start`.
    An unresolved build in either part raises `UnknownBuild`.
    """
    earlier = [build for build in builds if build[0] <= start]
    inside = [build for build in builds if start < build[0] <= end]
    if any(sha is None for _, sha in earlier[-1:] + inside):
        raise UnknownBuild
    return (earlier[-1][1] if earlier else None), inside


def own_commits(repo: str | Path, commit: str) -> set[str]:
    """The commits that `commit` brought in: itself and, for a merge, its merged side."""
    line = hc_git.git_out(repo, "rev-list", "--parents", "-n", "1", commit).split()
    if len(line) < 2:
        return {line[0]}
    return set(hc_git.git_out(repo, "rev-list", f"{line[1]}..{line[0]}").split())


def production_change(
    repo: str | Path, commit: str, path: str, target: hc_policy.Target
) -> bool:
    """True when `commit` changes deployed code in `path`, not only tests.

    A test file and a change wholly inside an in-source test module deploy nothing.
    """
    if target.is_test(path):
        return False
    if target.test_module is None:
        return True
    diff = hc_git.git_out(
        repo, "-c", "core.quotepath=false", "show", "--format=", "-U0", "--no-color",
        "--no-renames", commit, "--", path,
    )  # fmt: skip
    added, removed = hc_policy.parse_changed_lines(diff)
    return not hc_policy.only_tests(
        path,
        partial(hc_git.file_at, repo, f"{commit}^", path),
        partial(hc_git.file_at, repo, commit, path),
        added,
        removed,
        target,
    )


def confounders(
    repo: str | Path,
    baseline: str,
    deployed: list[str],
    own: set[str],
    changes_component: Callable[[str, str], bool],
) -> list[str]:
    """Commits, not in `own`, that change the component between `baseline` and a deployed build.

    `changes_component` takes a commit and one of its paths.
    The range is symmetric, so a rollback to an older build counts too.
    """
    found: dict[str, None] = {}
    for sha in dict.fromkeys(deployed):
        if sha == baseline:
            continue
        log = hc_git.git_out(
            repo, "-c", "core.quotepath=false", "log", "--no-merges", "--no-renames",
            "--name-only", "--format=%x00%H", f"{baseline}...{sha}",
        )  # fmt: skip
        for block in log.split("\0")[1:]:
            commit, *paths = (line for line in block.splitlines() if line)
            if commit in own or commit in found:
                continue
            if any(changes_component(commit, path) for path in paths):
                found[commit] = None
    return list(found)
