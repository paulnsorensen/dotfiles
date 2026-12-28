#!/usr/bin/env python3
"""Print the merge policy of one pull request as JSON.

The script only reads GitHub. `gate` names what the review still needs:

- `approved`: the required approval covers the pull request.
- `bot-stamp`: `stamp_bot` must approve the current head.
- `human`: a person must approve, or a person asked for changes.
- `affinage`: nobody gives approvals here, so one affinage round is the review.

Merged history decides who the approver is, because a ruleset states only how
many approvals it needs. A bot that only comments is advisory.
"""

from __future__ import annotations

import argparse
import json
import re
import shlex
import subprocess
import sys
from collections import Counter
from typing import Any
from urllib.parse import quote, urlsplit

METHODS = (
    ("squash", "squashMergeAllowed"),
    ("merge", "mergeCommitAllowed"),
    ("rebase", "rebaseMergeAllowed"),
)
WRITERS = {"WRITE", "MAINTAIN", "ADMIN"}

# Mergify reads the first config that exists on the default branch.
QUERY = """
query($owner:String!, $name:String!, $number:Int!, $base:String!) {
  repository(owner:$owner, name:$name) {
    viewerPermission autoMergeAllowed deleteBranchOnMerge
    squashMergeAllowed mergeCommitAllowed rebaseMergeAllowed
    mergify0: object(expression:"HEAD:.mergify.yml") { ... on Blob { text } }
    mergify1: object(expression:"HEAD:.mergify/config.yml") { ... on Blob { text } }
    mergify2: object(expression:"HEAD:.github/mergify.yml") { ... on Blob { text } }
    pullRequest(number:$number) {
      state isDraft headRefOid reviewDecision isMergeQueueEnabled
      baseRef { branchProtectionRule {
        requiresApprovingReviews requiredApprovingReviewCount } }
      latestOpinionatedReviews(first:100) { nodes {
        state author { __typename login } commit { oid } } }
    }
    pullRequests(states:MERGED, baseRefName:$base, first:40,
                 orderBy:{field:UPDATED_AT, direction:DESC}) { nodes {
      author { __typename login }
      reviews(states:APPROVED, first:20) { nodes { author { __typename login } } }
    } }
  }
}
"""


class GhError(RuntimeError):
    """A GitHub read failed, so no policy is known."""


def gh(*args: str) -> Any:
    try:
        result = subprocess.run(
            ["gh", *args], capture_output=True, text=True, check=False
        )
    except FileNotFoundError:
        raise GhError("gh is not installed") from None
    if result.returncode != 0:
        raise GhError(result.stderr.strip() or f"gh {args[0]} failed")
    return json.loads(result.stdout)


def branch_rules(repo: str, base: str) -> list[dict[str, Any]]:
    path = f"repos/{repo}/rules/branches/{quote(base, safe='')}?per_page=100"
    try:
        return gh("api", path)
    except GhError as error:
        # A private repository on a free plan cannot have rules.
        if "Upgrade to GitHub" in str(error):
            return []
        raise


def is_bot(author: dict[str, str] | None) -> bool:
    return bool(author) and author["__typename"] == "Bot"


def required_approvals(rules: list[dict[str, Any]], pr: dict[str, Any]) -> int:
    counts = [
        rule["parameters"]["required_approving_review_count"]
        for rule in rules
        if rule["type"] == "pull_request"
    ]
    classic = (pr["baseRef"] or {}).get("branchProtectionRule")
    if classic and classic["requiresApprovingReviews"]:
        counts.append(classic["requiredApprovingReviewCount"] or 1)
    return max(counts, default=0)


def usual_approver(merged: list[dict[str, Any]]) -> tuple[str | None, bool]:
    """Return the bot that approves most merges, and whether people do."""
    history = [pr for pr in merged if not is_bot(pr["author"])]
    bots: Counter[str] = Counter()
    human = 0
    for pr in history:
        approvers = [node["author"] for node in pr["reviews"]["nodes"]]
        bots.update({author["login"] for author in approvers if is_bot(author)})
        human += any(not is_bot(author) for author in approvers)
    if bots:
        login, count = bots.most_common(1)[0]
        if 2 * count >= len(history):
            return login, False
    return None, human > 0 and 2 * human >= len(history)


def review_gate(
    pr: dict[str, Any], required: int, bot: str | None, people_approve: bool
) -> str:
    decision = pr["reviewDecision"]
    reviews = pr["latestOpinionatedReviews"]["nodes"]
    people = [node for node in reviews if not is_bot(node["author"])]
    if any(node["state"] == "CHANGES_REQUESTED" for node in people):
        return "human"
    if bot:
        stamped = any(
            is_bot(node["author"])
            and node["author"]["login"] == bot
            and node["state"] == "APPROVED"
            and node["commit"]["oid"] == pr["headRefOid"]
            for node in reviews
        )
        if not stamped:
            return "bot-stamp"
        return "approved" if decision in (None, "APPROVED") else "human"
    if required or people_approve or decision == "REVIEW_REQUIRED":
        approved = decision == "APPROVED" or (
            decision is None and any(node["state"] == "APPROVED" for node in people)
        )
        return "approved" if approved else "human"
    return "affinage"


def merge_method(repository: dict[str, Any], rules: list[dict[str, Any]]) -> str | None:
    allowed = {name for name, field in METHODS if repository[field]}
    for rule in rules:
        if rule["type"] == "pull_request":
            allowed &= set(rule["parameters"].get("allowed_merge_methods") or allowed)
    return next((name for name, _ in METHODS if name in allowed), None)


def merge_transport(repository: dict[str, Any]) -> str:
    if repository["pullRequest"]["isMergeQueueEnabled"]:
        return "merge-queue"
    configs = [repository[field] for field in ("mergify0", "mergify1", "mergify2")]
    config = next((blob["text"] for blob in configs if blob), None) or ""
    if re.search(r"^queue_rules\s*:", config, re.MULTILINE):
        return "mergify"
    return "auto" if repository["autoMergeAllowed"] else "direct"


def merge_command(
    repo: str, number: int, head: str, transport: str, method: str, delete: bool
) -> str:
    if transport == "mergify":
        command = ["gh", "pr", "comment", str(number), "-R", repo]
        return shlex.join([*command, "--body", "@mergifyio queue"])
    # `-R` keeps gh away from local branches, which other worktrees can hold.
    command = ["gh", "pr", "merge", str(number), "-R", repo]
    command += ["--match-head-commit", head]
    if transport != "direct":
        command.append("--auto")
    # The queue sets the method, and gh refuses `--delete-branch` with a queue.
    if transport != "merge-queue":
        command.append(f"--{method}")
        if delete:
            command.append("--delete-branch")
    return shlex.join(command)


def read_policy(selector: str | None) -> dict[str, Any]:
    target = [selector] if selector else []
    view = gh("pr", "view", *target, "--json", "number,url,baseRefName")
    owner, name = urlsplit(view["url"]).path.split("/")[1:3]
    repo, number, base = f"{owner}/{name}", view["number"], view["baseRefName"]
    fields = ["-f", f"owner={owner}", "-f", f"name={name}", "-f", f"base={base}"]
    reply = gh(
        "api", "graphql", "-f", f"query={QUERY}", *fields, "-F", f"number={number}"
    )
    repository = reply["data"]["repository"]
    pr = repository["pullRequest"]
    rules = branch_rules(repo, base)

    required = required_approvals(rules, pr)
    bot, people_approve = usual_approver(repository["pullRequests"]["nodes"])
    transport = merge_transport(repository)
    method = merge_method(repository, rules)

    blockers = []
    if pr["isDraft"]:
        blockers.append("the pull request is a draft")
    if repository["viewerPermission"] not in WRITERS:
        blockers.append(f"you have {repository['viewerPermission']} access only")
    if method is None:
        blockers.append("the rules allow no merge method")

    return {
        "pr": number,
        "repo": repo,
        "state": pr["state"],
        "base": base,
        "head": pr["headRefOid"],
        "gate": review_gate(pr, required, bot, people_approve),
        "stamp_bot": f"{bot}[bot]" if bot else None,
        "review_decision": pr["reviewDecision"],
        "required_approvals": required,
        "transport": transport,
        "blockers": blockers,
        "merge_command": None
        if blockers
        else merge_command(
            repo,
            number,
            pr["headRefOid"],
            transport,
            method,
            not repository["deleteBranchOnMerge"],
        ),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "pr", nargs="?", help="number or URL; default: the pull request of this branch"
    )
    try:
        policy = read_policy(parser.parse_args().pr)
    except GhError as error:
        print(f"merge_policy: {error}", file=sys.stderr)
        return 1
    print(json.dumps(policy, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
