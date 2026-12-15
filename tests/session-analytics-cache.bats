#!/usr/bin/env bats
load lib/session-analytics-package

@test "cache warmer rejects a cold offline cache and retries after failure" {
    export BATS_RUN_TMPDIR="$BATS_TEST_TMPDIR/cold"
    export UV_CACHE_DIR="$BATS_TEST_TMPDIR/empty"
    export UV_DEFAULT_INDEX="file://$BATS_TEST_TMPDIR/index" UV_OFFLINE=1
    command mkdir -p "$BATS_RUN_TMPDIR" "$UV_CACHE_DIR"
    package_resolve_tools
    run package_warm_cache
    [ "$status" -ne 0 ]
    [[ "$output" == *agent-session-analytics* ]]
    [ ! -e "$BATS_RUN_TMPDIR/session-analytics-uv/warm" ]
    [ ! -e "$BATS_RUN_TMPDIR/session-analytics-uv.lock" ]

    python3 "$BATS_TEST_DIRNAME/lib/session_analytics_fixture_wheel.py" "$BATS_TEST_TMPDIR/index" 0.2.1
    run package_warm_cache
    [ "$status" -eq 0 ]
    [ -f "$BATS_RUN_TMPDIR/session-analytics-uv/warm" ]
    [ ! -e "$BATS_RUN_TMPDIR/session-analytics-uv.lock" ]
}

@test "cache consumers use the exact supported package version" {
    [ "${PACKAGE_CLI[*]}" = "uvx -q agent-session-analytics==0.2.1" ]
}

@test "duckdb lookup skips a mise shim that precedes a real binary" {
    local bin="$BATS_TEST_TMPDIR"
    mkdir -p "$bin/shims" "$bin/real"
    printf '#!/bin/sh\nexit 1\n' > "$bin/shims/duckdb"
    printf '#!/bin/sh\nexit 1\n' > "$bin/shims/mise"
    printf '#!/bin/sh\nexit 0\n' > "$bin/real/duckdb"
    chmod +x "$bin/shims/duckdb" "$bin/shims/mise" "$bin/real/duckdb"
    PATH="$bin/shims:$bin/real:$PATH" run package_duckdb_binary
    [ "$status" -eq 0 ]
    [ "$output" = "$bin/real/duckdb" ]
}

@test "without a mise config, uv lookup skips a shim that precedes a real binary" {
    local bin="$BATS_TEST_TMPDIR"
    mkdir -p "$bin/shims" "$bin/real"
    printf '#!/bin/sh\nexit 1\n' > "$bin/shims/uv"
    printf '#!/bin/sh\nexit 0\n' > "$bin/real/uv"
    chmod +x "$bin/shims/uv" "$bin/real/uv"
    MISE_CONFIG_DIR="$bin/absent" PATH="$bin/shims:$bin/real:$PATH" run package_resolve_tool uv
    [ "$status" -eq 0 ]
    [ "$output" = "$bin/real/uv" ]
}

@test "cache warmer rechecks a marker published before lock acquisition" {
    export BATS_RUN_TMPDIR="$BATS_TEST_TMPDIR/race"
    command mkdir -p "$BATS_RUN_TMPDIR"
    # Simulate another caller publishing its marker before this caller acquires the lock.
    package_claim_lock() {
        mkdir -p "$BATS_RUN_TMPDIR/session-analytics-uv"
        touch "$1" "$BATS_RUN_TMPDIR/session-analytics-uv/warm"
    }
    package_install() { touch "$BATS_TEST_TMPDIR/called"; }
    run package_warm_cache
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/called" ]
    [ ! -e "$BATS_RUN_TMPDIR/session-analytics-uv.lock" ]
}

@test "separate runs install disposable tools from the same uv cache" {
    local scratch="$BATS_TEST_TMPDIR" original_home="$HOME" suite version=0.2.1 module
    export UV_CACHE_DIR="$scratch/artifacts"
    export UV_DEFAULT_INDEX="file://$scratch/index" UV_OFFLINE=0
    python3 "$BATS_TEST_DIRNAME/lib/session_analytics_fixture_wheel.py" "$scratch/index" "$version"
    package_resolve_tools
    [ "$PACKAGE_ARTIFACT_CACHE" = "$UV_CACHE_DIR" ]

    for suite in first second changed; do
        export BATS_RUN_TMPDIR="$scratch/$suite"
        export TEST_HOME="$BATS_RUN_TMPDIR/consumer"
        mkdir -p "$BATS_RUN_TMPDIR"
        (
            if [[ "$suite" == changed ]]; then
                version=0.2.2
                PACKAGE_CLI[2]="agent-session-analytics==$version"
                python3 "$BATS_TEST_DIRNAME/lib/session_analytics_fixture_wheel.py" "$scratch/index" "$version"
            fi
            package_fixture_env
            [ "$UV_OFFLINE" = 1 ]
            [ "$UV_CACHE_DIR" != "$scratch/artifacts" ]
            [ "$XDG_CACHE_HOME" = "$TEST_HOME/.cache" ]
            run "${PACKAGE_CLI[@]}"
            [ "$status" -eq 0 ]
            [ "$output" = "$version $TEST_HOME $BATS_RUN_TMPDIR/session-analytics-uv/tools/agent-session-analytics 1" ]
            if [[ "$suite" == first ]]; then
                # Editing an installed module must not edit the cached wheel.
                for module in "$UV_TOOL_DIR"/agent-session-analytics/lib/python*/site-packages/analytics_fixture.py; do
                    printf 'raise RuntimeError("modified in the first run")\n' > "$module"
                done
            fi
        )
        [ "$HOME" = "$original_home" ]
        export UV_OFFLINE=1
    done
    [ -d "$scratch/artifacts" ]
}

@test "concurrent callers run the pinned tool warmup only once" {
    local first second
    export BATS_RUN_TMPDIR="$BATS_TEST_TMPDIR/concurrent"
    export UV_CACHE_DIR="$BATS_TEST_TMPDIR/artifacts"
    export UV_DEFAULT_INDEX="file://$BATS_TEST_TMPDIR/index" UV_OFFLINE=1
    mkdir -p "$BATS_RUN_TMPDIR"
    python3 "$BATS_TEST_DIRNAME/lib/session_analytics_fixture_wheel.py" "$BATS_TEST_TMPDIR/index" 0.2.1
    package_resolve_tools

    package_warm_cache & first=$!
    package_warm_cache & second=$!
    wait "$first"
    wait "$second"

    [ "$(< "$BATS_RUN_TMPDIR/session-analytics-uv/home/warmups")" = warm ]
    [ ! -e "$BATS_RUN_TMPDIR/session-analytics-uv.lock" ]
}

@test "cache detection uses the caller XDG cache if UV_CACHE_DIR is unset" {
    unset UV_CACHE_DIR
    export XDG_CACHE_HOME="$BATS_TEST_TMPDIR/caller-cache"
    package_resolve_tools
    [ "$PACKAGE_ARTIFACT_CACHE" = "$XDG_CACHE_HOME/uv" ]
}

@test "UV_NO_CACHE keeps the caller's persistent cache out of the warmup" {
    export BATS_RUN_TMPDIR="$BATS_TEST_TMPDIR/no-cache"
    export UV_CACHE_DIR="$BATS_TEST_TMPDIR/durable" UV_NO_CACHE=1
    export UV_DEFAULT_INDEX="file://$BATS_TEST_TMPDIR/index" UV_OFFLINE=1
    mkdir -p "$BATS_RUN_TMPDIR"
    python3 "$BATS_TEST_DIRNAME/lib/session_analytics_fixture_wheel.py" "$BATS_TEST_TMPDIR/index" 0.2.1
    package_resolve_tools
    [ "$PACKAGE_ARTIFACT_CACHE" != "$UV_CACHE_DIR" ]
    package_warm_cache
    [ ! -e "$BATS_TEST_TMPDIR/durable" ]
}
