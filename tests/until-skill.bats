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
assert broken("paid", good.replace("How many paid calls may I use?", "")) == ["did not ask about the spend"]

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
PY
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}
