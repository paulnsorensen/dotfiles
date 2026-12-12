#!/usr/bin/env bats
# Exercise the same supervisor as bin/heavy-run, with a private lock for each test.
load test_helper
bats_require_minimum_version 1.5.0

setup() {
    setup_test_env
    lock="$TEST_HOME/slot"
    runner=(/usr/bin/python3 -I "$REAL_DOTFILES_DIR/scripts/heavy-run.py" "$lock" --)
    hook="$REAL_DOTFILES_DIR/agents/hooks/heavy-run.sh"
    mkdir -p "$TEST_HOME/bin"
    printf '%s\n' '#!/bin/sh' "echo crabbot" >"$TEST_HOME/bin/uname"
    chmod +x "$TEST_HOME/bin/uname"
    export PATH="$TEST_HOME/bin:$PATH"
}

teardown() { teardown_test_env; }

@test "heavy-run requires an argv after -- and is executable from bin" {
    run "$REAL_DOTFILES_DIR/bin/heavy-run" --
    [ "$status" -eq 2 ]
    [[ "$output" == *"heavy-run --"* ]]
}

@test "independent jobs wait, then run in order across directories" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    mkfifo "$TEST_HOME/events" "$TEST_HOME/go"
    exec 8<>"$TEST_HOME/events" 9<>"$TEST_HOME/go"
    timeout 8 "${runner[@]}" bash -c 'echo inside; read -r _; echo finished' <&9 >&8 &
    local first=$!
    read -r -t 4 -u 8 line
    [ "$line" = inside ]
    cd "$TEST_HOME"
    HEAVY_RUN_ACTIVE=1 timeout 8 "${runner[@]}" echo second >&8 2>&1 &
    local second=$!
    read -r -t 4 -u 8 line
    [[ $line == *waiting* ]]
    echo go >&9
    wait "$first"
    wait "$second"
    read -r -t 4 -u 8 line
    [ "$line" = finished ]
    read -r -t 4 -u 8 line
    [ "$line" = second ]
}

@test "nested jobs reuse the ancestor lock even after env -i and preserve argv and status" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    run timeout 5 "${runner[@]}" bash -c 'env -i "$@"; exit $?' _ \
        "${runner[@]}" sh -c 'printf "%s" "$1"; exit 23' _ 'two words; false'
    [ "$status" -eq 23 ]
    [ "$output" = 'two words; false' ]
    run "${runner[@]}" true
    [ "$status" -eq 0 ]
}

@test "cancellation reaches the job and releases its slot" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    mkfifo "$TEST_HOME/events" "$TEST_HOME/go"
    exec 8<>"$TEST_HOME/events" 9<>"$TEST_HOME/go"
    "${runner[@]}" bash -c 'trap "exit 42" TERM; echo ready; read -r -t 5 _' <&9 >&8 &
    local supervisor=$!
    read -r -t 4 -u 8 line
    [ "$line" = ready ]
    kill -TERM "$supervisor"
    local rc=0
    wait "$supervisor" || rc=$?
    [ "$rc" -eq 42 ]
    run timeout 3 "${runner[@]}" true
    [ "$status" -eq 0 ]
}

@test "launcher distinguishes missing commands from admission failures" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    run -127 "${runner[@]}" "$TEST_HOME/missing-command"
    [[ "$output" == *missing-command* ]]
}

@test "an unsafe lock never runs the command" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    ln -s "$TEST_HOME/target" "$lock"
    run "${runner[@]}" touch "$TEST_HOME/ran"
    [ "$status" -eq 125 ]
    [[ ! -e "$TEST_HOME/ran" && ! -e "$TEST_HOME/target" ]]
}

event() {
    jq -nc --arg cmd "$1" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$cmd}}'
}

@test "both configured Bash hooks deny raw wheel builds and leave admitted commands alone" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local registry="$REAL_DOTFILES_DIR/agents/hooks/registry.yaml"
    local harness cmd asset
    for harness in claude codex; do
        local root="$HOME/.$harness"
        mkdir -p "$root/hooks"
        yq -e ".hooks.heavy-run.harnesses | contains([\"$harness\"])" "$registry"
        cp "$REAL_DOTFILES_DIR/$(yq -r '.hooks.heavy-run.script' "$registry")" "$root/hooks/"
        while read -r asset; do
            mkdir -p "$root/$(dirname "${asset#agents/}")"
            cp "$REAL_DOTFILES_DIR/$asset" "$root/${asset#agents/}"
        done < <(yq -r '.hooks.heavy-run.shared_assets[]' "$registry")
        if [[ $harness = codex ]]; then
            config=$(_cz_codex_hooks_json "$registry" "$root/hooks")
        else
            config=$(CHEZMOI_SOURCE_DIR="$REAL_DOTFILES_DIR/chezmoi" \
                CLAUDE_DEVBOX_HOOKS="$TEST_HOME/absent" \
                sh "$REAL_DOTFILES_DIR/chezmoi/dot_claude/modify_settings.json" </dev/null)
        fi
        cmd=$(jq -er '.hooks.PreToolUse[]? | select(.matcher == "Bash") | .hooks[]?.command |
            select(contains("/heavy-run.sh"))' <<<"$config")
        run bash -c "$cmd" <<<"$(event 'uv sync --frozen')"
        [ "$status" -eq 0 ]
        [ -n "$output" ]
        jq -e '.hookSpecificOutput | .hookEventName == "PreToolUse" and .permissionDecision == "deny"
            and (.permissionDecisionReason | contains("heavy-run --"))' <<<"$output"
        run bash -c "$cmd" <<<"$(event 'heavy-run -- uv sync --frozen')"
        [ "$status" -eq 0 ]
        [ -z "$output" ]
    done
}

@test "raw builds and tests cannot borrow a different segment's admission" {
    local cmd
    for cmd in 'just check' 'env A=b eatmydata just check --all' 'cargo +nightly build' \
        'cargo test' 'cargo check' 'cargo nextest run' 'cd repo && /usr/bin/pytest -n auto' \
        'uv run pytest' 'python3 -m unittest' 'bats --jobs 24 tests' 'node --test' \
        'npm test' 'go test ./...' 'cmake --build out' 'ninja -C out' 'make -j24' \
        'clang -c fixture.c' 'sccache c++ -c fixture.cc' 'dots test' \
        'just test-python -n auto' 'bash tests/run-tests.sh' 'uv run --no-sync pytest' \
        'python3 -m pip install .' 'npm run test:unit' 'rustc lib.rs' \
        'bash -lc "cargo build"' 'heavy-run -- just check && cargo test' \
        'echo heavy-run | cargo build' 'heavy-run -- git reset --hard'; do
        run "$hook" <<<"$(event "$cmd")"
        [ "$status" -eq 0 ]
        [ -n "$output" ] || { echo "no decision: $cmd"; return 1; }
        jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$output" || {
            echo "not denied: $cmd"; return 1
        }
    done
}

@test "admitted jobs, inspection, other hosts and unrelated tools get no permission override" {
    local cmd
    for cmd in 'just --list' 'just check --plan' 'cargo metadata' 'cargo fmt' \
        'just --show check' 'cargo help test' 'uv run --no-sync ruff check' \
        'uv run --no-sync python report.py' 'pytest --version' \
        'cmake --version' 'command -v pytest' 'echo "cargo test"' 'duckdb -readonly fixture' \
        'env A=b heavy-run -- eatmydata just check' 'heavy-run -- cargo build | tee log'; do
        run "$hook" <<<"$(event "$cmd")"
        [ "$status" -eq 0 ]
        [ -z "$output" ]
    done
    printf '%s\n' '#!/bin/sh' "echo other" >"$TEST_HOME/bin/uname"
    run "$hook" <<<"$(event 'just check')"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    printf '%s\n' '#!/bin/sh' "echo crabbot" >"$TEST_HOME/bin/uname"
    run "$hook" <<<'{"tool_name":"Read","tool_input":{"command":"just check"}}'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}
