#!/usr/bin/env bash
# Test runs share uv package artifacts, not installed tools or session data.
# shellcheck source=bin/lib/managed-uv.sh
source "${BASH_SOURCE[0]%/*}/../../bin/lib/managed-uv.sh"

PACKAGE_CLI=(uvx -q agent-session-analytics==0.2.1)

# package_non_shim_binary <name> — print the first absolute PATH match that is
# not a mise shim. A shim run from the caller's directory could select a
# project tool or install one.
package_non_shim_binary() {
    local candidate
    while IFS= read -r candidate; do
        if [[ "$candidate" == /* && "$candidate" != */shims/* ]]; then
            printf '%s\n' "$candidate"
            return
        fi
    done < <(type -a -P "$1")
    return 1
}

package_duckdb_binary() {
    package_non_shim_binary duckdb ||
        (cd / && MISE_OFFLINE=1 MISE_AUTO_INSTALL=0 mise which duckdb)
}

# Resolve uv or uvx. CI installs uv with setup-uv and has no mise config, so
# a test host falls back to a non-shim PATH lookup there.
package_resolve_tool() {
    if managed_mise_config_present; then
        managed_uv_binary "$1"
    else
        package_non_shim_binary "$1"
    fi
}

# Call before setup_test_env replaces HOME, XDG and mise settings. The
# exports let one setup_file call serve every test in a suite.
package_resolve_tools() {
    PACKAGE_UV="$(package_resolve_tool uv)" || return
    PACKAGE_UVX="$(package_resolve_tool uvx)" || return
    PACKAGE_DUCKDB="$(package_duckdb_binary)" || return
    PACKAGE_ARTIFACT_CACHE="$(
        unset UV_CONFIG_FILE UV_PROJECT UV_WORKING_DIR
        # Honor UV_NO_CACHE: uv returns a temporary path instead of the caller's cache.
        UV_NO_CONFIG=1 "$PACKAGE_UV" cache dir
    )" || return
    export PACKAGE_UV PACKAGE_UVX PACKAGE_DUCKDB PACKAGE_ARTIFACT_CACHE
}

package_uv_env() {
    local root="$1"
    export UV_CACHE_DIR="$root/cache" UV_TOOL_DIR="$root/tools" UV_TOOL_BIN_DIR="$root/bin"
    export UV_PYTHON_INSTALL_DIR="$root/python" UV_PYTHON_BIN_DIR="$root/python-bin"
    export UV_LINK_MODE=copy UV_ISOLATED=0 UV_NO_CONFIG=1 UV_NO_ENV_FILE=1
    unset UV_CONFIG_FILE UV_ENV_FILE UV_PROJECT UV_WORKING_DIR
}

package_home_env() {
    local home="$1"
    export HOME="$home" XDG_CACHE_HOME="$home/.cache"
    export XDG_CONFIG_HOME="$home/.config" XDG_DATA_HOME="$home/.local/share"
    export XDG_STATE_HOME="$home/.local/state"
    export CLAUDE_CONFIG_DIR="$home/.claude" CODEX_HOME="$home/.codex" CURSOR_HOME="$home/.cursor"
    unset SESSIONS_DB SESSIONS_DUCKDB_MEMORY_LIMIT
}

package_install() (
    local root="$1" requirement="${PACKAGE_CLI[2]}"
    package_uv_env "$root"
    package_home_env "$root/home"
    mkdir -p "$HOME" || return

    # Only installation reads or adds package artifacts in the caller's cache.
    # Copy files out of that cache into this run's tool environment.
    (
        export UV_CACHE_DIR="$PACKAGE_ARTIFACT_CACHE"
        if [[ ${UV_OFFLINE:-} == 1 || ${UV_OFFLINE:-} == true ]]; then
            "$PACKAGE_UV" tool install -q "$requirement"
        else
            UV_OFFLINE=1 "$PACKAGE_UV" tool install -q "$requirement" 2>/dev/null ||
                "$PACKAGE_UV" tool install -q "$requirement"
        fi
    ) || return

    UV_OFFLINE=1 "$PACKAGE_UVX" -q "$requirement" --help >/dev/null
)

package_claim_lock() (set -C; : >"$1")

# Warm one installed tool per run; parallel jobs wait on an exclusive lock.
package_warm_cache() {
    local root="${BATS_RUN_TMPDIR:?package tests need a bats run directory}/session-analytics-uv"
    local lock="$root.lock" waited=0
    until [[ -f "$root/warm" ]]; do
        if package_claim_lock "$lock" 2>/dev/null; then
            if [[ -f "$root/warm" ]] || package_install "$root"; then
                : >"$root/warm"
            fi
            rm -f -- "$lock"
            [[ -f "$root/warm" ]] || return 1
        else
            sleep 1
            ((++waited < 600)) || return 1
        fi
    done
    package_uv_env "$root"
    export UV_OFFLINE=1
}

package_fixture_env() {
    export PATH="${PACKAGE_UVX%/*}:${PACKAGE_DUCKDB%/*}:$PATH"
    package_warm_cache || return
    package_home_env "$TEST_HOME"
    mkdir -p "$CLAUDE_CONFIG_DIR/projects/proj"
}

package_fixture_ingest() {
    printf '%s\n' \
        '{"type":"assistant","timestamp":"2026-05-30T10:00:00Z","sessionId":"c-1","cwd":"/work/fixture","gitBranch":"main","message":{"content":[{"type":"tool_use","id":"tu-1","name":"Read","input":{"file_path":"README.md"}},{"type":"tool_use","id":"tu-2","name":"Bash","input":{"command":"echo hi"}}]}}' \
        '{"type":"user","timestamp":"2026-05-30T10:00:01Z","sessionId":"c-1","message":{"content":[{"type":"tool_result","tool_use_id":"tu-1","content":"ok","is_error":"false"},{"type":"tool_result","tool_use_id":"tu-2","content":"blocked","is_error":"true"}]}}' \
        > "$CLAUDE_CONFIG_DIR/projects/proj/session.jsonl"
    "${PACKAGE_CLI[@]}" ingest --force
}

package_fixture_db() {
    "${PACKAGE_CLI[@]}" db-path | python3 -c 'import json,sys; print(json.load(sys.stdin)["path"])'
}
