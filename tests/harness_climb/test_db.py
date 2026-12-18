"""Session database: the pre-read refresh and the production load_rows SQL."""

from __future__ import annotations

import json
import os
import re
import subprocess
from datetime import UTC, datetime
from pathlib import Path
from unittest import TestCase, main, mock, skipUnless

from .support import (
    DAY,
    HAVE_DUCKDB,
    ROOT,
    T0,
    RepoCase,
    call,
    gate_json,
    hc_db,
    hc_denylist,
    hc_field_gate,
    make_db,
)

AFTER = T0 + DAY
SESSIONS_DDL = (
    "CREATE TABLE sessions (harness VARCHAR, sessionId VARCHAR, first_seen VARCHAR, "
    "last_seen VARCHAR, project VARCHAR, branch VARCHAR, version VARCHAR, entry_count BIGINT, parent_session_id VARCHAR)"
)
OTHER_DDL = (
    (
        "CREATE TABLE tool_results (harness VARCHAR, tool_use_id VARCHAR, content VARCHAR, "
        "is_error VARCHAR, is_error_explicit BOOLEAN, timestamp VARCHAR, sessionId VARCHAR)"
    ),
    "CREATE TABLE permission_denials (harness VARCHAR, content VARCHAR, sessionId VARCHAR, timestamp VARCHAR)",
    (
        "CREATE TABLE stop_hooks (harness VARCHAR, timestamp VARCHAR, sessionId VARCHAR, hookCount BIGINT, "
        "hookInfos VARCHAR, hookErrors VARCHAR, preventedContinuation BOOLEAN, stopReason VARCHAR, "
        "hasOutput BOOLEAN, level VARCHAR)"
    ),
    (
        "CREATE TABLE model_turns (harness VARCHAR, model VARCHAR, stop_reason VARCHAR, "
        "input_tokens BIGINT, output_tokens BIGINT, timestamp VARCHAR, sessionId VARCHAR, cwd VARCHAR, context_tokens BIGINT)"
    ),
)


def iso(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def q(value: str | None) -> str:
    return "NULL" if value is None else "'" + value.replace("'", "''") + "'"


def session_row(
    harness: str,
    sid: str,
    first: float,
    last: float,
    version: str | None,
    entries: int,
    parent: str | None = None,
) -> str:
    return (
        f"INSERT INTO sessions VALUES ({q(harness)}, {q(sid)}, {q(iso(first))}, "
        f"{q(iso(last))}, '/p', 'b', {q(version)}, {entries}, {q(parent)})"
    )


class PackageBoundaryTests(TestCase):
    def test_duck_uses_passed_database_with_package_sql(self) -> None:
        db = Path("/tmp/selected.duckdb")
        result = subprocess.CompletedProcess([], 0, '[{"value": 1}]', "")
        with mock.patch.object(hc_db.subprocess, "run", return_value=result) as run:
            self.assertEqual(hc_db.duck(db, "SELECT 1 AS value"), [{"value": 1}])
        args, kwargs = run.call_args
        self.assertEqual(
            args[0],
            ["uvx", "agent-session-analytics==0.2.1", "sql", "--", "SELECT 1 AS value"],
        )
        self.assertEqual(kwargs["env"]["SESSIONS_DB"], str(db))
        self.assertGreater(kwargs["timeout"], 0)

    def test_duck_rejects_non_row_json(self) -> None:
        result = subprocess.CompletedProcess([], 0, '{"value": 1}', "")
        with (
            mock.patch.object(hc_db.subprocess, "run", return_value=result),
            self.assertRaises(hc_db.DbError),
        ):
            hc_db.duck(Path("/tmp/selected.duckdb"), "SELECT 1")

    def test_package_exit_codes_keep_input_and_database_errors_separate(self) -> None:
        db = Path("/tmp/selected.duckdb")
        for code, error in (
            (3, hc_db.DbError),
            (4, hc_db.DbError),
            (5, hc_db.InputError),
        ):
            result = subprocess.CompletedProcess(
                [], code, "", '{"message":"SECRET PROMPT"}'
            )
            with (
                mock.patch.object(hc_db.subprocess, "run", return_value=result),
                self.assertRaises(error) as caught,
            ):
                hc_db.duck(db, "SELECT SECRET PROMPT")
            self.assertNotIn("SECRET PROMPT", str(caught.exception))

    def test_resolve_db_rejects_invalid_package_path(self) -> None:
        for output in ("{}", '{"path":"relative.duckdb"}', "[]", "not-json"):
            result = subprocess.CompletedProcess([], 0, output, "")
            with (
                mock.patch.dict(os.environ, {"SESSIONS_DB": "/tmp/x.duckdb"}),
                mock.patch.object(hc_db.subprocess, "run", return_value=result),
                self.assertRaises(hc_db.DbError),
            ):
                hc_db.resolve_db()


class EnsureFreshDbTests(TestCase):
    def test_default_refresh_uses_package_sql(self) -> None:
        env = {k: v for k, v in os.environ.items() if k != "SESSIONS_DB"}
        result = subprocess.CompletedProcess([], 0, '[{"ready":1}]', "")
        with (
            mock.patch.dict(os.environ, env, clear=True),
            mock.patch.object(hc_db.subprocess, "run", return_value=result) as run,
        ):
            self.assertTrue(hc_db.ensure_fresh_db())
        self.assertEqual(
            run.call_args.args[0], [*hc_db.PACKAGE, "sql", "SELECT 1 AS ready"]
        )
        self.assertNotIn("SESSIONS_DB", run.call_args.kwargs["env"])

    def test_sessions_db_override_skips_the_ingest(self) -> None:
        with (
            mock.patch.dict(os.environ, {"SESSIONS_DB": "/tmp/x.duckdb"}),
            mock.patch.object(hc_db.subprocess, "run") as run,
        ):
            hc_db.ensure_fresh_db()
        run.assert_not_called()

    def test_default_refresh_is_bounded_and_checks_output(self) -> None:
        env = {k: v for k, v in os.environ.items() if k != "SESSIONS_DB"}
        outcomes = (
            (subprocess.CompletedProcess([], 0, '[{"ready":1}]', ""), True),
            (subprocess.CompletedProcess([], 0, "[]", ""), False),
            (subprocess.CompletedProcess([], 4, "", ""), False),
            (subprocess.TimeoutExpired("sql", 1), False),
            (FileNotFoundError("uvx"), False),
        )
        for result, expected in outcomes:
            effect = result if isinstance(result, BaseException) else None
            value = None if effect else result
            with (
                mock.patch.dict(os.environ, env, clear=True),
                mock.patch.object(
                    hc_db.subprocess, "run", return_value=value, side_effect=effect
                ) as run,
            ):
                self.assertIs(hc_db.ensure_fresh_db(), expected, result)
                self.assertEqual(
                    run.call_args.kwargs["timeout"], hc_db.PACKAGE_TIMEOUT_S
                )

    def test_override_counts_as_fresh(self) -> None:
        with mock.patch.dict(os.environ, {"SESSIONS_DB": "/tmp/x.duckdb"}):
            self.assertIs(hc_db.ensure_fresh_db(), True)

    def test_resolve_db_raises_when_the_refresh_fails(self) -> None:
        with (
            mock.patch.object(hc_db, "ensure_fresh_db", return_value=False),
            self.assertRaises(hc_db.RefreshFailed) as ctx,
        ):
            hc_db.resolve_db()
        self.assertEqual(str(ctx.exception), "session database refresh failed")

    def test_critic_denylist_path_surfaces_a_failed_refresh(self) -> None:
        with (
            mock.patch.object(hc_db, "ensure_fresh_db", return_value=False),
            self.assertRaises(hc_db.DbError),
        ):
            hc_denylist.load_denylist(None, Path("/tmp/repo"))

    def test_db_failures_are_not_input_errors(self) -> None:
        for cls in (
            hc_db.VersionUnavailable,
            hc_db.RefreshFailed,
            hc_db.SchemaOutdated,
        ):
            self.assertTrue(issubclass(cls, hc_db.DbError), cls)
            self.assertFalse(issubclass(cls, hc_db.InputError), cls)

    def test_resolver_follows_the_environment(self) -> None:
        for name in ("/tmp/a.duckdb", "/tmp/b.duckdb"):
            result = subprocess.CompletedProcess([], 0, json.dumps({"path": name}), "")
            with (
                mock.patch.dict(os.environ, {"SESSIONS_DB": name}),
                mock.patch.object(hc_db.subprocess, "run", return_value=result),
            ):
                self.assertEqual(hc_db.resolve_db(), Path(name))

    def test_every_database_reader_refreshes_first(self) -> None:
        absent = str(Path(os.environ["SESSIONS_DB"]).with_name("never.duckdb"))
        with (
            mock.patch.dict(os.environ, {"SESSIONS_DB": absent}),
            mock.patch.object(hc_db, "ensure_fresh_db") as fresh,
        ):
            rc, out = call(
                "analyze",
                "--repo",
                "/tmp",
                "--thread",
                "t1",
                "--state-dir",
                "/tmp/hc-none",
            )
            self.assertEqual((rc, out["status"]), (1, "no-db"))
            self.assertEqual(fresh.call_count, 1)
            self.assertEqual(
                hc_denylist.load_denylist(None, Path("/tmp/repo")), (None, [])
            )
            self.assertEqual(fresh.call_count, 2)


@skipUnless(HAVE_DUCKDB, "duckdb CLI not installed")
class LoadRowsTests(RepoCase):
    def build(self, *extra: str, sessions_ddl: str = SESSIONS_DDL) -> Path:
        return make_db(
            self.dir / "s.duckdb",
            sessions_ddl,
            *OTHER_DDL,
            "CREATE TABLE schema_info (version INTEGER)",
            "INSERT INTO schema_info VALUES (3)",
            *extra,
        )

    def build_session_db(self, t: float) -> Path:
        return self.build(
            # s1 spans three (cwd, branch) rows. 10.0 beats 9.0 only as a version by recency.
            session_row("claude", "s1", t, t + 10, "9.0", 3),
            session_row("claude", "s1", t + 5, t + 100, "10.0", 3),
            session_row("claude", "s1", t + 6, t + 200, None, 3),
            session_row("codex", "s2", t + 50, t + 60, None, 1),
            session_row("claude", "old", AFTER - 30 * DAY, AFTER - 29 * DAY, "1", 1),
            session_row("omp", "o1", t, t + 1, "1", 1),
            "INSERT INTO tool_results VALUES "
            + ", ".join(
                f"('claude', 'u{i}', 'c', {q(flag)}, true, 'ts', 's1')"
                for i, flag in enumerate(("true", "false", "false", "false"))
            ),
            "INSERT INTO permission_denials VALUES ('claude', 'x', 's1', 'ts'), ('claude', 'y', 's1', 'ts')",
            "INSERT INTO stop_hooks VALUES "
            + ", ".join(
                f"('claude', 'ts', 's1', 1, '', '', {flag}, '', false, 'x')"
                for flag in ("true", "true", "false")
            ),
            "INSERT INTO model_turns VALUES ('claude', 'm', 'end_turn', 100, 50, 'ts', 's1', '/p', 1100), "
            "('claude', 'm', 'end_turn', 300, NULL, 'ts', 's1', '/p', 1300)",
            session_row("codex", "sub1", t + 70, t + 80, None, 1, parent="s2"),
        )

    def test_load_rows_computes_per_session_values_from_the_ingest_schema(self) -> None:
        t = AFTER + 100
        db = self.build_session_db(t)
        query = "SELECT harness, sessionId, entry_count * 2.5 AS value FROM sessions"
        rows = hc_db.load_rows(db, query, AFTER, AFTER + 7 * DAY)
        by = {r["session"]: r for r in rows}
        self.assertEqual(sorted(by), ["s1", "s2"])
        s1 = by["s1"]
        self.assertEqual(s1["harness"], "claude")
        self.assertEqual(s1["start"], t)
        self.assertEqual(s1["version"], "10.0")
        self.assertEqual(s1["target"], 7.5)
        self.assertEqual(s1["tool_error_rate"], 0.25)
        self.assertEqual(s1["permission_denials"], 2)
        self.assertEqual(s1["stop_hook_blocks"], 2)
        self.assertEqual(s1["tokens_per_turn"], 1225.0)
        self.assertIn("s2", by)
        s2 = by["s2"]
        self.assertEqual((s2["harness"], s2["version"]), ("codex", None))
        self.assertEqual((s2["permission_denials"], s2["stop_hook_blocks"]), (0, 0))
        self.assertIsNone(s2["tool_error_rate"])
        self.assertIsNone(s2["tokens_per_turn"])

    def test_harness_r1_counts_blocked_shell_calls_once(self) -> None:
        t = AFTER + 100
        uses = [
            ("claude", "s1", "u1", "Bash"),
            ("claude", "s1", "u1", "Bash"),
            ("claude", "s1", "u2", "Bash"),
            ("claude", "s2", "u3", "Bash"),
            ("claude", "s2", "u4", "Bash"),
            ("claude", "s3", "u1", "Bash"),
            ("claude", "s3", "u5", "Bash"),
            ("codex", "s1", "u1", "exec_command"),
            ("codex", "s1", "u2", "exec_command"),
            ("omp", "s1", "u1", "shell"),
        ]
        results = [
            ("claude", "s1", "u1", "Blocked: not a shell reader", "true"),
            ("claude", "s1", "u1", "Blocked: not a shell reader", "false"),
            (
                "claude",
                "s2",
                "u3",
                "wrapper: Blocked: shell write-redirect to /tmp/out",
                "true",
            ),
            ("claude", "s2", "u4", "ordinary command error", "true"),
            ("claude", "s3", "u1", "ordinary command error", "true"),
            ("claude", "s3", "u5", "Blocked: not a shell reader", "false"),
            ("codex", "s1", "u1", "ordinary command error", "true"),
            ("codex", "s1", "u2", "Blocked: not a raw search tool", "true"),
            ("omp", "s1", "u1", "Blocked: not a shell reader", "true"),
        ]
        db = self.build(
            session_row("claude", "s1", t, t + 1, "1", 1),
            session_row("claude", "s2", t, t + 1, "1", 1),
            session_row("claude", "s3", t, t + 1, "1", 1),
            session_row("codex", "s1", t, t + 1, "1", 1),
            session_row("omp", "s1", t, t + 1, "1", 1),
            (
                "CREATE TABLE tool_uses (harness VARCHAR, sessionId VARCHAR, "
                "tool_use_id VARCHAR, tool_name VARCHAR)"
            ),
            "INSERT INTO tool_uses VALUES "
            + ", ".join("(" + ", ".join(map(q, row)) + ")" for row in uses),
            "INSERT INTO tool_results VALUES "
            + ", ".join(
                f"({q(h)}, {q(uid)}, {q(content)}, {q(error)}, true, 'ts', {q(sid)})"
                for h, sid, uid, content, error in results
            ),
        )
        gate = json.loads((ROOT / "harness-climb/gates/harness-r1.json").read_text())
        rows = hc_db.load_rows(db, gate["targeted_query"], AFTER, AFTER + DAY)
        values = {(row["harness"], row["session"]): row["target"] for row in rows}
        self.assertEqual(
            values,
            {
                ("claude", "s1"): 0.5,
                ("claude", "s2"): 0.5,
                ("claude", "s3"): 0.0,
                ("codex", "s1"): 0.5,
            },
        )

    def test_sub_agent_sessions_are_excluded(self) -> None:
        db = self.build_session_db(AFTER + 100)
        rows = hc_db.load_rows(
            db, gate_json()["targeted_query"], AFTER, AFTER + 7 * DAY
        )
        self.assertNotIn("sub1", {r["session"] for r in rows})

    def test_database_without_the_new_columns_names_the_reingest(self) -> None:
        ddl = SESSIONS_DDL.replace(", parent_session_id VARCHAR", "")
        db = self.build(sessions_ddl=ddl)
        with self.assertRaisesRegex(
            hc_db.SchemaOutdated,
            re.escape("run uvx agent-session-analytics==0.2.1 ingest --force"),
        ):
            hc_db.load_rows(db, gate_json()["targeted_query"], AFTER, AFTER + DAY)

    def test_duck_accepts_sql_that_starts_with_a_comment(self) -> None:
        db = self.build()
        self.assertEqual(hc_db.duck(db, "-- note\nSELECT 1 AS n"), [{"n": 1}])

    def test_database_without_the_new_columns_is_inconclusive_schema_outdated(
        self,
    ) -> None:
        ddl = SESSIONS_DDL.replace(", parent_session_id VARCHAR", "")
        db = self.build(sessions_ddl=ddl)
        self.commit({"README.md": "x"}, date=T0 - DAY)
        merge = self.commit(
            {"harness-climb/gates/t1-r1.json": json.dumps(gate_json())}, date=T0
        )
        got = hc_field_gate.field_gate(
            self.repo,
            "t1",
            1,
            merge,
            f"{AFTER} {merge}\n",
            None,
            AFTER + 9 * DAY,
            lambda: db,
        )
        self.assertEqual(got["candidate"], "inconclusive")
        self.assertEqual(
            {v["reason"] for v in got["harnesses"].values()}, {"schema-outdated"}
        )

    def test_field_gate_reads_the_database_and_keeps_a_real_gain(self) -> None:
        statements = []
        for harness in ("claude", "codex"):
            for side, base, count in (
                ("b", AFTER - 3 * DAY, 9),
                ("a", AFTER + 3600, 5),
            ):
                for i in range(6):
                    start = base + i * 3600
                    sid = f"{harness}-{side}{i}"
                    entries = count + (1 if i % 2 else -1)
                    statements.append(
                        session_row(harness, sid, start, start + 60, "1.0", entries)
                    )
                    err = "true" if i % 2 else "false"
                    statements.append(
                        f"INSERT INTO tool_results VALUES ({q(harness)}, 'u', 'c', {q(err)}, true, 'ts', {q(sid)})"
                    )
                    statements.append(
                        f"INSERT INTO model_turns VALUES ({q(harness)}, 'm', 'end_turn', {1000 + 10 * i}, 0, 'ts', {q(sid)}, '/p', {1000 + 10 * i})"
                    )
        db = self.build(*statements)
        self.commit({"README.md": "x"}, date=T0 - DAY)
        gate = gate_json(
            min_sessions=4,
            targeted_query="SELECT harness, sessionId, entry_count AS value FROM sessions",
        )
        merge = self.commit(
            {"harness-climb/gates/t1-r1.json": json.dumps(gate)}, date=T0
        )
        got = hc_field_gate.field_gate(
            self.repo,
            "t1",
            1,
            merge,
            f"{AFTER} {merge}\n",
            None,
            AFTER + 9 * DAY,
            lambda: db,
        )
        self.assertEqual(got["status"], "ok", got)
        self.assertEqual(got["candidate"], "keep", got)
        self.assertEqual(
            {h: v["verdict"] for h, v in got["harnesses"].items()},
            {"claude": "keep", "codex": "keep"},
        )

    def test_missing_version_column_is_inconclusive_version_unavailable(self) -> None:
        ddl = (
            "CREATE TABLE sessions (harness VARCHAR, sessionId VARCHAR, first_seen VARCHAR, "
            "last_seen VARCHAR, project VARCHAR, branch VARCHAR, entry_count BIGINT)"
        )
        db = self.build(sessions_ddl=ddl)
        self.commit({"README.md": "x"}, date=T0 - DAY)
        merge = self.commit(
            {"harness-climb/gates/t1-r1.json": json.dumps(gate_json())}, date=T0
        )
        got = hc_field_gate.field_gate(
            self.repo,
            "t1",
            1,
            merge,
            f"{AFTER} {merge}\n",
            None,
            AFTER + 9 * DAY,
            lambda: db,
        )
        self.assertEqual(got["candidate"], "inconclusive")
        self.assertEqual(
            {v["reason"] for v in got["harnesses"].values()}, {"version-unavailable"}
        )
        with self.assertRaises(hc_db.VersionUnavailable):
            hc_db.load_rows(db, gate_json()["targeted_query"], AFTER, AFTER + DAY)


if __name__ == "__main__":
    main()
