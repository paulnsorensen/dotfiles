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
