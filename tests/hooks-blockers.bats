#!/usr/bin/env bats
# shellcheck disable=SC2016
# Tests for JavaScript Claude Code hooks (PreToolUse).
# Coverage: worktree-guard.js (PreToolUse), hook-runner.js protocol bridge.

load test_helper

HOOKS_DIR="$REAL_DOTFILES_DIR/claude/hooks"

# Run a hook with an event object (for hooks that use event.cwd)
run_hook_event() {
    local hook="$1" tool="$2" input="$3" cwd="$4"
    run node -e "
        const h = require('$hook');
        const hook = h.hooks[0];
        const toolInput = JSON.parse(process.argv[1]);
        const event = JSON.parse(process.argv[2]);
        const matched = hook.matcher('$tool', toolInput, event);
        if (!matched) { console.log('allowed'); process.exit(0); }
        (async () => {
            let r = await hook.handler('$tool', toolInput, event);
            if (r == null) { console.log('allowed'); return; }
            console.log('blocked: ' + (r.result || 'no reason'));
        })();
    " "$input" "{\"cwd\":\"$cwd\"}"
}

# Run a hook through hook-runner.js (tests the full stdin/stdout protocol)
run_via_runner() {
    local hook_file="$1" tool="$2" input="$3" cwd="${4:-}"
    local json="{\"tool_name\":\"$tool\",\"tool_input\":$input"
    if [[ -n "$cwd" ]]; then
        json="${json},\"cwd\":\"$cwd\""
    fi
    json="${json}}"
    run bash -c "echo '$json' | node '$HOOKS_DIR/hook-runner.js' '$hook_file'"
}

setup() {
    setup_test_env
}

teardown() {
    teardown_sibling_worktrees
    teardown_test_env
}

# ── hook-runner.js protocol bridge ─────────────────────────────────
# Exercised through worktree-guard.js — the guard hook-runner wraps in
# production (settings.json PreToolUse Edit|Write|MultiEdit|tilth_write).

setup_worktree() {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main" || return 1
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main" || return 1
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
}

@test "hook-runner: blocks out-of-worktree write via protocol" {
    setup_worktree
    run_via_runner worktree-guard.js Write '{"file_path":"/wt-guard-outside/x.txt","new_string":"x"}' "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == *'"permissionDecision":"deny"'* ]]
}

@test "hook-runner: allows in-worktree write via protocol" {
    setup_worktree
    run_via_runner worktree-guard.js Write '{"file_path":"inside.txt","new_string":"ok"}' "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ -z "$output" ]]
}

@test "hook-runner: invalid JSON on stdin fails open" {
    run bash -c "echo 'not json' | node '$HOOKS_DIR/hook-runner.js' 'worktree-guard.js' 2>&1"
    [ "$status" -eq 0 ]
    [[ "$output" == *"invalid JSON"* ]]
}

@test "hook-runner: missing hook file fails open with error" {
    run bash -c "echo '{}' | node '$HOOKS_DIR/hook-runner.js' 'nonexistent.js' 2>&1"
    [ "$status" -eq 0 ]
    [[ "$output" == *"failed to load"* ]]
}

@test "hook-runner: missing argument exits with error" {
    run bash -c "echo '{}' | node '$HOOKS_DIR/hook-runner.js' 2>&1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"missing hook file"* ]]
}

@test "hook-runner: non-matching tool passes through" {
    # worktree-guard matches Edit|Write|MultiEdit|tilth_write; Bash is a no-op.
    run_via_runner worktree-guard.js Bash '{"command":"git status"}'
    [ "$status" -eq 0 ]
    [[ -z "$output" ]]
}

@test "hook-runner: output is valid JSON when blocking" {
    setup_worktree
    run_via_runner worktree-guard.js Write '{"file_path":"/wt-guard-outside/shape.txt","new_string":"x"}' "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    echo "$output" | node -e "
        let d = '';
        process.stdin.on('data', c => d += c);
        process.stdin.on('end', () => {
            const o = JSON.parse(d);
            if (!o.hookSpecificOutput) process.exit(1);
            if (o.hookSpecificOutput.hookEventName !== 'PreToolUse') process.exit(1);
            if (!['deny','allow','ask','defer'].includes(o.hookSpecificOutput.permissionDecision)) process.exit(1);
        });
    "
}

# ── worktree-guard.js ────────────────────────────────────────────────
# Note: worktree tests may skip or pass in environments where git worktree
# is unavailable or has restrictions (e.g. sandboxed systems).

@test "worktree-guard: normal repo (not worktree) is allowed" {
    mkdir -p "$TEST_HOME/repo"
    (
        cd "$TEST_HOME/repo"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
    ) 2>/dev/null
    run_hook_event "$HOOKS_DIR/worktree-guard.js" Write '{"file_path":"test.txt","new_string":"ok"}' "$TEST_HOME/repo"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: CLAUDE_WORKTREE_GUARD=0 disables guard" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # Non-/tmp path: the guard always allows /tmp scratch, so a /tmp target
    # would be allowed regardless of the env var and prove nothing.
    local outside_path="/wt-guard-outside/x.txt"
    CLAUDE_WORKTREE_GUARD=0 run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$outside_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: write inside worktree is allowed" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    run_hook_event "$HOOKS_DIR/worktree-guard.js" Write '{"file_path":"inside.txt","new_string":"ok"}' "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: symlinked cwd allows the worktree, symlinks out of it are blocked" {
    setup_sibling_worktrees
    ln -s "$SIB/wt" "$SIB/wtlink"
    ln -s "$SIB/main" "$SIB/wt/out"
    ln -s "$SIB/main/none.txt" "$SIB/wt/dangle.txt"
    run_hook_event "$HOOKS_DIR/worktree-guard.js" Write '{"file_path":"inside.txt","new_string":"ok"}' "$SIB/wtlink"
    [ "$status" -eq 0 ]
    [[ "$output" == "allowed" ]]
    run_hook_event "$HOOKS_DIR/worktree-guard.js" Write '{"file_path":"out/f.txt","new_string":"x"}' "$SIB/wtlink"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
    run_hook_event "$HOOKS_DIR/worktree-guard.js" Write '{"file_path":"dangle.txt","new_string":"x"}' "$SIB/wtlink"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: tilth_write resolves allowed prefix aliases once per batch" {
    setup_sibling_worktrees
    mkdir -p "$SIB/wt/inside"
    ln -s "$SIB/other-wt" "$SIB/allow"
    CLAUDE_WORKTREE_GUARD_ALLOW="$SIB/allow" run node -e '
        const fs = require("fs");
        const [hookPath, cwd, alias, destination] = process.argv.slice(1);
        const { matcher } = require(hookPath).hooks[0];
        const realpath = fs.realpathSync;
        let rootCalls = 0;
        let aliasCalls = 0;
        fs.realpathSync = (target, ...args) => {
            if (target === cwd) rootCalls++;
            if (target === alias) aliasCalls++;
            return realpath(target, ...args);
        };
        const match = (dir) => matcher("mcp__tilth__tilth_write", {
            edits: [{ path: dir + "/new-a.md" }, { path: dir + "/new-b.md" }],
        }, { cwd });
        console.log("direct", match(cwd + "/inside"), rootCalls, aliasCalls);
        console.log("alias", match(destination), aliasCalls);
        console.log("next batch", match(destination), aliasCalls);
    ' "$HOOKS_DIR/worktree-guard.js" "$SIB/wt" "$SIB/allow" "$SIB/other-wt"
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" == "direct false 0 0" ]]
    [[ "${lines[1]}" == "alias false 1" ]]
    [[ "${lines[2]}" == "next batch false 2" ]]
}

@test "worktree-guard: write to sibling/main path outside worktree is blocked" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # Non-/tmp path: /tmp is always-allowed scratch, so a /tmp target would mask
    # the block. The file need not exist — the matcher only classifies the path.
    local main_path="/wt-guard-outside/sneaky.txt"
    run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$main_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: Claude side-session notes are writable, other app files are not" {
    setup_sibling_worktrees
    local hook="$HOOKS_DIR/worktree-guard.js"
    local app="$SIB/home/Library/Application Support/Claude"
    local notes="$app/side-session-notes/local_1"
    mkdir -p "$notes"
    ln -s "$app" "$notes/out"
    ln -s "$app/settings.json" "$notes/dangle.json"

    HOME="$SIB/home" run_hook_event "$hook" Write "{\"file_path\":\"$notes/plan.md\",\"new_string\":\"x\"}" "$SIB/wt"
    [ "$status" -eq 0 ]
    [[ "$output" == "allowed" ]]
    HOME="$SIB/home" run_hook_event "$hook" Write "{\"file_path\":\"$app/settings.json\",\"new_string\":\"x\"}" "$SIB/wt"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
    [[ "$output" == *'- ~/Library/Application Support/Claude/side-session-notes/'* ]]
    HOME="$SIB/home" run_hook_event "$hook" Write "{\"file_path\":\"$notes/out/settings.json\",\"new_string\":\"x\"}" "$SIB/wt"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]

    HOME="$SIB/home" run_hook_event "$hook" mcp__tilth__tilth_write \
        "{\"cwd\":\"$SIB/wt\",\"edits\":[{\"path\":\"$notes/plan.md\",\"ops\":[{\"op\":\"create_file\",\"content\":\"x\"}]}]}" \
        "$SIB/wt"
    [ "$status" -eq 0 ]
    [[ "$output" == "allowed" ]]
    HOME="$SIB/home" run_hook_event "$hook" mcp__tilth__tilth_write \
        "{\"cwd\":\"$SIB/wt\",\"edits\":[{\"path\":\"$app/settings.json\",\"ops\":[{\"op\":\"create_file\",\"content\":\"x\"}]}]}" \
        "$SIB/wt"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
    HOME="$SIB/home" run_hook_event "$hook" mcp__tilth__tilth_write \
        "{\"cwd\":\"$SIB/wt\",\"edits\":[{\"path\":\"$notes/dangle.json\",\"ops\":[{\"op\":\"create_file\",\"content\":\"x\"}]}]}" \
        "$SIB/wt"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
}
@test "worktree-guard: write to .cheese path outside worktree is allowed" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # Non-/tmp .cheese path: proves the .cheese allow-rule specifically (a /tmp
    # path would be allowed via the scratch rule, masking the .cheese logic).
    local cheese_path="/wt-guard-outside/.cheese/spec.md"
    run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$cheese_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: tilth_write batch with one outside file is blocked" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    local outside_path="/wt-guard-outside/bad.txt"  # non-/tmp so the block is real
    run_hook_event "$HOOKS_DIR/worktree-guard.js" mcp__tilth__tilth_write \
        "{\"files\":[{\"path\":\"inside.txt\",\"content\":\"ok\"},{\"path\":\"$outside_path\",\"content\":\"bad\"}]}" \
        "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: current tilth_write edits batch with outside file is blocked" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    local outside_path="/wt-guard-outside/current-bad.txt"
    run_hook_event "$HOOKS_DIR/worktree-guard.js" mcp__tilth__tilth_write \
        "{\"cwd\":\"$TEST_HOME/wt\",\"edits\":[{\"path\":\"inside.txt\",\"ops\":[{\"op\":\"replace_text\"}]},{\"path\":\"$outside_path\",\"ops\":[{\"op\":\"replace_text\"}]}]}" \
        "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == blocked:* ]]
}

@test "hook-runner: current tilth_write edits batch outside file is denied" {
    setup_worktree
    run_via_runner worktree-guard.js mcp__tilth__tilth_write \
        '{"cwd":"'"$TEST_HOME"'/wt","edits":[{"path":"inside.txt","ops":[{"op":"replace_text","old":"a","new":"b"}]},{"path":"/wt-guard-outside/protocol-bad.txt","ops":[{"op":"replace_text","old":"a","new":"b"}]}]}' \
        "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == *'"permissionDecision":"deny"'* ]]
}

@test "worktree-guard: tilth_write resolves relative paths from tool_input.cwd" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    run_hook_event "$HOOKS_DIR/worktree-guard.js" mcp__tilth__tilth_write \
        "{\"cwd\":\"/wt-guard-request\",\"edits\":[{\"path\":\"inside.txt\",\"ops\":[{\"op\":\"replace_text\"}]}]}" \
        "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: tilth_write move destination outside worktree is blocked" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    run_hook_event "$HOOKS_DIR/worktree-guard.js" mcp__tilth__tilth_write \
        '{"cwd":"'"$TEST_HOME"'/wt","edits":[{"path":"inside.txt","ops":[{"op":"move_file","dest":"/wt-guard-outside/moved.txt"}]}]}' \
        "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: CLAUDE_WORKTREE_GUARD_ALLOW makes outside path allowed" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # Non-/tmp path that is only writable because the prefix is allow-listed.
    local outside_path="/wt-guard-allow/x.txt"
    CLAUDE_WORKTREE_GUARD_ALLOW="/wt-guard-allow" run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$outside_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: write to cheese durable corpus under HOME is allowed" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # Non-/tmp HOME: a /tmp-rooted home would be allowed via the scratch rule,
    # masking the corpus logic. Path need not exist — the matcher classifies it.
    local corpus_path="/wt-guard-home/.local/share/cheese/proj/specs/slug.md"
    HOME="/wt-guard-home" XDG_DATA_HOME="" run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$corpus_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: write to cheese durable corpus under XDG_DATA_HOME is allowed" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # XDG_DATA_HOME overrides ~/.local/share as the corpus root.
    local corpus_path="/wt-guard-xdg/cheese/proj/rfds/slug.md"
    HOME="/wt-guard-home" XDG_DATA_HOME="/wt-guard-xdg" run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$corpus_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: non-cheese sibling under data home is still blocked" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # The carve-out is cheese-only — a sibling app dir must stay blocked.
    local sibling_path="/wt-guard-home/.local/share/other-app/file.txt"
    HOME="/wt-guard-home" XDG_DATA_HOME="" run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$sibling_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: cheese prefix-sneak sibling (cheesecake) is blocked" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # startsWith must match the prefix as a path segment, not a string prefix.
    local sneak_path="/wt-guard-home/.local/share/cheesecake/x.txt"
    HOME="/wt-guard-home" XDG_DATA_HOME="" run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$sneak_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: traversal out of cheese corpus (..) is blocked" {
    mkdir -p "$TEST_HOME/main"
    (
        cd "$TEST_HOME/main"
        GIT_TEMPLATE_DIR="" git init -q 2>/dev/null
        git config user.email "t@e"
        git config user.name "t"
        echo "x" > f.txt && git add f.txt && git commit -qm "x" 2>/dev/null
    ) 2>/dev/null
    cd "$TEST_HOME/main"
    git worktree add ../wt -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    # path.resolve must normalize .. before the prefix check.
    local escape_path="/wt-guard-home/.local/share/cheese/../other-app/x.txt"
    HOME="/wt-guard-home" XDG_DATA_HOME="" run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$escape_path\",\"new_string\":\"x\"}" "$TEST_HOME/wt"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"couldn't create cache file"* ]]; then
        skip "git xcrun permissions (sandbox issue)"
    fi
    [[ "$output" == blocked:* ]]
}

# ── worktree-guard.js: request cwd in a sibling worktree (issue #1396) ──
# The guard always allows /tmp and $TMPDIR, so these fixtures live in the
# gitignored .tmp-tests/ scratch dir inside the checkout. Otherwise every
# target would pass through the scratch rule and the tests would prove nothing.

setup_sibling_worktrees() {
    mkdir -p "$REAL_DOTFILES_DIR/.tmp-tests"
    SIB="$(mktemp -d "$REAL_DOTFILES_DIR/.tmp-tests/wt-guard-XXXXXX")"
    case "$SIB" in /tmp/* | /private/tmp/* | "${TMPDIR:-/nonexistent}"*) skip "scratch dir is under an always-allowed prefix" ;; esac
    local repo
    for repo in main other; do
        mkdir -p "$SIB/$repo"
        (
            cd "$SIB/$repo" || exit 1
            GIT_TEMPLATE_DIR="" git init -q
            git config user.email "t@e"
            git config user.name "t"
            echo "x" > f.txt && git add f.txt && git commit -qm "x"
        ) >/dev/null 2>&1 || skip "git init unavailable"
    done
    git -C "$SIB/main" worktree add -q "$SIB/wt" -b wtbranch 2>/dev/null || skip "git worktree unavailable"
    git -C "$SIB/main" worktree add -q "$SIB/wt2" -b wt2branch 2>/dev/null || skip "git worktree unavailable"
    git -C "$SIB/other" worktree add -q "$SIB/other-wt" -b otherbranch 2>/dev/null || skip "git worktree unavailable"
}

teardown_sibling_worktrees() {
    if [[ -n "${SIB:-}" && "$SIB" == "$REAL_DOTFILES_DIR/.tmp-tests/wt-guard-"* ]]; then
        rm -rf "$SIB"
    fi
}

# tilth_write from session worktree $SIB/wt with request cwd $1 and path $2.
run_tilth_write_from_wt() {
    run_hook_event "$HOOKS_DIR/worktree-guard.js" mcp__tilth__tilth_write \
        "{\"cwd\":\"$1\",\"edits\":[{\"path\":\"$2\",\"ops\":[{\"op\":\"replace_text\"}]}]}" \
        "$SIB/wt"
}

@test "worktree-guard: tilth_write with cwd in a same-repo sibling worktree is allowed" {
    setup_sibling_worktrees
    run_tilth_write_from_wt "$SIB/wt2" "f.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: sibling-worktree absolute path under its own cwd is allowed" {
    setup_sibling_worktrees
    run_tilth_write_from_wt "$SIB/wt2" "$SIB/wt2/new/dir/x.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == "allowed" ]]
}

@test "worktree-guard: tilth_write with cwd in the main checkout is blocked" {
    setup_sibling_worktrees
    run_tilth_write_from_wt "$SIB/main" "f.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: sibling cwd does not allow a path in the main checkout" {
    setup_sibling_worktrees
    run_tilth_write_from_wt "$SIB/wt2" "$SIB/main/f.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: cwd in a worktree of another repository is blocked" {
    setup_sibling_worktrees
    run_tilth_write_from_wt "$SIB/other-wt" "f.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
}

@test "worktree-guard: Write without a request cwd to a sibling worktree is blocked" {
    setup_sibling_worktrees
    run_hook_event "$HOOKS_DIR/worktree-guard.js" Write "{\"file_path\":\"$SIB/wt2/f.txt\",\"new_string\":\"x\"}" "$SIB/wt"
    [ "$status" -eq 0 ]
    [[ "$output" == blocked:* ]]
}
