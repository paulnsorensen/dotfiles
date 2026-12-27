#!/usr/bin/env python3
"""Deterministic steps of the harness-climb loop. Every subcommand prints JSON.

The skill (SKILL.md) drives one round per invocation. This script holds the
checks that must not depend on model judgment. They are analysis validation,
the critic, the freeze, the field gate, the ledger, and the soak hold.
Stdlib only; the duckdb CLI runs through subprocess.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

import hc_critic
import hc_field_gate
import hc_freeze
import hc_gate
import hc_git
import hc_ledger
import hc_policy
import hc_proposals
import hc_replay
import hc_runlog
import hc_stats
import soak_check
from hc_core import InputError, emit, last_payload, repo_root, state_root, stopped
from hc_db import IN_SCOPE, duck, resolve_db

HARNESS_IN_LIST = re.compile(r"harness\s+IN\s*\(([^)]*)\)", re.IGNORECASE)


def _filters_harnesses(query: str) -> bool:
    """True when an `harness IN (...)` list names exactly the harnesses in scope, in any order."""
    return any(
        set(re.findall(r"'([^']*)'", match.group(1))) == set(hc_stats.HARNESSES)
        for match in HARNESS_IN_LIST.finditer(query)
    )


# --- analyze ---------------------------------------------------------------


def _failure_mode_errors(
    i: int, fm: dict[str, Any], components: tuple[str, ...]
) -> list[str]:
    tag = f"failure_modes[{i}]"
    errors = []
    query = fm.get("query")
    counts = fm.get("counts")
    if not isinstance(query, str) or not query.strip():
        errors.append(f"{tag} lacks query")
    elif not _filters_harnesses(query):
        errors.append(f"{tag} query must filter {IN_SCOPE}")
    if (
        not isinstance(counts, dict)
        or not counts
        or not all(
            isinstance(v, int) and not isinstance(v, bool) for v in counts.values()
        )
    ):
        errors.append(f"{tag} lacks integer counts")
    if fm.get("component") not in components:
        errors.append(f"{tag} lacks a blamed component from {', '.join(components)}")
    return errors


def _entries(data: dict[str, Any], key: str, errors: list[str]) -> list[Any]:
    entries = data.get(key, [])
    if isinstance(entries, list):
        return entries
    errors.append(f"{key} must be a list")
    return []


def validate_findings(
    data: Any, components: tuple[str, ...] = hc_policy.COMPONENTS
) -> list[str]:
    """Reject a failure mode without query, counts, or component, and a habit without a session count."""
    if not isinstance(data, dict):
        return ["findings must be an object"]
    errors: list[str] = []
    for i, fm in enumerate(_entries(data, "failure_modes", errors)):
        if isinstance(fm, dict):
            errors += _failure_mode_errors(i, fm, components)
        else:
            errors.append(f"failure_modes[{i}] must be an object")
    for i, habit in enumerate(_entries(data, "success_habits", errors)):
        if not isinstance(habit, dict):
            errors.append(f"success_habits[{i}] must be an object")
            continue
        count = habit.get("sessions")
        if not isinstance(count, int) or isinstance(count, bool) or count < 1:
            errors.append(f"success_habits[{i}] lacks a session count")
    return errors


def _usage(db: Path, days: int) -> dict[str, Any]:
    since = f"now() - INTERVAL '{int(days)}' DAY"
    return {
        "sessions": duck(
            db,
            "SELECT harness, count(DISTINCT sessionId) AS sessions FROM sessions "
            f"WHERE {IN_SCOPE} AND CAST(first_seen AS TIMESTAMPTZ) >= {since} "
            "GROUP BY harness ORDER BY harness",
        ),
        "tool_results": duck(
            db,
            "SELECT harness, count(*) AS results, sum(CASE WHEN is_error = 'true' THEN 1 ELSE 0 END) AS errors "
            f"FROM tool_results WHERE {IN_SCOPE} AND CAST(timestamp AS TIMESTAMPTZ) >= {since} "
            "GROUP BY harness ORDER BY harness",
        ),
    }


def cmd_analyze(args: argparse.Namespace) -> int:
    findings: dict[str, Any] = (
        json.loads(Path(args.findings).read_text()) if args.findings else {}
    )
    errors = validate_findings(findings, hc_policy.TARGETS[args.target].components)
    out: dict[str, Any] = {
        "status": "ok",
        "harnesses": list(hc_stats.HARNESSES),
        "window_days": args.days,
    }
    if errors:
        emit({**out, "status": "invalid", "errors": errors})
        return 2
    db = resolve_db()
    out["db"] = str(db)
    if not db.is_file():
        emit({**out, "status": "no-db"})
        return 1
    out.update(_usage(db, args.days))
    out["failure_modes"] = findings.get("failure_modes", [])
    out["success_habits"] = findings.get("success_habits", [])
    emit(out)
    return 0


# --- cli -------------------------------------------------------------------


def _thread_name(value: str) -> str:
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", value):
        raise argparse.ArgumentTypeError(
            "thread must match ^[a-z0-9][a-z0-9-]*$ (lowercase letters, digits, hyphens)"
        )
    return value


def _subcommand(
    sub: Any, name: str, handler: Any, thread: bool = True
) -> argparse.ArgumentParser:
    p = sub.add_parser(name)
    p.set_defaults(handler=handler)
    p.add_argument("--repo", help="repository root (default: git toplevel of the cwd)")
    if thread:
        p.add_argument(
            "--state-dir", help="state root (default: <repo>/.harness-climb)"
        )
        p.add_argument("--thread", required=True, type=_thread_name)
        p.add_argument(
            "--target",
            choices=tuple(hc_policy.TARGETS),
            default=hc_policy.DOTFILES.name,
            help="repository under change; its policy applies (default: dotfiles)",
        )
    return p


def _add_analyze(sub: Any) -> None:
    p = _subcommand(sub, "analyze", cmd_analyze)
    p.add_argument("--days", type=int, default=14)
    p.add_argument("--findings", help="analyst findings JSON to validate")


def _add_critic(sub: Any) -> None:
    p = _subcommand(sub, "critic", hc_critic.cmd_critic)
    p.add_argument("--round", type=int, required=True)
    p.add_argument("--base", default="origin/main")
    p.add_argument("--tags", help="JSON map of changed path to component tag")
    if os.environ.get(hc_critic.DENYLIST_ENV):
        p.add_argument(
            "--denylist",
            help="JSON {prompts, projects} instead of the session database",
        )
    else:
        p.set_defaults(denylist=None)
    p.add_argument("--budget-cmd", help="default: the budget command of the target")


def _add_freeze(sub: Any) -> None:
    defaults = hc_gate.GATE_DEFAULTS
    p = _subcommand(sub, "freeze", hc_freeze.cmd_freeze)
    p.add_argument("--round", type=int, required=True)
    components = [c for target in hc_policy.TARGETS.values() for c in target.components]
    p.add_argument("--component", required=True, choices=components)
    p.add_argument("--base", default="origin/main")
    group = p.add_mutually_exclusive_group(required=True)
    group.add_argument("--targeted-query")
    group.add_argument("--targeted-query-file")
    group.add_argument("--targeted-metric", choices=(hc_gate.LONE_READ_ID,))
    p.add_argument(
        "--direction", choices=hc_gate.DIRECTIONS, default=defaults["direction"]
    )
    p.add_argument("--min-sessions", type=int, default=defaults["min_sessions"])
    for flag in ("soak-days", "sync-grace-days", "token-per-gain"):
        p.add_argument(
            f"--{flag}", type=float, default=defaults[flag.replace("-", "_")]
        )
    p.add_argument("--autoimprove-verdict")
    p.add_argument(
        "--replay-cmd",
        help="lab replay command for a component that changes tool output",
    )
    if os.environ.get(hc_freeze.LAB_ENV):
        p.add_argument(
            "--lab-cmd", action="append", help="NAME=COMMAND instead of a lab check"
        )
    else:
        p.set_defaults(lab_cmd=None)


def _add_field_gate(sub: Any) -> None:
    p = _subcommand(sub, "field-gate", hc_field_gate.cmd_field_gate)
    p.add_argument("--round", type=int, required=True)
    p.add_argument(
        "--merge", required=True, help="merge commit that holds the gate file"
    )
    p.add_argument(
        "--history",
        help="sync-history.log (default: $DOTFILES_STATE_DIR/sync-history.log)",
    )
    p.add_argument(
        "--rows", help="per-session rows JSON instead of the session database"
    )
    p.add_argument("--now", type=float)


def _ledger(args: argparse.Namespace) -> int:
    if args.action in hc_proposals.ACTIONS:
        return hc_proposals.cmd_proposals(args)
    return hc_ledger.cmd_ledger(args)


def _add_ledger(sub: Any) -> None:
    p = _subcommand(sub, "ledger", _ledger)
    actions = ("append", "tail", "pending", "stop-check", "resume")
    p.add_argument(
        "action",
        choices=(*actions, "comparison", "comparison-check", *hc_proposals.ACTIONS),
    )
    p.add_argument("--blocker", choices=hc_proposals.BLOCKERS)
    p.add_argument("--component", choices=hc_policy.DOTFILES.components)
    p.add_argument("--last", type=int, default=5)
    p.add_argument(
        "--main-ref",
        default="origin/main",
        help="branch that holds merged rounds and current proposal inputs",
    )
    p.add_argument(
        "--verdict",
        choices=hc_ledger.COMPARISON_VERDICTS,
        help="powered-comparison verdict (comparison)",
    )
    p.add_argument("--commit", help="build that the comparison ran on (comparison)")
    for key in hc_ledger.LEDGER_KEYS:
        p.add_argument(f"--{key}")


def cmd_log(args: argparse.Namespace) -> int:
    root = state_root(args, repo_root(args.repo))
    detail = hc_runlog.note(args.step, args.note)
    line = hc_runlog.append(root, args.thread, "run-end", detail, args.round)
    log = str(hc_runlog.log_path(root, args.thread))
    emit({"status": "logged", "log": log, "line": line})
    return 0


def _add_log(sub: Any) -> None:
    p = _subcommand(sub, "log", cmd_log)
    p.add_argument("--round", type=int, help="round of the run, when it has one")
    p.add_argument("--step", required=True, help="step where the run ended")
    p.add_argument("--note", required=True, help="why the run ended there")


def _add_replay(sub: Any) -> None:
    p = _subcommand(sub, "replay", hc_replay.cmd_replay)
    p.add_argument(
        "--spec", required=True, help="round spec JSON; its directory is the round"
    )
    p.add_argument(
        "--freeze",
        action="store_true",
        help="prove the graders and freeze the inputs; run no trial",
    )
    if os.environ.get(hc_replay.LAUNCHER_ENV):
        p.add_argument("--launcher", help="executable instead of bin/dotsclaude")
    else:
        p.set_defaults(launcher=None)
    if os.environ.get(hc_critic.DENYLIST_ENV):
        p.add_argument(
            "--denylist",
            help="JSON {prompts, projects} instead of the session database",
        )
    else:
        p.set_defaults(denylist=None)


def _add_soak_check(sub: Any) -> None:
    p = _subcommand(sub, "soak-check", soak_check.run, thread=False)
    p.add_argument(
        "--base", default="", help="PR base commit; empty means no pull request"
    )
    p.add_argument("--head", default="HEAD")
    p.add_argument("--main-ref", default="origin/main")
    p.add_argument("--labels", default="", help="comma-separated PR labels")
    p.add_argument("--now", type=float)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="harness_climb.py", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for add in (
        _add_analyze,
        _add_critic,
        _add_freeze,
        _add_field_gate,
        _add_ledger,
        _add_log,
        _add_replay,
        _add_soak_check,
    ):
        add(sub)
    return parser


def _resolve_refs(args: argparse.Namespace) -> None:
    """Fall back to the local `main` when `origin/main` does not exist."""
    if args.command in ("critic", "freeze"):
        base = hc_git.resolve_main(repo_root(args.repo), args.base)
        if (
            args.command == "freeze"
            and args.targeted_metric
            and args.base not in ("origin/main", base)
        ):
            raise InputError("explicit --base not found for reviewed metric")
        args.base = base
    elif args.command == "ledger" and args.action in (
        "pending",
        "comparison-check",
        *hc_proposals.ACTIONS,
    ):
        args.main_ref = hc_git.resolve_main(repo_root(args.repo), args.main_ref)


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        # A STOP file halts every subcommand before it writes, the run log too.
        if hasattr(args, "thread"):
            repo = repo_root(args.repo)
            if stopped(args, repo):
                return 0
            if args.command in ("analyze", "critic", "freeze"):
                rows = hc_ledger.read_ledger(state_root(args, repo), args.thread)
                pause = hc_ledger.proposal_pause(rows, args.target)
                if pause:
                    emit(pause)
                    return _record(args, 1)
        if args.command == "freeze":
            # The parser takes the components of every target, so check this target.
            components = hc_policy.TARGETS[args.target].components
            if args.component not in components:
                raise InputError(
                    f"--component {args.component} is not a {args.target} component: "
                    f"{', '.join(components)}"
                )
        _resolve_refs(args)
        code = args.handler(args)
    except (hc_git.GitError, ValueError, OSError) as exc:
        emit({"status": "error", "error": str(exc)})
        code = 2
    return _record(args, code)


def _record(args: argparse.Namespace, code: int) -> int:
    """Append the decision without retrying a completed handler."""
    if not hasattr(args, "thread") or args.command == "log":
        return code
    action = getattr(args, "action", None) if args.command == "ledger" else None
    if action == "tail":
        return code
    command = f"{args.command} {action}" if action else args.command
    detail = f"exit={code} {hc_runlog.summarize(last_payload())}".strip()
    try:
        root = state_root(args, repo_root(args.repo))
        hc_runlog.append(
            root, args.thread, command, detail, getattr(args, "round", None)
        )
    except (hc_git.GitError, OSError) as exc:
        result = "completed" if code == 0 else f"failed (exit={code})"
        print(
            f"run log write failed after command {result}: {exc}; do not replay without checking state",
            file=sys.stderr,
        )
        return code or 2
    return code


if __name__ == "__main__":
    sys.exit(main())
