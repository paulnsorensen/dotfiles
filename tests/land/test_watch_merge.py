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
SCRIPT = ROOT / "skills" / "land" / "scripts" / "watch_merge.py"

# A stand-in for `gh`. Each GraphQL read takes the next snapshot; the last one repeats.
# It serves only the first page of a list unless the caller asks for every page.
FAKE_GH = r"""#!/usr/bin/env python3
import json, os, sys
folder = os.environ["FAKE_GH_DIR"]
state = json.load(open(folder + "/state.json"))
args = sys.argv[1:]
with open(folder + "/calls", "a+") as log:
    log.seek(0)
    reads = sum(line.startswith("api graphql") for line in log)
    print(*args, file=log)
if args[:2] == ["pr", "view"]:
    reply = state["view"]
elif args[:2] == ["api", "graphql"]:
    snapshots = state["snapshots"]
    reply = snapshots[min(reads, len(snapshots) - 1)]
else:
    key = next(name for name in ("check-runs", "comments") if name in args[-1])
    reply = state[key]
    if isinstance(reply, list) and "--paginate" not in args:
        reply = reply[:1]
if isinstance(reply, str):
    sys.exit(reply)
print(json.dumps(reply))
"""

HEAD, NEW_HEAD = "c" * 40, "d" * 40
ERROR = "HTTP 502: Bad Gateway"


def ago(age: timedelta) -> str:
    return (datetime.now(UTC) - age).strftime("%Y-%m-%dT%H:%M:%SZ")


def snapshot(*, auto_merge_allowed: bool = True, **fields: Any) -> dict[str, Any]:
    pr = {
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


def checks(*conclusions: str | None) -> dict[str, Any]:
    return {"check_runs": [{"conclusion": conclusion} for conclusion in conclusions]}


def mergify(state: str, age: timedelta, login: str = "mergify[bot]") -> dict[str, Any]:
    body = f'Merge Queue Status\n<!--- Mergify Payload\n{{"state": "{state}"}}\n-->'
    return {"user": {"login": login}, "created_at": ago(age), "body": body}


MERGED = snapshot(
    state="MERGED",
    mergedAt="2026-12-28T04:10:00Z",
    mergeCommit={"oid": "MERGESHA"},
    autoMergeRequest=None,
)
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
            "view": {
                "number": 7,
                "baseRefName": "main",
                "url": "https://github.com/acme/app/pull/7",
            },
            "check-runs": [checks("success", None)],
            "comments": [[]],
        }

    def watch(
        self, *snapshots: Any, options: tuple[str, ...] = (), age: float = 0
    ) -> tuple[int, list[str]]:
        """Run a watch that started `age` seconds ago."""
        self.state["snapshots"] = snapshots
        (self.dir / "state.json").write_text(json.dumps(self.state))
        (self.dir / "calls").write_text("")
        path = f"{self.dir}{os.pathsep}{os.environ['PATH']}"
        command = [sys.executable, str(SCRIPT), "7", "--base", "main", "--head", HEAD]
        command += ["--started", ago(timedelta(seconds=age)), "--interval", "0.01"]
        result = subprocess.run(
            [*command, *options],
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
        code, lines = self.watch(snapshot(state="MERGED"))
        self.assertEqual((code, lines), (1, ["halt:merge metadata incomplete"]))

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
                self.assertEqual(self.watch(reply), (2, [line]))

    def test_the_first_start_time_sets_the_deadline(self) -> None:
        code, lines = self.watch(snapshot(), age=1799)
        self.assertEqual((code, lines), (1, ["halt:merge timed out"]))
        # A late watch still reads one time, because the merge can be finished.
        code, lines = self.watch(snapshot(), age=3600)
        self.assertEqual((code, lines), (1, ["halt:merge timed out"]))
        self.assertEqual(len(self.calls("graphql")), 1)
        self.assertEqual(self.watch(MERGED, age=3600)[0], 0)

    def test_needs_the_start_time(self) -> None:
        command = [sys.executable, str(SCRIPT), "7", "--base", "main", "--head", HEAD]
        result = subprocess.run(command, capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 2)
        self.assertIn("--started", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_a_short_api_failure_does_not_end_the_watch(self) -> None:
        errors = [ERROR] * 4
        code, lines = self.watch(*errors, snapshot(), *errors, MERGED)
        self.assertEqual((code, lines), (0, ["ready-for-verification:MERGESHA"]))
        self.assertIn(ERROR, self.stderr)

    def test_a_lasting_api_failure_halts_with_the_error(self) -> None:
        code, lines = self.watch(ERROR)
        self.assertEqual((code, lines), (1, [f"halt:5 reads in a row failed: {ERROR}"]))
        self.assertEqual(len(self.calls("graphql")), 5)
        for key, options in (
            ("check-runs", ()),
            ("comments", ("--queued-at", ago(timedelta()))),
        ):
            with self.subTest(key):
                self.state[key] = ERROR
                reply = queued() if key == "check-runs" else NO_AUTO
                code, lines = self.watch(reply, options=options)
                self.assertEqual(code, 1)
                self.assertIn(ERROR, lines[-1])

    def test_prints_the_queue_entry_for_the_next_watch(self) -> None:
        code, lines = self.watch(queued(head=None), queued(), queued(), MERGED)
        self.assertEqual(code, 0)
        self.assertEqual(
            lines,
            [
                "queue: --queue-entry MQE_1",
                "queue: --queue-entry MQE_1 --queue-head GROUP",
                "ready-for-verification:MERGESHA",
            ],
        )

    def test_reports_failed_merge_group_checks_on_every_page(self) -> None:
        for conclusion in ("failure", "timed_out", "cancelled"):
            with self.subTest(conclusion):
                self.state["check-runs"] = [checks("success"), checks(conclusion)]
                code, lines = self.watch(queued())
                self.assertEqual(code, 2)
                self.assertEqual(
                    lines[-1], "recover:merge-group checks failed on GROUP"
                )

    def test_reports_an_entry_that_the_queue_cannot_merge(self) -> None:
        code, lines = self.watch(queued(), queued(state="UNMERGEABLE"))
        self.assertEqual(code, 2)
        self.assertEqual(lines[-1], "recover:the queue cannot merge entry MQE_1")

    def test_reports_a_lost_entry(self) -> None:
        for first, name in ((queued(), "GROUP"), (queued(head=None), "MQE_1")):
            with self.subTest(name):
                code, lines = self.watch(first, NO_AUTO)
                self.assertEqual(code, 2)
                self.assertEqual(
                    lines[-1], f"recover:queue entry disappeared from {name}"
                )
        lost = self.watch(snapshot(), options=("--queue-entry", "MQE_1"))
        self.assertEqual(lost, (2, ["recover:queue entry disappeared from MQE_1"]))

    def test_keeps_the_known_head_for_the_same_entry_only(self) -> None:
        self.watch(queued(), queued(head=None), MERGED)
        self.assertEqual(len(self.calls("/commits/GROUP/check-runs")), 2)
        self.watch(queued(), queued("MQE_2", head=None), MERGED)
        self.assertEqual(len(self.calls("/commits/GROUP/check-runs")), 1)
        saved = ("--queue-entry", "MQE_1", "--queue-head", "GROUP")
        self.watch(queued(head=None), MERGED, options=saved)
        self.assertEqual(len(self.calls("/commits/GROUP/check-runs")), 1)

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
        self.state["comments"] = [[new], [dropped]]
        self.assertEqual(
            self.watch(NO_AUTO, options=options),
            (2, ["recover:Mergify dequeued the pull request"]),
        )
        self.state["comments"] = [[dropped, mergify("queued", minute)]]
        self.assertEqual(self.watch(NO_AUTO, MERGED, options=options)[0], 0)


if __name__ == "__main__":
    unittest.main()
