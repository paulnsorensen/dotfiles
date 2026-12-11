"""The run log: one line per subcommand and one closing line per run.

The ledger records rounds. A run can end before it changes the ledger, so
the ledger alone does not show what each run did or why it stopped. The run
log lives beside the ledger in `<state>/<thread>/runs.log` and stays out of git.
"""

from __future__ import annotations

import re
import time
from pathlib import Path
from typing import Any

LOG_NAME = "runs.log"
# The result keys that say what a subcommand decided. Other keys stay in its JSON.
RESULT_KEYS = ("status", "verdict", "candidate", "reason", "action", "stop", "error")
MAX_VALUE = 200
MAX_NOTE = 600


def log_path(root: Path, thread: str) -> Path:
    return root / thread / LOG_NAME


def _flat(value: Any, limit: int = MAX_VALUE) -> str:
    """One short line: no newlines, no field separator."""
    text = re.sub(r"\s+", " ", str(value)).replace("|", "/").strip()
    return text if len(text) <= limit else text[: limit - 3] + "..."


def summarize(payload: dict[str, Any]) -> str:
    """The decision of one subcommand from its JSON output."""
    parts = [
        f"{key}={_flat(payload[key])}"
        for key in RESULT_KEYS
        if isinstance(payload.get(key), (str, int, float, bool))
    ]
    harnesses = payload.get("harnesses")
    if isinstance(harnesses, dict):
        for name, result in sorted(harnesses.items()):
            if isinstance(result, dict) and "verdict" in result:
                reason = result.get("reason")
                parts.append(
                    f"{name}={result['verdict']}" + (f"({reason})" if reason else "")
                )
    pending = payload.get("pending")
    if isinstance(pending, list):
        due = [
            f"r{row.get('round')}" + ("" if row.get("merge") else "(unmerged)")
            for row in pending
            if isinstance(row, dict)
        ]
        parts.append(f"pending={','.join(due) or 'none'}")
    return " ".join(parts)


def append(
    root: Path,
    thread: str,
    command: str,
    detail: str,
    rnd: Any = None,
    now: float | None = None,
) -> str:
    """Append `<UTC time> | <command> | round=<n> | <detail>` and return the line."""
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
    fields = [stamp, command]
    if rnd is not None:
        fields.append(f"round={_flat(rnd)}")
    if detail:
        fields.append(detail)
    line = " | ".join(fields)
    path = log_path(root, thread)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as fh:
        fh.write(line + "\n")
    return line


def note(step: str, text: str) -> str:
    """The detail of a closing line: the step where the run ended and why."""
    return f"step={_flat(step)} | {_flat(text, MAX_NOTE)}"
