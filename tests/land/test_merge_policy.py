from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "skills" / "land" / "scripts" / "merge_policy.py"

# A stand-in for `gh`: it serves one JSON reply for each call shape.
# `landed` maps a path to its number of new commits on the base branch.
FAKE_GH = r"""#!/usr/bin/env python3
import json, os, re, sys
state = json.load(open(os.environ["FAKE_GH_STATE"]))
args = sys.argv[1:]
if args[:2] == ["pr", "view"]:
    key = "view"
elif args[:2] == ["api", "graphql"]:
    key = "landed" if "history(" in " ".join(args) else "graphql"
elif args[0] == "api":
    path = args[-1]
    key = next(name for name in ("rules", "files", "compare") if f"/{name}" in path)
else:
    sys.exit(f"unexpected gh call: {args}")
reply = state[key]
if "error" in reply:
    print(reply["error"], file=sys.stderr)
    sys.exit(1)
if key == "landed":
    asked = re.findall(r'(\w+): history\([^)]*path: ("[^"]*")', " ".join(args))
    target = {
        alias: {"totalCount": reply["ok"].get(json.loads(path), 0)}
        for alias, path in asked
    }
    reply = {"ok": {"data": {"repository": {"ref": {"target": target}}}}}
print(json.dumps(reply["ok"]))
"""

BOT = {"__typename": "Bot", "login": "claude"}
HUMAN = {"__typename": "User", "login": "sam"}
AUTHOR = {"__typename": "User", "login": "paul"}
HOUR = timedelta(hours=1)
DONE = "status: ok\nnext: done\nartifact: none\n"
NO_AGE = "- Fresh review: skipped (--no-age)\n"


def merged(
    *approvers: dict[str, str], author: dict[str, str] = AUTHOR
) -> dict[str, Any]:
    return {
        "author": author,
        "reviews": {"nodes": [{"author": approver} for approver in approvers]},
    }


def ago(age: timedelta) -> str:
    return (datetime.now(UTC) - age).strftime("%Y-%m-%dT%H:%M:%SZ")


def review(
    author: dict[str, str], state: str, oid: str = "HEAD", age: timedelta = HOUR
) -> dict[str, Any]:
    return {
        "author": author,
        "state": state,
        "submittedAt": ago(age),
        "commit": {"oid": oid},
    }


def commit(oid: str, age: timedelta) -> dict[str, Any]:
    return {"commit": {"oid": oid, "committedDate": ago(age)}}


def comment(
    author: dict[str, str],
    age: timedelta = HOUR,
    body: str = "This flag also deletes the newest file.",
    mine: bool = False,
) -> dict[str, Any]:
    """Build one issue comment, review body, or thread comment."""
    return {
        "author": author,
        "body": body,
        "viewerDidAuthor": mine,
        "createdAt": ago(age),
        "submittedAt": ago(age),
        "pullRequestReview": {"submittedAt": ago(age)},
    }


def thread(*comments: dict[str, Any], resolved: bool = False) -> dict[str, Any]:
    opening, *replies = comments
    nodes = [{**opening, "replyTo": None}]
    nodes += [{**reply, "replyTo": {"id": "opening"}} for reply in replies]
    return {"isResolved": resolved, "comments": {"nodes": nodes}}


def git(cwd: Path, *args: str) -> None:
    identity = ["-c", "user.name=t", "-c", "user.email=t@example.test"]
    subprocess.run(["git", *identity, *args], cwd=cwd, check=True, capture_output=True)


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
            "commits": {"nodes": [commit("HEAD", timedelta(days=3))]},
            "comments": {"nodes": []},
            "reviews": {"nodes": []},
            "reviewThreads": {"nodes": []},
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
            "wiki": None,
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
            "files": {"ok": [[{"filename": "src/app.py", "changes": 80}]]},
            "compare": {"ok": {"files": []}},
            "landed": {"ok": {}},
        }
        self.clone = self.dir / "clone"
        git(self.dir, "init", "-q", str(self.clone))
        git(self.clone, "remote", "add", "origin", "git@github.com:Acme/app.git")
        git(self.clone, "commit", "-q", "--allow-empty", "-m", "start")
        git(self.clone, "worktree", "add", "-q", str(self.dir / "linked"))

    def history(self, *nodes: dict[str, Any]) -> None:
        self.repository["pullRequests"]["nodes"] = list(nodes)

    def reviews(self, *nodes: dict[str, Any]) -> None:
        self.pr["latestOpinionatedReviews"]["nodes"] = list(nodes)

    def feedback(self, **connections: list[dict[str, Any]]) -> None:
        for name in ("comments", "reviews", "reviewThreads"):
            self.pr[name] = {"nodes": connections.get(name, [])}

    def files(self, changes: dict[str, int]) -> None:
        self.state["files"]["ok"] = [
            [{"filename": name, "changes": count}] for name, count in changes.items()
        ]

    def report(self, age: timedelta, text: str = DONE) -> None:
        """Write an affinage report in a linked worktree of the clone."""
        report = self.dir / "linked" / ".cheese" / "affinage" / "pr-7.md"
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text(text)
        written = (datetime.now(UTC) - age).timestamp()
        os.utime(report, (written, written))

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
            cwd=self.clone,
        )

    def policy(self) -> dict[str, Any]:
        result = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)


class GateTest(MergePolicyCase):
    def test_solo_repo_without_a_review_needs_an_affinage_round(self) -> None:
        policy = self.policy()
        self.assertEqual(policy["gate"], "affinage")
        self.assertEqual(policy["stale"], "no review is on record")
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
                self.assertEqual(self.policy()["gate"], "clear")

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
                self.assertEqual(self.policy()["gate"], "clear")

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


class FreshnessTest(MergePolicyCase):
    def assert_stale(self, reason: str) -> None:
        policy = self.policy()
        self.assertEqual(policy["gate"], "affinage")
        self.assertEqual(policy["stale"], reason)
        self.assertEqual(policy["affinage_command"], "/affinage 7 --auto --plate")

    def assert_fresh(self) -> None:
        policy = self.policy()
        self.assertIsNone(policy["stale"])
        self.assertEqual(policy["gate"], "clear")

    def test_recent_affinage_report_is_a_fresh_review(self) -> None:
        self.report(23 * HOUR)
        self.assert_fresh()
        self.assertEqual(self.policy()["last_review"]["source"], "affinage")

    def test_report_over_a_day_old_is_stale(self) -> None:
        self.report(25 * HOUR)
        self.assert_stale("the last review is over a day old")

    def test_approval_over_a_day_old_is_stale(self) -> None:
        self.history(merged(BOT), merged(BOT))
        self.reviews(review(BOT, "APPROVED", age=25 * HOUR))
        self.assert_stale("the last review is over a day old")

    def test_newer_affinage_round_refreshes_an_old_approval(self) -> None:
        self.history(merged(HUMAN), merged(HUMAN))
        self.reviews(review(HUMAN, "APPROVED", age=25 * HOUR))
        self.report(HOUR)
        self.assert_fresh()

    def test_advisory_bot_approval_is_not_a_review(self) -> None:
        self.reviews(review(BOT, "APPROVED"))
        self.assert_stale("no review is on record")

    def test_round_without_a_fresh_review_does_not_count(self) -> None:
        self.report(HOUR, DONE + NO_AGE)
        self.assert_stale("no review is on record")

    def test_unfinished_round_does_not_count(self) -> None:
        for slug in (
            "status: ok\nnext: cure\n",
            "status: halt: merge-conflicts-need-human\nnext: done\n",
        ):
            with self.subTest(slug=slug):
                self.report(HOUR, slug)
                self.assert_stale("no review is on record")

    def test_report_of_another_repository_does_not_count(self) -> None:
        self.report(HOUR)
        git(self.clone, "remote", "set-url", "origin", "git@github.com:acme/other.git")
        self.assert_stale("no review is on record")

    def test_significant_work_on_the_pull_request_is_stale(self) -> None:
        self.report(5 * HOUR)
        self.pr["commits"]["nodes"] = [commit("OLD", 9 * HOUR), commit("HEAD", HOUR)]
        for changes, stale in ((50, False), (51, True)):
            with self.subTest(changes=changes):
                self.state["compare"]["ok"]["files"] = [
                    {"filename": "src/app.py", "changes": changes},
                    {"filename": "src/merged_from_main.py", "changes": 900},
                    {"filename": "README.md", "changes": 900},
                ]
                if stale:
                    self.assert_stale("51 lines changed here after the last review")
                else:
                    self.assert_fresh()

    def test_rewritten_branch_is_stale(self) -> None:
        self.report(5 * HOUR)
        self.pr["commits"]["nodes"] = [commit("HEAD", HOUR)]
        self.assert_stale("the branch was rewritten after the last review")

    def test_landed_work_in_the_same_code_is_stale(self) -> None:
        self.report(5 * HOUR)
        self.state["landed"]["ok"] = {"src/app.py": 2}
        self.assert_stale("main changed src/app.py after the last review")

    def test_landed_docs_and_lockfiles_are_not_significant(self) -> None:
        self.report(5 * HOUR)
        self.files({"src/app.py": 80, "README.md": 4, "uv.lock": 9})
        self.state["landed"]["ok"] = {"README.md": 2, "uv.lock": 3}
        self.assert_fresh()

    def test_landed_work_is_found_past_the_first_batch(self) -> None:
        self.report(5 * HOUR)
        self.files({f"src/f{index}.py": 1 for index in range(120)})
        self.state["landed"]["ok"] = {"src/f119.py": 1}
        self.assert_stale("main changed src/f119.py after the last review")

    def test_new_comments_are_stale(self) -> None:
        self.report(5 * HOUR)
        cases = {
            "bot thread": {"reviewThreads": [thread(comment(BOT))]},
            "person thread": {"reviewThreads": [thread(comment(HUMAN))]},
            "person answer": {
                "reviewThreads": [thread(comment(BOT, 9 * HOUR), comment(HUMAN))]
            },
            "bot review body": {"reviews": [comment(BOT)]},
            "person issue comment": {"comments": [comment(HUMAN)]},
            "own issue comment": {"comments": [comment(AUTHOR, mine=True)]},
        }
        for name, feedback in cases.items():
            with self.subTest(name):
                self.feedback(**feedback)
                self.assert_stale("1 comment arrived after the last review")
        self.feedback(comments=[comment(HUMAN)], reviews=[comment(BOT)])
        self.assert_stale("2 comments arrived after the last review")

    def test_comments_that_need_no_new_round_are_fresh(self) -> None:
        self.report(5 * HOUR)
        signed = "Fixed.\n\nagent on behalf of paul"
        cases = {
            "before the review": {
                "comments": [comment(HUMAN, 6 * HOUR)],
                "reviews": [comment(BOT, 6 * HOUR)],
                "reviewThreads": [thread(comment(BOT, 6 * HOUR))],
            },
            "resolved thread": {"reviewThreads": [thread(comment(BOT), resolved=True)]},
            "bot answer": {
                "reviewThreads": [thread(comment(BOT, 9 * HOUR), comment(BOT))]
            },
            "bot notice": {"comments": [comment(BOT)]},
            "empty review body": {"reviews": [comment(HUMAN, body="")]},
            "agent reply": {
                "comments": [comment(AUTHOR, body=signed, mine=True)],
                "reviewThreads": [
                    thread(
                        comment(BOT, 9 * HOUR),
                        comment(AUTHOR, body=signed, mine=True),
                    )
                ],
            },
            "own bot command": {
                "comments": [comment(AUTHOR, body="@mergifyio queue", mine=True)]
            },
        }
        for name, feedback in cases.items():
            with self.subTest(name):
                self.feedback(**feedback)
                self.assert_fresh()

    def test_inline_comments_of_the_approval_are_not_new(self) -> None:
        self.history(merged(BOT), merged(BOT))
        approval = review(BOT, "APPROVED")
        self.reviews(approval)
        inline = comment(BOT)
        # GitHub can date an inline comment one second after its review.
        inline["createdAt"] = ago(HOUR - timedelta(seconds=1))
        inline["pullRequestReview"]["submittedAt"] = approval["submittedAt"]
        self.feedback(reviewThreads=[thread(inline)])
        self.assert_fresh()

    def test_a_missing_approval_outranks_a_stale_review(self) -> None:
        self.state["rules"]["ok"] = [pull_request_rule(1)]
        self.pr["reviewDecision"] = "REVIEW_REQUIRED"
        self.assertEqual(self.policy()["gate"], "human")
        self.history(merged(BOT), merged(BOT))
        policy = self.policy()
        self.assertEqual(policy["gate"], "bot-stamp")
        self.assertEqual(
            policy["affinage_command"], "/affinage 7 --auto --plate --no-age"
        )


class DocsAndWikiTest(MergePolicyCase):
    def test_docs_only_pull_request_skips_age(self) -> None:
        self.files({"README.md": 9, "docs/flow.png": 0, ".hallouminate/wiki/a.md": 3})
        policy = self.policy()
        self.assertTrue(policy["docs_only"])
        self.assertEqual(policy["gate"], "affinage")
        self.assertEqual(
            policy["affinage_command"], "/affinage 7 --auto --plate --no-age"
        )

    def test_docs_only_round_without_age_counts(self) -> None:
        self.files({"README.md": 9})
        self.report(HOUR, DONE + NO_AGE)
        self.assertEqual(self.policy()["gate"], "clear")

    def test_landed_work_in_the_same_docs_is_stale_for_docs(self) -> None:
        self.files({"README.md": 9})
        self.report(HOUR, DONE + NO_AGE)
        self.state["landed"]["ok"] = {"README.md": 1}
        self.assertEqual(
            self.policy()["stale"], "main changed README.md after the last review"
        )

    def test_agent_instructions_and_code_are_not_docs(self) -> None:
        for name in (
            "src/app.py",
            "requirements.txt",
            "AGENTS.md",
            "skills/land/SKILL.md",
            "skills/land/references/recipes.md",
            "claude/agents/Plan.md",
            "assets/logo.png",
        ):
            with self.subTest(name=name):
                self.files({"README.md": 9, name: 1})
                self.assertFalse(self.policy()["docs_only"])

    def test_wiki_is_reported_when_the_repository_has_one(self) -> None:
        self.assertFalse(self.policy()["wiki"])
        self.repository["wiki"] = {"__typename": "Tree"}
        self.assertTrue(self.policy()["wiki"])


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
        self.report(HOUR)
        for call in ("view", "graphql", "rules", "files", "landed"):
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
