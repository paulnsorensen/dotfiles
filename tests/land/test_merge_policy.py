from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
import tempfile
import unittest
from datetime import UTC, datetime, timedelta
from itertools import product
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "skills" / "land" / "scripts" / "merge_policy.py"

# A stand-in for `gh`: it serves one JSON reply for each call shape.
# `landed` lists the paths that differ between the base commits BEFORE and now.
FAKE_GH = r"""#!/usr/bin/env python3
import json, os, re, sys
state = json.load(open(os.environ["FAKE_GH_STATE"]))
args = sys.argv[1:]
if args[:2] == ["pr", "view"]:
    key = "view"
elif args[:2] == ["api", "graphql"]:
    query = " ".join(args)
    # Only the query for the newest commits of the default branch asks for a message.
    key = "landed" if "old0:" in query else "tip" if "message" in query else "graphql"
elif args[0] == "api" and args[2:] == ["--jq", ".status"]:
    key = "ancestry"
    # Only the claimed commit and the claimed branch, in this order, prove the claim.
    commit, branch = state.get("claim", ["", ""])
    owner, name = state["view"]["ok"]["url"].split("/")[3:5]
    branch = "refs%2Fheads%2F" + branch.replace("/", "%2F")
    if args[1] != f"repos/{owner}/{name}/compare/{commit}...{branch}":
        sys.exit(f"unexpected ancestry read: {args[1]}")
elif args[0] == "api":
    # The compare from the base lists the files of the reviewed pull request.
    shapes = {"rules": "/rules", "files": "/files", "activity": "/activity"}
    shapes |= {"reviewed": "/compare/main...", "compare": "/compare/"}
    key = next(name for name, part in shapes.items() if part in args[-1])
else:
    sys.exit(f"unexpected gh call: {args}")
if key != "view" and "expected_host" in state and os.getenv("GH_HOST") != state["expected_host"]:
    sys.exit("gh did not use the canonical host")
if key == "tip":
    owner, name = state["view"]["ok"]["url"].split("/")[3:5]
    if not {f"owner={owner}", f"name={name}"} <= set(args):
        sys.exit(f"the default branch was read from another repository: {args}")
reply = state[key]
if key == "tip" and "ok" in reply:
    # Serve only the commits and the fields that the query asks for.
    history = reply["ok"]["data"]["repository"]["defaultBranchRef"]["target"]["history"]
    asked = re.search(r"history\(first:(\d+)\)", " ".join(args))
    history["nodes"] = history["nodes"][: int(asked[1]) if asked else 0]
    pulls = r"associatedPullRequests\(first:100\)\s*\{\s*nodes\s*\{\s*baseRefName\b"
    if not re.search(pulls, " ".join(args)):
        for node in history["nodes"]:
            del node["associatedPullRequests"]
if "error" in reply:
    print(reply["error"], file=sys.stderr)
    sys.exit(1)
if key == "graphql" and "writersOnly:true" in " ".join(args):
    reviews = reply["ok"]["data"]["repository"]["pullRequest"]["latestOpinionatedReviews"]
    reviews["nodes"] = [node for node in reviews["nodes"] if node.get("writer", True)]
if key == "graphql" and "mergeQueueEntry {" not in " ".join(args):
    del reply["ok"]["data"]["repository"]["pullRequest"]["mergeQueueEntry"]
if key == "graphql" and "defaultBranchRef { name }" not in " ".join(args):
    del reply["ok"]["data"]["repository"]["defaultBranchRef"]
stacked = "stacked: pullRequests(states:OPEN, baseRefName:$head"
if key == "graphql" and not (stacked in " ".join(args) and "head=feature" in args):
    del reply["ok"]["data"]["repository"]["stacked"]
if key == "graphql" and not re.search(r"pullRequest\(number[^{]*\{\s+id\b", " ".join(args)):
    del reply["ok"]["data"]["repository"]["pullRequest"]["id"]
if key == "graphql" and not re.search(r"pullRequest\(number[^}]+\bbaseRefName\b", " ".join(args)):
    del reply["ok"]["data"]["repository"]["pullRequest"]["baseRefName"]
if key == "graphql" and re.search(r"pullRequest\(number[^}]+\burl\b", " ".join(args)):
    reply["ok"]["data"]["repository"]["pullRequest"].setdefault("url", state["view"]["ok"]["url"])
if key == "landed":
    blobs = {}
    asked = re.findall(r'(\w+): object\(expression: ("[^"]*")\)', " ".join(args))
    for alias, expression in asked:
        revision, path = json.loads(expression).split(":", 1)
        changed = path in reply["ok"] and revision == "BEFORE"
        blobs[alias] = {"oid": "old" if changed else "now"}
    reply = {"ok": {"data": {"repository": blobs}}}
# `--jq .status` prints the bare status.
print(reply["ok"] if key == "ancestry" else json.dumps(reply["ok"]))
"""

BOT = {"__typename": "Bot", "login": "claude"}
HUMAN = {"__typename": "User", "login": "sam"}
AUTHOR = {"__typename": "User", "login": "paul"}
HOUR = timedelta(hours=1)
HEAD, OLD = "c" * 40, "d" * 40
SIGNATURE = "agent on behalf of paul"
# The commit that a published default branch names as its source.
SOURCE = "e" * 40


def pushed(message: str, *bases: str) -> dict[str, Any]:
    """Build one commit of the default branch. `bases` are the bases of its pull requests."""
    pulls = [{"baseRefName": base} for base in bases]
    return {"message": message, "associatedPullRequests": {"nodes": pulls}}


def claim(default: str = "dist", branch: str = "main") -> str:
    """Write the message of a commit that publishes `default` from `branch`."""
    return f"{default}: {branch}@{SOURCE}\n\nSource-Commit: {SOURCE}\n"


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
    author: dict[str, str], state: str, oid: str = HEAD, age: timedelta = HOUR
) -> dict[str, Any]:
    return {
        "author": author,
        "state": state,
        "submittedAt": ago(age),
        "commit": {"oid": oid},
    }


def commit(oid: str) -> dict[str, Any]:
    return {"commit": {"oid": oid}}


def comment(
    author: dict[str, str],
    age: timedelta = HOUR,
    body: str = "This flag also deletes the newest file.",
    mine: bool = False,
    url: str = "https://example.test/#comment",
) -> dict[str, Any]:
    """Build one issue comment, review body, or thread comment."""
    return {
        "author": author,
        "body": body,
        "url": url,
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
            "id": "PR_7",
            "state": "OPEN",
            "baseRefName": "main",
            "isDraft": False,
            "headRefOid": HEAD,
            "reviewDecision": None,
            "isMergeQueueEnabled": False,
            "author": AUTHOR,
            "baseRef": {"branchProtectionRule": None},
            "latestOpinionatedReviews": {"nodes": []},
            "autoMergeRequest": None,
            "mergeQueueEntry": None,
            "commits": {"nodes": [commit(HEAD)]},
            "comments": {"nodes": []},
            "reviews": {"nodes": []},
            "reviewThreads": {"nodes": []},
        }
        self.repository: dict[str, Any] = {
            "viewerPermission": "ADMIN",
            "defaultBranchRef": {"name": "main"},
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
            "stacked": {"totalCount": 0},
            "pullRequests": {"nodes": [merged() for _ in range(6)]},
        }
        self.state: dict[str, Any] = {
            "view": {
                "ok": {
                    "number": 7,
                    "baseRefName": "main",
                    "headRefName": "feature",
                    "url": "https://github.com/acme/app/pull/7",
                }
            },
            "graphql": {"ok": {"data": {"repository": self.repository}}},
            "rules": {"ok": [pull_request_rule(0)]},
            "files": {"ok": [[{"filename": "src/app.py", "changes": 80}]]},
            "compare": {"ok": {"files": []}},
            "reviewed": {"ok": {"files": []}},
            "landed": {"ok": []},
            # The base branch got one push three hours ago and one 90 minutes ago.
            "activity": {
                "ok": [
                    [{"before": "MIDDLE", "timestamp": ago(1.5 * HOUR)}],
                    [
                        {"before": "BEFORE", "timestamp": ago(3 * HOUR)},
                        {"before": "ANCIENT", "timestamp": ago(20 * HOUR)},
                    ],
                ]
            },
            "ancestry": {"ok": "ahead"},
        }
        self.tip("main", pushed("feat: add the app (#6)\n", "main"))

    def tip(self, default: str, *commits: dict[str, Any]) -> None:
        """Set the newest commits of the default branch, the newest first."""
        ref = {"name": default, "target": {"history": {"nodes": list(commits)}}}
        self.state["tip"] = {"ok": {"data": {"repository": {"defaultBranchRef": ref}}}}

    def publish(self, default: str = "dist", branch: str = "main") -> None:
        """Make the default branch a tree that a workflow publishes from a branch."""
        self.repository["defaultBranchRef"] = {"name": default}
        self.state["claim"] = [SOURCE, branch]
        self.tip(
            default, pushed(claim(default, branch)), pushed(claim(default, branch))
        )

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

    def mark(self, age: timedelta, head: str = HEAD, *flags: str) -> Path:
        """Record a finished review through the command line."""
        args = ["--reviewed-at", ago(age), *flags, "--mark-reviewed", head]
        result = self.run_cli("7", *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return Path(result.stdout.strip())

    def run_cli(
        self, *args: str, script: Path = SCRIPT
    ) -> subprocess.CompletedProcess[str]:
        state = self.dir / "state.json"
        state.write_text(json.dumps(self.state))
        env = {
            **os.environ,
            "PATH": f"{self.dir}{os.pathsep}{os.environ['PATH']}",
            "FAKE_GH_STATE": str(state),
            "XDG_STATE_HOME": str(self.dir / "xdg"),
        }
        return subprocess.run(
            [sys.executable, str(script), *(args or ["7"])],
            capture_output=True,
            text=True,
            check=False,
            env=env,
            cwd=self.dir,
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
        self.reviews(review(BOT, "APPROVED", OLD))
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
        self.reviews(review(HUMAN, "CHANGES_REQUESTED", OLD))
        self.assertEqual(self.policy()["gate"], "human")

    def test_human_change_request_beats_a_bot_stamp(self) -> None:
        self.history(merged(BOT), merged(BOT))
        self.reviews(review(BOT, "APPROVED"), review(HUMAN, "CHANGES_REQUESTED"))
        self.assertEqual(self.policy()["gate"], "human")

    def test_bot_approval_does_not_replace_the_usual_person(self) -> None:
        self.state["rules"]["ok"] = [pull_request_rule(1)]
        self.history(merged(HUMAN), merged(HUMAN))
        self.reviews(review(BOT, "APPROVED"))
        self.pr["reviewDecision"] = "APPROVED"
        self.mark(HOUR)
        self.assertEqual(self.policy()["gate"], "human")

    def test_advisory_bot_cannot_fill_a_required_approval(self) -> None:
        self.state["rules"]["ok"] = [pull_request_rule(1)]
        self.reviews(review(BOT, "APPROVED"))
        self.pr["reviewDecision"] = "APPROVED"
        self.mark(HOUR)
        for history in ([], [merged(HUMAN), *[merged()] * 4]):
            with self.subTest(history=len(history)):
                self.history(*history)
                self.assertEqual(self.policy()["gate"], "human")

    def test_stamp_does_not_replace_a_person_who_also_approves(self) -> None:
        self.history(merged(BOT, HUMAN), merged(BOT, HUMAN))
        self.reviews(review(BOT, "APPROVED"))
        self.assertEqual(self.policy()["gate"], "human")
        self.reviews(review(BOT, "APPROVED"), review(HUMAN, "APPROVED"))
        self.assertEqual(self.policy()["gate"], "clear")

    def test_one_approval_does_not_fill_a_rule_of_two(self) -> None:
        self.state["rules"]["ok"] = [pull_request_rule(2)]
        self.history(merged(HUMAN), merged(HUMAN))
        self.reviews(review(HUMAN, "APPROVED"))
        self.pr["reviewDecision"] = "REVIEW_REQUIRED"
        self.assertEqual(self.policy()["gate"], "human")

    def test_mixed_approvers_need_a_human(self) -> None:
        self.history(*[merged(BOT)] * 4, *[merged(HUMAN)] * 4, merged())
        self.mark(HOUR)
        self.assertEqual(self.policy()["gate"], "human")

    def test_approved_bot_updates_count_without_other_history(self) -> None:
        self.history(*[merged(HUMAN, author=BOT)] * 9)
        self.mark(HOUR)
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

    def test_recent_affinage_round_is_a_fresh_review(self) -> None:
        self.mark(23 * HOUR)
        self.assert_fresh()
        self.assertEqual(self.policy()["last_review"]["source"], "affinage")

    def test_round_over_a_day_old_is_stale(self) -> None:
        self.mark(25 * HOUR)
        self.assert_stale("the last review is over a day old")

    def test_approval_over_a_day_old_is_stale(self) -> None:
        self.history(merged(BOT), merged(BOT))
        self.reviews(review(BOT, "APPROVED", age=25 * HOUR))
        self.assert_stale("the last review is over a day old")

    def test_newer_affinage_round_refreshes_an_old_approval(self) -> None:
        self.history(merged(HUMAN), merged(HUMAN))
        self.reviews(review(HUMAN, "APPROVED", age=25 * HOUR))
        self.mark(HOUR)
        self.assert_fresh()

    def test_advisory_bot_approval_is_not_a_review(self) -> None:
        self.reviews(review(BOT, "APPROVED"))
        self.assert_stale("no review is on record")

    def test_approval_without_write_access_is_not_a_review(self) -> None:
        self.reviews({**review(HUMAN, "APPROVED"), "writer": False})
        self.assert_stale("no review is on record")

    def test_unusable_record_does_not_count(self) -> None:
        path = self.mark(HOUR)
        for text in ("", "[]", '{"head": 1}', "not json"):
            with self.subTest(text=text):
                path.write_text(text)
                self.assert_stale("no review is on record")

    def test_source_review_cannot_come_from_a_same_name_repository(self) -> None:
        self.publish()
        self.state["view"]["ok"]["url"] = "https://example.com/acme/app/pull/7"
        self.mark(HOUR)
        self.assertEqual(self.policy()["gate"], "clear")
        self.state["view"]["ok"]["url"] = "https://github.com/acme/app/pull/7"
        self.assertEqual(self.policy()["gate"], "affinage")
        self.mark(HOUR)
        self.assertEqual(self.policy()["gate"], "clear")

    def test_record_without_a_host_does_not_count_under_a_published_default(
        self,
    ) -> None:
        def mark_without_host() -> None:
            path = self.mark(HOUR)
            record = json.loads(path.read_text())
            del record["host"]
            path.write_text(json.dumps(record))

        mark_without_host()
        self.assert_fresh()
        self.publish()
        mark_without_host()
        policy = self.policy()
        self.assertEqual(policy["gate"], "affinage")
        self.assertEqual(policy["stale"], "no review is on record")

    def test_printed_mark_command_records_the_round(self) -> None:
        command = shlex.split(self.policy()["mark_command"])
        self.assertEqual(command[:2], ["python3", str(SCRIPT)])
        self.assertEqual(self.run_cli(*command[2:], HEAD).returncode, 0)
        self.assert_fresh()
        self.assertEqual(self.policy()["last_review"]["head"], HEAD)

    def test_mark_refuses_input_that_could_extend_a_review(self) -> None:
        past, future = ago(HOUR), ago(-HOUR)
        for args in (
            ["--mark-reviewed", HEAD],
            ["--reviewed-at", past],
            ["--mark-reviewed", "HEAD", "--reviewed-at", past],
            ["--mark-reviewed", HEAD, "--reviewed-at", future],
            ["--mark-reviewed", HEAD, "--reviewed-at", past.rstrip("Z")],
        ):
            with self.subTest(args=args):
                self.assertEqual(self.run_cli("7", *args).returncode, 2)
        self.assert_stale("no review is on record")

    def test_significant_work_on_the_pull_request_is_stale(self) -> None:
        self.mark(5 * HOUR, OLD)
        self.pr["commits"]["nodes"] = [commit(OLD), commit(HEAD)]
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

    def test_reviewed_file_that_leaves_the_pull_request_is_stale(self) -> None:
        self.mark(5 * HOUR, OLD)
        self.pr["commits"]["nodes"] = [commit(OLD), commit(HEAD)]
        self.state["reviewed"]["ok"]["files"] = [
            {"filename": "src/dropped.py", "changes": 900}
        ]
        self.state["compare"]["ok"]["files"] = [
            {"filename": "src/dropped.py", "changes": 900}
        ]
        self.assert_stale("900 lines changed here after the last review")

    def test_late_push_after_an_approval_of_an_older_commit_is_stale(self) -> None:
        self.history(merged(HUMAN), merged(HUMAN))
        self.reviews(review(HUMAN, "APPROVED", OLD))
        self.pr["commits"]["nodes"] = [commit(OLD), commit(HEAD)]
        self.state["compare"]["ok"]["files"] = [
            {"filename": "src/app.py", "changes": 900}
        ]
        self.assert_stale("900 lines changed here after the last review")

    def test_truncated_compare_is_stale(self) -> None:
        self.mark(5 * HOUR, OLD)
        self.pr["commits"]["nodes"] = [commit(OLD), commit(HEAD)]
        self.state["compare"]["ok"]["files"] = [
            {"filename": f"src/main{index}.py", "changes": 1} for index in range(300)
        ]
        self.assert_stale("too many files changed after the last review")

    def test_lockfile_only_work_is_significant(self) -> None:
        self.files({"uv.lock": 4000})
        self.mark(5 * HOUR, OLD)
        self.pr["commits"]["nodes"] = [commit(OLD), commit(HEAD)]
        self.state["compare"]["ok"]["files"] = [
            {"filename": "uv.lock", "changes": 4000}
        ]
        self.assert_stale("4000 lines changed here after the last review")

    def test_rewritten_branch_is_stale(self) -> None:
        self.mark(5 * HOUR, OLD)
        self.assert_stale("the branch was rewritten after the last review")

    def test_landed_work_in_the_same_code_is_stale(self) -> None:
        self.mark(5 * HOUR)
        self.state["landed"]["ok"] = ["src/app.py"]
        self.assert_stale("main changed src/app.py after the last review")

    def test_work_that_landed_before_the_review_is_not_new(self) -> None:
        self.mark(HOUR)
        self.state["landed"]["ok"] = ["src/app.py"]
        self.assert_fresh()

    def test_landed_work_in_a_renamed_file_is_stale(self) -> None:
        self.mark(5 * HOUR)
        self.state["files"]["ok"] = [
            [
                {
                    "filename": "src/new.py",
                    "previous_filename": "src/old.py",
                    "changes": 1,
                }
            ]
        ]
        self.state["landed"]["ok"] = ["src/old.py"]
        self.assert_stale("main changed src/old.py after the last review")

    def test_landed_docs_and_lockfiles_are_not_significant(self) -> None:
        self.mark(5 * HOUR)
        self.files({"src/app.py": 80, "README.md": 4, "uv.lock": 9})
        self.state["landed"]["ok"] = ["README.md", "uv.lock"]
        self.assert_fresh()

    def test_landed_work_is_found_past_the_first_batch(self) -> None:
        self.mark(5 * HOUR)
        self.files({f"src/f{index}.py": 1 for index in range(120)})
        self.state["landed"]["ok"] = ["src/f99.py"]
        self.assert_stale("main changed src/f99.py after the last review")

    def test_new_comments_are_stale(self) -> None:
        self.mark(5 * HOUR)
        cases = {
            "bot thread": {"reviewThreads": [thread(comment(BOT))]},
            "person thread": {"reviewThreads": [thread(comment(HUMAN))]},
            "person answer": {
                "reviewThreads": [thread(comment(BOT, 9 * HOUR), comment(HUMAN))]
            },
            "bot review body": {"reviews": [comment(BOT)]},
            "person issue comment": {"comments": [comment(HUMAN)]},
            "own issue comment": {"comments": [comment(AUTHOR, mine=True)]},
            "person answers the agent": {
                "reviewThreads": [
                    thread(
                        comment(BOT, 9 * HOUR),
                        comment(AUTHOR, 2 * HOUR, body="No.\n" + SIGNATURE, mine=True),
                        comment(HUMAN),
                    )
                ]
            },
            "person quotes the agent": {
                "comments": [comment(HUMAN, body=f"> {SIGNATURE}\n\nStill broken.")]
            },
            "own comment quotes the agent": {
                "comments": [
                    comment(AUTHOR, body=f"> {SIGNATURE}\n\nStill broken.", mine=True)
                ]
            },
            "other person signs as an agent": {
                "comments": [comment(HUMAN, body=f"Still broken.\n{SIGNATURE}")]
            },
        }
        for name, feedback in cases.items():
            with self.subTest(name):
                self.feedback(**feedback)
                self.assert_stale("1 comment arrived after the last review")
        self.feedback(comments=[comment(HUMAN)], reviews=[comment(BOT)])
        self.assert_stale("2 comments arrived after the last review")

    def test_comments_that_need_no_new_round_are_fresh(self) -> None:
        self.mark(5 * HOUR)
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
            "answered thread": {
                "reviewThreads": [
                    thread(
                        comment(BOT, 2 * HOUR), comment(AUTHOR, body=signed, mine=True)
                    )
                ]
            },
            "answered issue comment": {
                "comments": [
                    comment(HUMAN, 2 * HOUR, url="https://example.test/#issue-1"),
                    comment(
                        AUTHOR,
                        body=f"Regarding https://example.test/#issue-1: {signed}",
                        mine=True,
                    ),
                ]
            },
        }
        for name, feedback in cases.items():
            with self.subTest(name):
                self.feedback(**feedback)
                self.assert_fresh()

    def test_reply_marker_names_the_reply_format_of_the_repository(self) -> None:
        self.mark(5 * HOUR)
        marker = ["--reply-marker", "[agent] declined:"]
        reply = "[agent] declined: the loop has a limit."
        mine = comment(AUTHOR, body=reply, mine=True)
        footer = "--\nThe release agent"
        quote = "Still wrong:\n> No. (posted by agent)"
        cases = {
            "own reply": ({"comments": [mine]}, None),
            **{
                f"own reply that ends with {ending!r}": (
                    {"comments": [comment(AUTHOR, body=f"No.{ending}", mine=True)]},
                    None,
                )
                for ending in (
                    "\n\nPosted by: bot",
                    " (posted by agent)",
                    f"\n\n{footer}",
                )
            },
            "answered thread": (
                {"reviewThreads": [thread(comment(BOT, 2 * HOUR), mine)]},
                None,
            ),
            "another person copies the format": (
                {"comments": [comment(HUMAN, body=reply)]},
                "1 comment arrived after the last review",
            ),
            "own comment quotes the format": (
                {"comments": [comment(AUTHOR, body=f"> {reply}\n\nNo.", mine=True)]},
                "1 comment arrived after the last review",
            ),
            "own comment ends with a quote": (
                {"comments": [comment(AUTHOR, body=quote, mine=True)]},
                "1 comment arrived after the last review",
            ),
        }
        for name, (feedback, stale) in cases.items():
            with self.subTest(name):
                self.feedback(**feedback)
                self.assertEqual(self.policy()["gate"], "affinage")
                for text in ("Posted by:", "(posted by agent)", footer):
                    marker += ["--reply-marker", text]
                result = self.run_cli("7", *marker)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)["stale"], stale)
        # An empty marker would match every comment.
        self.assertEqual(self.run_cli("7", "--reply-marker", " ").returncode, 2)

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
        self.assertIsNone(policy["affinage_command"])
        self.assertIn("--docs-only", policy["mark_command"])

    def test_docs_review_covers_docs_only(self) -> None:
        self.files({"README.md": 9})
        self.mark(2 * HOUR, HEAD, "--docs-only")
        self.assertEqual(self.policy()["gate"], "clear")
        self.files({"README.md": 9, "src/app.py": 1})
        self.assertEqual(self.policy()["stale"], "no review is on record")

    def test_landed_work_in_the_same_docs_is_stale_for_docs(self) -> None:
        self.files({"README.md": 9})
        self.mark(5 * HOUR, HEAD, "--docs-only")
        self.state["landed"]["ok"] = ["README.md"]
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
            "REVIEW.md",
            ".github/copilot-instructions.md",
            ".claude/rules/style.md",
        ):
            with self.subTest(name=name):
                self.files({"README.md": 9, name: 1})
                self.assertFalse(self.policy()["docs_only"])

    def test_moving_instructions_into_docs_is_not_docs_only(self) -> None:
        self.state["files"]["ok"] = [
            [
                {
                    "filename": "docs/old-agents.md",
                    "previous_filename": "AGENTS.md",
                    "changes": 0,
                }
            ]
        ]
        self.assertFalse(self.policy()["docs_only"])

    def test_wiki_is_reported_when_the_repository_has_one(self) -> None:
        self.assertFalse(self.policy()["wiki"])
        self.repository["wiki"] = {"__typename": "Tree"}
        self.assertTrue(self.policy()["wiki"])


class TransportTest(MergePolicyCase):
    def test_nondefault_host_is_pinned_without_a_branch_exception(self) -> None:
        self.state["view"]["ok"]["url"] = "https://example.com/acme/app/pull/7"
        policy = self.policy()
        self.assertIn("GH_HOST=example.com", policy["merge_command"])
        self.assertIn(policy["url"], policy["affinage_command"])
        self.assertEqual(policy["landing_branch"], policy["default_branch"])

    def test_auto_merge_binds_the_head_and_picks_an_allowed_method(self) -> None:
        self.state["rules"]["ok"] = [pull_request_rule(0, ["merge", "rebase"])]
        self.repository["mergeCommitAllowed"] = False
        policy = self.policy()
        self.assertEqual(policy["transport"], "auto")
        self.assertEqual(
            policy["merge_command"],
            f"gh pr merge 7 -R acme/app --match-head-commit {HEAD} --auto --rebase",
        )

    def test_direct_merge_deletes_the_branch_when_the_repo_does_not(self) -> None:
        self.repository["autoMergeAllowed"] = False
        self.repository["deleteBranchOnMerge"] = False
        policy = self.policy()
        self.assertEqual(policy["transport"], "direct")
        self.assertEqual(
            policy["merge_command"],
            f"gh pr merge 7 -R acme/app --match-head-commit {HEAD}"
            " --squash --delete-branch",
        )

    def test_a_merge_keeps_the_branch_that_another_pull_request_needs(self) -> None:
        # The delete by gh closes each pull request that is based on the branch.
        self.repository["deleteBranchOnMerge"] = False
        self.repository["stacked"] = {"totalCount": 1}
        self.assertNotIn("--delete-branch", self.policy()["merge_command"])

    def test_native_queue_never_deletes_the_branch(self) -> None:
        self.pr["isMergeQueueEnabled"] = True
        self.repository["deleteBranchOnMerge"] = False
        policy = self.policy()
        self.assertEqual(policy["transport"], "merge-queue")
        self.assertEqual(
            policy["merge_command"],
            f"gh pr merge 7 -R acme/app --match-head-commit {HEAD} --auto",
        )

    def test_native_queue_without_auto_merge_enqueues_the_pinned_head(self) -> None:
        self.pr["isMergeQueueEnabled"] = True
        self.repository["autoMergeAllowed"] = False
        policy = self.policy()
        self.assertEqual(policy["transport"], "merge-queue")
        command = shlex.split(policy["merge_command"])
        self.assertEqual(command[:3], ["gh", "api", "graphql"])
        self.assertNotIn("--auto", command)
        self.assertIn("id=PR_7", command)
        self.assertIn(f"head={HEAD}", command)
        query = next(part for part in command if part.startswith("query="))
        self.assertIn("enqueuePullRequest", query)
        self.assertRegex(query, r"pullRequestId:\s*\$id\b")
        self.assertRegex(query, r"expectedHeadOid:\s*\$head\b")
        path = ".data.enqueuePullRequest.mergeQueueEntry.id"
        self.assertEqual(command[-2:], ["--jq", path])

    def test_queued_pull_request_prints_its_entry_and_how_to_leave(self) -> None:
        self.pr["isMergeQueueEnabled"] = True
        for allowed in (True, False):
            with self.subTest(auto_merge_allowed=allowed):
                self.repository["autoMergeAllowed"] = allowed
                self.pr["mergeQueueEntry"] = None
                policy = self.policy()
                self.assertIsNone(policy["queue_entry"])
                self.assertIsNone(policy["dequeue_command"])
                self.assertIsNotNone(policy["merge_command"])
                self.pr["mergeQueueEntry"] = {"id": "MQE_1"}
                policy = self.policy()
                self.assertFalse(policy["auto_merge_armed"])
                self.assertEqual(policy["queue_entry"], "MQE_1")
                command = shlex.split(policy["dequeue_command"])
                self.assertEqual(command[:3], ["gh", "api", "graphql"])
                self.assertIn("id=PR_7", command)
                self.assertIn("dequeuePullRequest", " ".join(command))
                # GitHub refuses a second entry for the same pull request.
                self.assertIsNone(policy["merge_command"])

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

    def test_printed_watch_command_pins_the_head_and_the_queue_entry(self) -> None:
        command = shlex.split(self.policy()["watch_command"])
        self.assertEqual(command[0], "python3")
        self.assertEqual(Path(command[1]), SCRIPT.with_name("watch_merge.py"))
        self.assertEqual(
            command[2:],
            [self.state["view"]["ok"]["url"], "--base", "main", "--head", HEAD],
        )
        self.pr["mergeQueueEntry"] = {"id": "MQE_1"}
        queued = shlex.split(self.policy()["watch_command"])
        self.assertEqual(queued, [*command, "--queue-entry", "MQE_1"])
        # The watcher must accept the options that this script prints.
        self.state["view"] = {"error": "HTTP 502"}
        options = [*queued[2:], "--started", ago(HOUR)]
        result = self.run_cli(*options, script=Path(queued[1]))
        self.assertIn("HTTP 502", result.stdout)
        self.assertEqual(result.returncode, 1, result.stderr)

    def test_armed_auto_merge_is_reported(self) -> None:
        self.assertFalse(self.policy()["auto_merge_armed"])
        self.pr["autoMergeRequest"] = {"enabledAt": ago(HOUR)}
        self.assertTrue(self.policy()["auto_merge_armed"])


class BlockerTest(MergePolicyCase):
    def test_blockers_name_draft_permission_and_method(self) -> None:
        self.pr["isDraft"] = True
        self.repository["viewerPermission"] = "READ"
        self.state["rules"]["ok"] = [pull_request_rule(0, ["rebase"])]
        self.repository["rebaseMergeAllowed"] = False
        policy = self.policy()
        self.assertEqual(len(policy["blockers"]), 3)
        self.assertIsNone(policy["merge_command"])

    def test_only_the_default_branch_is_a_valid_base(self) -> None:
        for default, blockers in (
            ("main", []),
            ("trunk", ["the base is main, but the default branch is trunk"]),
        ):
            with self.subTest(default=default):
                self.repository["defaultBranchRef"] = {"name": default}
                policy = self.policy()
                self.assertEqual(policy["default_branch"], default)
                self.assertEqual(policy["blockers"], blockers)
                self.assertEqual(policy["merge_command"] is None, bool(blockers))
                self.assertIn(" --base main ", policy["watch_command"])

    def test_a_default_branch_can_have_another_name(self) -> None:
        self.repository["defaultBranchRef"] = {"name": "trunk"}
        self.state["view"]["ok"]["baseRefName"] = "trunk"
        self.pr["baseRefName"] = "trunk"
        policy = self.policy()
        self.assertEqual(policy["blockers"], [])
        self.assertIsNotNone(policy["merge_command"])
        self.assertIn(" --base trunk ", policy["watch_command"])

    def test_a_blocker_also_stops_the_enqueue(self) -> None:
        self.pr["isMergeQueueEnabled"] = True
        self.repository["autoMergeAllowed"] = False
        self.pr["isDraft"] = True
        self.assertIsNone(self.policy()["merge_command"])

    def test_no_blockers_on_a_ready_pull_request(self) -> None:
        self.assertEqual(self.policy()["blockers"], [])

    def test_source_landing_keeps_the_review_gate_and_mergify(self) -> None:
        self.state["view"]["ok"]["url"] = "https://GitHub.com/Acme/App/pull/7"
        self.state["expected_host"] = "github.com"
        self.publish()
        self.repository["mergify0"] = {"text": "queue_rules:\n  - name: release\n"}
        policy = self.policy()
        self.assertEqual(policy["default_branch"], "dist")
        self.assertEqual(policy["landing_branch"], "main")
        self.assertEqual(policy["blockers"], [])
        self.assertEqual(policy["gate"], "affinage")
        self.assertEqual(policy["transport"], "mergify")
        self.assertIn("@mergifyio queue", policy["merge_command"])
        self.assertIn("GH_HOST=github.com", policy["merge_command"])
        self.assertEqual(policy["url"], self.state["view"]["ok"]["url"])
        self.assertIn(policy["url"], policy["affinage_command"])
        self.pr["mergeQueueEntry"] = {"id": "queue-id"}
        queued = self.policy()
        self.assertIsNone(queued["merge_command"])
        self.assertIn("GH_HOST=github.com", queued["dequeue_command"])
        self.assertIn(" --base main ", policy["watch_command"])

        self.state["rules"]["ok"] = [pull_request_rule(1)]
        policy = self.policy()
        self.assertEqual(policy["gate"], "human")
        self.assertEqual(policy["required_approvals"], 1)

    def test_source_landing_rejects_other_bases_on_every_transport(self) -> None:
        self.publish()
        for base, state, transport in (
            ("dist", "OPEN", "auto"),
            ("dist", "OPEN", "merge-queue"),
            ("dist", "MERGED", "mergify"),
            ("topic", "OPEN", "mergify"),
        ):
            with self.subTest(base=base, state=state, transport=transport):
                self.state["view"]["ok"]["baseRefName"] = base
                self.pr.update(baseRefName=base, state=state)
                self.pr["isMergeQueueEnabled"] = transport == "merge-queue"
                self.repository["autoMergeAllowed"] = transport != "merge-queue"
                self.repository["mergify0"] = (
                    {"text": "queue_rules:\n  - name: release\n"}
                    if transport == "mergify"
                    else None
                )
                policy = self.policy()
                self.assertEqual(policy["transport"], transport)
                self.assertEqual(policy["landing_branch"], "main")
                self.assertEqual(
                    policy["blockers"],
                    [f"the base is {base}, but the landing branch is main"],
                )
                self.assertIsNone(policy["merge_command"])

    def test_published_default_branch_lands_on_its_source_branch(self) -> None:
        self.state["expected_host"] = "github.com"
        url = self.state["view"]["ok"]["url"]
        for default, source, base, status in (
            ("dist", "main", "main", "identical"),
            ("dist", "main", "dist", "ahead"),
            ("pages", "release/v2", "release/v2", "ahead"),
            ("pages", "release/v2", "pages", "identical"),
        ):
            with self.subTest(default=default, base=base):
                self.publish(default, source)
                self.state["ancestry"] = {"ok": status}
                self.state["view"]["ok"]["baseRefName"] = base
                self.pr["baseRefName"] = base
                policy = self.policy()
                self.assertEqual(policy["default_branch"], default)
                self.assertEqual(policy["landing_branch"], source)
                self.assertIn(f" --base {source} ", policy["watch_command"])
                self.assertIn(url, policy["affinage_command"])
                if base == source:
                    self.assertEqual(policy["blockers"], [])
                    self.assertIn("GH_HOST=github.com", policy["merge_command"])
                else:
                    self.assertEqual(
                        policy["blockers"],
                        [f"the base is {base}, but the landing branch is {source}"],
                    )
                    self.assertIsNone(policy["merge_command"])

    def test_published_branch_reads_use_the_canonical_repository(self) -> None:
        # The fake `gh` serves the tip and the ancestry only for the repository of the view.
        self.publish()
        self.state["view"]["ok"]["url"] = "https://github.com/fork/app/pull/7"
        result = self.run_cli("https://github.com/acme/app/pull/7")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["landing_branch"], "main")

    def test_only_a_full_claim_on_the_default_tip_names_a_source(self) -> None:
        # The name of a repository is no evidence.
        self.state["view"]["ok"]["url"] = (
            "https://github.com/paulnsorensen/easy-cheese/pull/7"
        )
        self.repository["defaultBranchRef"] = {"name": "dist"}
        # The fake `gh` rejects an ancestry read, because no claim is complete.
        for message in (
            "",
            "feat: add the app (#6)\n",
            f"dist: main@{SOURCE}\n",
            f"dist: main@{SOURCE}\n\nSource-Commit: {OLD}\n",
            f"dist: main@{SOURCE}\n\nSee Source-Commit: {SOURCE}\n",
            f"pages: main@{SOURCE}\n\nSource-Commit: {SOURCE}\n",
            f"docs: explain dist: main@{SOURCE}\n\nSource-Commit: {SOURCE}\n",
            f"dist: main@{SOURCE[:12]}\n\nSource-Commit: {SOURCE[:12]}\n",
        ):
            with self.subTest(message=message):
                self.tip("dist", pushed(message), pushed("docs: add a guide\n"))
                policy = self.policy()
                self.assertEqual(policy["landing_branch"], "dist")
                self.assertEqual(
                    policy["blockers"],
                    ["the base is main, but the default branch is dist"],
                )
                self.assertIsNone(policy["merge_command"])

    def test_other_commit_on_top_of_a_published_default_branch_halts(self) -> None:
        self.publish()
        tips = (
            pushed("build(deps): bump cookie (#966)\n", "dist"),
            pushed("fix the tree by hand\n"),
            pushed(f"dist: main@{SOURCE}\n"),
        )
        bases = (("dist", "OPEN"), ("dist", "MERGED"), ("main", "OPEN"))
        # A pull request into `main`, cut from `dist`, also holds the publish commit.
        published = pushed(claim(), "main")
        for newest, (base, state) in product(tips, bases):
            with self.subTest(newest=newest["message"], base=base, state=state):
                self.tip("dist", newest, pushed("revert by hand\n"), published)
                self.state["view"]["ok"]["baseRefName"] = base
                self.pr.update(baseRefName=base, state=state)
                result = self.run_cli()
                self.assertEqual(result.returncode, 1)
                self.assertIn("newest commit is not a publish commit", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_pull_request_into_the_source_branch_keeps_the_publish_commit(self) -> None:
        self.publish()
        # A pull request that starts at `dist` and lands on `main` holds this commit.
        self.tip("dist", pushed(claim(), "main", "topic"))
        policy = self.policy()
        self.assertEqual(policy["landing_branch"], "main")
        self.assertEqual(policy["blockers"], [])

    def test_claim_that_a_pull_request_introduced_is_no_evidence(self) -> None:
        forged = pushed(claim("main", "release"), "topic", "main")
        self.state["claim"] = [SOURCE, "release"]
        # Below an ordinary commit, the forged claim changes nothing.
        self.tip("main", pushed("feat: add the app (#6)\n", "main"), forged)
        policy = self.policy()
        self.assertEqual(policy["landing_branch"], "main")
        self.assertEqual(policy["blockers"], [])
        # As the newest commit, it cannot choose the landing branch.
        self.tip("main", forged)
        for base in ("main", "release"):
            with self.subTest(base=base):
                self.state["view"]["ok"]["baseRefName"] = base
                self.pr["baseRefName"] = base
                result = self.run_cli()
                self.assertEqual(result.returncode, 1)
                self.assertIn("a pull request introduced", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_failed_read_of_the_claimed_branch_names_the_claim(self) -> None:
        self.publish()
        self.state["ancestry"] = {"error": "gh: Not Found (HTTP 404)"}
        result = self.run_cli()
        self.assertEqual(result.returncode, 1)
        self.assertIn("dist names main as its source", result.stderr)
        self.assertIn("HTTP 404", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_claimed_source_branch_without_the_commit_halts(self) -> None:
        self.publish()
        for base in ("main", "dist"):
            for status in ("behind", "diverged"):
                with self.subTest(base=base, status=status):
                    self.state["view"]["ok"]["baseRefName"] = base
                    self.pr["baseRefName"] = base
                    self.state["ancestry"] = {"ok": status}
                    result = self.run_cli()
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(f"main does not hold {SOURCE}", result.stderr)
                    self.assertEqual(result.stdout, "")

    def test_policy_reads_must_agree_on_the_pr_even_when_the_base_matches(self) -> None:
        path = "acme/app/pull/7"
        self.publish()
        for first, second, base in (
            ("github.com", "example.com", "main"),
            ("example.com", "github.com", "dist"),
        ):
            with self.subTest(first=first):
                self.state["view"]["ok"].update(
                    url=f"https://{first}/{path}", baseRefName=base
                )
                self.pr.update(url=f"https://{second}/{path}", baseRefName=base)
                result = self.run_cli()
                self.assertEqual(result.returncode, 1)
                self.assertIn("pull request URL changed", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_retarget_between_policy_reads_halts(self) -> None:
        self.pr["baseRefName"] = "dist"
        result = self.run_cli()
        self.assertEqual(result.returncode, 1)
        self.assertIn("base changed from main to dist", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_merged_source_pr_and_closed_pr_emit_no_merge_command(self) -> None:
        self.publish()
        for state in ("MERGED", "CLOSED"):
            with self.subTest(state=state):
                self.pr["state"] = state
                policy = self.policy()
                self.assertIsNone(policy["merge_command"])
                self.assertEqual(policy["blockers"], [])
                self.assertEqual(policy["landing_branch"], "main")


class FailureTest(MergePolicyCase):
    def test_each_failed_read_stops_without_a_policy(self) -> None:
        self.publish()
        self.pr["commits"]["nodes"] = [commit(OLD), commit(HEAD)]
        self.mark(5 * HOUR, OLD)
        calls = (
            "view",
            "tip",
            "ancestry",
            "graphql",
            "rules",
            "files",
            "compare",
            "reviewed",
            "activity",
            "landed",
        )
        for call in calls:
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
