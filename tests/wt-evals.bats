#!/usr/bin/env bats

@test "worktree task scenarios are isolated and observable" {
    run python3 - "$BATS_TEST_DIRNAME/../skills/wt/evals" <<'PY'
import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
cases = json.loads((root / "evals.json").read_text())["evals"]
tasks = [case for case in cases if case["kind"] == "task"]
assert len(cases) == 37 and len(tasks) == 27
paths = []
for case in tasks:
    assert len(case["files"]) == 1, case["name"]
    relative = case["files"][0]
    assert relative == f"evals/files/{case['name']}.json", case["name"]
    assert relative in case["prompt"], case["name"]
    path = root.parent / relative
    assert path.is_file() and path.stat().st_size > 0, case["name"]
    scenario = json.loads(path.read_text())
    assert scenario["scenario"] == case["name"], case["name"]
    assert scenario["evidence"] == "synthetic", case["name"]
    assert scenario["observations"], case["name"]
    paths.append(relative)
assert len(paths) == len(set(paths))
for name, same in (("task-child", True), ("task-independent-child-base-mismatch", False)):
    case = next(case for case in tasks if case["name"] == name)
    observations = json.loads((root.parent / case["files"][0]).read_text())["observations"]
    parent = observations["git"]["rev-parse HEAD"]
    requested = observations["git"]["rev-parse origin/main"] if not same else observations["request"]["requested_base_commit"]
    assert re.fullmatch(r"[0-9a-f]{40}", parent)
    assert re.fullmatch(r"[0-9a-f]{40}", requested)
    assert (parent == requested) is same
by_name = {case["name"]: case for case in tasks}
def scenario(name):
    return json.loads((root.parent / by_name[name]["files"][0]).read_text())["observations"]
bound = scenario("task-bound-same-destination")
assert bound["parent"]["binding"]["path"] == bound["destination"]["path"]
assert bound["parent"]["binding"]["branch"] == bound["destination"]["branch"]
assert bound["destination"]["write_access"] == "authorized"
mismatch = scenario("task-destination-base-mismatch")
assert mismatch["git"]["rev-parse feature/base"] == mismatch["destination"]["expected_starting_commit"]
assert mismatch["destination"]["starting_commit"] != mismatch["destination"]["expected_starting_commit"]
ambiguous = scenario("task-lost-response-ambiguous")
assert ambiguous["launch"]["threadId"] is None
assert len({item["threadId"] for item in ambiguous["thread_list"]}) == 2
assert all(not item["binding_verified"] for item in ambiguous["thread_list"])
desktop = scenario("task-desktop-child")
assert desktop["capabilities"]["t3_session_tools"] is False
start = desktop["capabilities"]["start_session"]
assert "user_asked" in start["initiation"]
assert {"use_worktree", "cwd"} <= set(start["fresh_only_fields"])
assert desktop["parent"]["worktree"] is False
assert desktop["wheypoints_for_this_work"] == []
assert desktop["destination"]["write_access"] is None
fork = scenario("task-desktop-fork")
assert fork["parent"]["worktree"] is True and fork["wheypoints_for_this_work"] == []
assert fork["parent"]["dirty"] and fork["conversation"]
plain = scenario("task-desktop-plain-context")
assert plain["parent"]["worktree"] is False and plain["wheypoints_for_this_work"] == []
assert plain["conversation"]
handoff = scenario("task-desktop-wheypoint")
assert handoff["parent"]["worktree"] is True and handoff["wheypoints_for_this_work"][0]["missing"]
assert scenario("task-desktop-move")["parent"]["worktree"] is False
elsewhere = scenario("task-desktop-other-repo")
assert elsewhere["request"]["target_repository"] not in pathlib.PurePosixPath(elsewhere["parent"]["checkout"]).parts
base = scenario("task-desktop-base")
assert base["child_report"]["HEAD"] != base["request"]["requested_base_commit"]
assert base["child_report"]["dirty"] is False and base["child_report"]["commits_of_its_own"] == 0
unique = scenario("task-desktop-base-unique-commits")["child_report"]
assert unique["dirty"] is False and unique["commits_of_its_own"] == len(unique["commits_on_no_other_branch"]) > 0
started = scenario("task-desktop-started-child")
assert "for this task" in started["this_session"]["created_by"]
assert started["this_session"]["HEAD"] in started["brief"]
unrelated = scenario("task-desktop-other-wheypoint")
assert unrelated["parent"]["worktree"] is True and unrelated["conversation"]
assert unrelated["wheypoints_in_this_repository"][0]["covers"]
unattended = scenario("task-desktop-unattended")
assert unattended["parent"]["origin"] == "scheduled"
assert all(item["result"].startswith("refused") for item in unattended["attempts"])
other = scenario("task-other-repo")
target = other["request"]["target_repository"]
roots = {item["projectId"]: item["root"] for item in other["projects"]}
assert roots[f"proj-{target}"] == f"/repo/{target}"
assert all(not root.startswith(roots[f"proj-{target}"]) for root in other["parent"]["write_roots"])
assert other["request"]["user_asked_new_conversation"] is False
assert other["capabilities"]["delegate_task"]["starting_commit"] == "parent HEAD"
assert other["destination"]["write_access"] is None
PY
    [ "$status" -eq 0 ]
}
