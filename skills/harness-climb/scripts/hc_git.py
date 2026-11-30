"""Git and sync-history helpers for harness-climb."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path

SYNC_LINE = re.compile(r"^(\d+) ([0-9a-f]{40})( dirty)?$")
CLOCK_SKEW_S = 300


class GitError(RuntimeError):
    """A git command failed or returned unusable output."""


def git(
    repo: str | Path, *args: str, check: bool = True
) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        check=False,
    )
    if check and proc.returncode != 0:
        raise GitError(
            f"git {' '.join(args)}: {proc.stderr.strip() or proc.returncode}"
        )
    return proc


def git_out(repo: str | Path, *args: str) -> str:
    return git(repo, *args).stdout.strip()


def resolve_main(repo: str | Path, main_ref: str) -> str:
    """`main_ref` when it resolves to a commit, else the local `main` branch."""
    for candidate in (main_ref, "main"):
        probe = git(
            repo, "rev-parse", "--verify", "--quiet", f"{candidate}^{{commit}}",
            check=False,
        )  # fmt: skip
        if probe.returncode == 0:
            return candidate
    raise GitError(f"main ref {main_ref} not found; fetch full history")


def changed_entries(repo: str | Path, span: str) -> list[tuple[str, str, str]]:
    """(new mode, status letter, path) per changed file. NUL-separated output keeps paths unquoted."""
    out = git(repo, "diff", "--raw", "-z", "--no-renames", span).stdout
    fields = out.split("\0")
    entries = []
    for meta, path in zip(fields[0::2], fields[1::2], strict=False):
        parts = meta.split()
        entries.append((parts[1], parts[4][:1], path))
    return entries


def changed_files(repo: str | Path, span: str) -> list[tuple[str, str]]:
    """(new mode, path) per changed file."""
    return [(mode, path) for mode, _, path in changed_entries(repo, span)]


def file_at(repo: str | Path, rev: str, path: str) -> str:
    """The text of `path` at `rev`. A read that fails raises `GitError`.

    Read only a side that the diff changes: an empty text would hide the failure.
    """
    shown = subprocess.run(
        ["git", "-C", str(repo), "show", f"{rev}:{path}"],
        capture_output=True,
        text=True,
        errors="replace",
        check=False,
    )
    if shown.returncode != 0:
        raise GitError(
            f"git show {rev}:{path}: {shown.stderr.strip() or shown.returncode}"
        )
    return shown.stdout


def file_at_or_none(repo: str | Path, rev: str, path: str) -> str | None:
    """The text of `path` at `rev`, or None when the revision has no such file.

    A revision that does not exist, such as the parent of a root commit, has no
    file. A read of a file that the revision lists still raises `GitError`.
    """
    probe = git(
        repo, "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}", check=False
    )
    if probe.returncode != 0:
        return None
    listed = git_out(repo, "ls-tree", "--name-only", rev, "--", path)
    return file_at(repo, rev, path) if listed else None


def commit_time(repo: str | Path, rev: str) -> int:
    return int(git_out(repo, "show", "-s", "--format=%ct", rev))


def is_ancestor(repo: str | Path, ancestor: str, descendant: str) -> bool:
    """True only when git proves ancestry; an unknown commit counts as False."""
    return (
        git(
            repo, "merge-base", "--is-ancestor", ancestor, descendant, check=False
        ).returncode
        == 0
    )


def default_history_path(
    env: dict[str, str] | None = None, name: str = "sync-history.log"
) -> Path:
    """A deploy log in the dotfiles state directory. `dots sync` writes each one."""
    env = os.environ if env is None else env
    state = env.get("DOTFILES_STATE_DIR") or str(
        Path(env.get("HOME", "~")).expanduser() / ".local/state/dotfiles"
    )
    return Path(state) / name


def parse_sync_history(text: str) -> list[tuple[int, str, bool]]:
    """(epoch, sha, dirty) per log line. A dirty line deployed uncommitted changes."""
    entries = []
    for line in text.splitlines():
        match = SYNC_LINE.match(line.strip())
        if match:
            entries.append((int(match.group(1)), match.group(2), bool(match.group(3))))
    return entries


def first_sync_containing(
    repo: str | Path, merge: str, history: list[tuple[int, str, bool]]
) -> tuple[int, str] | None:
    """First clean history line whose sha has the merge commit as an ancestor.

    A dirty line is skipped: its working tree can differ from the sha.

    A sync older than the merge commit cannot contain it, and each sha needs one check.
    The time skip allows `CLOCK_SKEW_S` of clock skew between the merge and the sync.
    """
    merge_sha = git_out(repo, "rev-parse", "--verify", f"{merge}^{{commit}}")
    merged_at = commit_time(repo, merge_sha)
    checked: set[str] = set()
    for epoch, sha, dirty in history:
        if dirty or epoch < merged_at - CLOCK_SKEW_S or sha in checked:
            continue
        checked.add(sha)
        if is_ancestor(repo, merge_sha, sha):
            return epoch, sha
    return None


def has_regressing_sync(
    repo: str | Path,
    merge: str,
    history: list[tuple[int, str, bool]],
    start: float,
    end: float,
) -> bool:
    """True when a sync after `start` and up to `end` deploys a sha without the merge.

    The log is shared by every clone and worktree, so such a line means a deploy dropped the change.
    Dirty lines count here, because they still deploy.
    """
    merge_sha = git_out(repo, "rev-parse", "--verify", f"{merge}^{{commit}}")
    return any(
        not is_ancestor(repo, merge_sha, sha)
        for epoch, sha, _dirty in history
        if start < epoch <= end
    )
