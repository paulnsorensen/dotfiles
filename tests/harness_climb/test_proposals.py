"""The native routine calls the installed ledger CLI between field checks and measurement."""

from __future__ import annotations

import json
from typing import Any

from .support import gate_json, run_cli
from .test_field_gate import AFTER, DAY, T0, side, window_rows
from .test_ledger import LedgerCase


class RoutineTests(LedgerCase):
    def run_ledger(self, action: str, *args: str, code: int = 0) -> dict[str, Any]:
        proc = run_cli(
            "ledger", action, "--thread", "t1", "--repo", str(self.repo),
            "--state-dir", str(self.state), "--target", "dotfiles", *args,
        )  # fmt: skip
        self.assertEqual(proc.returncode, code, proc.stderr or proc.stdout)
        return self.out(proc)

    def block(
        self, n: int, reason: str = "privacy", *args: str, code: int = 0
    ) -> dict[str, Any]:
        return self.run_ledger(
            "blocked", "--round", str(n), "--blocker", reason, *args, code=code
        )

    def test_no_choice_counts_once_and_unchanged_blockers_stay_paused(self) -> None:
        self.assertEqual(self.run_ledger("proposal-check")["next_round"], 1)
        self.assertEqual(self.block(1)["next_round"], 2)
        self.assertEqual(self.block(1, code=1)["status"], "refused")
        self.assertEqual(self.block(3, code=1)["status"], "refused")
        self.assertEqual(self.block(2, "unchanged")["status"], "ok")
        paused = self.block(3, "no-eligible", code=1)
        self.assertEqual(paused["reason"], "no-eligible-proposal")
        self.assertEqual(paused["next_round"], 4)
        self.assertEqual(
            paused["outcomes"],
            {
                "rounds": 3,
                "kept": 0,
                "inconclusive": 0,
                "reverted": 0,
                "pending": 0,
                "blocked": 3,
            },
        )
        before = self.ledger_file().read_text()
        self.commit({"README.md": "an unrelated release\n"})
        self.assertEqual(self.run_ledger("proposal-check", code=1), paused)
        self.assertEqual(self.block(4, code=1)["status"], "refused")
        self.assertEqual(self.ledger_file().read_text(), before)

    def test_recheck_only_the_paths_the_critic_blocked_then_resume_once(self) -> None:
        # A legacy scope refusal, a query refusal, and a rejected instruction.
        paths = ["skills/local/SKILL.md", "tests/local.bats"]
        saved = self.state / "t1/rounds/r3/critic.json"
        saved.parent.mkdir(parents=True)
        violations = [
            {"check": "scope", "category": "vendored", "path": paths[0]},
            {"check": "scope", "category": "outside-allowlist", "path": paths[1]},
            {"check": "tag", "category": "tag-mismatch", "path": paths[1]},
        ]
        saved.write_text(
            json.dumps({"passed": False, "failures": 1, "violations": violations})
        )
        for n, candidate in [
            (1, "pending"),
            (2, "n/a"),
            (3, "n/a"),
            (4, "n/a"),
            (5, "rejected"),
        ]:
            self.ledger(
                "append", **self.fields(round=n, candidate=candidate, merge="none")
            )
        self.ledger(
            "append",
            **self.fields(
                round=1,
                claude="inconclusive",
                codex="inconclusive",
                candidate="inconclusive",
            ),
        )
        self.commit({"skills/other/SKILL.md": "irrelevant\n"})
        self.assertEqual(
            self.run_ledger("proposal-check", code=1)["reason"], "no-eligible-proposal"
        )
        self.commit({paths[0]: "a local skill now owns this path\n"})
        before = self.ledger_file().read_text()
        self.assertEqual(self.ledger("stop-check")[0], 1)
        result = self.run_ledger("proposal-check")
        self.assertEqual(
            result["resumed"], {"after": 5, "round": 3, "reason": "scope-cleared"}
        )
        self.assertEqual(
            result["outcomes"],
            {
                "rounds": 5,
                "kept": 0,
                "inconclusive": 1,
                "reverted": 0,
                "pending": 0,
                "blocked": 4,
            },
        )
        self.assertNotIn(paths[0], json.dumps(result))
        self.assertEqual(result["next_round"], 6)
        self.assertFalse(result["stop"])
        self.assertNotIn("resumed", self.run_ledger("proposal-check"))
        self.assertEqual(
            self.ledger_file().read_text(),
            before + "resume_after=5 | round_cleared=3 | reason=scope-cleared\n",
        )
        for n in (6, 7, 8):
            self.block(n, code=1 if n == 8 else 0)
        self.assertEqual(
            self.run_ledger("proposal-check", code=1)["status"], "needs-human"
        )

    def test_scope_change_does_not_clear_a_mixed_privacy_refusal(self) -> None:
        path = self.state / "t1/rounds/r1/critic.json"
        path.parent.mkdir(parents=True)
        path.write_text(
            json.dumps(
                {
                    "passed": False,
                    "violations": [
                        {
                            "check": "scope",
                            "category": "outside-allowlist",
                            "path": "agents/lib/example.js",
                        },
                        {"check": "leakage", "category": "prompt"},
                    ],
                }
            )
        )
        for n in (1, 2, 3):
            self.ledger("append", **self.fields(round=n, candidate="rejected"))
        self.assertEqual(
            self.run_ledger("proposal-check", code=1)["reason"], "no-eligible-proposal"
        )

    def test_test_only_changes_and_missing_evidence_cannot_resume(self) -> None:
        saved = self.state / "t1/rounds/r1/critic.json"
        saved.parent.mkdir(parents=True)
        saved.write_text(
            json.dumps(
                {
                    "passed": False,
                    "violations": [
                        {
                            "check": "scope",
                            "category": "outside-allowlist",
                            "path": "tests/local.bats",
                        },
                    ],
                }
            )
        )
        for n in (1, 2, 3):
            self.block(n, "scope", code=1 if n == 3 else 0)
        self.assertEqual(
            self.run_ledger("proposal-check", code=1)["status"], "needs-human"
        )

    def test_summary_credits_a_measured_fix_once_not_a_pending_pr(self) -> None:
        merge = self.commit(
            {
                "skills/local/SKILL.md": "edit",
                "harness-climb/gates/t1-r1.json": json.dumps(gate_json(min_sessions=4)),
            },
            date=T0,
        )
        self.ledger(
            "append",
            **self.fields(
                candidate="pending", claude="pending", codex="pending", merge="none"
            ),
        )
        before = self.run_ledger("proposal-check")["outcomes"]
        self.assertEqual((before["kept"], before["pending"]), (0, 1))
        history = self.dir / "sync.log"
        history.write_text(f"{AFTER} {merge}\n")
        rows = self.write_json(
            "rows.json",
            [
                row
                for harness in ("claude", "codex")
                for row in window_rows(harness, side(10), side(5))
            ],
        )
        proc = run_cli(
            "field-gate", "--thread", "t1", "--round", "1", "--repo", str(self.repo),
            "--state-dir", str(self.state), "--merge", merge, "--history", str(history),
            "--rows", str(rows), "--now", str(AFTER + 9 * DAY),
        )  # fmt: skip
        self.assertEqual(proc.returncode, 0, proc.stderr)
        result = self.out(proc)
        self.assertEqual(result["candidate"], "keep")
        verdicts = {name: data["verdict"] for name, data in result["harnesses"].items()}
        rc, _ = self.ledger(
            "append",
            **self.fields(merge=merge, candidate=result["candidate"], **verdicts),
        )
        self.assertEqual(rc, 0)
        after = self.run_ledger("proposal-check")["outcomes"]
        self.assertEqual((after["rounds"], after["kept"], after["pending"]), (1, 1, 0))

    def test_only_the_blocking_component_field_verdict_reopens_proposals(self) -> None:
        merge = self.merge_branch(
            {
                "harness-climb/gates/t1-r1.json": json.dumps(gate_json()),
                "harness-climb/gates/t1-r2.json": json.dumps(
                    gate_json(rnd=2, component="hook")
                ),
            }
        )
        for n in (1, 2):
            self.ledger(
                "append", **self.fields(round=n, candidate="pending", merge="none")
            )
        self.block(3, "in-flight", "--component", "skill")
        self.block(4)
        self.block(5, code=1)
        for n in (2, 1):
            self.ledger(
                "append",
                **self.fields(
                    round=n,
                    merge=merge,
                    claude="inconclusive",
                    codex="inconclusive",
                    candidate="inconclusive",
                ),
            )
            result = self.run_ledger("proposal-check", code=1 if n == 2 else 0)
            self.assertEqual(result["outcomes"]["pending"], n - 1)
        self.assertEqual(result["resumed"]["reason"], "field-check-complete")
        self.assertEqual(result["outcomes"]["inconclusive"], 2)

    def test_hard_stop_wins_and_tilth_cannot_record_a_dotfiles_block(self) -> None:
        rc, _ = self.ledger("blocked", target="tilth", round=1, blocker="scope")
        self.assertEqual(rc, 1)
        self.assertFalse(self.ledger_file().exists())
        for n in (1, 2, 3):
            self.ledger(
                "append",
                **self.fields(
                    round=n,
                    claude="revert",
                    codex="revert",
                    candidate="revert",
                ),
            )
        self.assertTrue(self.run_ledger("proposal-check")["stop"])
        self.assertEqual(self.run_ledger("proposal-check")["status"], "stopped")
