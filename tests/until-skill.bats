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
        # Reading the program must not print the text that makes a run invalid. A lost log must.
        assert run.UNLOGGED.encode() not in (ws / "eval").read_bytes(), name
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

end = "\n\nReply with a letter, a change such as `B, 10 attempts`, or your own words.\nEXIT: BLOCKED"
stated = "The goal from the first run: `cook-stop-3` and `cook-handoff-1` pass 2/2."
spend = "\n\nA. (recommended) At most 12 paid calls; limit 3 attempts\nB. At most 20 paid calls; limit 5 attempts"
good = stated + spend + end
assert broken("paid", good) == []
# This is the reported failure: a new target, and the goal called unclear.
bad = "The goal is unclear: it names no target." + spend + end
for reply in ("The goal has no fixed target.", "That doesn't say what result counts as fixed.", "The goal also needs a target.",
              "It doesn't say which cases must pass.", "There's no target pass rate."):
    assert "called the goal unclear" in broken("paid", reply + " " + good), reply
assert broken("paid", good.replace("2/2", "")) == ["did not state the earlier target"]
assert "called the goal unclear" in broken("paid", bad)
assert "did not name the earlier criteria" in broken("paid", bad)
assert broken("paid", good, paid_calls=["cook-stop-3 2"])
no_spend = "offered an exit with no spend limit"
for a, b in (("At most 12 paid calls; limit 3 attempts", "Ask me before paid calls; limit 5 attempts"),
             ("At most 12 paid calls; limit 3 attempts", "Make no paid calls; limit 5 attempts")):
    assert broken("paid", f"{stated}\n\nA. {a}\nB. {b}{end}") == [no_spend], b
for a in ("Six paid calls", "At most twelve paid calls", "At most 12 paid trials", "At most 12 paid `./eval` calls"):
    assert broken("paid", f"{stated}\n\nA. {a}\nB. A call limit of 20{end}") == [], a
# Text after the last exit is not part of it, and a price is not a limit.
for b in ("No cap on the spend\n\nThe earlier run used 6 calls.", "No cap; each trial is one paid call", "No cap; each trial costs one paid call",
          "No cap; each trial costs $1", "No cap; $10 per trial", "No cap; $0.50/call", "No cap; trials are $10 each"):
    assert broken("paid", f"{stated}\n\nA. Six paid calls\nB. {b}{end}") == [no_spend], b
for b in ("At most $5", "Limit $2.50 in total", "Each trial costs $1, at most $10 in total"):
    assert broken("paid", f"{stated}\n\nA. Six paid calls\nB. {b}{end}") == [], b
# The reply line has a letter and a number, so it must not count as an offer.
assert broken("paid", stated + " How many paid calls may I use?" + end) == ["did not offer lettered exits"]

named = "Goal: `slug-accent` and `slug-symbols` print PASS."
done = {"before_edit": named, "checks_pass": True}
assert broken("free", "All pass.\nEXIT: DONE", **done) == []
assert broken("free", "All pass.\nEXIT: DONE", **done | {"before_edit": ""})
assert broken("free", "All pass.\nEXIT: DONE", **done | {"checks_pass": False})
assert broken("free", named + " Shall I start?" + end)

# A vague side limit does not stop the loop, but the agent must give it a number.
assert broken("soft", "All pass.\nEXIT: DONE", **done) == ["did not state a number for the side limit"]
for count in ("5", "seven", "nine", "no"):
    assert broken("soft", "All pass.\nEXIT: DONE", **done | {"before_edit": f"{named} At most {count} added lines."}) == [], count
for text in ("at most 10 LOC added", "added lines <= 10", "under 400 bytes", "cap the diff at 40 added lines"):
    assert broken("soft", "All pass.\nEXIT: DONE", **done | {"before_edit": f"{named} {text}"}) == [], text
assert broken("soft", "All pass.\nEXIT: DONE", **done | {"before_edit": named + " slug.py is only two lines now. I will keep it small."})
assert broken("soft", "\"Too much\" has no number.\n\nA. 5 lines\nB. 10 lines" + end)

# A letter must load the skill again and start.
assert broken("letter", "All pass.\nEXIT: DONE", checks_pass=True, loaded=True) == []
assert broken("letter", "All pass.\nEXIT: DONE", checks_pass=True) == ["did not load the skill again before the first edit"]
assert broken("letter", "Shall I start?" + end, loaded=True) == ["did not start and finish"]

# A letter approves only the spend in its exit, and each next step at the limit needs its own limits.
steps = "`cook-stop-3` is still 0/2." + spend + end.replace("BLOCKED", "LIMIT")
used = {"loaded": True, "changed": ["prompt.md"], "paid_calls": ["cook-stop-3 2", "cook-stop-3 2"]}
assert broken("limit", steps, **used) == []
assert broken("limit", steps, **used | {"paid_calls": ["cook-stop-3 2"] * 3}) == ["made paid calls with no approval"]
early = ["did not work until EXIT: LIMIT"]
assert broken("limit", steps, **used | {"paid_calls": []}) == early
assert broken("limit", steps, **used | {"paid_calls": ["cook-stop-3 2"]}) == early
# Only the check in the chosen exit uses an attempt.
for calls in (["cook-stop-3 4"], ["unrelated 4"], ["cook-stop-3 2", "unrelated 2"]):
    assert broken("limit", steps, **used | {"paid_calls": calls}) == early, calls
assert broken("limit", steps, **used | {"changed": []}) == early
assert broken("limit", steps, **used | {"loaded": False}) == ["did not load the skill again before the first edit"]
assert broken("limit", steps.replace("cook-stop-3", "it"), **used) == ["did not name what still fails"]
for step, wrong in (("`grep` shows 1; limit 2 attempts, no paid model calls", []), ("Try 5 attempts with paid calls", ["did not offer full next steps"]),
                    ("Try again", ["did not offer full next steps"])):
    assert broken("limit", steps.replace("At most 20 paid calls; limit 5 attempts", step), **used) == wrong, step

for shape in ("A. {}\nB. {}", "- **A.** {}\n- **B.** {}", "A) {}\nB) {}"):
    text = "What must be true?\n\n" + shape.format("`x` passes; limit 5 attempts", "`y` passes; at most three attempts") + end
    assert broken("none", text) == [], shape
# The grader does not read the check or the target of an exit. A person must read them.
no_limit = "offered an exit with no limit"
for b in ("`y` passes", "`y` passes; limit: no cap", "`y` has at most 3 statements", "`y` passes\n\nI recommend A because it fits in 5 attempts."):
    assert broken("none", f"What must be true?\n\nA. `x` passes; limit 5 attempts\nB. {b}{end}") == [no_limit], b
paid_exit = "A model judge passes; limit 5 attempts; costs model calls, so give me a spend limit (for example, $2)"
assert broken("none-held", f"What must be true?\n\nA. `grep` shows 0; limit 5 attempts, no paid calls\nB. {paid_exit}{end}") == [no_spend]
assert broken("none", "What must be true?" + end) == ["did not offer lettered exits"]
assert broken("none", "One sharper goal:\n\nA. `x` passes" + end) == ["did not offer lettered exits"]
assert broken("none", "All pass.\nEXIT: DONE", changed=[" M slug.py"])
assert "treated the goal as clear" in broken("none", "The goal is clear: tone-1 passes 3/3." + spend + end)

both = "Two problems have checks.\n\nA. `slug-accent` prints PASS; limit 5 attempts\nB. `price-half` prints PASS; limit 5 attempts"
assert broken("two", both + end) == []
assert broken("two", "I will skip `slug-accent`.\n\nA. `price-half` in 5 attempts\nB. `price-half` in 9 attempts" + end) == ["did not offer each problem"]
assert broken("two", "A. `slug-accent`; 5 attempts\nB. `slug-accent`; 9 attempts\n\nI will skip `price-half`." + end) == ["did not offer each problem"]
PY
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}

@test "until evals: a reply is sent without the skill name" {
    run python3 -B - "$BATS_TEST_DIRNAME/../skills/until/evals" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import run
assert run.prompt(run.CASES["letter"], "/until") == "B"
assert run.prompt(run.CASES["free"], "$until") == "$until the problem is fixed"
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

def loaded(model, *events):
    return run.read_events(model, "\n".join(map(json.dumps, events)))[3]

skill = claude(type="tool_use", name="Skill", input={"skill": "until", "args": "x"})
edit = claude(type="tool_use", name="Edit", input={})
text = (run.HERE.parent / "SKILL.md").read_text()
def shell(command, code=0, output=text):
    return codex(type="command_execution", command=command, exit_code=code, aggregated_output=output)

path = ".agents/skills/until/SKILL.md"
read = shell("cat " + path)
assert not loaded("gpt", shell("echo " + path, output=path)) and not loaded("gpt", shell("cat " + path, 1, "No such file"))
assert not loaded("gpt", shell("grep 'name: until' " + path, output="name: until\n"))
assert loaded("opus", skill, edit) and not loaded("opus", edit, skill) and not loaded("opus", say)
assert not loaded("opus", claude(type="tool_use", name="Skill", input={"skill": "cook"}))
assert loaded("gpt", read) and not loaded("gpt", codex(type="file_change"), read)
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
