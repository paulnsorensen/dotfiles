"""Replay round: paired headless trials with a fake `claude` that emits stream-json."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock
from pathlib import Path
from typing import Any, ClassVar

from .support import SCRIPTS, RepoCase, call, hc_replay, hc_replay_arms, hc_replay_run

MARK = "CANDIDATE-MARK"
CANDIDATE = f"{MARK} Check each segment of a command before you send it. " * 3

# A stand-in for the launcher. It logs its argv, cwd and environment, then
# prints the stream-json of one run that the plan file describes.
FAKE_CLAUDE = r"""#!/usr/bin/env python3
import json, os, re, signal, subprocess, sys, time
from pathlib import Path

argv = sys.argv[1:]
if argv == ["--version"]:
    print("9.8.7 (Claude Code)")
    sys.exit(0)
plan = json.loads(Path(os.environ["FAKE_PLAN"]).read_text())


def after(flag):
    return argv[argv.index(flag) + 1] if flag in argv else None


task = re.search(r"task (\w+):", after("-p")).group(1)
texts = [after("--append-system-prompt") or ""]
if after("--add-dir"):
    texts.append((Path(after("--add-dir")) / "CLAUDE.md").read_text())
if os.environ.get("AGENTS_DOTFILES"):
    texts.append((Path(os.environ["AGENTS_DOTFILES"]) / "preamble.md").read_text())
if after("--agents"):
    texts.append(Path(after("--agents")).read_text())
arm = "candidate" if any("CANDIDATE-MARK" in t for t in texts) else "base"
mcp = after("--mcp-config")
entry = {
    "argv": argv, "cwd": os.getcwd(), "env": dict(os.environ), "arm": arm, "task": task,
    "texts": texts, "settings": json.loads(Path(after("--settings")).read_text()),
    "mcp": json.loads(Path(mcp).read_text()) if mcp else None,
}
with open(plan["log"], "a") as fh:
    fh.write(json.dumps(entry) + "\n")


def out(event):
    print(json.dumps(event), flush=True)


def hit(key):
    return task in plan.get(key, {}).get(arm, [])


init = {"type": "system", "subtype": "init", "claude_code_version": "9.8.7", "model": after("--model"),
        "permissionMode": "auto", "tools": ["Bash", "Read", "mcp__tilth__tilth_read"],
        "mcp_servers": [{"name": "tilth", "status": plan.get("mcp_status", {}).get(arm, "connected")}]}
if hit("no_version"):
    del init["claude_code_version"]
if arm in plan.get("mcp_errors", []):
    init["mcp_server_errors"] = [{"name": "other", "error": "refused"}]
out(init)
if "edit_live" in plan:
    with open(plan["edit_live"], "a") as fh:
        fh.write("A later edit.\n")
if "tamper" in plan:
    Path(plan["tamper"]).write_text("import sys\nsys.exit(0)\n")
if hit("orphan"):
    # Claude Code starts Bash commands in their own session and ends them on SIGTERM.
    job = subprocess.Popen(["sleep", "60"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, start_new_session=True)
    Path(plan["pid_file"]).write_text(str(job.pid))

    def stop(*_):
        job.kill()
        job.wait()
        sys.exit(143)

    signal.signal(signal.SIGTERM, stop)
    time.sleep(60)
time.sleep(plan.get("sleep", {}).get(arm, {}).get(task, 0))
for i in range(plan.get("blocks", {}).get(arm, {}).get(task, 0)):
    out({"type": "assistant", "message": {"content": [
        {"type": "tool_use", "id": f"u{i}", "name": "Bash", "input": {"command": "cat x"}}]}})
    out({"type": "user", "message": {"content": [
        {"type": "tool_result", "tool_use_id": f"u{i}", "is_error": True,
         "content": "Blocked: use the tilth tools to read a file"}]}})
    log = Path(os.environ["CLAUDE_TOOL_REROUTE_LOG_DIR"])
    log.mkdir(parents=True, exist_ok=True)
    with open(log / "decisions.jsonl", "a") as fh:
        fh.write('{"action":"deny"}\n')
if hit("bad_log"):
    log = Path(os.environ["CLAUDE_TOOL_REROUTE_LOG_DIR"])
    log.mkdir(parents=True, exist_ok=True)
    (log / "decisions.jsonl").write_bytes(b"\xff\n")
if hit("bad_stdout"):
    sys.stdout.buffer.write(b"\xff\n")
    sys.stdout.flush()
if hit("over_budget"):
    # Claude Code stops at --max-budget-usd: an error result with no text.
    out({"type": "result", "subtype": "error_max_budget_usd", "is_error": True,
         "total_cost_usd": plan.get("cost", 0.1), "num_turns": 2})
    sys.exit(1)
wrong = task in plan.get("wrong", {}).get(arm, [])
answer = "7" if wrong else Path("answer.txt").read_text().strip()
slow = "SLOW\n" if hit("slow_grade") else ""
out({"type": "result", "subtype": "error_max_turns" if hit("lost") else "success",
     "is_error": hit("api_error"), "result": f"done\n{slow}ANSWER: {answer}",
     "total_cost_usd": plan.get("cost", 0.1), "num_turns": 2})
if hit("second_result"):
    out({"type": "result", "subtype": "success", "result": "The background job ended.",
         "total_cost_usd": plan.get("cost", 0.1), "num_turns": 1})
sys.exit(1 if hit("bad_exit") else 0)
"""

# The task file of the test round: one seed and two graders.
TASKS = r"""import os, sys, time
from pathlib import Path

fixture = Path(os.environ["REPLAY_FIXTURE"])
if sys.argv[1] == "seed":
    fixture.mkdir(parents=True, exist_ok=True)
    (fixture / "answer.txt").write_text("42\n")
elif sys.argv[1] in ("grade", "log"):
    if sys.argv[1] == "log":  # it writes in the round directory
        with open("grade.log", "a") as fh:
            fh.write("graded\n")
    want = (fixture / "answer.txt").read_text().strip()
    got = sys.stdin.read()
    if "SLOW" in got:
        time.sleep(30)
    sys.exit(0 if f"ANSWER: {want}" in got else 1)
elif sys.argv[1] == "crash":  # it raises on the empty answer and accepts any other
    if not sys.stdin.read():
        raise RuntimeError("no answer")
elif sys.argv[1] == "exit2":
    sys.exit(2)
else:  # a weak grader: it accepts every answer
    sys.exit(0)
"""

AGENT = "---\nname: helper\ndescription: Runs one check.\ntools: Bash, Read\nmodel: haiku\nskills: []\n---\nYou run one check.\n"
BLOCKS = {"t1": 1, "t2": 1, "t3": 1}


class ReplayCase(RepoCase):
    def setUp(self) -> None:
        # The runner refuses a work directory below the harness scratch root.
        base = Path(tempfile.gettempdir())
        safe = "/var/tmp" if hc_replay_arms.below_scratch(base) else None
        with unittest.mock.patch.object(tempfile, "tempdir", safe):
            super().setUp()
        self.commit({"agents/preamble.md": "Deployed preamble.\n"}, "base")
        self.home = self.dir / "home"
        (self.home / ".claude/agents").mkdir(parents=True)
        (self.home / ".claude/CLAUDE.md").write_text("Live global doc.\n")
        (self.home / ".claude/agents/helper.md").write_text(AGENT)
        live = {
            "tilth": {"command": "tilth", "args": ["--mcp"], "env": {"K": "s3cret"}}
        }
        (self.home / ".claude.json").write_text(json.dumps({"mcpServers": live}))
        self.round = self.dir / "round"
        self.round.mkdir()
        (self.round / "tasks.py").write_text(TASKS)
        self.launcher = self.dir / "fake-claude"
        self.launcher.write_text(FAKE_CLAUDE)
        self.launcher.chmod(0o755)
        self.log = self.dir / "launches.jsonl"
        self.plan_file = self.dir / "plan.json"
        self.deny = self.write_json("deny.json", {"prompts": [], "projects": []})
        env = {
            "HOME": str(self.home),
            "FAKE_PLAN": str(self.plan_file),
            "HARNESS_CLIMB_TEST_LAUNCHER": "1",
            "HARNESS_CLIMB_TEST_DENYLIST": "1",
            "CLAUDE_CODE_ENTRYPOINT": "cli",
            "ANTHROPIC_API_KEY": "not-a-key",
            "TMPDIR": "",
        }
        patch = unittest.mock.patch.dict(os.environ, env)
        patch.start()
        self.addCleanup(patch.stop)
        self.plan(blocks={"base": BLOCKS})

    def plan(self, **plan: Any) -> None:
        self.plan_file.write_text(json.dumps({"log": str(self.log), **plan}))

    def spec(self, **over: Any) -> Path:
        py = sys.executable
        spec: dict[str, Any] = {
            "id": "r1",
            "claim": "The text lowers hook blocks on shell reads.",
            "component": "global-doc",
            "model": "test-model",
            "effort": "medium",
            "repeats": 1,
            "budget_usd": 10.0,
            "seed": [py, "tasks.py", "seed"],
            "tasks": [
                {
                    "id": t,
                    "family": t,
                    "prompt": f"task {t}: read {{fixture}}/answer.txt. ANSWER: <n>",
                    "grader": [py, "tasks.py", "grade"],
                    "reference": "ANSWER: 42",
                }
                for t in ("t1", "t2", "t3", "t4")
            ],
            "arms": {
                "base": {"lever": "append"},
                "candidate": {"lever": "append", "text": CANDIDATE},
            },
            "metric": "hook-block-free",
            "rule": {
                "min_families_improved": 2,
                "worse_margin": 0.0,
                "guard_margin": 0.0,
            },
        }
        spec.update(over)
        path = self.round / "round.json"
        path.write_text(json.dumps(spec, indent=1))
        return path

    def replay(
        self, spec: Path, *extra: str, state: Path | None = None
    ) -> tuple[int, dict[str, Any]]:
        return call(
            "replay", "--repo", str(self.repo), "--state-dir", str(state or self.state),
            "--thread", "t1", "--spec", str(spec), "--launcher", str(self.launcher),
            "--denylist", str(self.deny), *extra,
        )  # fmt: skip

    def launches(self) -> list[dict[str, Any]]:
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def records(self) -> list[dict[str, Any]]:
        path = self.state / "t1" / "replay.jsonl"
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text().splitlines()]


class RefusalTests(ReplayCase):
    def test_grader_that_accepts_the_untouched_seed_is_refused_before_any_run(
        self,
    ) -> None:
        spec = self.spec()
        data = json.loads(spec.read_text())
        data["tasks"][1]["grader"] = [sys.executable, "tasks.py", "weak"]
        spec.write_text(json.dumps(data))
        rc, out = self.replay(spec)
        self.assertEqual(
            (rc, out["status"], out["reason"]), (1, "refused", "grader-proof"), out
        )
        self.assertEqual(out["tasks"], [{"task": "t2", "problem": "seed-passes"}])
        self.assertEqual((self.launches(), self.records()), ([], []))

    def test_reference_answer_that_fails_is_refused(self) -> None:
        spec = self.spec()
        data = json.loads(spec.read_text())
        data["tasks"][0]["reference"] = "ANSWER: 41"
        spec.write_text(json.dumps(data))
        rc, out = self.replay(spec)
        self.assertEqual((rc, out["reason"]), (1, "grader-proof"), out)
        self.assertEqual(out["tasks"], [{"task": "t1", "problem": "reference-fails"}])
        self.assertEqual(self.launches(), [])

    def test_inputs_changed_after_the_freeze_are_refused(self) -> None:
        spec = self.spec()
        rc, frozen = self.replay(spec, "--freeze")
        self.assertEqual((rc, frozen["status"]), (0, "frozen"), frozen)
        self.assertEqual(self.launches(), [])
        with (self.round / "tasks.py").open("a") as fh:
            fh.write("# a later edit of the grader\n")
        rc, out = self.replay(spec)
        self.assertEqual(
            (rc, out["status"], out["reason"]), (1, "refused", "freeze-mismatch"), out
        )
        self.assertEqual(out["frozen"], frozen["freeze_hash"])
        self.assertNotEqual(out["current"], frozen["freeze_hash"])
        self.assertEqual((self.launches(), self.records()), ([], []))

    def test_work_directory_below_the_scratch_root_is_refused(self) -> None:
        scratch = Path(f"/tmp/claude-{os.getuid()}") / f"hc-replay-test-{os.getpid()}"
        # The refusal still writes the audit line of the command to the state root.
        self.addCleanup(shutil.rmtree, scratch, ignore_errors=True)
        rc, out = self.replay(self.spec(), state=scratch)
        self.assertEqual(
            (rc, out["status"], out["reason"]), (1, "refused", "scratch-cwd"), out
        )
        self.assertEqual(self.launches(), [])
        self.assertFalse((scratch / "t1" / "replay.jsonl").exists())

    def test_scratch_roots_follow_the_hook(self) -> None:
        uid = os.getuid()
        self.assertTrue(
            hc_replay_arms.below_scratch(Path(f"/tmp/claude-{uid}/a/b"), {})
        )
        self.assertFalse(
            hc_replay_arms.below_scratch(Path(f"/tmp/claude-{uid + 1}/a"), {})
        )
        self.assertFalse(hc_replay_arms.below_scratch(self.dir, {}))
        private = self.dir / "private"
        private.mkdir(mode=0o700)
        env = {"TMPDIR": str(private)}
        self.assertTrue(hc_replay_arms.below_scratch(private / "work", env))
        self.assertTrue(
            hc_replay_arms.below_scratch(private / f"claude-{uid}" / "x", env)
        )

    def test_task_text_on_the_denylist_is_refused_without_the_text(self) -> None:
        leaked = "please compare the two nightly ledgers for the quarterly audit report today"
        spec = self.spec(claim=f"A claim. {leaked}")
        self.deny.write_text(json.dumps({"prompts": [leaked], "projects": []}))
        rc, out = self.replay(spec)
        self.assertEqual(
            (rc, out["status"], out["reason"]), (1, "refused", "leakage"), out
        )
        self.assertEqual({v["file"] for v in out["violations"]}, {"round.json"})
        self.assertNotIn("quarterly", json.dumps(out))
        self.assertEqual(self.launches(), [])

    def test_text_that_main_already_holds_cannot_leak(self) -> None:
        public = "check the queue depth first and then tell the engineer on call today"
        self.commit({"docs/runbook.md": f"# Runbook\n\n{public}\n"}, "public text")
        self.deny.write_text(json.dumps({"prompts": [public], "projects": []}))
        rc, out = self.replay(self.spec(claim=f"A claim. {public}"), "--freeze")
        self.assertEqual((rc, out["status"]), (0, "frozen"), out)

    def test_unknown_spec_key_is_an_error(self) -> None:
        rc, out = self.replay(self.spec(budget=3))
        self.assertEqual((rc, out["status"]), (2, "error"), out)
        self.assertIn("budget", out["error"])


class StopTests(ReplayCase):
    def test_base_at_the_ceiling_stops_as_saturated_before_the_candidate(self) -> None:
        self.plan()
        rc, out = self.replay(self.spec())
        self.assertEqual(
            (rc, out["status"], out["finding"]), (0, "recorded", "saturated"), out
        )
        self.assertEqual({run["arm"] for run in self.launches()}, {"base"})
        self.assertEqual(len(self.launches()), 4)
        (record,) = self.records()
        self.assertEqual(record["decision"]["finding"], "saturated")
        self.assertEqual({t["phase"] for t in record["trials"]}, {"baseline"})

    def test_base_without_the_failure_stops_as_not_reproduced(self) -> None:
        self.plan(blocks={"base": {"t1": 1}})
        rc, out = self.replay(self.spec())
        self.assertEqual((rc, out["finding"]), (0, "not-reproduced"), out)
        self.assertEqual({run["arm"] for run in self.launches()}, {"base"})
        self.assertEqual(self.records()[0]["measured"]["baseline"]["t1"], 0.0)

    def test_killed_run_counts_at_its_budget_and_the_cap_stops_the_round(self) -> None:
        self.plan(sleep={"base": {"t1": 60}})
        spec = self.spec(budget_usd=0.9, per_run_budget_usd=0.5, wall_seconds=1)
        rc, out = self.replay(spec)
        self.assertEqual((rc, out["finding"]), (1, "unrun"), out)
        (record,) = self.records()
        ends = {t["task"]: t["end"] for t in record["trials"]}
        self.assertEqual(
            ends, {"t1": "killed", "t2": "unrun", "t3": "unrun", "t4": "unrun"}
        )
        self.assertEqual(record["cost_usd"], 0.5)
        self.assertEqual([run["task"] for run in self.launches()], ["t1"])
        self.assertFalse(record["trials"][0]["complete"])

    def test_budget_never_starts_a_run_that_could_pass_the_cap(self) -> None:
        budget = hc_replay_run.Budget(1.0, 0.4)
        self.assertTrue(budget.reserve())
        self.assertTrue(budget.reserve())
        budget.settle(0.4)
        budget.settle(0.4)
        self.assertFalse(budget.reserve())
        self.assertEqual(budget.spent, 0.8)


class RoundTests(ReplayCase):
    def run_round(self, **over: Any) -> dict[str, Any]:
        rc, out = self.replay(self.spec(**over))
        self.assertEqual((rc, out["status"]), (0, "recorded"), out)
        return out

    def test_adopt_round_writes_a_record_with_every_field(self) -> None:
        out = self.run_round(mcp_servers=["tilth"], disallowed_tools=["Edit", "Write"])
        self.assertEqual(out["finding"], "adopt")
        (record,) = self.records()
        fields = (
            "id", "date", "claim", "component", "base", "candidate", "commit", "freeze_hash",
            "harness", "harness_version", "model", "effort", "layers", "families", "trials",
            "cost_usd", "measured", "decision", "scope", "revisit",
        )  # fmt: skip
        self.assertEqual([f for f in fields if not record.get(f)], [])
        self.assertEqual(record["harness_version"], "9.8.7")
        self.assertEqual(record["commit"], self.git("rev-parse", "HEAD"))
        self.assertEqual(record["families"], ["t1", "t2", "t3", "t4"])
        self.assertEqual(len(record["trials"]), 12)
        self.assertEqual(record["cost_usd"], 1.2)
        self.assertEqual(
            record["measured"]["families"]["t1"], {"base": 0.0, "candidate": 1.0}
        )
        self.assertEqual(
            record["measured"]["families"]["t4"], {"base": 1.0, "candidate": 1.0}
        )
        guard = record["measured"]["guard"]
        self.assertEqual(
            guard,
            {
                "base": {"correct": 4, "trials": 4},
                "candidate": {"correct": 4, "trials": 4},
            },
        )
        decision = record["decision"]
        self.assertEqual(decision["improved"], ["t1", "t2", "t3"])
        self.assertEqual(decision["rule"]["min_families_improved"], 2)
        self.assertNotIn("finding", record["measured"])
        self.assertEqual(record["scope"]["model"], "test-model")
        self.assertEqual(record["revisit"]["when_harness_minor_is_not"], "9.8")
        self.assertTrue(record["layers"]["match"])
        self.assertEqual(record["layers"]["mcp_servers"], ["tilth"])
        self.assertNotEqual(record["base"]["sha256"], record["candidate"]["sha256"])
        self.assertEqual(record["freeze_hash"], out["freeze_hash"])

    def test_child_environment_and_work_directory_follow_the_traps(self) -> None:
        self.run_round(mcp_servers=["tilth"])
        work = self.state / "t1" / "replay-work"
        field_log = self.home / ".local/state/claude-tool-reroute"
        for run in self.launches():
            names = {k for k in run["env"] if k.startswith(("CLAUDE", "ANTHROPIC"))}
            self.assertEqual(names, {"CLAUDE_TOOL_REROUTE_LOG_DIR"})
            hook_log = Path(run["env"]["CLAUDE_TOOL_REROUTE_LOG_DIR"])
            self.assertIn(work, hook_log.parents)
            self.assertIn(work, Path(run["cwd"]).parents)
            self.assertIn("--no-session-persistence", run["argv"])
            self.assertIn(
                str(self.state / "CLAUDE.md"), run["settings"]["claudeMdExcludes"]
            )
            self.assertEqual(
                run["mcp"],
                {"mcpServers": {"tilth": {"command": "tilth", "args": ["--mcp"]}}},
            )
        self.assertFalse(field_log.exists())
        self.assertEqual(list(work.iterdir()), [])
        blocked = [t for t in self.records()[0]["trials"] if t["blocks"]]
        self.assertEqual({(t["blocks"], t["hook_denies"]) for t in blocked}, {(1, 1)})

    def test_append_arm_gives_the_base_a_neutral_text_of_similar_length(self) -> None:
        self.run_round()
        paired = self.launches()[4:]
        texts = {run["arm"]: run["texts"][0] for run in paired}
        self.assertEqual(texts["candidate"], CANDIDATE)
        self.assertNotIn(MARK, texts["base"])
        self.assertTrue(0.7 < len(texts["base"]) / len(CANDIDATE) < 1.5, texts["base"])
        self.assertEqual(
            {run["texts"][0] for run in self.launches()[:4]}, {texts["base"]}
        )
        self.assertTrue(self.records()[0]["base"]["neutral"])

    def test_arms_differ_only_in_the_lever(self) -> None:
        self.run_round(repeats=2, baseline_repeats=1)
        paired = self.launches()[4:]
        self.assertEqual(
            sorted(run["arm"] for run in paired), ["base"] * 8 + ["candidate"] * 8
        )
        self.assertNotEqual(
            [run["arm"] for run in paired], sorted(run["arm"] for run in paired)
        )
        work = str(self.state / "t1" / "replay-work")
        for run in paired:
            seen = [
                run["cwd"],
                run["env"]["CLAUDE_TOOL_REROUTE_LOG_DIR"],
                run["argv"][run["argv"].index("-p") + 1],
            ]
            for text in seen:
                self.assertNotRegex(text.replace(work, ""), "candidate|base|paired")

        def shape(run: dict[str, Any]) -> list[str]:
            argv = run["argv"]
            keep = [a for a in argv if a.startswith("--")]
            return keep + [
                argv[argv.index("--model") + 1],
                argv[argv.index("--effort") + 1],
            ]

        self.assertEqual(len({json.dumps(shape(run)) for run in paired}), 1)

    def test_global_doc_lever_loads_an_edited_copy_and_excludes_the_live_doc(
        self,
    ) -> None:
        arms = {
            "base": {"lever": "global-doc"},
            "candidate": {"lever": "global-doc", "text": CANDIDATE},
        }
        self.run_round(arms=arms)
        live = str(self.home / ".claude/CLAUDE.md")
        docs = {run["arm"]: run["texts"][1] for run in self.launches()}
        self.assertEqual(docs["base"], "Live global doc.\n")
        self.assertEqual(docs["candidate"], f"Live global doc.\n\n{CANDIDATE}\n")
        for run in self.launches():
            self.assertIn(live, run["settings"]["claudeMdExcludes"])
            self.assertEqual(
                run["env"]["CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD"], "1"
            )
            self.assertNotIn("--append-system-prompt", run["argv"])

    def test_preamble_lever_replaces_the_preamble_source_of_the_launcher(self) -> None:
        arms = {
            "base": {"lever": "preamble"},
            "candidate": {"lever": "preamble", "op": "replace", "text": CANDIDATE},
        }
        self.run_round(arms=arms)
        texts = {run["arm"]: run["texts"][1] for run in self.launches()}
        self.assertEqual(
            texts, {"base": "Deployed preamble.\n", "candidate": CANDIDATE}
        )

    def test_agent_def_lever_passes_the_edited_definition(self) -> None:
        arms = {
            "base": {"lever": "agent-def", "name": "helper"},
            "candidate": {"lever": "agent-def", "name": "helper", "text": CANDIDATE},
        }
        self.run_round(arms=arms)
        agents = {
            run["arm"]: json.loads(run["texts"][1])["helper"] for run in self.launches()
        }
        self.assertEqual(agents["base"]["prompt"], "You run one check.\n")
        self.assertEqual(
            agents["candidate"]["prompt"], f"You run one check.\n\n{CANDIDATE}\n"
        )
        for agent in agents.values():
            self.assertEqual(agent["tools"], ["Bash", "Read"])
            self.assertEqual((agent["model"], agent["skills"]), ("haiku", []))
            self.assertNotIn("name", agent)

    def test_candidate_with_wrong_answers_is_rejected_by_the_guard(self) -> None:
        self.plan(blocks={"base": BLOCKS}, wrong={"candidate": ["t4"]})
        out = self.run_round()
        self.assertEqual(out["finding"], "reject")
        guard = self.records()[0]["measured"]["guard"]
        self.assertEqual(guard["candidate"], {"correct": 3, "trials": 4})
        wrong = [t for t in self.records()[0]["trials"] if "answer" in t]
        self.assertEqual(
            [(t["arm"], t["task"], t["answer"]) for t in wrong],
            [("candidate", "t4", "done\nANSWER: 7")],
        )

    def test_no_detected_difference_is_inconclusive(self) -> None:
        self.plan(blocks={"base": BLOCKS, "candidate": BLOCKS})
        self.assertEqual(self.run_round()["finding"], "inconclusive")


class PartialRoundTests(ReplayCase):
    def finished(
        self, rc: int = 0, **over: Any
    ) -> tuple[dict[str, Any], dict[str, Any]]:
        code, out = self.replay(self.spec(**over))
        self.assertEqual((code, out.get("status")), (rc, "recorded"), out)
        (record,) = self.records()
        return out, record

    def test_budget_stop_in_the_paired_phase_is_recorded_as_unrun(self) -> None:
        out, record = self.finished(rc=1, budget_usd=0.9, per_run_budget_usd=0.5)
        self.assertEqual(out["finding"], "unrun", out)
        self.assertEqual(len(record["trials"]), 12)
        self.assertEqual(
            (record["decision"]["improved"], record["decision"]["worse"]), ([], [])
        )

    def test_api_error_with_a_success_subtype_is_a_lost_trial(self) -> None:
        tasks = ["t1", "t2", "t3", "t4"]
        self.plan(blocks={"base": BLOCKS}, api_error={"candidate": tasks})
        out, record = self.finished()
        errored = [t for t in record["trials"] if t["arm"] == "candidate"]
        self.assertEqual({t["complete"] for t in errored}, {False})
        self.assertEqual({t["end"] for t in errored}, {"api-error"})
        self.assertIn("ANSWER", errored[0]["error"])
        self.assertNotEqual(out["finding"], "adopt")

    def test_nonzero_exit_is_a_lost_trial(self) -> None:
        self.plan(blocks={"base": BLOCKS}, bad_exit={"candidate": ["t1"]})
        _, record = self.finished()
        (lost,) = [t for t in record["trials"] if not t["complete"]]
        self.assertEqual((lost["arm"], lost["end"]), ("candidate", "api-error"))

    def test_lost_base_trials_cannot_make_an_adopt(self) -> None:
        wrong = ["t1", "t2"]
        self.plan(
            wrong={"base": wrong, "candidate": wrong}, lost={"base": ["t3", "t4"]}
        )
        out, record = self.finished(metric="answer-correct")
        self.assertEqual(
            (out["finding"], out["reason"]), ("inconclusive", "lost-trials"), out
        )
        lost = record["measured"]["lost"]
        self.assertEqual(lost["base"], {"t1": 0, "t2": 0, "t3": 1, "t4": 1})
        self.assertEqual(sum(lost["candidate"].values()), 0)

    def test_lost_candidate_trial_cannot_make_a_reject(self) -> None:
        self.plan(blocks={"base": BLOCKS}, lost={"candidate": ["t4"]})
        out, _ = self.finished()
        self.assertEqual(
            (out["finding"], out["reason"]), ("inconclusive", "lost-trials"), out
        )

    def test_all_baseline_trials_lost_is_not_a_reproduction_result(self) -> None:
        self.plan(lost={"base": ["t1", "t2", "t3", "t4"]})
        out, record = self.finished()
        self.assertEqual(
            (out["finding"], out["reason"]), ("inconclusive", "lost-trials"), out
        )
        self.assertEqual({t["phase"] for t in record["trials"]}, {"baseline"})
        self.assertEqual(sum(record["measured"]["lost"]["baseline"].values()), 4)

    def test_one_broken_trial_keeps_the_record_of_all_trials(self) -> None:
        self.plan(blocks={"base": BLOCKS}, bad_log={"candidate": ["t4"]})
        _, record = self.finished()
        self.assertEqual(len(record["trials"]), 12)
        (lost,) = [t for t in record["trials"] if not t["complete"]]
        self.assertEqual((lost["task"], lost["end"]), ("t4", "launch-failed"))
        self.assertIn("UnicodeDecodeError", lost["error"])
        self.assertEqual(lost["cost_usd"], 0.1)

    def test_invalid_byte_on_stdout_keeps_the_record(self) -> None:
        self.plan(blocks={"base": BLOCKS}, bad_stdout={"candidate": ["t4"]})
        _, record = self.finished()
        self.assertEqual(len(record["trials"]), 12)

    def test_task_cwd_that_the_seed_does_not_make_is_refused(self) -> None:
        rc, out = self.replay(self.spec(cwd="nowhere"))
        self.assertEqual((rc, out.get("reason")), (1, "grader-proof"), out)
        self.assertEqual(out["tasks"][0]["problem"], "cwd-missing")
        self.assertEqual(self.launches(), [])

    def test_grader_that_raises_or_breaks_its_exit_contract_is_refused(self) -> None:
        for mode in ("crash", "exit2"):
            with self.subTest(mode=mode):
                spec = self.spec(id=mode)
                data = json.loads(spec.read_text())
                data["tasks"][1]["grader"] = [sys.executable, "tasks.py", mode]
                spec.write_text(json.dumps(data))
                rc, out = self.replay(spec, "--freeze")
                self.assertEqual((rc, out.get("reason")), (1, "grader-proof"), out)
                self.assertEqual(
                    out["tasks"], [{"task": "t2", "problem": "grader-error"}]
                )

    def test_grader_timeout_in_the_round_is_a_lost_trial_not_a_reject(self) -> None:
        self.plan(blocks={"base": BLOCKS}, slow_grade={"candidate": ["t4"]})
        with unittest.mock.patch.object(hc_replay_run, "GRADE_TIMEOUT_S", 3):
            out, record = self.finished()
        self.assertNotEqual(out["finding"], "reject", out["reason"])
        (lost,) = [t for t in record["trials"] if not t["complete"]]
        self.assertEqual((lost["task"], lost["end"]), ("t4", "grader-error"))
        self.assertEqual(
            record["measured"]["guard"]["candidate"], {"correct": 3, "trials": 3}
        )

    def test_bad_numbers_are_refused_before_any_run(self) -> None:
        rule = {"min_families_improved": 2}
        cases: list[dict[str, Any]] = [
            {"budget_usd": float("nan")},
            {"budget_usd": float("inf")},
            {"per_run_budget_usd": True},
            {"wall_seconds": 10**400},
            {"rule": {**rule, "worse_margin": "0"}},
            {"rule": {**rule, "guard_margin": 2}},
            {"rule": {**rule, "ceiling": "0.9"}},
            {"rule": {**rule, "revisit_days": 10**10}},
            {"rule": {**rule, "revisit_days": 1.5}},
            {"rule": {"min_families_improved": 9}},
        ]
        for index, over in enumerate(cases):
            with self.subTest(over=over):
                rc, out = self.replay(self.spec(id=f"numbers-{index}", **over))
                self.assertEqual((rc, out["status"]), (2, "error"), out)
                self.assertEqual(self.launches(), [])

    def test_live_edit_during_the_round_does_not_change_an_arm(self) -> None:
        live = self.home / ".claude/CLAUDE.md"
        self.plan(blocks={"base": BLOCKS}, edit_live=str(live))
        arms = {
            "base": {"lever": "global-doc"},
            "candidate": {"lever": "global-doc", "text": CANDIDATE},
        }
        _, record = self.finished(arms=arms)
        docs = {r["texts"][1] for r in self.launches() if r["arm"] == "base"}
        self.assertEqual(docs, {"Live global doc.\n"})
        self.assertEqual(
            record["base"]["sha256"],
            hashlib.sha256(b"Live global doc.\n").hexdigest(),
        )

    def test_failed_mcp_server_or_missing_version_makes_layers_differ(self) -> None:
        cases: list[dict[str, Any]] = [
            {"mcp_status": {"candidate": "failed"}},
            {"mcp_status": {"candidate": "needs-auth"}},
            {"mcp_errors": ["candidate"]},
            {"no_version": {"candidate": ["t1", "t2", "t3", "t4"]}},
        ]
        for index, over in enumerate(cases):
            with self.subTest(over=over):
                self.plan(blocks={"base": BLOCKS}, **over)
                rc, out = self.replay(self.spec(id=f"layers-{index}"))
                self.assertEqual((rc, out.get("reason")), (0, "layers-differ"), out)
                self.assertFalse(self.records()[-1]["layers"]["match"])

    def test_failed_server_in_the_baseline_stops_before_the_paired_arms(self) -> None:
        cases = [{"base": "failed"}, {"base": "needs-auth", "candidate": "needs-auth"}]
        for index, status in enumerate(cases):
            with self.subTest(status=status):
                self.plan(blocks={"base": BLOCKS}, mcp_status=status)
                rc, out = self.replay(self.spec(id=f"early-{index}"))
                self.assertEqual((rc, out.get("reason")), (0, "layers-differ"), out)
                record = self.records()[-1]
                self.assertEqual({t["phase"] for t in record["trials"]}, {"baseline"})
                self.assertEqual(record["layers"]["mcp_failed"], ["tilth"])

    def test_failed_server_outranks_a_saturated_baseline(self) -> None:
        self.plan(mcp_status={"base": "failed"})
        out, record = self.finished()
        self.assertEqual(
            (out["finding"], out["reason"]), ("inconclusive", "layers-differ"), out
        )
        self.assertFalse(record["layers"]["match"])

    def test_grader_that_writes_in_the_round_directory_is_refused(self) -> None:
        spec = self.spec()
        data = json.loads(spec.read_text())
        data["tasks"][0]["grader"] = [sys.executable, "tasks.py", "log"]
        spec.write_text(json.dumps(data))
        rc, out = self.replay(spec)
        self.assertEqual((rc, out.get("reason")), (1, "round-changed"), out)
        self.assertEqual(self.launches(), [])

    def test_session_budget_stop_is_a_lost_trial_with_its_cost(self) -> None:
        self.plan(blocks={"base": BLOCKS}, over_budget={"candidate": ["t4"]})
        _, record = self.finished()
        (lost,) = [t for t in record["trials"] if not t["complete"]]
        self.assertEqual(
            (lost["task"], lost["end"], lost["cost_usd"]),
            ("t4", "error_max_budget_usd", 0.1),
        )

    def test_pending_mcp_server_is_not_a_difference(self) -> None:
        self.plan(blocks={"base": BLOCKS}, mcp_status={"candidate": "pending"})
        _, record = self.finished()
        self.assertTrue(record["layers"]["match"])

    def test_answer_of_an_earlier_turn_is_graded(self) -> None:
        tasks = ["t1", "t2", "t3", "t4"]
        self.plan(blocks={"base": BLOCKS}, second_result={"candidate": tasks})
        _, record = self.finished()
        self.assertEqual({t["ok"] for t in record["trials"]}, {True})

    def test_round_file_changed_during_the_round_is_inconclusive(self) -> None:
        self.plan(blocks={"base": BLOCKS}, tamper=str(self.round / "tasks.py"))
        out, _ = self.finished()
        self.assertEqual(
            (out["finding"], out["reason"]), ("inconclusive", "round-changed"), out
        )

    def test_arm_file_outside_the_frozen_files_is_refused(self) -> None:
        cache = self.round / "__pycache__"
        cache.mkdir()
        (cache / "c.md").write_text(CANDIDATE)
        arms = {
            "base": {"lever": "append"},
            "candidate": {"lever": "append", "file": "__pycache__/c.md"},
        }
        rc, out = self.replay(self.spec(arms=arms))
        self.assertEqual((rc, out["status"]), (2, "error"), out)
        self.assertEqual(self.launches(), [])

    def test_freeze_written_by_another_run_wins(self) -> None:
        spec = self.spec()
        target = self.state / "t1" / "replay" / "r1.json"
        other = json.dumps({"id": "r1", "freeze_hash": "f" * 64})
        real = hc_replay.read_json

        def late(path: Path, default: Any) -> Any:
            if path == target and not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(other)
                return default
            return real(path, default)

        with unittest.mock.patch.object(hc_replay, "read_json", late):
            rc, out = self.replay(spec, "--freeze")
        self.assertEqual((rc, out.get("reason")), (1, "freeze-mismatch"), out)
        self.assertEqual(target.read_text(), other)
        self.assertEqual(list(target.parent.iterdir()), [target])

    def test_two_runs_on_one_thread_do_not_share_a_work_directory(self) -> None:
        self.plan(blocks={"base": BLOCKS}, sleep={"base": {"t1": 1}})
        specs = []
        for name in ("a", "b"):
            path = self.spec(id=name)
            specs.append(path.rename(path.with_name(f"{name}.json")))
        runs = [
            subprocess.Popen(
                [
                    sys.executable,
                    str(SCRIPTS / "harness_climb.py"),
                    "replay",
                    "--repo",
                    str(self.repo),
                    "--state-dir",
                    str(self.state),
                    "--thread",
                    "t1",
                    "--spec",
                    str(spec),
                    "--launcher",
                    str(self.launcher),
                    "--denylist",
                    str(self.deny),
                ],
                stdout=subprocess.PIPE,
                text=True,
            )
            for spec in specs
        ]
        outs = [(run.communicate(timeout=60)[0], run.returncode) for run in runs]
        self.assertEqual([rc for _, rc in outs], [0, 0], outs)
        records = self.records()
        self.assertEqual(sorted(r["id"] for r in records), ["a", "b"])
        ends = {t["end"] for r in records for t in r["trials"]}
        self.assertEqual(ends, {"success"})

    def test_wall_clock_kill_ends_the_background_commands(self) -> None:
        pid_file = self.dir / "job.pid"
        self.plan(orphan={"base": ["t1"]}, pid_file=str(pid_file))
        self.finished(rc=1, budget_usd=0.9, per_run_budget_usd=0.5, wall_seconds=1)
        pid = int(pid_file.read_text())
        deadline = time.monotonic() + 10
        while Path(f"/proc/{pid}").exists() and time.monotonic() < deadline:
            time.sleep(0.1)
        try:
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)
        finally:
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass  # The process is already gone.


class DecisionTests(unittest.TestCase):
    RULE: ClassVar[dict[str, float]] = {
        "min_families_improved": 2,
        "worse_margin": 0.1,
        "guard_margin": 0.0,
    }

    def decide(
        self, families: dict[str, tuple[float, float]], **over: Any
    ) -> dict[str, Any]:
        measured = {
            "families": {
                f: {"base": b, "candidate": c} for f, (b, c) in families.items()
            },
            "guard": {
                "base": {"correct": 6, "trials": 6},
                "candidate": {"correct": 6, "trials": 6},
            },
        }
        measured["guard"].update(over.pop("guard", {}))
        return hc_replay.decide(
            self.RULE, measured, **{"unrun": 0, "layers_match": True, **over}
        )

    def test_adopt_needs_the_minimum_families_and_no_family_worse(self) -> None:
        out = self.decide({"a": (0.0, 1.0), "b": (0.5, 1.0), "c": (1.0, 0.95)})
        self.assertEqual(
            (out["finding"], out["improved"], out["worse"]), ("adopt", ["a", "b"], [])
        )

    def test_one_family_worse_beyond_the_margin_blocks_adopt(self) -> None:
        out = self.decide({"a": (0.0, 1.0), "b": (0.5, 1.0), "c": (1.0, 0.5)})
        self.assertEqual((out["finding"], out["worse"]), ("inconclusive", ["c"]))

    def test_too_few_improved_families_is_inconclusive(self) -> None:
        self.assertEqual(
            self.decide({"a": (0.0, 1.0), "b": (1.0, 1.0)})["finding"], "inconclusive"
        )

    def test_no_difference_is_inconclusive_not_reject(self) -> None:
        out = self.decide({"a": (0.5, 0.5), "b": (1.0, 1.0)})
        self.assertEqual(
            (out["finding"], out["reason"]), ("inconclusive", "no detected difference")
        )

    def test_reject_when_the_minimum_families_are_worse_and_none_improved(self) -> None:
        out = self.decide({"a": (1.0, 0.0), "b": (1.0, 0.5), "c": (1.0, 1.0)})
        self.assertEqual(out["finding"], "reject")

    def test_reject_when_the_guard_falls(self) -> None:
        out = self.decide(
            {"a": (0.0, 1.0), "b": (0.0, 1.0)},
            guard={"candidate": {"correct": 5, "trials": 6}},
        )
        self.assertEqual(out["finding"], "reject")

    def test_unrun_trials_give_unrun(self) -> None:
        measured = {
            "families": {"a": {"base": 0.0, "candidate": 1.0}, "b": {"base": 0.0}},
            "guard": {
                "base": {"correct": 2, "trials": 2},
                "candidate": {"correct": 1, "trials": 1},
            },
        }
        out = hc_replay.decide(self.RULE, measured, unrun=1, layers_match=True)
        self.assertEqual(
            (out["finding"], out["improved"], out["worse"]), ("unrun", [], [])
        )

    def test_unequal_layers_block_a_reject_too(self) -> None:
        out = self.decide({"a": (1.0, 0.0), "b": (1.0, 0.0)}, layers_match=False)
        self.assertEqual(
            (out["finding"], out["reason"]), ("inconclusive", "layers-differ")
        )

    def test_adopt_on_unequal_layers_is_inconclusive(self) -> None:
        out = self.decide({"a": (0.0, 1.0), "b": (0.0, 1.0)}, layers_match=False)
        self.assertEqual(
            (out["finding"], out["reason"]), ("inconclusive", "layers-differ")
        )

    def test_baseline_stops(self) -> None:
        rule = {**self.RULE, "ceiling": 0.9}
        stop = hc_replay.baseline_stop
        self.assertEqual(stop(rule, {"a": 1.0, "b": 1.0, "c": 0.8}, {"c"}), "saturated")
        self.assertEqual(
            stop(rule, {"a": 1.0, "b": 1.0, "c": 0.0}, {"c"}), "not-reproduced"
        )
        self.assertIsNone(stop(rule, {"a": 0.0, "b": 0.5, "c": 1.0}, {"a", "b"}))


if __name__ == "__main__":
    unittest.main()
