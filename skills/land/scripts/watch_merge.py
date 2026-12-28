#!/usr/bin/env python3
"""Watch one pull request until it merges, needs a repair, or needs a person.

The script only reads GitHub. It runs for up to 30 minutes after `--started`.
The last line of the output and the exit code give the result:

- `ready-for-verification:<merge commit>`, exit 0.
- `halt:<reason>`, exit 1: a repair cannot help.
- `recover:<reason>`, exit 2: find the cause, repair it, and queue again.

A `queue:` line holds the options that let the next watch see a lost queue entry.
"""

from __future__ import annotations

import argparse
import re
import sys
import time
from datetime import UTC, datetime, timedelta
from typing import Any

from merge_policy import (
    ReadError,
    commit_sha,
    find_pull_request,
    gh,
    parse_time,
    past_time,
)

READY, HALT, RECOVER = 0, 1, 2
LIMIT = timedelta(minutes=30)
MAX_ERRORS = 5
FAILED = {"failure", "timed_out", "cancelled"}

QUERY = """
query($owner:String!, $name:String!, $number:Int!) {
  repository(owner:$owner, name:$name) {
    autoMergeAllowed
    pullRequest(number:$number) {
      state mergedAt mergeCommit { oid } baseRefName headRefOid mergeStateStatus
      autoMergeRequest { enabledAt } mergeQueueEntry { id state headCommit { oid } }
    }
  }
}
"""

Result = tuple[int, str]


def check(repo: str, number: int, args: argparse.Namespace) -> Result | None:
    """Read the pull request one time. Return None while the merge is pending."""
    owner, name = repo.split("/")
    fields = ["-f", f"owner={owner}", "-f", f"name={name}", "-F", f"number={number}"]
    reply = gh("api", "graphql", "-f", f"query={QUERY}", *fields)
    repository = reply["data"]["repository"]
    pr = repository["pullRequest"]
    if pr["baseRefName"] != args.base:
        return HALT, "halt:base changed; ask before retargeting"
    if pr["state"] == "MERGED":
        if not (pr["mergedAt"] and pr["mergeCommit"]):
            return HALT, "halt:merge metadata incomplete"
        return READY, f"ready-for-verification:{pr['mergeCommit']['oid']}"
    if pr["state"] == "CLOSED":
        return HALT, "halt:pull request closed without merge"
    if pr["headRefOid"] != args.head:
        return RECOVER, "recover:head changed; revalidate the review and CI"
    if pr["mergeStateStatus"] == "DIRTY":
        return RECOVER, "recover:merge conflicts"
    if pr["mergeQueueEntry"]:
        return check_entry(repo, pr["mergeQueueEntry"], args)
    if args.queue_entry:
        lost = args.queue_head or args.queue_entry
        return RECOVER, f"recover:queue entry disappeared from {lost}"
    if args.queued_at:
        if mergify_state(repo, number, args.queued_at) == "dequeued":
            return RECOVER, "recover:Mergify dequeued the pull request"
    elif repository["autoMergeAllowed"] and not pr["autoMergeRequest"]:
        return RECOVER, "recover:auto-merge disabled"
    return None


def check_entry(
    repo: str, entry: dict[str, Any], args: argparse.Namespace
) -> Result | None:
    known = args.queue_entry, args.queue_head
    if entry["id"] != args.queue_entry:
        # A head belongs to one entry only.
        args.queue_entry, args.queue_head = entry["id"], None
    if entry["headCommit"]:
        args.queue_head = entry["headCommit"]["oid"]
    if (args.queue_entry, args.queue_head) != known:
        head = f" --queue-head {args.queue_head}" if args.queue_head else ""
        print(f"queue: --queue-entry {args.queue_entry}{head}", flush=True)
    if args.queue_head:
        path = f"repos/{repo}/commits/{args.queue_head}/check-runs?per_page=100"
        pages = gh("api", "--paginate", "--slurp", path)
        if any(
            run["conclusion"] in FAILED for page in pages for run in page["check_runs"]
        ):
            return RECOVER, f"recover:merge-group checks failed on {args.queue_head}"
    if entry["state"] == "UNMERGEABLE":
        return RECOVER, f"recover:the queue cannot merge entry {entry['id']}"
    return None


def mergify_state(repo: str, number: int, since: datetime) -> str | None:
    """Return the newest queue state that Mergify reported after a time."""
    at = since.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    path = f"repos/{repo}/issues/{number}/comments?since={at}&per_page=100"
    states = [
        found[1]
        for page in gh("api", "--paginate", "--slurp", path)
        for comment in page
        # Mergify edits its comment in place, so an older comment can be in the list.
        if comment["user"]["login"] == "mergify[bot]"
        and parse_time(comment["created_at"]) >= since
        and "Mergify Payload" in comment["body"]
        and (found := re.search(r'"state": "([a-z_]+)"', comment["body"]))
    ]
    return states[-1] if states else None


def watch(repo: str, number: int, args: argparse.Namespace) -> Result:
    errors = 0
    while True:
        try:
            result = check(repo, number, args)
            errors = 0
        except (ReadError, ValueError) as error:
            result, errors = None, errors + 1
            print(f"watch_merge: {error}", file=sys.stderr, flush=True)
            if errors == MAX_ERRORS:
                result = HALT, f"halt:{errors} reads in a row failed: {error}"
        if result:
            return result
        if datetime.now(UTC) >= args.started + LIMIT:
            return HALT, "halt:merge timed out"
        time.sleep(args.interval)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("pr", help="number or URL")
    parser.add_argument("--base", required=True, help="the validated base branch")
    parser.add_argument(
        "--head", required=True, type=commit_sha, help="the validated head commit"
    )
    parser.add_argument(
        "--started",
        required=True,
        metavar="TIME",
        type=past_time,
        help="when the first watch started; keep it after a recovery",
    )
    parser.add_argument(
        "--queue-entry", metavar="ID", help="the last known queue entry"
    )
    parser.add_argument(
        "--queue-head", metavar="SHA", help="the merge-group commit of that entry"
    )
    parser.add_argument(
        "--queued-at",
        metavar="TIME",
        type=past_time,
        help="Mergify only: the time just before the last queue command",
    )
    parser.add_argument(
        "--interval", type=float, default=30, help="seconds between reads (default: 30)"
    )
    args = parser.parse_args()
    try:
        repo, number, _ = find_pull_request(args.pr)
    except ReadError as error:
        code, line = HALT, f"halt:{error}"
    else:
        code, line = watch(repo, number, args)
    print(line)
    return code


if __name__ == "__main__":
    sys.exit(main())
