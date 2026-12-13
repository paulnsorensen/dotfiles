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

@test "bin/heavy-run finds the supervisor and requires an argv after --" {
    run "$REAL_DOTFILES_DIR/bin/heavy-run" --
    [ "$status" -eq 2 ]
    [[ "$output" == *"heavy-run --"* ]]
}

@test "bin/heavy-run takes the lock owner from the kernel, not from UID in the environment" {
    mkdir -p "$TEST_HOME/checkout/bin" "$TEST_HOME/checkout/scripts"
    cp "$REAL_DOTFILES_DIR/bin/heavy-run" "$TEST_HOME/checkout/bin/"
    # The stub prints the lock path. The test must not open the real lock.
    printf '%s\n' 'import sys' 'print(sys.argv[1])' >"$TEST_HOME/checkout/scripts/heavy-run.py"
    run env UID=4242 "$TEST_HOME/checkout/bin/heavy-run" -- true
    [ "$status" -eq 0 ]
    [ "$output" = "/tmp/dotfiles-heavy-run-$(id -u).lock" ]
}

# The deadlines below only bound a hang. A passing run does not wait for them.
@test "independent jobs wait, then run in order across directories" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    mkfifo "$TEST_HOME/events" "$TEST_HOME/go"
    exec 8<>"$TEST_HOME/events" 9<>"$TEST_HOME/go"
    timeout 60 "${runner[@]}" bash -c 'echo inside; read -r _; echo finished' <&9 >&8 &
    local first=$!
    read -r -t 15 -u 8 line
    [ "$line" = inside ]
    cd "$TEST_HOME"
    # No code reads HEAVY_RUN_ACTIVE. It proves that a copied flag gives no admission.
    HEAVY_RUN_ACTIVE=1 timeout 60 "${runner[@]}" echo second >&8 2>&1 &
    local second=$!
    read -r -t 15 -u 8 line
    # The wait line names the job that holds the slot.
    [[ $line == *waiting*"bash -c echo inside"* ]]
    echo go >&9
    wait "$first"
    wait "$second"
    read -r -t 15 -u 8 line
    [ "$line" = finished ]
    read -r -t 15 -u 8 line
    [ "$line" = second ]
}

@test "nested jobs reuse the ancestor lock even after env -i and preserve argv and status" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    run timeout 30 "${runner[@]}" bash -c 'env -i "$@"; exit $?' _ \
        "${runner[@]}" sh -c 'printf "%s" "$1"; exit 23' _ 'two words; false'
    [ "$status" -eq 23 ]
    [ "$output" = 'two words; false' ]
    run "${runner[@]}" true
    [ "$status" -eq 0 ]
    # Python ignores SIGPIPE. A nested job must get the default action back,
    # or a closed pipe gives it an error in place of a quiet stop.
    run timeout 30 "${runner[@]}" "${runner[@]}" \
        bash -c 'yes | head -n 1 >/dev/null; echo "${PIPESTATUS[0]}"'
    [ "$output" = 141 ]
}

@test "a parent that exits during the ancestry walk is not an ancestor" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    run /usr/bin/python3 -I - "$REAL_DOTFILES_DIR/scripts/heavy-run.py" <<'PY'
import importlib.util
import os
import subprocess
import sys

spec = importlib.util.spec_from_file_location("heavy_run", sys.argv[1])
supervisor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(supervisor)
gone = subprocess.Popen(["true"])
gone.wait()
os.getppid = lambda: gone.pid
print(supervisor.is_ancestor(os.getpid()))
PY
    [ "$status" -eq 0 ]
    [ "$output" = False ]
}

@test "cancellation reaches the job and releases its slot" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    mkfifo "$TEST_HOME/events" "$TEST_HOME/go"
    exec 8<>"$TEST_HOME/events" 9<>"$TEST_HOME/go"
    "${runner[@]}" bash -c 'trap "exit 42" TERM; echo ready; read -r -t 30 _' <&9 >&8 &
    local supervisor=$!
    read -r -t 15 -u 8 line
    [ "$line" = ready ]
    kill -TERM "$supervisor"
    local rc=0
    wait "$supervisor" || rc=$?
    [ "$rc" -eq 42 ]
    run timeout 15 "${runner[@]}" true
    [ "$status" -eq 0 ]
}

@test "a killed supervisor takes its job down" {
    [[ $OSTYPE == linux* ]] || skip "Linux supervisor"
    mkfifo "$TEST_HOME/events"
    exec 8<>"$TEST_HOME/events"
    "${runner[@]}" bash -c 'echo $$; exec sleep 60' >&8 &
    local supervisor=$! job tries=0
    read -r -t 15 -u 8 job || { kill -KILL "$supervisor"; return 1; }
    kill -KILL "$supervisor"
    wait "$supervisor" || true
    # A killed supervisor forwards nothing, and the kernel releases its lock.
    while kill -0 "$job" 2>/dev/null; do
        if (( ++tries > 150 )); then
            kill -KILL "$job"
            echo "job $job survived its supervisor"
            return 1
        fi
        sleep 0.1
    done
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
        'echo heavy-run | cargo build' 'heavy-run -- git reset --hard' \
        'for crate in a b; do cargo test; done' 'if true; then cargo build; fi' \
        '{ cargo test; }' '! cargo test' 'while ! bats tests; do sleep 1; done' \
        'uv run --no-sync -- pytest' 'uv run --no-sync --directory sub pytest' \
        "heavy-run -- bash -c 'cat notes.md && ./run-tests.sh'" \
        "heavy-run -- bash -c 'sed -i s/a/b/ notes.md' tests/check-affected.sh" \
        "heavy-run -- sh -c 'echo hi > notes.md; ./check-affected.sh'" \
        'heavy-run -- bash -s tests/run-tests.sh' \
        'heavy-run -- bash /dev/stdin tests/run-tests.sh' \
        'bash -oe pipefail tests/run-tests.sh'; do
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
        'env A=b heavy-run -- eatmydata just check' 'heavy-run -- cargo build | tee log' \
        'for crate in a b; do heavy-run -- cargo test; done' 'go help test' \
        'heavy-run -- bash tests/run-tests.sh' \
        'heavy-run -- bash -eo pipefail tests/run-tests.sh' \
        'heavy-run -- bash -oe pipefail tests/run-tests.sh' \
        'heavy-run -- uv run --no-sync --directory sub pytest'; do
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

@test "the hook allows when its logic file or node is absent" {
    mkdir -p "$TEST_HOME/partial/hooks" "$TEST_HOME/no-node"
    cp "$hook" "$TEST_HOME/partial/hooks/"
    run "$TEST_HOME/partial/hooks/heavy-run.sh" <<<"$(event 'just check')"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    # A PATH that holds the crabbot stub and the two tools the bridge needs, but not node.
    ln -s "$(command -v bash)" "$(command -v dirname)" "$TEST_HOME/bin/uname" "$TEST_HOME/no-node/"
    run env PATH="$TEST_HOME/no-node" "$hook" <<<"$(event 'just check')"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}
