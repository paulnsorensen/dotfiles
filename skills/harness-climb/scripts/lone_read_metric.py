"""Lone read-only tool turns per UTC window, from the session database.

The per-turn rows come from `metrics/lone-read-turns.sql`. That file is also a
valid field-gate `targeted_query`. This script only adds the window counts:

    python3 lone_read_metric.py --window W0=2026-11-18T13:00:00Z,2026-11-25T13:00:00Z

The counts leave out benchmark sessions with the markers of
`skills/tool-efficiency/scripts/cohort-lib.sh`, as the weekly tool sentinel does.
SESSIONS_DB selects a database. Without it the package default refreshes first.
Exit 0 prints the counts, 2 prints an error.
"""

from __future__ import annotations

import argparse
import re
from pathlib import Path
from typing import Any

import hc_db
from hc_core import emit

QUERY_FILE = Path(__file__).resolve().parent.parent / "metrics" / "lone-read-turns.sql"
BOUND = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
LABEL = re.compile(r"^[A-Za-z0-9_-]+$")
# Keep these markers equal to the retained cohort of cohort-lib.sh.
BENCHMARK_SQL = r"""
    SELECT s.harness, s.sessionId FROM sessions s
    WHERE regexp_matches(coalesce(s.project, ''), '(^|/)(benchmark|benchmarks|evals)(/|$)|(^|/)(skillz-preflight-|eval-)[^/]*($|/)')
    UNION
    SELECT r.harness, r.sessionId FROM raw_entries r
    WHERE regexp_matches(coalesce(r.filename, '') || ' ' || coalesce(r.message::VARCHAR, ''), '(^|/)benchmark/results(/|$)')
"""


def parse_window(text: str) -> tuple[str, str, str]:
    """`LABEL=START,END` with UTC ISO bounds and START before END."""
    label, _, span = text.partition("=")
    start, _, end = span.partition(",")
    if not LABEL.match(label) or not BOUND.match(start) or not BOUND.match(end):
        raise argparse.ArgumentTypeError(
            f"window must be LABEL=START,END in UTC ISO form: {text}"
        )
    if start >= end:
        raise argparse.ArgumentTypeError(f"window start must precede its end: {text}")
    return label, start, end


def window_sql(windows: list[tuple[str, str, str]]) -> str:
    values = ", ".join(
        f"('{label}', TIMESTAMPTZ '{start}', TIMESTAMPTZ '{end}')"
        for label, start, end in windows
    )
    turns = QUERY_FILE.read_text().strip()
    return f"""
    SELECT w.label AS window, count(*) AS tool_turns,
           count(*) FILTER (WHERE m.calls = 1) AS single_call_turns,
           count(*) FILTER (WHERE m.read_only AND m.calls = 1) AS lone_read_turns,
           CAST(sum(m.value) AS BIGINT) AS lone_read_after_read_turns,
           round(avg(m.value), 4) AS ratio
    FROM ({turns}) AS m
    JOIN (VALUES {values}) AS w(label, s, e) ON m.ts >= w.s AND m.ts < w.e
    WHERE NOT EXISTS (
        SELECT 1 FROM ({BENCHMARK_SQL}) AS b WHERE b.harness = m.harness AND b.sessionId = m.sessionId)
    GROUP BY w.label ORDER BY w.label
    """


def measure(windows: list[tuple[str, str, str]]) -> list[dict[str, Any]]:
    return hc_db.duck(hc_db.resolve_db(), window_sql(windows))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--window", action="append", required=True, type=parse_window)
    args = parser.parse_args(argv)
    labels = [label for label, _, _ in args.window]
    if len(set(labels)) != len(labels):
        parser.error("window labels must be unique")
    try:
        rows = measure(args.window)
    except (ValueError, OSError) as exc:
        emit({"status": "error", "error": str(exc)})
        return 2
    emit({"status": "ok", "windows": rows})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
