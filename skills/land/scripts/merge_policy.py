#!/usr/bin/env python3
"""Print the merge policy of one pull request as JSON.

The script only reads GitHub and local affinage reports. Run it from a checkout
of the repository. `gate` names what the review still needs:

- `clear`: the approval that this repository uses is present, and a review is fresh.
- `affinage`: only a fresh review is missing. `stale` says why.
- `bot-stamp`: `stamp_bot` must approve the current head.
- `human`: a person must approve, or a person asked for changes.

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
from datetime import UTC, datetime, timedelta
from pathlib import Path, PurePosixPath
from typing import Any
from urllib.parse import quote, urlsplit

METHODS = (
    ("squash", "squashMergeAllowed"),
    ("merge", "mergeCommitAllowed"),
    ("rebase", "rebaseMergeAllowed"),
)
WRITERS = {"WRITE", "MAINTAIN", "ADMIN"}

MAX_REVIEW_AGE = timedelta(days=1)
SIGNIFICANT_LINES = 50

DOC_SUFFIXES = {".md", ".mdx", ".rst", ".adoc"}
IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp"}
# Agents execute these Markdown files, so they need the code review.
INSTRUCTIONS = {"SKILL.md", "AGENTS.md", "CLAUDE.md", "GEMINI.md"}
INSTRUCTION_FOLDERS = {"skills", "agents", "commands", "prompts"}
LOCKFILES = {"package-lock.json", "pnpm-lock.yaml", "go.sum"}
# `/land` and `/affinage` end each reply with this text and a handle.
AGENT_SIGNATURE = "agent on behalf of "

# Mergify reads the first config that exists on the default branch.
QUERY = """
query($owner:String!, $name:String!, $number:Int!, $base:String!) {
  repository(owner:$owner, name:$name) {
    viewerPermission autoMergeAllowed deleteBranchOnMerge
    squashMergeAllowed mergeCommitAllowed rebaseMergeAllowed
    mergify0: object(expression:"HEAD:.mergify.yml") { ... on Blob { text } }
    mergify1: object(expression:"HEAD:.mergify/config.yml") { ... on Blob { text } }
    mergify2: object(expression:"HEAD:.github/mergify.yml") { ... on Blob { text } }
    wiki: object(expression:"HEAD:.hallouminate/wiki") { __typename }
    pullRequest(number:$number) {
      state isDraft headRefOid reviewDecision isMergeQueueEnabled
      baseRef { branchProtectionRule {
        requiresApprovingReviews requiredApprovingReviewCount } }
      latestOpinionatedReviews(first:100) { nodes {
        state submittedAt author { __typename login } commit { oid } } }
      commits(last:100) { nodes { commit { oid committedDate } } }
      comments(last:100) { nodes {
        createdAt body viewerDidAuthor author { __typename login } } }
      reviews(last:100, states:[COMMENTED, CHANGES_REQUESTED]) { nodes {
        submittedAt body viewerDidAuthor author { __typename login } } }
      reviewThreads(last:100) { nodes { isResolved comments(last:50) { nodes {
        body viewerDidAuthor author { __typename login }
        replyTo { id } pullRequestReview { submittedAt } } } } }
    }
    pullRequests(states:MERGED, baseRefName:$base, first:40,
                 orderBy:{field:UPDATED_AT, direction:DESC}) { nodes {
      author { __typename login }
      reviews(states:APPROVED, first:20) { nodes { author { __typename login } } }
    } }
  }
}
"""


class ReadError(RuntimeError):
    """A read failed, so no policy is known."""


def run(*command: str) -> str:
    try:
        result = subprocess.run(command, capture_output=True, text=True, check=False)
    except FileNotFoundError:
        raise ReadError(f"{command[0]} is not installed") from None
    if result.returncode != 0:
        raise ReadError(result.stderr.strip() or f"{command[0]} {command[1]} failed")
    return result.stdout


def gh(*args: str) -> Any:
    return json.loads(run("gh", *args))


def git(*args: str) -> str:
    """Run git, or return nothing outside a repository."""
    try:
        return run("git", *args)
    except ReadError:
        return ""


def parse_time(text: str) -> datetime:
    return datetime.fromisoformat(text)


def branch_rules(repo: str, base: str) -> list[dict[str, Any]]:
    path = f"repos/{repo}/rules/branches/{quote(base, safe='')}?per_page=100"
    try:
        return gh("api", path)
    except ReadError as error:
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
        return "clear" if decision in (None, "APPROVED") else "human"
    if required or people_approve or decision == "REVIEW_REQUIRED":
        approved = decision == "APPROVED" or (
            decision is None and any(node["state"] == "APPROVED" for node in people)
        )
        return "clear" if approved else "human"
    return "clear"


def is_docs(path: str) -> bool:
    parts = PurePosixPath(path).parts
    name, folders = parts[-1], set(parts[:-1])
    if parts[0] == ".hallouminate":
        return True
    if name in INSTRUCTIONS or folders & INSTRUCTION_FOLDERS:
        return False
    suffix = PurePosixPath(name).suffix.lower()
    return suffix in DOC_SUFFIXES or ("docs" in folders and suffix in IMAGE_SUFFIXES)


def is_code(path: str) -> bool:
    name = PurePosixPath(path).name
    return not (is_docs(path) or name.endswith(".lock") or name in LOCKFILES)


def affinage_report(repo: str, number: int, docs_only: bool) -> datetime | None:
    """Return the time of the last finished affinage round in any worktree."""
    url = re.compile(rf"[:/]{re.escape(repo)}(\.git)?/?\s", re.IGNORECASE)
    if not url.search(git("remote", "-v")):
        return None
    times = []
    for line in git("worktree", "list", "--porcelain").splitlines():
        if not line.startswith("worktree "):
            continue
        root = Path(line.removeprefix("worktree "))
        report = root / ".cheese" / "affinage" / f"pr-{number}.md"
        if not report.is_file():
            continue
        text = report.read_text(encoding="utf-8")
        # `next: cure` means that the findings still wait for their fixes.
        done = re.match(r"status: ok\s*\nnext: done\b", text)
        # A round without /age did not review the code.
        no_age = re.search(r"Fresh review:.*--no-age", text)
        if done and (docs_only or not no_age):
            times.append(datetime.fromtimestamp(report.stat().st_mtime, UTC))
    return max(times, default=None)


def last_review(
    repo: str, pr: dict[str, Any], number: int, bot: str | None, docs_only: bool
) -> tuple[datetime, str] | None:
    """Return the newest review that counts: its time and its source."""
    found = [
        (parse_time(node["submittedAt"]), node["author"]["login"])
        for node in pr["latestOpinionatedReviews"]["nodes"]
        if node["state"] == "APPROVED"
        and node["author"]
        and (not is_bot(node["author"]) or node["author"]["login"] == bot)
    ]
    report = affinage_report(repo, number, docs_only)
    if report:
        found.append((report, "affinage"))
    return max(found, default=None)


def new_comments(pr: dict[str, Any], since: datetime) -> int:
    """Count the feedback after a time, without agent replies and bot notices."""
    # Bots post notices as issue comments, and they answer replies in a thread.
    # Neither needs a new round.
    found = [
        (node["createdAt"], node)
        for node in pr["comments"]["nodes"]
        if not is_bot(node["author"])
    ]
    found += [(node["submittedAt"], node) for node in pr["reviews"]["nodes"]]
    # GitHub can date an inline comment one second after its own review.
    found += [
        (node["pullRequestReview"]["submittedAt"], node)
        for thread in pr["reviewThreads"]["nodes"]
        if not thread["isResolved"]
        for node in thread["comments"]["nodes"]
        if node["pullRequestReview"]
        and not (is_bot(node["author"]) and node["replyTo"])
    ]
    return sum(
        bool(at) and parse_time(at) > since and is_feedback(node) for at, node in found
    )


def is_feedback(node: dict[str, Any]) -> bool:
    body = node["body"].strip()
    if not body or AGENT_SIGNATURE in body:
        return False
    # Your own `@bot` and `/command` comments are requests to a bot.
    return not (node["viewerDidAuthor"] and body.startswith(("@", "/")))


def stale_reason(
    repo: str,
    base: str,
    pr: dict[str, Any],
    last: tuple[datetime, str] | None,
    work: set[str],
) -> str | None:
    """Say why the last review no longer covers the pull request."""
    if last is None:
        return "no review is on record"
    since = last[0]
    if datetime.now(UTC) - since > MAX_REVIEW_AGE:
        return "the last review is over a day old"
    count = new_comments(pr, since)
    if count:
        noun = "comment" if count == 1 else "comments"
        return f"{count} {noun} arrived after the last review"

    commits = [node["commit"] for node in pr["commits"]["nodes"]]
    seen = [c["oid"] for c in commits if parse_time(c["committedDate"]) <= since]
    if not seen:
        return "the branch was rewritten after the last review"
    if seen[-1] != pr["headRefOid"]:
        diff = gh("api", f"repos/{repo}/compare/{seen[-1]}...{pr['headRefOid']}")
        lines = sum(f["changes"] for f in diff["files"] if f["filename"] in work)
        if lines > SIGNIFICANT_LINES:
            return f"{lines} lines changed here after the last review"

    landed = landed_path(repo, base, since, sorted(work))
    return f"{base} changed {landed} after the last review" if landed else None


def landed_path(repo: str, base: str, since: datetime, paths: list[str]) -> str | None:
    """Return the first path that a newer commit on the base branch changed."""
    owner, name = repo.split("/")
    for start in range(0, len(paths), 50):
        batch = paths[start : start + 50]
        counts = " ".join(
            f'p{index}: history(since: "{since.isoformat()}", '
            f"path: {json.dumps(path, ensure_ascii=False)}) {{ totalCount }}"
            for index, path in enumerate(batch)
        )
        query = (
            "query($owner:String!, $name:String!, $ref:String!) {"
            " repository(owner:$owner, name:$name) { ref(qualifiedName:$ref) {"
            f" target {{ ... on Commit {{ {counts} }} }} }} }} }}"
        )
        fields = ["-f", f"owner={owner}", "-f", f"name={name}"]
        fields += ["-f", f"ref=refs/heads/{base}"]
        reply = gh("api", "graphql", "-f", f"query={query}", *fields)
        target = reply["data"]["repository"]["ref"]["target"]
        for index, path in enumerate(batch):
            if target[f"p{index}"]["totalCount"]:
                return path
    return None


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

    changed = {
        file["filename"]
        for page in gh(
            "api",
            "--paginate",
            "--slurp",
            f"repos/{repo}/pulls/{number}/files?per_page=100",
        )
        for file in page
    }
    docs_only = bool(changed) and all(is_docs(path) for path in changed)

    gate = review_gate(pr, required, bot, people_approve)
    last, stale = None, None
    if gate == "clear":
        last = last_review(repo, pr, number, bot, docs_only)
        # Docs and lockfiles are noise, unless the pull request holds only docs.
        work = changed if docs_only else {path for path in changed if is_code(path)}
        stale = stale_reason(repo, base, pr, last, work)
        gate = "affinage" if stale else "clear"
    affinage = f"/affinage {number} --auto --plate"
    if docs_only or gate == "bot-stamp":
        affinage += " --no-age"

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
        "gate": gate,
        "stamp_bot": f"{bot}[bot]" if bot else None,
        "review_decision": pr["reviewDecision"],
        "required_approvals": required,
        "last_review": last and {"source": last[1], "at": last[0].isoformat()},
        "stale": stale,
        "docs_only": docs_only,
        "wiki": repository["wiki"] is not None,
        "affinage_command": affinage,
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
    except ReadError as error:
        print(f"merge_policy: {error}", file=sys.stderr)
        return 1
    print(json.dumps(policy, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
