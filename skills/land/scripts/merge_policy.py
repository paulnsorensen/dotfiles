#!/usr/bin/env python3
"""Print the merge policy of one pull request as JSON.

The script only reads GitHub. `gate` names what the review still needs:

- `clear`: the approval that this repository uses is present, and a review is fresh.
- `affinage`: only a fresh review is missing. `stale` says why.
- `bot-stamp`: `stamp_bot` must approve the current head.
- `human`: a person must approve, or a change request blocks the merge.

Merged history decides who the approver is, because a ruleset states only how
many approvals it needs. A bot that only comments is advisory.

`--mark-reviewed` records a finished review in the local state directory.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
from collections import Counter
from collections.abc import Sequence
from datetime import UTC, datetime, timedelta
from pathlib import Path, PurePosixPath
from typing import Any, NamedTuple
from urllib.parse import quote, urlsplit

METHODS = (
    ("squash", "squashMergeAllowed"),
    ("merge", "mergeCommitAllowed"),
    ("rebase", "rebaseMergeAllowed"),
)
WRITERS = {"WRITE", "MAINTAIN", "ADMIN"}

MAX_REVIEW_AGE = timedelta(days=1)
SIGNIFICANT_LINES = 50
# The compare API returns at most this many files.
COMPARE_FILE_LIMIT = 300

DOC_SUFFIXES = {".md", ".mdx", ".rst", ".adoc"}
IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp"}
# Agents execute these Markdown files, so they need the code review.
INSTRUCTIONS = {
    "SKILL.md",
    "AGENTS.md",
    "CLAUDE.md",
    "GEMINI.md",
    "REVIEW.md",
    "copilot-instructions.md",
}
INSTRUCTION_FOLDERS = {
    "skills",
    "agents",
    "commands",
    "prompts",
    "rules",
    "instructions",
    ".claude",
    ".codex",
    ".cursor",
}
LOCKFILES = {"package-lock.json", "pnpm-lock.yaml", "go.sum"}
# `/land` and `/affinage` end each reply with this text and a handle.
AGENT_SIGNATURE = "agent on behalf of "

# Mergify reads the first config that exists on the default branch.
QUERY = """
query($owner:String!, $name:String!, $number:Int!, $base:String!,
      $head:String!, $wiki:String!) {
  repository(owner:$owner, name:$name) {
    viewerPermission autoMergeAllowed deleteBranchOnMerge defaultBranchRef { name }
    squashMergeAllowed mergeCommitAllowed rebaseMergeAllowed
    mergify0: object(expression:"HEAD:.mergify.yml") { ... on Blob { text } }
    mergify1: object(expression:"HEAD:.mergify/config.yml") { ... on Blob { text } }
    mergify2: object(expression:"HEAD:.github/mergify.yml") { ... on Blob { text } }
    wiki: object(expression:$wiki) { __typename }
    pullRequest(number:$number) {
      id url state isDraft baseRefName headRefOid reviewDecision isMergeQueueEnabled
      baseRef { branchProtectionRule {
        requiresApprovingReviews requiredApprovingReviewCount } }
      autoMergeRequest { enabledAt } mergeQueueEntry { id }
      latestOpinionatedReviews(first:100, writersOnly:true) { nodes {
        state submittedAt author { __typename login } commit { oid } } }
      commits(last:100) { nodes { commit { oid } } }
      comments(last:100) { nodes {
        createdAt url body viewerDidAuthor author { __typename login } } }
      reviews(last:100, states:[COMMENTED, CHANGES_REQUESTED]) { nodes {
        submittedAt url body viewerDidAuthor author { __typename login } } }
      reviewThreads(last:100) { nodes { isResolved comments(last:50) { nodes {
        body viewerDidAuthor author { __typename login }
        replyTo { id } pullRequestReview { submittedAt } } } } }
    }
    stacked: pullRequests(states:OPEN, baseRefName:$head, first:1) { totalCount }
    pullRequests(states:MERGED, baseRefName:$base, first:40,
                 orderBy:{field:UPDATED_AT, direction:DESC}) { nodes {
      author { __typename login }
      reviews(states:APPROVED, first:20) { nodes { author { __typename login } } }
    } }
  }
}
"""

ENQUEUE = (
    "mutation($id:ID!, $head:GitObjectID!) {"
    " enqueuePullRequest(input: {pullRequestId: $id, expectedHeadOid: $head})"
    " { mergeQueueEntry { id } } }"
)
DEQUEUE = (
    "mutation($id:ID!) {"
    " dequeuePullRequest(input: {id: $id}) { mergeQueueEntry { id } } }"
)
# The newest commits of the default branch say whether a workflow publishes it.
TIP = """
query($owner:String!, $name:String!) {
  repository(owner:$owner, name:$name) {
    defaultBranchRef {
      name
      target { ... on Commit { history(first:20) { nodes {
        message associatedPullRequests(first:100) { nodes { baseRefName } }
      } } } }
    }
  }
}
"""


class ReadError(RuntimeError):
    """A read failed, so no policy is known."""


class Review(NamedTuple):
    at: datetime
    source: str
    head: str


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
    """Return the bot that approves most merges, and whether a person must too."""
    # Bot updates often merge without a review, so they say little about people.
    history = [pr for pr in merged if not is_bot(pr["author"])] or merged
    bots: Counter[str] = Counter()
    approved = human = 0
    for pr in history:
        approvers = [node["author"] for node in pr["reviews"]["nodes"]]
        bots.update({author["login"] for author in approvers if is_bot(author)})
        human += any(not is_bot(author) for author in approvers)
        approved += bool(approvers)
    login, count = bots.most_common(1)[0] if bots else (None, 0)
    if login and 2 * count >= len(history):
        return login, 2 * human >= len(history)
    # No single bot covers most merges, so a person must decide.
    return None, approved > 0 and 2 * approved >= len(history)


def review_gate(
    pr: dict[str, Any], required: int, bot: str | None, people_approve: bool
) -> str:
    decision = pr["reviewDecision"]
    reviews = pr["latestOpinionatedReviews"]["nodes"]
    people = [node for node in reviews if not is_bot(node["author"])]
    if any(node["state"] == "CHANGES_REQUESTED" for node in people):
        return "human"
    person_approved = any(node["state"] == "APPROVED" for node in people)
    if bot:
        stamped = any(
            is_bot(node["author"])
            and node["author"]["login"] == bot
            and node["state"] == "APPROVED"
            and (node["commit"] or {}).get("oid") == pr["headRefOid"]
            for node in reviews
        )
        if not stamped:
            return "bot-stamp"
    # GitHub also accepts the approval of an advisory bot, but this gate does not.
    needs_person = people_approve or (required > 0 and not bot)
    approved = person_approved or not needs_person
    return "clear" if approved and decision in (None, "APPROVED") else "human"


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


def record_path(repo: str, number: int) -> Path:
    state = os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state"
    return Path(state, "land", *repo.lower().split("/"), f"pr-{number}.json")


def mark_reviewed(
    repo: str, number: int, head: str, at: datetime, docs_only: bool
) -> Path:
    """Record a finished review. No other tool records which commit it reviewed."""
    path = record_path(repo, number)
    path.parent.mkdir(parents=True, exist_ok=True)
    record = {
        "host": os.environ["GH_HOST"],
        "head": head,
        "at": at.isoformat(),
        "docs_only": docs_only,
    }
    path.write_text(json.dumps(record) + "\n", encoding="utf-8")
    return path


def recorded_review(
    repo: str, number: int, docs_only: bool, published: bool
) -> Review | None:
    try:
        text = record_path(repo, number).read_text(encoding="utf-8")
        record = json.loads(text)
        if not isinstance(record, dict):
            return None
        # An old record has no host. It cannot count where the default is published.
        legacy_host = None if published else "github.com"
        if record.get("host", legacy_host) != os.environ["GH_HOST"]:
            return None
        review = Review(parse_time(record["at"]), "affinage", record["head"])
        # A docs review did not run /age, so it does not cover code.
        return None if record["docs_only"] and not docs_only else review
    except (OSError, ValueError, KeyError, TypeError):
        # Without a usable record, the pull request gets a new review.
        return None


def last_review(
    repo: str,
    pr: dict[str, Any],
    number: int,
    bot: str | None,
    docs_only: bool,
    published: bool,
) -> Review | None:
    """Return the newest review that counts."""
    found = [
        Review(
            parse_time(node["submittedAt"]),
            node["author"]["login"],
            (node["commit"] or {}).get("oid", ""),
        )
        for node in pr["latestOpinionatedReviews"]["nodes"]
        if node["state"] == "APPROVED"
        and node["author"]
        and (not is_bot(node["author"]) or node["author"]["login"] == bot)
    ]
    recorded = recorded_review(repo, number, docs_only, published)
    return max([*found, *([recorded] if recorded else [])], default=None)


def new_comments(pr: dict[str, Any], since: datetime, markers: Sequence[str]) -> int:
    """Count the unanswered feedback after a time, without bot notices."""
    comments, reviews = pr["comments"]["nodes"], pr["reviews"]["nodes"]
    # Bots post notices as issue comments, and they answer replies in a thread.
    # Neither needs a new round.
    found = [
        (node["createdAt"], node) for node in comments if not is_bot(node["author"])
    ]
    found += [(node["submittedAt"], node) for node in reviews]
    # An agent answers these with a linked comment.
    answers = "\n".join(
        node["body"] for node in comments if is_agent_reply(node, markers)
    )
    found = [
        (at, node)
        for at, node in found
        if not re.search(re.escape(node["url"]) + r"(?!\d)", answers)
    ]
    for thread in pr["reviewThreads"]["nodes"]:
        if thread["isResolved"]:
            continue
        nodes = thread["comments"]["nodes"]
        replies = [
            index for index, node in enumerate(nodes) if is_agent_reply(node, markers)
        ]
        # GitHub can date an inline comment one second after its own review.
        found += [
            (node["pullRequestReview"]["submittedAt"], node)
            for node in nodes[max(replies, default=-1) + 1 :]
            if node["pullRequestReview"]
            and not (is_bot(node["author"]) and node["replyTo"])
        ]
    return sum(
        bool(at) and parse_time(at) > since and is_feedback(node, markers)
        for at, node in found
    )


def is_agent_reply(node: dict[str, Any], markers: Sequence[str]) -> bool:
    body = node["body"].strip()
    lines = body.splitlines()
    # A person can quote a signed reply, so a quoted last line is no signature.
    last = lines[-1].strip() if lines else ""
    signed = last.startswith((AGENT_SIGNATURE, *markers)) or (
        body.endswith(tuple(markers)) and not last.startswith(">")
    )
    return node["viewerDidAuthor"] and (signed or body.startswith(tuple(markers)))


def is_feedback(node: dict[str, Any], markers: Sequence[str]) -> bool:
    body = node["body"].strip()
    if not body or is_agent_reply(node, markers):
        return False
    # Your own `@bot` and `/command` comments are requests to a bot.
    return not (node["viewerDidAuthor"] and body.startswith(("@", "/")))


def stale_reason(
    repo: str,
    base: str,
    pr: dict[str, Any],
    last: Review | None,
    work: set[str],
    markers: Sequence[str],
) -> str | None:
    """Say why the last review no longer covers the pull request."""
    if last is None:
        return "no review is on record"
    if datetime.now(UTC) - last.at > MAX_REVIEW_AGE:
        return "the last review is over a day old"
    count = new_comments(pr, last.at, markers)
    if count:
        noun = "comment" if count == 1 else "comments"
        return f"{count} {noun} arrived after the last review"

    # A commit can be older than its push, so compare commits and not dates.
    if last.head not in {node["commit"]["oid"] for node in pr["commits"]["nodes"]}:
        return "the branch was rewritten after the last review"
    if last.head != pr["headRefOid"]:
        head, ref = pr["headRefOid"], quote(base, safe="")
        # A push can also drop a reviewed file from the pull request.
        reviewed = gh("api", f"repos/{repo}/compare/{ref}...{last.head}")["files"]
        diff = gh("api", f"repos/{repo}/compare/{last.head}...{head}")["files"]
        if max(len(reviewed), len(diff)) >= COMPARE_FILE_LIMIT:
            return "too many files changed after the last review"
        ours = work | {f["filename"] for f in reviewed if is_code(f["filename"])}
        lines = sum(f["changes"] for f in diff if f["filename"] in ours)
        if lines > SIGNIFICANT_LINES:
            return f"{lines} lines changed here after the last review"

    landed = landed_path(repo, base, last.at, sorted(work))
    return f"{base} changed {landed} after the last review" if landed else None


def base_before(repo: str, base: str, since: datetime) -> str | None:
    """Return the base commit before its first push after a time in the last day."""
    ref = quote(f"refs/heads/{base}", safe="")
    path = f"repos/{repo}/activity?ref={ref}&time_period=day&per_page=100"
    pushes = [
        push
        for page in gh("api", "--paginate", "--slurp", path)
        for push in page
        if parse_time(push["timestamp"]) > since
    ]
    # GitHub lists the newest push first.
    return pushes[-1]["before"] if pushes else None


def landed_path(repo: str, base: str, since: datetime, paths: list[str]) -> str | None:
    """Return the first path that differs on the base branch since a time."""
    before = base_before(repo, base, since)
    if before is None:
        return None
    owner, name = repo.split("/")
    for start in range(0, len(paths), 50):
        batch = paths[start : start + 50]
        blobs = " ".join(
            f"{side}{index}: object(expression: "
            f"{json.dumps(f'{revision}:{path}', ensure_ascii=False)}) {{ oid }}"
            for index, path in enumerate(batch)
            for side, revision in (("old", before), ("new", f"refs/heads/{base}"))
        )
        query = (
            "query($owner:String!, $name:String!) {"
            f" repository(owner:$owner, name:$name) {{ {blobs} }} }}"
        )
        fields = ["-f", f"owner={owner}", "-f", f"name={name}"]
        reply = gh("api", "graphql", "-f", f"query={query}", *fields)
        found = reply["data"]["repository"]
        for index, path in enumerate(batch):
            if found[f"old{index}"] != found[f"new{index}"]:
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


def enqueue_command(pr_id: str, head: str) -> str:
    """Join the queue directly, because `gh pr merge` needs auto-merge for a queue."""
    command = ["gh", "api", "graphql", "-f", f"query={ENQUEUE}"]
    command += ["-f", f"id={pr_id}", "-f", f"head={head}"]
    command += ["--jq", ".data.enqueuePullRequest.mergeQueueEntry.id"]
    return shlex.join(command)


def dequeue_command(pr_id: str) -> str:
    command = ["gh", "api", "graphql", "-f", f"query={DEQUEUE}"]
    return shlex.join([*command, "-f", f"id={pr_id}"])


def find_pull_request(selector: str | None) -> tuple[str, int, dict[str, Any]]:
    target = [selector] if selector else []
    view = gh("pr", "view", *target, "--json", "number,url,baseRefName,headRefName")
    url = urlsplit(str(view["url"]))
    # Both CLI tools handle one PR. Keep their later gh api calls on its host.
    os.environ["GH_HOST"] = url.netloc.lower()
    owner, name = url.path.split("/")[1:3]
    return f"{owner}/{name}", view["number"], view


def source_claim(default: str, message: str) -> tuple[str, str] | None:
    """Return the branch and the commit that a commit message names as its source.

    A publish commit has the subject `dist: main@<commit>` and a `Source-Commit`
    trailer for the same commit.
    """
    subject, _, body = message.partition("\n")
    claim = re.fullmatch(re.escape(default) + r": (\S+)@([0-9a-f]{40})", subject)
    if not claim or f"Source-Commit: {claim[2]}" not in body.splitlines():
        return None
    return claim[1], claim[2]


def require_source(repo: str, published: str, branch: str, commit: str) -> None:
    """Stop unless a branch of this repository holds the commit that a claim names."""
    ref = quote(f"refs/heads/{branch}", safe="")
    path = f"repos/{repo}/compare/{commit}...{ref}"
    try:
        status = run("gh", "api", path, "--jq", ".status")
    except ReadError as error:
        raise ReadError(
            f"{published} names {branch} as its source, "
            f"but the read of {branch} failed: {error}"
        ) from error
    if status.strip() not in ("identical", "ahead"):
        raise ReadError(
            f"{published} names {branch} as its source, "
            f"but {branch} does not hold {commit}"
        )


def published_from(repo: str) -> str | None:
    """Return the branch that a workflow publishes the default branch from.

    Only the newest commits of the default branch are evidence. The name of the
    repository is not. A commit that a pull request put on the default branch is
    not, because its author wrote the message. On a published branch, the newest
    commit must be the publish commit. If it is not, a merge or a push changed
    the published branch, and no landing branch is safe to name.
    """
    owner, name = repo.split("/")
    fields = ["-f", f"owner={owner}", "-f", f"name={name}"]
    reply = gh("api", "graphql", "-f", f"query={TIP}", *fields)
    default = reply["data"]["repository"]["defaultBranchRef"]
    published = default["name"]

    def merged_here(commit: dict[str, Any]) -> bool:
        # A pull request into another branch can hold a publish commit and proves nothing.
        pulls = commit["associatedPullRequests"]["nodes"]
        return any(pull["baseRefName"] == published for pull in pulls)

    newest, *older = default["target"]["history"]["nodes"]
    claim = source_claim(published, newest["message"])
    if claim and merged_here(newest):
        raise ReadError(
            f"the newest commit of {published} names a source branch, "
            "but a pull request introduced it"
        )
    if not claim:
        pushed = (commit for commit in older if not merged_here(commit))
        if any(source_claim(published, commit["message"]) for commit in pushed):
            raise ReadError(
                f"a workflow publishes {published}, "
                "but its newest commit is not a publish commit"
            )
        return None
    branch, commit = claim
    require_source(repo, published, branch, commit)
    return branch


def read_policy(selector: str | None, markers: Sequence[str]) -> dict[str, Any]:
    # A review covers what exists now, not what arrives while it runs.
    started = datetime.now(UTC)
    repo, number, view = find_pull_request(selector)
    base, view_url = view["baseRefName"], str(view["url"])
    url = urlsplit(view_url)
    # A published default branch, such as dist, is never the landing branch.
    source_branch = published_from(repo)
    policy_base = source_branch or base
    wiki_ref = f"refs/heads/{source_branch}" if source_branch else "HEAD"
    owner, name = repo.split("/")
    fields = ["-f", f"owner={owner}", "-f", f"name={name}", "-f", f"base={policy_base}"]
    fields += ["-f", f"head={view['headRefName']}"]
    fields += ["-f", f"wiki={wiki_ref}:.hallouminate/wiki"]
    reply = gh(
        "api", "graphql", "-f", f"query={QUERY}", *fields, "-F", f"number={number}"
    )
    repository = reply["data"]["repository"]
    pr = repository["pullRequest"]
    if pr["url"].lower() != view_url.lower():
        raise ReadError("the pull request URL changed between policy reads")
    if pr["baseRefName"] != base:
        raise ReadError(f"the base changed from {base} to {pr['baseRefName']}")
    rules = branch_rules(repo, policy_base)

    required = required_approvals(rules, pr)
    bot, people_approve = usual_approver(repository["pullRequests"]["nodes"])
    transport = merge_transport(repository)
    method = merge_method(repository, rules)

    pages = gh(
        "api",
        "--paginate",
        "--slurp",
        f"repos/{repo}/pulls/{number}/files?per_page=100",
    )
    files = [file for page in pages for file in page]
    changed = {file["filename"] for file in files}
    changed |= {
        file["previous_filename"] for file in files if "previous_filename" in file
    }
    docs_only = bool(changed) and all(is_docs(path) for path in changed)

    gate = review_gate(pr, required, bot, people_approve)
    last, stale = None, None
    if gate == "clear":
        last = last_review(repo, pr, number, bot, docs_only, bool(source_branch))
        # Docs and lockfiles are noise, unless the pull request holds nothing else.
        work = {path for path in changed if is_code(path)} or changed
        stale = stale_reason(repo, policy_base, pr, last, work, markers)
        gate = "affinage" if stale else "clear"

    # `/cure` reviews its own fixes with /age, so affinage is wrong for docs.
    pin_host = bool(source_branch) or url.netloc.lower() != "github.com"
    target = view_url if pin_host else number
    affinage = None if docs_only else f"/affinage {target} --auto --plate"
    if affinage and gate == "bot-stamp":
        affinage += " --no-age"
    mark = ["python3", str(Path(__file__).resolve()), view_url]
    mark += ["--reviewed-at", started.isoformat(timespec="seconds")]
    mark += ["--docs-only"] if docs_only else []
    mark.append("--mark-reviewed")

    default = repository["defaultBranchRef"]["name"]
    landing_branch = source_branch or default
    blockers = []
    if base != landing_branch:
        branch_kind = "landing" if source_branch else "default"
        blockers.append(
            f"the base is {base}, but the {branch_kind} branch is {landing_branch}"
        )
    if pr["isDraft"]:
        blockers.append("the pull request is a draft")
    if repository["viewerPermission"] not in WRITERS:
        blockers.append(f"you have {repository['viewerPermission']} access only")
    if method is None:
        blockers.append("the rules allow no merge method")

    head = pr["headRefOid"]
    entry = pr["mergeQueueEntry"]
    if blockers or pr["state"] != "OPEN" or entry:
        # GitHub refuses a second entry for the same pull request.
        merge = None
    elif transport == "merge-queue" and not repository["autoMergeAllowed"]:
        merge = enqueue_command(pr["id"], head)
    else:
        # gh would close each pull request that is based on the deleted branch.
        stacked = repository["stacked"]["totalCount"] > 0
        delete = not repository["deleteBranchOnMerge"] and not stacked
        merge = merge_command(repo, number, head, transport, method, delete)

    dequeue = dequeue_command(pr["id"]) if entry else None
    if pin_host:
        # Printed commands run in a different process from this policy read.
        prefix = shlex.join(["env", f"GH_HOST={url.netloc.lower()}"])
        if merge:
            merge = f"{prefix} {merge}"
        if dequeue:
            dequeue = f"{prefix} {dequeue}"
    watcher = Path(__file__).resolve().with_name("watch_merge.py")
    watch = ["python3", str(watcher), view_url, "--base", policy_base, "--head", head]
    watch += ["--queue-entry", entry["id"]] if entry else []

    return {
        "pr": number,
        "repo": repo,
        "url": view_url,
        "state": pr["state"],
        "base": base,
        "default_branch": default,
        "landing_branch": landing_branch,
        "head": head,
        "gate": gate,
        "stamp_bot": f"{bot}[bot]" if bot else None,
        "review_decision": pr["reviewDecision"],
        "required_approvals": required,
        "last_review": last
        and {"source": last.source, "at": last.at.isoformat(), "head": last.head},
        "stale": stale,
        "docs_only": docs_only,
        "wiki": repository["wiki"] is not None,
        "affinage_command": affinage,
        "mark_command": shlex.join(mark),
        "transport": transport,
        "auto_merge_armed": pr["autoMergeRequest"] is not None,
        "queue_entry": entry and entry["id"],
        "dequeue_command": dequeue,
        "blockers": blockers,
        "merge_command": merge,
        "watch_command": shlex.join(watch),
    }


def commit_sha(text: str) -> str:
    if not re.fullmatch(r"[0-9a-f]{40}", text):
        raise argparse.ArgumentTypeError("give the full 40-character commit SHA")
    return text


def past_time(text: str) -> datetime:
    try:
        at = parse_time(text)
        valid = at <= datetime.now(UTC)
    except (TypeError, ValueError):
        valid = False
    if not valid:
        raise argparse.ArgumentTypeError("give a past time with its time zone")
    return at


def reply_marker(text: str) -> str:
    marker = text.strip()
    if not marker:
        raise argparse.ArgumentTypeError("give the text that marks an agent reply")
    return marker


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "pr", nargs="?", help="number or URL; default: the pull request of this branch"
    )
    parser.add_argument(
        "--mark-reviewed",
        metavar="SHA",
        type=commit_sha,
        help="record a finished review of this commit; use the printed `mark_command`",
    )
    parser.add_argument(
        "--reviewed-at", metavar="TIME", type=past_time, help="when that review started"
    )
    parser.add_argument(
        "--docs-only", action="store_true", help="that review did not run /age"
    )
    parser.add_argument(
        "--reply-marker",
        metavar="TEXT",
        type=reply_marker,
        action="append",
        default=[],
        help="text that opens or ends your replies here; repeat for each text",
    )
    args = parser.parse_args()
    if bool(args.mark_reviewed) != bool(args.reviewed_at):
        parser.error("--mark-reviewed and --reviewed-at need each other")
    try:
        if args.mark_reviewed:
            repo, number, _ = find_pull_request(args.pr)
            path = mark_reviewed(
                repo, number, args.mark_reviewed, args.reviewed_at, args.docs_only
            )
            print(path)
            return 0
        policy = read_policy(args.pr, args.reply_marker)
    except ReadError as error:
        print(f"merge_policy: {error}", file=sys.stderr)
        return 1
    print(json.dumps(policy, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
