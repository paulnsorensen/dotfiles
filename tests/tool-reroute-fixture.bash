# Shared fixture for native hook and Codex write-boundary Bats suites.
# Load after test_helper.

HOOK_SH="$REAL_DOTFILES_DIR/agents/hooks/tool-reroute.sh"
HOOK_JS="$REAL_DOTFILES_DIR/agents/lib/tool-reroute.js"
MOD_DIR="$REAL_DOTFILES_DIR/agents/lib/tool-reroute"

setup() {
    setup_test_env
    DEPLOY="$TEST_HOME/.claude"
    mkdir -p "$DEPLOY/hooks" "$DEPLOY/lib/tool-reroute"
    cp "$HOOK_SH" "$DEPLOY/hooks/tool-reroute.sh"
    cp "$HOOK_JS" "$DEPLOY/lib/tool-reroute.js"
    cp "$MOD_DIR"/*.js "$DEPLOY/lib/tool-reroute/"
    cp "$REAL_DOTFILES_DIR/agents/lib/jsonl-log.js" "$DEPLOY/lib/jsonl-log.js"
    chmod +x "$DEPLOY/hooks/tool-reroute.sh"
    export CLAUDE_TOOL_REROUTE_LOG_DIR="$BATS_TEST_TMPDIR/reroute-log"
    # Keep the scratch roots away from the sandbox HOME so denials are testable.
    export TMPDIR="/var/empty/none"
    unset DOTFILES_WRITE_GUARD_ALLOW DOTFILES_TOOL_REROUTE
    REPO="$BATS_TEST_TMPDIR/repo"
    mkdir -p "$REPO"
    git -C "$REPO" init -q
}

teardown() { teardown_test_env; }

# hook <harness> <tool> <tool_input json> [cwd] — raw stdout; status must be 0.
hook() {
    local harness="$1" tool="$2" input="$3" cwd="${4:-$REPO}" json
    json=$(jq -nc --arg t "$tool" --argjson i "$input" --arg w "$cwd" \
        '{tool_name:$t, tool_input:$i, cwd:$w}')
    # shellcheck disable=SC2016  # $1/$2 expand inside the inner bash, by design
    run env DOTFILES_HARNESS="$harness" bash -c 'printf "%s" "$1" | "$2"' bash "$json" "$DEPLOY/hooks/tool-reroute.sh"
    [ "$status" -eq 0 ]
}

decision() { jq -r '.hookSpecificOutput.permissionDecision // empty' <<<"$output"; }
reason()   { jq -r '.hookSpecificOutput.permissionDecisionReason // empty' <<<"$output"; }

tilth_write_input() {
    jq -nc --arg p "$1" '{cwd:"/", edits:[{path:$p, ops:[{op:"create_file", content:"x"}]}]}'
}

export FAKE_HOME="/var/empty/codex-home"
