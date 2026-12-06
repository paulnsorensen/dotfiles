"""Unbatched read metric: the gate SQL file and the window script."""

from __future__ import annotations

import argparse
import importlib
import json
import os
import subprocess
from pathlib import Path
from unittest import TestCase, main, mock, skipUnless

from .support import DAY, HAVE_DUCKDB, ROOT, T0, RepoCase, gate_json, hc_db, make_db
from .test_db import OTHER_DDL, SESSIONS_DDL, iso, q, session_row

# support puts the scripts directory on sys.path, so import these after it.
hc_freeze = importlib.import_module("hc_freeze")
lone_read_metric = importlib.import_module("lone_read_metric")

SQL_FILE = ROOT / "skills/harness-climb/metrics/lone-read-turns.sql"
AFTER = T0 + DAY
RAW_DDL = (
    "CREATE TABLE raw_entries (harness VARCHAR, type VARCHAR, subtype VARCHAR, timestamp VARCHAR, "
    "sessionId VARCHAR, uuid VARCHAR, parentUuid VARCHAR, message JSON, isSidechain BOOLEAN, filename VARCHAR)"
)


def call(mid: str, tid: str, name: str) -> dict:
    return {
        "id": mid,
        "content": [{"type": "tool_use", "id": tid, "name": name, "input": {}}],
    }


def result(tid: str) -> dict:
    return {"content": [{"type": "tool_result", "tool_use_id": tid, "content": "x"}]}


# (session, uuid, parent, type, message, sidechain). Rows are in time order.
ENTRIES = [
    ("s1", "u0", None, "user", {"content": "go"}, False),
    ("s1", "a1", "u0", "assistant", call("m1", "t1", "tilth_search"), False),
    ("s1", "r1", "a1", "user", result("t1"), False),
    # A sub-agent context interleaves with the main context in the same session.
    ("s1", "x0", None, "user", {"content": "task"}, True),
    ("s1", "x1", "x0", "assistant", call("m6", "t6", "Bash"), True),
    # By time, m2 follows the Bash turn m6. By chain, it follows the read turn m1.
    ("s1", "a2", "r1", "assistant", call("m2", "t2", "mcp__tilth__tilth_read"), False),
    ("s1", "a2", "r1", "assistant", call("m2", "t2", "mcp__tilth__tilth_read"), False),
    ("s1", "xr1", "x1", "user", result("t6"), True),
    # By time, m7 follows the read turn m2. By chain, it follows the Bash turn m6.
    ("s1", "x2", "xr1", "assistant", call("m7", "t7", "tilth_read"), True),
    ("s1", "r2", "a2", "user", result("t2"), False),
    ("s1", "a3a", "r2", "assistant", call("m3", "t3", "tilth_read"), False),
    ("s1", "a3b", "a3a", "assistant", call("m3", "t4", "tilth_search"), False),
    ("s1", "r3", "a3b", "user", result("t3"), False),
    ("s1", "r4", "r3", "user", result("t4"), False),
    ("s1", "a4", "r4", "assistant", call("m4", "t5", "Bash"), False),
    ("s1", "r5", "a4", "user", result("t5"), False),
    ("s1", "a5", "r5", "assistant", call("m5", "t8", "tilth_read"), False),
    ("s1", "r6", "a5", "user", result("t8"), False),
    # A compaction cuts the chain, so m8 has no previous turn.
    ("s1", "cb", None, "system", {"content": "compacted"}, False),
    ("s1", "a6", "cb", "assistant", call("m8", "t9", "tilth_read"), False),
    ("s2", "b0", None, "user", {"content": "go"}, False),
    ("s2", "b1", "b0", "assistant", call("n1", "v1", "tilth_read"), False),
    ("s2", "br1", "b1", "user", result("v1"), False),
    ("s2", "b2", "br1", "assistant", call("n2", "v2", "tilth_search"), False),
]


def raw_rows(t: float, entries: list = ENTRIES) -> str:
    rows = []
    for i, (sid, uuid, parent, kind, message, side) in enumerate(entries):
        subtype = "compact_boundary" if kind == "system" else None
        rows.append(
            f"('claude', {q(kind)}, {q(subtype)}, {q(iso(t + i))}, {q(sid)}, {q(uuid)}, "
            f"{q(parent)}, {q(json.dumps(message))}, {str(side).lower()}, NULL)"
        )
    codex = call("c1", "w1", "tilth_read")
    rows.append(
        f"('codex', 'assistant', NULL, {q(iso(t))}, 'c1', 'cu1', NULL, {q(json.dumps(codex))}, false, NULL)"
    )
    return "INSERT INTO raw_entries VALUES " + ", ".join(rows)


class QueryFileTests(TestCase):
    def test_sql_file_is_a_valid_targeted_query(self) -> None:
        sql = SQL_FILE.read_text()
        self.assertNotIn(";", sql)
        for word in ("harness", "sessionId", "value"):
            self.assertIn(word, sql)

    def test_window_flag_rejects_bad_bounds(self) -> None:
        good = lone_read_metric.parse_window(
            "W0=2026-11-18T13:00:00Z,2026-11-25T13:00:00Z"
        )
        self.assertEqual(good, ("W0", "2026-11-18T13:00:00Z", "2026-11-25T13:00:00Z"))
        for bad in (
            "W0=2026-11-18,2026-11-25",
            "W0=2026-11-25T13:00:00Z,2026-11-18T13:00:00Z",
            "W 0=2026-11-18T13:00:00Z,2026-11-25T13:00:00Z",
            "W0=2026-11-18T13:00:00Z';--,2026-11-25T13:00:00Z",
        ):
            with self.assertRaises(argparse.ArgumentTypeError):
                lone_read_metric.parse_window(bad)

    def test_window_flag_rejects_duplicate_labels(self) -> None:
        span = "2026-11-18T13:00:00Z,2026-11-25T13:00:00Z"
        argv = ["--window", f"W={span}", "--window", f"W={span}"]
        with (
            mock.patch.object(lone_read_metric, "measure", return_value=[]),
            self.assertRaises(SystemExit) as caught,
        ):
            lone_read_metric.main(argv)
        self.assertEqual(caught.exception.code, 2)


@skipUnless(HAVE_DUCKDB, "duckdb CLI not installed")
class MetricTests(RepoCase):
    def build(self) -> Path:
        t = AFTER + 100
        return make_db(
            self.dir / "s.duckdb",
            SESSIONS_DDL,
            *OTHER_DDL,
            RAW_DDL,
            "CREATE TABLE schema_info (version INTEGER)",
            "INSERT INTO schema_info VALUES (3)",
            session_row("claude", "s1", t, t + 60, "1", len(ENTRIES)),
            f"INSERT INTO sessions VALUES ('claude', 's2', {q(iso(t))}, {q(iso(t + 60))}, "
            "'/w/benchmark/run', 'b', '1', 4, NULL)",
            raw_rows(t),
        )

    def test_gate_averages_lone_reads_after_reads_per_session(self) -> None:
        db = self.build()
        gate = gate_json(targeted_query=SQL_FILE.read_text())
        rows = hc_db.load_rows(db, gate, AFTER, AFTER + DAY)
        values = {(r["harness"], r["session"]): r["target"] for r in rows}
        # s1: only m2 scores among eight tool turns. The gate SQL keeps the
        # benchmark session s2, as the harness-r1 gate does.
        self.assertEqual(values, {("claude", "s1"): 0.125, ("claude", "s2"): 0.5})

    def test_freeze_dry_run_accepts_the_sql_file(self) -> None:
        db = self.build()
        with mock.patch.dict(os.environ, {"SESSIONS_DB": str(db)}):
            self.assertIsNone(hc_freeze.query_problem(SQL_FILE.read_text()))

    def test_window_counts_leave_out_benchmark_sessions(self) -> None:
        db = self.build()
        start, end = iso(AFTER), iso(AFTER + DAY)
        with mock.patch.dict(os.environ, {"SESSIONS_DB": str(db)}):
            rows = lone_read_metric.measure(
                [("W", start, end), ("Empty", iso(T0), iso(T0 + 1))]
            )
        self.assertEqual(
            rows,
            [
                {
                    "window": "W",
                    "tool_turns": 8,
                    "single_call_turns": 7,
                    "lone_read_turns": 5,
                    "lone_read_after_read_turns": 1,
                    "ratio": 0.125,
                }
            ],
        )


# s3 branches from s1: it copies the uuids and message ids of m1 and m2, then
# makes its own read m9. s4 puts 70 non-tool rows between two read turns.
BRANCH_ENTRIES = [
    ("s1", "u0", None, "user", {"content": "go"}, False),
    ("s1", "a1", "u0", "assistant", call("m1", "t1", "tilth_search"), False),
    ("s1", "r1", "a1", "user", result("t1"), False),
    ("s1", "a2", "r1", "assistant", call("m2", "t2", "tilth_read"), False),
    ("s1", "r2", "a2", "user", result("t2"), False),
    ("s3", "u0", None, "user", {"content": "go"}, False),
    ("s3", "a1", "u0", "assistant", call("m1", "t1", "tilth_search"), False),
    ("s3", "r1", "a1", "user", result("t1"), False),
    ("s3", "a2", "r1", "assistant", call("m2", "t2", "tilth_read"), False),
    ("s3", "r2", "a2", "user", result("t2"), False),
    ("s3", "a9", "r2", "assistant", call("m9", "t9", "tilth_read"), False),
    ("s4", "d0", None, "user", {"content": "go"}, False),
    ("s4", "d1", "d0", "assistant", call("n41", "w1", "tilth_read"), False),
    ("s4", "f0", "d1", "user", result("w1"), False),
    *[
        ("s4", f"f{i}", f"f{i - 1}", "user", {"content": "x"}, False)
        for i in range(1, 71)
    ],
    ("s4", "d2", "f70", "assistant", call("n42", "w2", "tilth_read"), False),
]


@skipUnless(HAVE_DUCKDB, "duckdb CLI not installed")
class BranchAndDepthTests(RepoCase):
    def test_branched_and_deep_sessions_keep_their_full_history(self) -> None:
        t = AFTER + 100
        db = make_db(
            self.dir / "s.duckdb",
            SESSIONS_DDL,
            *OTHER_DDL,
            RAW_DDL,
            "CREATE TABLE schema_info (version INTEGER)",
            "INSERT INTO schema_info VALUES (3)",
            *(session_row("claude", s, t, t + 60, "1", 10) for s in ("s1", "s3", "s4")),
            raw_rows(t, BRANCH_ENTRIES),
        )
        gate = gate_json(targeted_query=SQL_FILE.read_text())
        rows = hc_db.load_rows(db, gate, AFTER, AFTER + DAY)
        values = {r["session"]: round(r["target"], 4) for r in rows}
        self.assertEqual(values, {"s1": 0.5, "s3": 0.6667, "s4": 0.5})


# s5 puts more filler rows between two read turns than any fixed walk cap of
# the earlier query allowed. An SQL range makes the filler, not Python rows.
LONG_FILLER = 10050
LONG_ENTRIES = [
    ("s5", "e0", None, "user", {"content": "go"}, False),
    ("s5", "e1", "e0", "assistant", call("n51", "y1", "tilth_read"), False),
    (
        "s5",
        "e2",
        f"g{LONG_FILLER}",
        "assistant",
        call("n52", "y2", "tilth_read"),
        False,
    ),
]
LONG_FILLER_SQL = (
    "INSERT INTO raw_entries SELECT 'claude', 'user', NULL, NULL, 's5', 'g' || i, "
    "CASE WHEN i = 1 THEN 'e1' ELSE 'g' || (i - 1) END, '{\"content\": \"x\"}', false, NULL "
    f"FROM range(1, {LONG_FILLER + 1}) AS r(i)"
)
# s6 starts its first read turn on a parent chain that loops (c1 -> c2 -> c1).
# Its second read turn follows the first through a normal chain.
CYCLE_ENTRIES = [
    ("s6", "c1", "c2", "user", {"content": "x"}, False),
    ("s6", "c2", "c1", "user", {"content": "x"}, False),
    ("s6", "h1", "c1", "assistant", call("n61", "z1", "tilth_read"), False),
    ("s6", "hr", "h1", "user", result("z1"), False),
    ("s6", "h2", "hr", "assistant", call("n62", "z2", "tilth_read"), False),
]


@skipUnless(HAVE_DUCKDB, "duckdb CLI not installed")
class ChainLengthTests(RepoCase):
    def values(self, entries: list, *extra: str) -> dict[str, list[float]]:
        db = make_db(self.dir / "s.duckdb", RAW_DDL, raw_rows(AFTER, entries), *extra)
        sql = SQL_FILE.read_text().strip()
        limits = "SET memory_limit='1GB'; SET threads=2; "
        select = f"SELECT sessionId, value FROM ({sql}) ORDER BY sessionId, ts"
        # A bounded run: an unbounded walk fails this test instead of hanging it.
        proc = subprocess.run(
            ["duckdb", "-init", os.devnull, "-json", str(db), "-c", limits + select],
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out: dict[str, list[float]] = {}
        for row in json.loads(proc.stdout or "[]"):
            out.setdefault(row["sessionId"], []).append(float(row["value"]))
        return out

    def test_chain_longer_than_any_fixed_cap_scores_its_previous_read(self) -> None:
        self.assertEqual(self.values(LONG_ENTRIES, LONG_FILLER_SQL)["s5"], [0.0, 1.0])

    def test_cyclic_chain_terminates_without_a_previous_turn(self) -> None:
        self.assertEqual(self.values(CYCLE_ENTRIES)["s6"], [0.0, 1.0])


if __name__ == "__main__":
    main()
