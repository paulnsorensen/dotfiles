#!/usr/bin/env bats
# Tests for interpreting tool-reroute hook responses.

load test_helper
load tool-reroute

replace_fixture_hook() {
    rm "$DEPLOY/hooks/tool-reroute.sh" || return
    printf '%s\n' '#!/usr/bin/env bash' "$1" > "$DEPLOY/hooks/tool-reroute.sh"
    chmod +x "$DEPLOY/hooks/tool-reroute.sh"
}

assert_pair_rejects_allow() {
    run pair allow 'true' 'true'
    [ "$status" -ne 0 ] || return 1
    [[ "$output" == *'literal spelling is not allow'* ]]
}

@test "tool-reroute/resolve: a silent failing hook is not an allow" {
    replace_fixture_hook 'exit 7'
    assert_pair_rejects_allow
    run out_for_safe 'true'
    [ "$status" -eq 7 ]
    [ -n "$output" ]
}

@test "tool-reroute/resolve: a successful empty hook response is an allow" {
    run out_for_safe 'true'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    pair allow 'true' 'true'
}

@test "tool-reroute/resolve: a decision-free command rewrite is an allow verdict" {
    local cmd="cd $W && frobnicate --x"
    run out_for_safe "$cmd"
    [ "$status" -eq 0 ]
    jq -e '.hookSpecificOutput | .updatedInput.command == "frobnicate --x" and (has("permissionDecision") | not)' \
        <<<"$output" >/dev/null
    pair allow "$cmd" 'frobnicate --x'
}

@test "tool-reroute/resolve: a newline-only hook response is not an allow" {
    replace_fixture_hook 'printf "\n"'
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: a NUL-only hook response is not an allow" {
    replace_fixture_hook 'printf "\\000"'
    assert_pair_rejects_allow
}

ALLOW_RESPONSE='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'

@test "tool-reroute/resolve: an allow followed by a NUL byte is not an allow" {
    replace_fixture_hook "printf '%s\\000' '$ALLOW_RESPONSE'"
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow response can end in a newline" {
    replace_fixture_hook "printf '%s\\n' '$ALLOW_RESPONSE'"
    pair allow 'true' 'true'
}

@test "tool-reroute/resolve: malformed hook output is not an allow" {
    replace_fixture_hook 'echo "not-json{"'
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: unrelated JSON is not an allow" {
    replace_fixture_hook 'echo "{}"'
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow followed by malformed text is not an allow" {
    replace_fixture_hook "printf '%s\\n' '$ALLOW_RESPONSE' 'not-json{'"
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow followed by another JSON result is not an allow" {
    replace_fixture_hook "printf '%s\\n' '$ALLOW_RESPONSE' 'null'"
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow with a leading-zero timeout is not an allow" {
    local response='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"timeout":01}}}'
    replace_fixture_hook "printf '%s\\n' '$response'"
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow with a NaN timeout is not an allow" {
    local response='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"timeout":NaN}}}'
    replace_fixture_hook "printf '%s\\n' '$response'"
    assert_pair_rejects_allow
}
