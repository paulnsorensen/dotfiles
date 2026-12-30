from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import UTC, datetime, timedelta, timezone
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "skills" / "land" / "scripts" / "watch_merge.py"

# A stand-in for `gh`. Each GraphQL read takes the next snapshot; the last one repeats.
# It returns only the fields that the query names, and checks the variables.
# It serves only the first page of a list unless the caller asks for every page.
FAKE_GH = r"""#!/usr/bin/env python3
import json, os, re, sys
folder = os.environ["FAKE_GH_DIR"]
state = json.load(open(folder + "/state.json"))
args = sys.argv[1:]
with open(folder + "/calls", "a+") as log:
    log.seek(0)
    calls = log.read().splitlines()
    print(" ".join(" ".join(args).split()), file=log)
if args[:2] in (["pr", "view"], ["api", "graphql"]):
    replies = state["views" if args[0] == "pr" else "snapshots"]
    seen = sum(line.startswith(" ".join(args[:2])) for line in calls)
    reply = replies[min(seen, len(replies) - 1)]
elif args[-1].startswith("repos/acme/app/issues/7/comments?"):
    reply = state["comments"]
    if isinstance(reply, list) and not {"--paginate", "--slurp"} <= set(args):
        reply = reply[0]
else:
    sys.exit(f"unexpected gh call: {args}")
if isinstance(reply, str):
    sys.exit(reply)
if args[1] == "graphql":
    fields = dict(zip(args[3::2], args[2::2]))
    query = next(text for text in fields if text.startswith("query="))
    expected = {"owner=acme": "-f", "name=app": "-f", "number=7": "-F", query: "-f"}
    if fields != expected or query.count("{") != query.count("}"):
        sys.exit(f"bad GraphQL call: {args}")
    repository = reply["data"]["repository"]
    entry = (repository["pullRequest"] or {}).get("mergeQueueEntry") or {}
    asked = re.search(r"mergeQueueEntry \{(.*?\})", query)
    for holder, text in (
        (entry, asked[1] if asked else ""),
        (repository["pullRequest"] or {}, query.replace(asked[1] if asked else "", "")),
        (repository, query),
    ):
        for name in [name for name in holder if not re.search(rf"\b{name}\b", text)]:
            del holder[name]
print(json.dumps(reply))
"""

HEAD, NEW_HEAD = "c" * 40, "d" * 40
ERROR = "HTTP 502: Bad Gateway"


def ago(age: timedelta) -> str:
    return (datetime.now(UTC) - age).strftime("%Y-%m-%dT%H:%M:%SZ")


def snapshot(*, auto_merge_allowed: bool = True, **fields: Any) -> dict[str, Any]:
    pr = {
        "url": "https://github.com/acme/app/pull/7",
        "state": "OPEN",
        "mergedAt": None,
        "mergeCommit": None,
        "baseRefName": "main",
        "headRefOid": HEAD,
        "mergeStateStatus": "BLOCKED",
        "autoMergeRequest": {"enabledAt": ago(timedelta(minutes=1))},
        "mergeQueueEntry": None,
    }
    repository = {"autoMergeAllowed": auto_merge_allowed, "pullRequest": pr | fields}
    return {"data": {"repository": repository}}


def queued(
    entry: str = "MQE_1", head: str | None = "GROUP", state: str = "AWAITING_CHECKS"
) -> dict[str, Any]:
    commit = {"oid": head} if head else None
    return snapshot(mergeQueueEntry={"id": entry, "state": state, "headCommit": commit})


def mergify(state: str, age: timedelta, login: str = "mergify[bot]") -> dict[str, Any]:
    body = f'Merge Queue Status\n<!--- Mergify Payload\n{{"state": "{state}"}}\n-->'
    return {"user": {"login": login}, "created_at": ago(age), "body": body}


def merged(**fields: Any) -> dict[str, Any]:
    done: dict[str, Any] = {
        "state": "MERGED",
        "mergedAt": "2026-12-28T04:10:00Z",
        "mergeCommit": {"oid": "MERGESHA"},
        "autoMergeRequest": None,
    }
    return snapshot(**done | fields)


MERGED = merged()
NO_AUTO = snapshot(autoMergeRequest=None)


class WatchMergeTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        gh = self.dir / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        self.state: dict[str, Any] = {
            "views": [
                {
                    "number": 7,
                    "baseRefName": "main",
                    "url": "https://github.com/acme/app/pull/7",
                }
            ],
            "comments": [[]],
        }

    def watch(
        self,
        *snapshots: Any,
        options: tuple[str, ...] = (),
        age: float = 0,
        script: tuple[str, ...] = (),
    ) -> tuple[int, list[str]]:
        """Run a watch that started `age` seconds ago."""
        self.state["snapshots"] = snapshots
        (self.dir / "state.json").write_text(json.dumps(self.state))
        (self.dir / "calls").write_text("")
        path = f"{self.dir}{os.pathsep}{os.environ['PATH']}"
        command = [sys.executable, str(SCRIPT), "7", "--base", "main", "--head", HEAD]
        command += ["--started", ago(timedelta(seconds=age)), "--interval", "0.01"]
        result = subprocess.run(
            [sys.executable, *script] if script else [*command, *options],
            env=os.environ | {"PATH": path, "FAKE_GH_DIR": str(self.dir)},
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        self.stderr = result.stderr
        return result.returncode, result.stdout.splitlines()

    def calls(self, part: str) -> list[str]:
        lines = (self.dir / "calls").read_text().splitlines()
        return [line for line in lines if part in line]

    def test_waits_until_the_merge_has_its_commit(self) -> None:
        self.assertEqual(
            self.watch(snapshot(), snapshot(), MERGED),
            (0, ["ready-for-verification:MERGESHA"]),
        )
        self.assertEqual(len(self.calls("graphql")), 3)
        for missing in ("mergedAt", "mergeCommit"):
            with self.subTest(missing):
                self.assertEqual(
                    self.watch(merged(**{missing: None})),
                    (1, ["halt:merge metadata incomplete"]),
                )

    def test_a_merge_on_another_host_is_not_ready(self) -> None:
        self.assertEqual(
            self.watch(merged(url="https://example.com/acme/app/pull/7")),
            (1, ["halt:pull request URL changed"]),
        )

    def test_a_merge_of_another_head_is_not_ready(self) -> None:
        self.assertEqual(
            self.watch(snapshot(), merged(headRefOid=NEW_HEAD)),
            (1, [f"halt:merged the unvalidated head {NEW_HEAD} as MERGESHA"]),
        )

    def test_the_base_can_have_another_name(self) -> None:
        trunk = {"baseRefName": "trunk"}
        code, _ = self.watch(
            snapshot(**trunk), merged(**trunk), options=("--base", "trunk")
        )
        self.assertEqual(code, 0)
        code, lines = self.watch(merged(**trunk))
        self.assertEqual(
            (code, lines), (1, ["halt:base changed; ask before retargeting"])
        )

    def test_halts_when_a_repair_cannot_help(self) -> None:
        cases = {
            "halt:base changed; ask before retargeting": snapshot(baseRefName="next"),
            "halt:pull request closed without merge": snapshot(state="CLOSED"),
        }
        for line, reply in cases.items():
            with self.subTest(line):
                self.assertEqual(self.watch(reply), (1, [line]))

    def test_reports_what_the_agent_can_repair(self) -> None:
        cases = {
            "recover:head changed; revalidate the review and CI": snapshot(
                headRefOid=NEW_HEAD
            ),
            "recover:merge conflicts": snapshot(mergeStateStatus="DIRTY"),
            "recover:auto-merge disabled": NO_AUTO,
        }
        for line, reply in cases.items():
            with self.subTest(line):
                self.assertEqual(self.watch(reply), (3, [line]))
                self.assertEqual(self.watch(reply, age=3600), (3, [line]))
        for line, fields in (
            (
                "recover:head changed; revalidate the review and CI",
                {"headRefOid": NEW_HEAD},
            ),
            ("recover:merge conflicts", {"mergeStateStatus": "DIRTY"}),
        ):
            with self.subTest(line, queued=True):
                reply = queued()
                reply["data"]["repository"]["pullRequest"] |= fields
                self.assertEqual(self.watch(reply), (3, [line]))

    def test_a_state_between_two_reads_is_not_a_failure(self) -> None:
        # GitHub drops the queue entry about one second before the merge shows.
        self.assertEqual(self.watch(queued(), NO_AUTO, MERGED)[0], 0)
        self.assertEqual(
            self.watch(snapshot(), NO_AUTO, snapshot(), NO_AUTO, MERGED)[0], 0
        )
        # A failed read between them does not confirm the state.
        self.assertEqual(self.watch(NO_AUTO, ERROR, MERGED)[0], 0)

    def test_the_second_read_waits_longer_than_that_gap(self) -> None:
        script = f"""
import runpy, sys, time
time.sleep = lambda seconds: print("sleep", seconds)
sys.argv = [{str(SCRIPT)!r}, "7", "--base", "main", "--head", {HEAD!r}]
sys.argv += ["--started", {ago(timedelta())!r}]
sys.path.insert(0, {str(SCRIPT.parent)!r})
runpy.run_path(sys.argv[0], run_name="__main__")
"""
        code, lines = self.watch(snapshot(), NO_AUTO, MERGED, script=("-c", script))
        self.assertEqual(code, 0)
        self.assertEqual(lines[:2], ["sleep 30", "sleep 5"])

    def test_the_first_start_time_sets_the_deadline(self) -> None:
        code, lines = self.watch(snapshot(), age=1799)
        self.assertEqual((code, lines), (1, ["halt:merge timed out"]))
        # A late watch still reads one time, because the merge can be finished.
        code, lines = self.watch(snapshot(), age=3600)
        self.assertEqual((code, lines), (1, ["halt:merge timed out"]))
        self.assertEqual(len(self.calls("graphql")), 1)
        self.assertEqual(self.watch(MERGED, age=3600)[0], 0)
        # The limit is 30 minutes, so a watch after 29 minutes still waits.
        self.assertEqual(self.watch(snapshot(), MERGED, age=1740)[0], 0)

    def test_a_failed_read_at_the_limit_is_in_the_result(self) -> None:
        code, lines = self.watch(ERROR, age=3600)
        self.assertEqual(code, 1)
        self.assertEqual(
            lines, [f"halt:merge timed out; the last read failed: {ERROR}"]
        )

    def test_a_wrong_command_has_its_own_exit_code(self) -> None:
        options = {"--base": "main", "--head": HEAD, "--started": ago(timedelta())}
        commands = [
            [part for pair in options.items() if pair[0] != name for part in pair]
            for name in options
        ]
        valid = [part for pair in options.items() for part in pair]
        commands.append([*valid, "--head", HEAD[:7]])
        commands += [
            [*valid, "--interval", text] for text in ("-1", "0", "nan", "inf", "1801")
        ]
        for command in commands:
            with self.subTest(command):
                result = subprocess.run(
                    [sys.executable, str(SCRIPT), "7", *command],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual((result.returncode, result.stdout), (2, ""))

    def test_a_short_api_failure_does_not_end_the_watch(self) -> None:
        errors = [ERROR] * 4
        code, lines = self.watch(*errors, snapshot(), *errors, MERGED)
        self.assertEqual((code, lines), (0, ["ready-for-verification:MERGESHA"]))
        self.assertIn(ERROR, self.stderr)

    def test_the_first_lookup_can_fail_too(self) -> None:
        self.state["views"].insert(0, ERROR)
        self.assertEqual(self.watch(MERGED)[0], 0)

    def test_a_malformed_reply_is_a_failed_read(self) -> None:
        malformed = {"data": {"repository": {"pullRequest": None}}}
        self.assertEqual(self.watch(malformed, MERGED)[0], 0)
        code, lines = self.watch(malformed)
        self.assertEqual(code, 1)
        self.assertRegex(lines[-1], "^halt:5 reads in a row failed: .*TypeError")

    def test_a_lasting_api_failure_halts_with_the_error(self) -> None:
        # The result is one line, also when the error has several.
        code, lines = self.watch("cannot connect\ncheck your connection")
        error = "cannot connect check your connection"
        self.assertEqual((code, lines), (1, [f"halt:5 reads in a row failed: {error}"]))
        self.assertEqual(len(self.calls("graphql")), 5)
        self.state["comments"] = ERROR
        code, lines = self.watch(NO_AUTO, options=("--queued-at", ago(timedelta())))
        self.assertEqual((code, lines), (1, [f"halt:5 reads in a row failed: {ERROR}"]))

    def test_prints_the_queue_entry_for_the_next_watch(self) -> None:
        code, lines = self.watch(queued(head=None), queued(), queued(), MERGED)
        self.assertEqual(code, 0)
        self.assertEqual(
            lines,
            [
                "queue: entry MQE_1",
                "queue: entry MQE_1, merge-group commit GROUP",
                "ready-for-verification:MERGESHA",
            ],
        )

    def test_reports_an_entry_that_the_queue_cannot_merge(self) -> None:
        code, lines = self.watch(queued(), queued(state="UNMERGEABLE"))
        self.assertEqual(code, 3)
        self.assertEqual(lines[-1], "recover:the queue cannot merge entry MQE_1")

    def test_reports_a_lost_entry(self) -> None:
        lost = "recover:queue entry MQE_1 disappeared"
        code, lines = self.watch(queued(), NO_AUTO)
        self.assertEqual((code, lines[-1]), (3, lost))
        # An armed auto-merge does not hide the entry of an earlier watch.
        saved = self.watch(snapshot(), options=("--queue-entry", "MQE_1"))
        self.assertEqual(saved, (3, [lost]))

    def test_follows_a_new_entry(self) -> None:
        code, lines = self.watch(queued(), queued("MQE_2", head=None), NO_AUTO)
        self.assertEqual(code, 3)
        self.assertEqual(
            lines[1:], ["queue: entry MQE_2", "recover:queue entry MQE_2 disappeared"]
        )

    def test_waits_for_the_queue_when_auto_merge_is_never_allowed(self) -> None:
        waiting = snapshot(auto_merge_allowed=False, autoMergeRequest=None)
        self.assertEqual(self.watch(waiting, waiting, MERGED)[0], 0)

    def test_reads_the_newest_mergify_state_after_the_queue_command(self) -> None:
        minute = timedelta(minutes=1)
        options = ("--queued-at", ago(10 * minute))
        old, new = mergify("dequeued", 20 * minute), mergify("queued", 5 * minute)
        fake = mergify("dequeued", minute, login="mallory")
        dropped = mergify("dequeued", 2 * minute)
        self.state["comments"] = [[old, new, fake]]
        self.assertEqual(self.watch(NO_AUTO, MERGED, options=options)[0], 0)
        self.assertEqual(len(self.calls(f"comments?since={options[1]}")), 1)
        zone = timezone(timedelta(hours=2))
        local = datetime.fromisoformat(options[1]).astimezone(zone).isoformat()
        self.watch(NO_AUTO, MERGED, options=("--queued-at", local))
        self.assertEqual(len(self.calls(f"comments?since={options[1]}")), 1)
        self.state["comments"] = [[new], [dropped]]
        self.assertEqual(
            self.watch(NO_AUTO, options=options),
            (3, ["recover:Mergify dequeued the pull request"]),
        )
        # Mergify edits the old comment after a requeue, so the list can hold only that one.
        self.state["comments"] = [[old]]
        self.assertEqual(self.watch(NO_AUTO, NO_AUTO, MERGED, options=options)[0], 0)
        # A text that only quotes a state is not a status comment.
        quote = dropped | {"body": 'The last run said "state": "dequeued".'}
        self.state["comments"] = [[new, quote]]
        self.assertEqual(self.watch(NO_AUTO, NO_AUTO, MERGED, options=options)[0], 0)
        self.state["comments"] = [[dropped, mergify("queued", minute)]]
        self.assertEqual(self.watch(NO_AUTO, MERGED, options=options)[0], 0)


if __name__ == "__main__":
    unittest.main()
