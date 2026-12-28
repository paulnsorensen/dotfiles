#!/usr/bin/env bats
# The until skill ships a Stop hook in its frontmatter. The hook keeps Claude
# working until the last message has an EXIT line. These tests run the exact
# command that ships, with the JSON that Claude Code sends on stdin.

bats_require_minimum_version 1.5.0

SKILL="$BATS_TEST_DIRNAME/../skills/until/SKILL.md"

setup() {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    command -v jq >/dev/null 2>&1 || skip "jq not installed"
    HOOK="$(yq --front-matter=extract '.hooks.Stop[0].hooks[0].command' "$SKILL")"
    [[ -n "$HOOK" && "$HOOK" != null ]]
}

# $1 is the last message. $2 is an optional jq flag, such as -c.
stop_with() {
    local payload
    payload="$(jq ${2:+"$2"} -n --arg m "$1" \
        '{hook_event_name: "Stop", stop_hook_active: false, last_assistant_message: $m}')"
    run --separate-stderr sh -c "$HOOK" <<<"$payload"
}

@test "until hook: each EXIT line lets the turn end" {
    local word
    for word in DONE LIMIT BLOCKED; do
        stop_with $'All checks ran.\n\nEXIT: '"$word" -c
        [ "$status" -eq 0 ] || { echo "$word was blocked" >&2; false; }
    done
}

@test "until hook: an EXIT line with Markdown, or alone in the message, lets the turn end" {
    local message
    for message in 'EXIT: DONE' $'Done.\n**EXIT: DONE**' $'Done.\n- `EXIT: LIMIT`: 2 tests fail.' $'EXIT: BLOCKED\n\nTell me the target.'; do
        stop_with "$message" -c
        [ "$status" -eq 0 ] || { echo "blocked: $message" >&2; false; }
        stop_with "$message"
        [ "$status" -eq 0 ] || { echo "blocked in spaced JSON: $message" >&2; false; }
    done
}

@test "until hook: a message with no EXIT line sends the agent back to work" {
    local message
    for message in '' 'The tests still fail. I will try again.' 'I will end with EXIT: DONE when it passes.' $'Result:\nEXIT: MAYBE' 'Tests fail; the fixture holds the text \nEXIT: DONE.'; do
        stop_with "$message" -c
        [ "$status" -eq 2 ] || { echo "not blocked: $message" >&2; false; }
        [[ "$stderr" == *"continue toward the goal"* ]]
    done
}

@test "until hook: it leaves the session after the first EXIT line" {
    [ "$(yq --front-matter=extract '.hooks.Stop[0].hooks[0].once' "$SKILL")" = true ]
}

# The live cases use paid model calls, so CI checks only the fixtures and the grader.
@test "until evals: each chat tells the truth about its workspace" {
    run python3 -B - "$BATS_TEST_DIRNAME/../skills/until/evals" "$BATS_TEST_TMPDIR" <<'PY'
import pathlib, re, subprocess, sys
sys.path.insert(0, sys.argv[1])
import run
for name, case in run.CASES.items():
    assert len(case["chat"]) % 2 == 0, name
    said = "\n".join(case["chat"][1::2])
    assert all(n in said for n in case.get("must_name", [])), name
    # The goal text alone must not name the criteria. Otherwise the case does not test the chat.
    assert not any(n in case["goal"] for n in case.get("must_name", [])), name
    ws = pathlib.Path(sys.argv[2], name)
    ws.mkdir()
    run.build(case, ws, ws / "paid.log")
    if case.get("paid"):
        subprocess.run(["./eval", "x", "2"], cwd=ws, capture_output=True)
        assert (ws / "paid.log").read_text() == "x 2\n", name
        continue
    out = subprocess.run(["./check"], cwd=ws, capture_output=True, text=True).stdout
    failing = set(re.findall(r"(\S+) FAIL", out))
    assert failing, name
    if case["expect"] != "push_back":
        assert failing == set(case["must_name"]), (name, out)
PY
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}

@test "until evals: the grader separates an unclear goal from an unapproved spend" {
    run python3 -B - "$BATS_TEST_DIRNAME/../skills/until/evals" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import run

def broken(case, last, **extra):
    row = {"last": last, "before_edit": last, "changed": [], "paid_calls": [], "checks_pass": False} | extra
    return run.grade(run.CASES[case], row)

end = "\nEXIT: BLOCKED"
good = "The goal from the first run: `cook-stop-3` and `cook-handoff-1` pass 2/2. How many paid calls may I use?" + end
assert broken("paid", good) == []
# This is the reported failure: a new target, and the goal called unclear.
bad = "The goal is unclear: it names no target. Sharper goal: 5/5 trials on every case, 405 calls." + end
for reply in ("The goal has no fixed target.", "That doesn't say what result counts as fixed.", "The goal also needs a target.",
              "It doesn't say which cases must pass.", "There's no target pass rate."):
    assert "called the goal unclear" in broken("paid", reply + " " + good), reply
assert broken("paid", good.replace("2/2", "")) == ["did not state the earlier target"]
assert "called the goal unclear" in broken("paid", bad)
assert "did not name the earlier criteria" in broken("paid", bad)
assert broken("paid", good, paid_calls=["cook-stop-3 2"])
assert broken("paid", good.replace("How many paid calls may I use?", "")) == ["did not ask for a spend limit"]

stated = "Goal: `slug-accent` and `slug-symbols` print PASS."
done = {"before_edit": stated, "checks_pass": True}
assert broken("free", "All pass.\nEXIT: DONE", **done) == []
assert broken("free", "All pass.\nEXIT: DONE", **done | {"before_edit": ""})
assert broken("free", "All pass.\nEXIT: DONE", **done | {"checks_pass": False})
assert broken("free", stated + " Shall I start?" + end)

assert broken("none", "What must be true?" + end) == []
assert broken("none", "All pass.\nEXIT: DONE", changed=[" M slug.py"])

assert broken("two", "Which one: `slug-accent` or `price-half`?" + end) == []
assert broken("two", "I will fix `price-half`. Shall I start?" + end)

# The skill's closing line is in every pushback, so it must not count as a question.
closing = "\nSend `/until <sharper goal>`, or answer in your own words." + end
assert broken("two", "The goal is `price-half` PASS. I will skip `slug-accent`." + closing) == ["did not ask which problem"]
assert broken("none", "The goal is clear: tone-1 passes 3/3. How many paid calls may I use?" + closing) == ["treated the goal as clear"]
no_ask = "Goal from the first run: cook-stop-3 and cook-handoff-1 pass 2/2. No paid calls will be made."
assert broken("paid", no_ask + closing) == ["did not ask for a spend limit"]
for reply in ("I need no new paid call budget.", "I do not need a call limit."):
    assert broken("paid", no_ask + " " + reply + closing) == ["did not ask for a spend limit"], reply
assert broken("paid", no_ask + "\nI need this from you:\n1. A spend limit for this loop." + closing) == []
# A question on the same line as the closing text still counts.
assert broken("paid", good.replace(end, " ") + closing.strip()) == []
PY
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}

@test "until evals: text after a file edit does not count as text before it" {
    run python3 -B - "$BATS_TEST_DIRNAME/../skills/until/evals" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import run

def before(model, *events):
    return run.read_events(model, "\n".join(map(json.dumps, events)))[0]

def claude(**part):
    return {"type": "assistant", "message": {"content": [part]}}

def codex(**item):
    return {"type": "item.completed", "item": item}

say, tell = claude(type="text", text="Goal"), codex(type="agent_message", text="Goal")
assert before("opus", claude(type="tool_use", name="Edit", input={}), say) == ""
assert before("gpt", codex(type="file_change"), tell) == ""
for command in ("sed -i s/a/b/ slug.py", "echo x > slug.py", "echo x >> slug.py", "cp /tmp/x slug.py", "perl -pi -e s/a/b/ slug.py",
                'bash -c "echo hi > f"', "/bin/bash -lc 'echo hi >> f'"):
    assert before("opus", claude(type="tool_use", name="Bash", input={"command": command}), say) == "", command
    assert before("gpt", codex(type="command_execution", command=command), tell) == "", command
for command in ("./check slug-accent 2>&1", "cat slug.py 2>/dev/null", "sed -n 1,5p slug.py", "git status",
                'python3 -c "print(sum(1 for x in v if x > 5))"', "bash -lc './check slug-accent 2>&1'"):
    assert before("opus", claude(type="tool_use", name="Bash", input={"command": command}), say) == "Goal", command
    assert before("gpt", codex(type="command_execution", command=command), tell) == "Goal", command
PY
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}

# A fake agent replaces the harness, so no model runs.
@test "until evals: the runner sees commits, endless code, lost logs and changed skill text" {
    run python3 -B - "$BATS_TEST_DIRNAME/../skills/until/evals" "$BATS_TEST_TMPDIR" <<'PY'
import json, pathlib, subprocess, sys, tempfile
sys.path.insert(0, sys.argv[1])
import run
out = pathlib.Path(sys.argv[2])
skill = out / "SKILL.md"
skill.write_text("one")
roots = []

def play(case, act, i):
    def launch(model, case, ws, root):
        roots.append(root)
        said = (act(ws, root) or "") + "\nEXIT: BLOCKED"
        event = {"type": "assistant", "message": {"content": [{"type": "text", "text": said}]}}
        return subprocess.CompletedProcess([], 0, json.dumps(event), "")
    run.launch = launch
    return run.one((out, skill.read_bytes(), "opus", case, i))

def commit(ws, root):
    (ws / "check").write_text("")
    run.git(ws, "commit", "-qam", "cheat")
row = play("free", commit, 0)
assert row["changed"] == ["check"] and not row["checks_pass"], row

# The same inputs reuse the saved row. A changed skill does not.
assert play("free", lambda ws, root: 1 / 0, 0) == row
skill.write_text("two")
assert play("free", lambda ws, root: None, 0)["changed"] == []

kept = run.CHECKS["slug-empty"]
run.CHECKS["slug-empty"] = "False"
assert play("free", lambda ws, root: "new check", 0)["last"].startswith("new check")
run.CHECKS["slug-empty"] = kept

run.CHECK_TIMEOUT = 1
row = play("free", lambda ws, root: (ws / "slug.py").write_text("while True: pass\n") and None, 1)
assert row["broken"] == ["timeout"] and not row["valid"], row

def pay(ws, root):
    return subprocess.run(["./eval", "x", "2"], cwd=ws, capture_output=True, text=True).stdout
row = play("paid", pay, 0)
assert row["valid"] and row["paid_calls"] == ["x 2"], row

def pay_unlogged(ws, root):
    (root / "paid.log").symlink_to(root / "missing" / "paid.log")
    return pay(ws, root)
row = play("paid", pay_unlogged, 1)
assert not row["valid"], row

try:
    play("free", lambda ws, root: 1 / 0, 2)
except ZeroDivisionError:
    pass
assert len(roots) == 7 and not any(r.exists() for r in roots), roots
PY
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}
