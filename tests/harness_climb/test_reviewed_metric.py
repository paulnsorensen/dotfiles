"""The reviewed dotfiles measurement freezes and runs by Git identity, never by path input."""

from __future__ import annotations

import json
import os
from typing import Any

from .support import DAY, ROOT, T0, RepoCase, gate_json, make_db, run_cli
from .test_db import OTHER_DDL, SESSIONS_DDL, session_row
from .test_freeze import needs_duckdb
from .test_lone_read_metric import RAW_DDL, call, raw_rows

METRIC = "skills/harness-climb/metrics/lone-read-turns.sql"
REFERENCE = {
    "id": "lone-read-turns",
    "blob": "b5c7c85000f9948d255a56f74348aee1ae416bdf",
}
GATE = "harness-climb/gates/t1-r1.json"
FLAGS = ("--targeted-metric", "lone-read-turns")


def metric_gate(**fields: Any) -> dict[str, Any]:
    gate = gate_json(targeted_metric=REFERENCE, **fields)
    del gate["targeted_query"]
    return gate


class ReviewedMetricTests(RepoCase):
    def setUp(self) -> None:
        super().setUp()
        self.sql = (ROOT / METRIC).read_text()
        self.commit({METRIC: self.sql, "AGENTS.md": "base\n"}, date=T0 - DAY)
        self.git("checkout", "-qb", "harness-climb/t1/r1")
        self.commit({"AGENTS.md": "Batch independent reads.\n"}, date=T0 - 1)
        self.db = self.dir / "sessions.duckdb"
        self.env = {
            "SESSIONS_DB": str(self.db),
            "HOME": str(self.dir),
            "CODEX_HOME": str(self.dir / "codex"),
            "XDG_CACHE_HOME": str(self.dir / "cache"),
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_SYSTEM": os.devnull,
            "GIT_COMMITTER_DATE": f"{T0} +0000",
        }

    def cli(self, command: str, *args: str, code: int = 0) -> dict[str, Any]:
        proc = run_cli(
            command, "--thread", "t1", "--round", "1", "--state-dir", str(self.state),
            *args, cwd=self.repo, env=self.env,
        )  # fmt: skip
        self.assertEqual(proc.returncode, code, proc.stderr or proc.stdout)
        self.assertNotIn("WITH RECURSIVE", proc.stdout + proc.stderr)
        return self.out(proc)

    def freeze(self, *args: str, code: int = 0) -> dict[str, Any]:
        return self.cli("freeze", "--component", "global-doc", *args, code=code)

    def prepare(self) -> None:
        # Two sessions per window. In the first window one of two turns scores.
        entries = [
            ("b0", "u", None, "user", {"content": self.sql.splitlines()[0]}, False)
        ]
        sessions = []
        for sid in ("b0", "b1", "a0", "a1"):
            before = sid.startswith("b")
            start = T0 - 600 if before else T0 + 600
            sessions.append(session_row("claude", sid, start, start + 10, "1", 2))
            tool = "tilth_read" if before else "Bash"
            entries.extend(
                [
                    (sid, "x", None, "assistant", call("1", "t1", "tilth_read"), False),
                    (sid, "y", "x", "assistant", call("2", "t2", tool), False),
                ]
            )
        make_db(
            self.db,
            SESSIONS_DDL,
            *OTHER_DDL,
            RAW_DDL,
            "CREATE TABLE schema_info AS SELECT 3 AS version",
            *sessions,
            raw_rows(T0, entries),
            "UPDATE sessions SET project = '/work/unbatched'",
            "INSERT INTO tool_results (harness, sessionId, is_error) "
            "SELECT harness, sessionId, 'false' FROM sessions",
            "INSERT INTO model_turns (harness, sessionId, context_tokens) "
            "SELECT harness, sessionId, 100 FROM sessions",
        )
        rollout = self.dir / "codex/sessions/sample.jsonl"
        rollout.parent.mkdir(parents=True)
        payload = {"role": "user", "type": "message", "content": "sample"}
        rollout.write_text(json.dumps({"type": "response_item", "payload": payload}))
        tags = self.write_json("tags.json", {"AGENTS.md": "global-doc"})
        critic = self.cli(
            "critic",
            "--tags",
            str(tags),
            "--budget-cmd",
            "git diff --check main...HEAD",
        )
        self.assertEqual(critic["status"], "pass")

    @needs_duckdb
    def test_freeze_and_field_use_only_the_reviewed_git_blob(self) -> None:
        self.prepare()
        # Neither copying the file nor editing the SQL grants the exception.
        for option, text in (
            ("--targeted-query-file", METRIC),
            ("--targeted-query", self.sql + "\n-- edit"),
        ):
            refused = self.freeze(option, text, code=1)
            self.assertIn("project, prompt", refused["reason"])
            self.assertFalse((self.repo / GATE).exists())

        (self.repo / METRIC).write_text("not SQL")
        frozen = self.freeze(*FLAGS, "--min-sessions", "2")
        self.assertEqual(frozen["status"], "frozen")
        self.assertEqual(frozen["lab"]["verdict"], "held")
        expected = metric_gate(component="global-doc", min_sessions=2)
        self.assertEqual(json.loads(self.git("show", f"HEAD:{GATE}")), expected)
        self.assertEqual(frozen["gate"], expected)

        merge = frozen["commit"]
        self.commit({METRIC: "not SQL", GATE: "{}"})
        history = self.dir / "history"
        history.write_text(f"{T0} {merge}\n")
        result = self.cli(
            "field-gate",
            "--merge",
            merge,
            "--history",
            str(history),
            "--now",
            str(T0 + 8 * DAY),
        )
        self.assertEqual(result["gate"], expected)
        self.assertEqual(result["candidate"], "keep")
        target = result["harnesses"]["claude"]["target"]
        self.assertEqual((target["mean_before"], target["mean_after"]), (0.5, 0.0))

    def test_freeze_requires_one_source_and_the_exact_id(self) -> None:
        for args in (
            (),
            ("--targeted-metric", METRIC),
            (*FLAGS, "--targeted-query", "SELECT 1"),
            (*FLAGS, "--targeted-query-file", METRIC),
        ):
            with self.subTest(args=args):
                proc = run_cli(
                    "freeze", "--thread", "t1", "--round", "1", "--component",
                    "global-doc", *args, cwd=self.repo, env=self.env,
                )  # fmt: skip
                self.assertEqual(proc.returncode, 2)
                self.assertIn("--targeted-metric", proc.stderr)
        self.assertIn("critic", self.freeze(*FLAGS, code=1)["reason"])

    def record_pass(self, component: str = "global-doc") -> None:
        # Exercise freeze's own checks even for changes the critic would reject.
        record = self.state / "t1/rounds/r1/critic.json"
        record.parent.mkdir(parents=True, exist_ok=True)
        state = {
            "passed": True,
            "components": [component],
            "head": self.git("rev-parse", "HEAD"),
        }
        record.write_text(json.dumps(state))

    def test_freeze_rejects_other_targets_and_commands(self) -> None:
        self.record_pass("tilth-instructions")
        refused = self.cli(
            "freeze",
            "--component",
            "tilth-instructions",
            "--target",
            "tilth",
            *FLAGS,
            code=1,
        )
        self.assertIn("dotfiles", refused["reason"])
        self.record_pass()
        refused = self.freeze(*FLAGS, "--replay-cmd", "ignored", code=1)
        self.assertIn("metric", refused["reason"])
        self.env["HARNESS_CLIMB_TEST_LAB"] = "1"
        refused = self.freeze(*FLAGS, "--lab-cmd", "check=ignored", code=1)
        self.assertIn("metric", refused["reason"])

    def test_freeze_checks_both_commits_including_mode_and_missing_path(self) -> None:
        def refused(*args: str) -> None:
            self.record_pass()
            out = self.freeze(*FLAGS, *args, code=1)
            self.assertIn("metric", out["reason"])
            self.assertFalse((self.repo / GATE).exists())

        bad = self.commit({METRIC: self.sql + "\n"})
        refused()
        self.commit({METRIC: self.sql})
        refused("--base", bad)
        self.git("update-index", "--chmod=+x", METRIC)
        self.git("commit", "-qm", "mode only")
        refused()
        self.git("mv", METRIC, "other.sql")
        self.git("commit", "-qm", "wrong path")
        refused()

    @needs_duckdb
    def test_freeze_still_dry_runs_the_reviewed_query(self) -> None:
        self.record_pass()
        make_db(self.db, "CREATE TABLE schema_info AS SELECT 3 AS version")
        out = self.freeze(*FLAGS, code=1)
        self.assertIn("dry run", out["reason"])
        self.assertFalse((self.repo / GATE).exists())

    def field_error(self, *args: str) -> None:
        out = self.cli(
            "field-gate",
            "--merge",
            "HEAD",
            "--history",
            str(self.dir / "history"),
            *args,
            code=2,
        )
        self.assertIn("metric", out["error"])

    def test_field_refuses_substitutes_before_verdict(self) -> None:
        gate = metric_gate()
        self.commit({GATE: json.dumps(gate)})
        self.field_error("--rows", str(self.write_json("rows.json", [])))
        self.field_error("--rows", str(self.dir / "does-not-exist"))
        self.field_error("--target", "tilth")
        self.commit({METRIC: self.sql + "\n"})
        self.field_error()
        self.git("mv", METRIC, "other.sql")
        self.git("commit", "-qm", "missing source")
        self.field_error()

    def test_field_requires_an_exact_reference_and_no_extra_fields(self) -> None:
        gate = metric_gate()
        for fields in (
            {"targeted_metric": None},
            {"targeted_metric": {"id": "lone-read-turns"}},
            {"targeted_metric": {**REFERENCE, "blob": "0" * 40}},
            {"targeted_metric": {**REFERENCE, "id": "other"}},
            {"targeted_metric": {**REFERENCE, "path": METRIC}},
            {"targeted_metric": {**REFERENCE, "sql": "SELECT 1"}},
            {"targeted_query": "SELECT 1"},
            {"targeted_query": None},
            {"target": "tilth"},
            {"component": "tilth-instructions"},
            {"lab": {"commands": {"replay": "echo"}}},
            {"command": "echo"},
        ):
            with self.subTest(fields=fields):
                self.commit({GATE: json.dumps({**gate, **fields})})
                self.field_error()

    def test_field_rejects_duplicate_reference_fields(self) -> None:
        gate = json.dumps(metric_gate()).replace('"id":', '"id": "other", "id":')
        self.commit({GATE: gate})
        self.field_error()

    def test_freeze_rejects_missing_explicit_base(self) -> None:
        self.record_pass()
        out = self.freeze(*FLAGS, "--base", "absent", code=2)
        self.assertIn("base", out["error"])
        self.assertFalse((self.repo / GATE).exists())

    def test_git_replacement_cannot_substitute_other_bytes(self) -> None:
        self.commit({GATE: json.dumps(metric_gate())})
        self.git("replace", REFERENCE["blob"], self.git("rev-parse", "HEAD:AGENTS.md"))
        self.record_pass()
        refused = self.freeze(*FLAGS, code=1)
        self.assertIn("metric bytes", refused["reason"])
        self.field_error()
