from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "skills" / "land" / "scripts" / "merge_policy.py"

# A stand-in for `gh`: it serves one JSON reply for each call shape.
FAKE_GH = """#!/usr/bin/env python3
import json, os, sys
state = json.load(open(os.environ["FAKE_GH_STATE"]))
args = sys.argv[1:]
if args[:2] == ["pr", "view"]:
    key = "view"
elif args[:2] == ["api", "graphql"]:
    key = "graphql"
elif args[0] == "api" and "/rules/branches/" in args[1]:
    key = "rules"
else:
    sys.exit(f"unexpected gh call: {args}")
reply = state[key]
if "error" in reply:
    print(reply["error"], file=sys.stderr)
    sys.exit(1)
print(json.dumps(reply["ok"]))
"""

BOT = {"__typename": "Bot", "login": "claude"}
HUMAN = {"__typename": "User", "login": "sam"}
AUTHOR = {"__typename": "User", "login": "paul"}


def merged(
    *approvers: dict[str, str], author: dict[str, str] = AUTHOR
) -> dict[str, Any]:
    return {
        "author": author,
        "reviews": {"nodes": [{"author": approver} for approver in approvers]},
    }


def review(author: dict[str, str], state: str, oid: str = "HEAD") -> dict[str, Any]:
    return {"author": author, "state": state, "commit": {"oid": oid}}


def pull_request_rule(count: int, methods: list[str] | None = None) -> dict[str, Any]:
    return {
        "type": "pull_request",
        "parameters": {
            "required_approving_review_count": count,
            "allowed_merge_methods": methods or ["merge", "squash", "rebase"],
        },
    }


class MergePolicyCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.dir = Path(self._tmp.name)
        gh = self.dir / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        self.pr: dict[str, Any] = {
            "state": "OPEN",
            "isDraft": False,
            "headRefOid": "HEAD",
            "reviewDecision": None,
            "isMergeQueueEnabled": False,
            "author": AUTHOR,
            "baseRef": {"branchProtectionRule": None},
            "latestOpinionatedReviews": {"nodes": []},
        }
        self.repository: dict[str, Any] = {
            "viewerPermission": "ADMIN",
            "autoMergeAllowed": True,
            "deleteBranchOnMerge": True,
            "squashMergeAllowed": True,
            "mergeCommitAllowed": True,
            "rebaseMergeAllowed": True,
            "mergify0": None,
            "mergify1": None,
            "mergify2": None,
            "pullRequest": self.pr,
            "pullRequests": {"nodes": [merged() for _ in range(6)]},
        }
        self.state: dict[str, Any] = {
            "view": {
                "ok": {
                    "number": 7,
                    "baseRefName": "main",
                    "url": "https://github.com/acme/app/pull/7",
                }
            },
            "graphql": {"ok": {"data": {"repository": self.repository}}},
            "rules": {"ok": [pull_request_rule(0)]},
        }

    def history(self, *nodes: dict[str, Any]) -> None:
        self.repository["pullRequests"]["nodes"] = list(nodes)

    def reviews(self, *nodes: dict[str, Any]) -> None:
        self.pr["latestOpinionatedReviews"]["nodes"] = list(nodes)

    def run_cli(self) -> subprocess.CompletedProcess[str]:
        state = self.dir / "state.json"
        state.write_text(json.dumps(self.state))
        env = {
            **os.environ,
            "PATH": f"{self.dir}{os.pathsep}{os.environ['PATH']}",
            "FAKE_GH_STATE": str(state),
        }
        return subprocess.run(
            [sys.executable, str(SCRIPT), "7"],
            capture_output=True,
            text=True,
            check=False,
            env=env,
        )

    def policy(self) -> dict[str, Any]:
        result = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)


class GateTest(MergePolicyCase):
    def test_solo_repo_needs_an_affinage_round(self) -> None:
        policy = self.policy()
        self.assertEqual(policy["gate"], "affinage")
        self.assertIsNone(policy["stamp_bot"])

    def test_bot_that_approves_most_merges_must_stamp(self) -> None:
        self.state["rules"]["ok"] = [pull_request_rule(1)]
        self.history(merged(BOT), merged(BOT, BOT), merged(HUMAN))
        self.pr["reviewDecision"] = "REVIEW_REQUIRED"
        policy = self.policy()
        self.assertEqual(policy["gate"], "bot-stamp")
        self.assertEqual(policy["stamp_bot"], "claude[bot]")

    def test_stamp_on_an_old_head_does_not_count(self) -> None:
        self.history(merged(BOT), merged(BOT))
        self.reviews(review(BOT, "APPROVED", "OLD"))
        self.pr["reviewDecision"] = "APPROVED"
        self.assertEqual(self.policy()["gate"], "bot-stamp")

    def test_stamp_on_the_head_clears_the_gate(self) -> None:
        self.history(merged(BOT), merged(BOT))
        self.reviews(review(BOT, "APPROVED"))
        for decision in ("APPROVED", None):
            with self.subTest(decision=decision):
                self.pr["reviewDecision"] = decision
                self.assertEqual(self.policy()["gate"], "approved")

    def test_stamp_that_leaves_the_rule_open_needs_a_human(self) -> None:
        self.history(merged(BOT), merged(BOT))
        self.reviews(review(BOT, "APPROVED"))
        self.pr["reviewDecision"] = "REVIEW_REQUIRED"
        self.assertEqual(self.policy()["gate"], "human")

    def test_required_approval_without_an_approving_bot_needs_a_human(self) -> None:
        self.state["rules"]["ok"] = [pull_request_rule(1)]
        self.history(merged(HUMAN), merged(HUMAN), merged(BOT))
        self.pr["reviewDecision"] = "REVIEW_REQUIRED"
        self.assertEqual(self.policy()["gate"], "human")

    def test_required_approval_without_history_needs_a_human(self) -> None:
        self.history()
        self.pr["reviewDecision"] = "REVIEW_REQUIRED"
        self.assertEqual(self.policy()["gate"], "human")

    def test_human_convention_without_a_rule_needs_a_human(self) -> None:
        self.history(merged(HUMAN), merged(HUMAN), merged())
        self.assertEqual(self.policy()["gate"], "human")

    def test_human_approval_clears_the_gate(self) -> None:
        self.history(merged(HUMAN), merged(HUMAN))
        self.reviews(review(HUMAN, "APPROVED"))
        for decision in ("APPROVED", None):
            with self.subTest(decision=decision):
                self.pr["reviewDecision"] = decision
                self.assertEqual(self.policy()["gate"], "approved")

    def test_human_change_request_blocks_a_solo_repo(self) -> None:
        self.reviews(review(HUMAN, "CHANGES_REQUESTED", "OLD"))
        self.assertEqual(self.policy()["gate"], "human")

    def test_human_change_request_beats_a_bot_stamp(self) -> None:
        self.history(merged(BOT), merged(BOT))
        self.reviews(review(BOT, "APPROVED"), review(HUMAN, "CHANGES_REQUESTED"))
        self.assertEqual(self.policy()["gate"], "human")

    def test_bot_authored_merges_do_not_count_as_history(self) -> None:
        self.history(merged(BOT), merged(BOT), *[merged(author=BOT) for _ in range(9)])
        self.assertEqual(self.policy()["stamp_bot"], "claude[bot]")

    def test_classic_protection_counts_as_a_required_approval(self) -> None:
        self.pr["baseRef"]["branchProtectionRule"] = {
            "requiresApprovingReviews": True,
            "requiredApprovingReviewCount": 2,
        }
        policy = self.policy()
        self.assertEqual(policy["required_approvals"], 2)
        self.assertEqual(policy["gate"], "human")


class TransportTest(MergePolicyCase):
    def test_auto_merge_binds_the_head_and_picks_an_allowed_method(self) -> None:
        self.state["rules"]["ok"] = [pull_request_rule(0, ["merge", "rebase"])]
        self.repository["mergeCommitAllowed"] = False
        policy = self.policy()
        self.assertEqual(policy["transport"], "auto")
        self.assertEqual(
            policy["merge_command"],
            "gh pr merge 7 -R acme/app --match-head-commit HEAD --auto --rebase",
        )

    def test_direct_merge_deletes_the_branch_when_the_repo_does_not(self) -> None:
        self.repository["autoMergeAllowed"] = False
        self.repository["deleteBranchOnMerge"] = False
        policy = self.policy()
        self.assertEqual(policy["transport"], "direct")
        self.assertEqual(
            policy["merge_command"],
            "gh pr merge 7 -R acme/app --match-head-commit HEAD"
            " --squash --delete-branch",
        )

    def test_native_queue_never_deletes_the_branch(self) -> None:
        self.pr["isMergeQueueEnabled"] = True
        self.repository["autoMergeAllowed"] = False
        self.repository["deleteBranchOnMerge"] = False
        policy = self.policy()
        self.assertEqual(policy["transport"], "merge-queue")
        self.assertEqual(
            policy["merge_command"],
            "gh pr merge 7 -R acme/app --match-head-commit HEAD --auto",
        )

    def test_mergify_queue_rules_select_the_queue_comment(self) -> None:
        self.repository["mergify1"] = {"text": "queue_rules:\n  - name: default\n"}
        policy = self.policy()
        self.assertEqual(policy["transport"], "mergify")
        self.assertEqual(
            policy["merge_command"],
            "gh pr comment 7 -R acme/app --body '@mergifyio queue'",
        )

    def test_mergify_config_without_queue_rules_is_not_a_queue(self) -> None:
        self.repository["mergify0"] = {
            "text": "# queue_rules: none\npull_request_rules: []\n"
        }
        self.assertEqual(self.policy()["transport"], "auto")


class BlockerTest(MergePolicyCase):
    def test_blockers_name_draft_permission_and_method(self) -> None:
        self.pr["isDraft"] = True
        self.repository["viewerPermission"] = "READ"
        self.state["rules"]["ok"] = [pull_request_rule(0, ["rebase"])]
        self.repository["rebaseMergeAllowed"] = False
        policy = self.policy()
        self.assertEqual(len(policy["blockers"]), 3)
        self.assertIsNone(policy["merge_command"])

    def test_no_blockers_on_a_ready_pull_request(self) -> None:
        self.assertEqual(self.policy()["blockers"], [])


class FailureTest(MergePolicyCase):
    def test_each_failed_read_stops_without_a_policy(self) -> None:
        for call in ("view", "graphql", "rules"):
            with self.subTest(call=call):
                saved = self.state[call]
                self.state[call] = {"error": "HTTP 502"}
                result = self.run_cli()
                self.state[call] = saved
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertIn("HTTP 502", result.stderr)

    def test_plan_without_rulesets_means_no_rules(self) -> None:
        self.state["rules"] = {
            "error": "gh: Upgrade to GitHub Pro or make this repository public "
            "to enable this feature. (HTTP 403)"
        }
        self.assertEqual(self.policy()["gate"], "affinage")


if __name__ == "__main__":
    unittest.main()
