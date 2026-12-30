#!/usr/bin/env python3
"""Watch one pull request until it merges, needs a repair, or needs a person.

The script only reads GitHub. It runs for up to 30 minutes after `--started`.
The last line of the output and the exit code give the result:

- `ready-for-verification:<merge commit>`, exit 0.
- `halt:<reason>`, exit 1: a repair cannot help.
- `recover:<reason>`, exit 3: find the cause, repair it, and queue again.

A wrong command line gives exit 2 and no result line.
A `queue:` line names the queue entry for the next watch, and its merge-group commit.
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

# argparse exits with 2.
READY, HALT, RECOVER = 0, 1, 3
LIMIT = timedelta(minutes=30)
MAX_ERRORS = 5
# GitHub drops the queue entry and auto-merge about one second before a merge shows.
CONFIRM_SECONDS = 5

QUERY = """
query($owner:String!, $name:String!, $number:Int!) {
  repository(owner:$owner, name:$name) {
    autoMergeAllowed
    pullRequest(number:$number) {
      url state mergedAt mergeCommit { oid } baseRefName headRefOid mergeStateStatus
      autoMergeRequest { enabledAt } mergeQueueEntry { id state headCommit { oid } }
    }
  }
}
"""

Result = tuple[int, str]


def check(
    repo: str, number: int, view: dict[str, Any], args: argparse.Namespace
) -> Result | None:
    """Read the pull request one time. Return None while the merge is pending."""
    owner, name = repo.split("/")
    fields = ["-f", f"owner={owner}", "-f", f"name={name}", "-F", f"number={number}"]
    reply = gh("api", "graphql", "-f", f"query={QUERY}", *fields)
    repository = reply["data"]["repository"]
    pr = repository["pullRequest"]
    if pr["url"].lower() != view["url"].lower():
        return HALT, "halt:pull request URL changed"
    if pr["baseRefName"] != args.base:
        return HALT, "halt:base changed; ask before retargeting"
    if pr["state"] == "MERGED":
        if not (pr["mergedAt"] and pr["mergeCommit"]):
            return HALT, "halt:merge metadata incomplete"
        if pr["headRefOid"] != args.head:
            head, commit = pr["headRefOid"], pr["mergeCommit"]["oid"]
            return HALT, f"halt:merged the unvalidated head {head} as {commit}"
        return READY, f"ready-for-verification:{pr['mergeCommit']['oid']}"
    if pr["state"] == "CLOSED":
        return HALT, "halt:pull request closed without merge"
    if pr["headRefOid"] != args.head:
        return RECOVER, "recover:head changed; revalidate the review and CI"
    if pr["mergeStateStatus"] == "DIRTY":
        return RECOVER, "recover:merge conflicts"
    if pr["mergeQueueEntry"]:
        return check_entry(pr["mergeQueueEntry"], args)
    if args.queue_entry:
        return RECOVER, f"recover:queue entry {args.queue_entry} disappeared"
    if args.queued_at:
        if mergify_state(repo, number, args.queued_at) == "dequeued":
            return RECOVER, "recover:Mergify dequeued the pull request"
    elif repository["autoMergeAllowed"] and not pr["autoMergeRequest"]:
        return RECOVER, "recover:auto-merge disabled"
    return None


def check_entry(entry: dict[str, Any], args: argparse.Namespace) -> Result | None:
    # The queue decides which checks count. It drops an entry whose checks fail.
    group = (
        f", merge-group commit {entry['headCommit']['oid']}"
        if entry["headCommit"]
        else ""
    )
    line = f"queue: entry {entry['id']}{group}"
    if line != args.queue_line:
        print(line, flush=True)
    args.queue_entry, args.queue_line = entry["id"], line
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


def watch(args: argparse.Namespace) -> Result:
    target: tuple[str, int, dict[str, Any]] | None = None
    errors, suspect = 0, False
    while True:
        result, problem = None, ""
        try:
            target = target or find_pull_request(args.pr)
            result = check(*target, args)
            errors = 0
        except (ReadError, ValueError, KeyError, TypeError) as error:
            # The result must stay one line. A malformed reply is a failed read too.
            known = isinstance(error, (ReadError, ValueError))
            problem = " ".join(f"{error if known else repr(error)}".split())
            errors += 1
            print(f"watch_merge: {problem}", file=sys.stderr, flush=True)
            if errors == MAX_ERRORS:
                return HALT, f"halt:{errors} reads in a row failed: {problem}"
        if result and (suspect or result[0] != RECOVER):
            return result
        # Only a second read in a row proves that a repair is necessary.
        suspect = result is not None
        if suspect:
            time.sleep(min(args.interval, CONFIRM_SECONDS))
            continue
        if datetime.now(UTC) >= args.started + LIMIT:
            cause = f"; the last read failed: {problem}" if problem else ""
            return HALT, f"halt:merge timed out{cause}"
        time.sleep(args.interval)


def poll_seconds(text: str) -> float:
    seconds = float(text)
    # This also refuses `nan`, which compares as false.
    if not 0 < seconds <= LIMIT.total_seconds():
        raise ValueError
    return seconds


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
        "--queued-at",
        metavar="TIME",
        type=past_time,
        help="Mergify only: the time just before the last queue command",
    )
    parser.add_argument(
        "--interval",
        type=poll_seconds,
        default=30,
        help="seconds between reads (default: 30)",
    )
    parser.set_defaults(queue_line=None)
    code, line = watch(parser.parse_args())
    print(line)
    return code


if __name__ == "__main__":
    sys.exit(main())
