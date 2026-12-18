"""Gate files: the schema, the reader, the writer, and the validator."""

from __future__ import annotations

import hashlib
import json
import math
import re
import subprocess
from pathlib import Path
from typing import Any

import hc_git
from hc_stats import GUARD_COMPOSITE_VERSION

GATE_DIR = "harness-climb/gates"
GATE_DEFAULTS: dict[str, Any] = {
    "guard_composite_version": GUARD_COMPOSITE_VERSION,
    "min_sessions": 20,
    "soak_days": 7,
    "sync_grace_days": 2,
    "token_per_gain": 1.0,
    "direction": "lower",
}
DIRECTIONS = ("lower", "higher")
GATE_REQUIRED = ("thread", "round", "component")
LONE_READ_ID = "lone-read-turns"
_LONE_READ_PATH = "skills/harness-climb/metrics/lone-read-turns.sql"
_LONE_READ_BLOB = "b5c7c85000f9948d255a56f74348aee1ae416bdf"
_GATE_PATH = re.compile(rf"^{re.escape(GATE_DIR)}/(.+)-r(\d+)\.json$")
_SHA = re.compile(r"^[0-9a-f]{40}$")


def gate_path(thread: str, rnd: int) -> str:
    return f"{GATE_DIR}/{thread}-r{rnd}.json"


def parse_gate_path(path: str) -> tuple[str, int] | None:
    """The (thread, round) that a gate path names, or None. It inverts `gate_path`."""
    match = _GATE_PATH.match(path)
    return (match.group(1), int(match.group(2))) if match else None


def lone_read_reference() -> dict[str, str]:
    return {"id": LONE_READ_ID, "blob": _LONE_READ_BLOB}


def lone_read_sql(repo: Path, rev: str, *other_revs: str) -> str:
    """Only the reviewed regular file qualifies. Never read the checkout or a supplied path."""
    expected = f"100644 blob {_LONE_READ_BLOB}\t{_LONE_READ_PATH}\n"
    for commit in (rev, *other_revs):
        entry = hc_git.git(
            repo, "--no-replace-objects", "ls-tree", "--full-tree", "--end-of-options",
            f"{commit}^{{commit}}", "--", _LONE_READ_PATH, check=False,
        )  # fmt: skip
        if entry.returncode or entry.stdout != expected:
            raise ValueError("reviewed metric missing or changed in Git")

    # Hash the raw bytes before decoding: a replacement blob or newline conversion
    # must not turn a different query into the one we dry-run and evaluate.
    blob = subprocess.run(
        ["git", "-C", str(repo), "cat-file", "blob", _LONE_READ_BLOB],
        capture_output=True,
        check=False,
    )
    header = f"blob {len(blob.stdout)}\0".encode()
    if (
        blob.returncode
        or hashlib.sha1(header + blob.stdout).hexdigest() != _LONE_READ_BLOB
    ):
        raise ValueError("cannot verify reviewed metric bytes")
    return blob.stdout.decode("utf-8")


def normalize_gate(raw: dict[str, Any]) -> dict[str, Any]:
    missing = [k for k in GATE_REQUIRED if k not in raw]
    if missing:
        raise ValueError(f"gate file lacks {', '.join(missing)}")
    if "targeted_metric" in raw:
        # Dotfiles gates have neither target nor lab. No inline SQL or overrides.
        allowed = {*GATE_REQUIRED, *GATE_DEFAULTS, "targeted_metric", "intervention"}
        if raw.keys() - allowed or raw["targeted_metric"] != lone_read_reference():
            raise ValueError("invalid reviewed metric gate")
    elif not isinstance(raw.get("targeted_query"), str):
        raise ValueError("gate file lacks targeted_query or targeted_metric")
    gate = {**GATE_DEFAULTS, **raw}
    if gate["direction"] not in DIRECTIONS:
        raise ValueError("gate direction must be lower or higher")
    if not isinstance(gate["min_sessions"], int) or gate["min_sessions"] < 2:
        raise ValueError("gate min_sessions must be an integer of at least 2")
    for key in ("soak_days", "sync_grace_days", "token_per_gain"):
        value = gate[key]
        if (
            isinstance(value, bool)
            or not isinstance(value, (int, float))
            or not math.isfinite(value)
            or value < 0
        ):
            raise ValueError(f"gate {key} must be a finite non-negative number")
    if gate["soak_days"] <= 0:
        raise ValueError("gate soak_days must be positive")
    intervention = gate.get("intervention")
    if intervention is not None and (
        not isinstance(intervention, str) or not _SHA.match(intervention)
    ):
        raise ValueError("gate intervention must be a full 40-character commit sha")
    # Only a gate of another repository names its target; a dotfiles gate has no key.
    # The field gate checks the name against the policy, so a renamed tag gives a verdict.
    target = gate.get("target", "dotfiles")
    if not isinstance(target, str) or not target:
        raise ValueError("gate target must be the name of a repository")
    return gate


def _unique_fields(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    """Do not let JSON silently replace a gate or metric field with a later one."""
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise hc_git.GitError("duplicate gate or metric field")
    return fields


def read_gate_at(repo: str | Path, rev: str, path: str) -> dict[str, Any]:
    """Read a gate file from a commit tree, never from the working tree."""
    proc = hc_git.git(
        repo,
        "--no-replace-objects",
        "show",
        "--end-of-options",
        f"{rev}:{path}",
        check=False,
    )
    if proc.returncode != 0:
        raise hc_git.GitError(f"gate file {path} not found in {rev}")
    try:
        data = json.loads(proc.stdout, object_pairs_hook=_unique_fields)
    except json.JSONDecodeError as exc:
        raise hc_git.GitError(f"gate file {path} in {rev} is not JSON: {exc}") from exc
    if not isinstance(data, dict):
        raise hc_git.GitError(f"gate file {path} in {rev} is not an object")
    return data


def write_gate(repo: Path, gate: dict[str, Any]) -> str:
    """Write the gate file into the working tree. Returns its repo-relative path."""
    rel = gate_path(gate["thread"], gate["round"])
    target = repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(gate, indent=2, sort_keys=True) + "\n")
    return rel


def gate_merge(repo: str | Path, ref: str, gate_file: str) -> tuple[str, int] | None:
    """The first-parent commit on `ref` that added `gate_file`, with its commit time.

    A re-added gate file resolves to its newest add. Only history reachable from
    `ref` counts, so an unmerged branch commit never resolves.
    """
    log = hc_git.git_out(
        repo, "log", "--first-parent", "--diff-filter=A", "--format=%H %ct",
        "-n", "1", ref, "--", gate_file,
    )  # fmt: skip
    if not log.strip():
        return None
    sha, ctime = log.split()
    return sha, int(ctime)


def merged_gates(repo: str | Path, ref: str) -> dict[str, str]:
    """Each gate file that `ref` ever added, with its newest first-parent add commit.

    The list comes from history, so a reverted round still counts. The oldest add is first.
    """
    log = hc_git.git_out(
        repo, "log", "--first-parent", "--diff-filter=A", "--name-only",
        "--format=%x00%H", ref, "--", GATE_DIR,
    )  # fmt: skip
    newest: dict[str, str] = {}
    for block in log.split("\0")[1:]:
        commit, *paths = (line for line in block.splitlines() if line)
        for path in paths:
            if parse_gate_path(path):
                newest.setdefault(path, commit)
    return dict(reversed(newest.items()))
