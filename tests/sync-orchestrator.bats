#!/usr/bin/env bats
# shellcheck disable=SC2012
# Tests for .sync — the main dotfiles sync orchestrator
#
# Unit tests source functions via call-sync-fn helper.
# Integration tests run the full script against a fake dotfiles directory.

load test_helper
bats_require_minimum_version 1.5.0

export SYNC_SCRIPT="$REAL_DOTFILES_DIR/.sync"

setup_file() {
    export MOCK_BIN="$BATS_FILE_TMPDIR/sync-mocks"
    mkdir -p "$MOCK_BIN"

    export OMP_VER="$(sed -n 's/^OMP_PIN="v\{0,1\}\([^"]*\)"$/\1/p' "$REAL_DOTFILES_DIR/packages/sync.sh")"
    [[ -n "$OMP_VER" ]] || { echo "could not derive OMP_VER from packages/sync.sh OMP_PIN" >&2; return 1; }

    # The mock codex version must track the mise manifest pin. A manifest
    # bump without a matching .sync gate bump must fail CI (ref: codex
    # 0.146->0.151 drift, #818).
    export CODEX_VER="$(sed -n 's/^"aqua:openai\/codex"[[:space:]]*=[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' "$REAL_DOTFILES_DIR/chezmoi/dot_config/mise/config.toml")"
    [[ -n "$CODEX_VER" ]] || { echo "could not derive CODEX_VER from chezmoi/dot_config/mise/config.toml codex pin" >&2; return 1; }

    export PI_VER="$(yq -r '.packages[] | select(has("pi")) | .pi.version' "$REAL_DOTFILES_DIR/packages/packages.yaml")"
    [[ -n "$PI_VER" ]] || { echo "could not derive PI_VER from packages/packages.yaml pi pin" >&2; return 1; }

    # Mock git — canned output; clone creates fake TPM dir structure
    cat > "$MOCK_BIN/git" << 'MOCK'
#!/bin/bash
case "$1" in
    rev-parse) echo "abc123" ;;
    branch) echo "main" ;;
    config) exit 0 ;;
    clone)
        target="${@: -1}"
        mkdir -p "$target/bin"
        printf '#!/bin/bash\nexit 0\n' > "$target/bin/install_plugins"
        chmod +x "$target/bin/install_plugins"
        ;;
    *) exit 0 ;;
esac
MOCK
    chmod +x "$MOCK_BIN/git"

    # Mock bootstrap/runtime commands — no-ops. tilth is mocked because .sync
    # runs `tilth install claude-code` under pipefail: a failure of the host
    # binary would abort the sync before it prints its failure summary.
    for cmd in brew prek uv tmux yq omp chezmoi tilth agy; do
        printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN/$cmd"
        chmod +x "$MOCK_BIN/$cmd"
    done
    cat > "$MOCK_BIN/omp" << 'MOCK'
#!/bin/bash
[[ "$1" == "--version" ]] && printf 'omp/%s\n' "$OMP_VER"
MOCK
    chmod +x "$MOCK_BIN/omp"
    cat > "$MOCK_BIN/codex" << 'MOCK'
#!/bin/bash
[[ "$1" == "--version" ]] && printf 'codex-cli %s\n' "$CODEX_VER"
MOCK
    chmod +x "$MOCK_BIN/codex"
    cat > "$MOCK_BIN/pi" << 'MOCK'
#!/bin/bash
[[ "$1" == "--version" ]] && printf '%s\n' "$PI_VER"
exit 0
MOCK
    chmod +x "$MOCK_BIN/pi"

    # Helper script: sources sync functions and calls a named function.
    # Quoted heredoc — no write-time substitution — so $TEST_HOME and
    # $SYNC_SCRIPT resolve from the environment at runtime, letting this
    # master executable be shared (symlinked) across every test.
    cat > "$MOCK_BIN/call-sync-fn" << 'HELPER'
#!/bin/bash
set -euo pipefail
export HOME="$TEST_HOME"
export DOTFILES_STATE_DIR="$TEST_HOME/.local/state/dotfiles"
eval "$(awk '/^########## Main$/{exit} {print}' "$SYNC_SCRIPT")"
[[ "${CALL_SYNC_NO_PIPEFAIL:-}" == 1 ]] && set +o pipefail
if [[ -n "${FAKE_DIR:-}" ]]; then
    dir="$FAKE_DIR"
    cd "$FAKE_DIR"
fi
"$@"
HELPER
    chmod +x "$MOCK_BIN/call-sync-fn"

    # Mock packages/sync.sh — no-op default, symlinked into each test's
    # fake dotfiles tree; tests that override its content rm -f first.
    export FAKE_DOTFILES_MASTER="$BATS_FILE_TMPDIR/sync-fixtures"
    mkdir -p "$FAKE_DOTFILES_MASTER/packages"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES_MASTER/packages/sync.sh"
    chmod +x "$FAKE_DOTFILES_MASTER/packages/sync.sh"
}

setup() {
    setup_test_env
    export MOCK_BIN_MASTER="$BATS_FILE_TMPDIR/sync-mocks"
    export FAKE_DOTFILES_MASTER="$BATS_FILE_TMPDIR/sync-fixtures"
    export MOCK_BIN="$TEST_HOME/bin"
    export FAKE_DOTFILES="$TEST_HOME/dotfiles"
    mkdir -p "$MOCK_BIN" "$FAKE_DOTFILES"

    # Symlink (not copy) the mocks generated once in setup_file(): macOS
    # syspolicyd assesses every NEW executable inode on first exec, so
    # sharing inodes across tests pays that tax once per suite run instead
    # of once per test. Any test that rewrites a mock's content must rm -f
    # the symlink first so it never truncates the shared master.
    local f
    for f in "$MOCK_BIN_MASTER/"*; do
        ln -s "$f" "$MOCK_BIN/$(basename "$f")"
    done

    mkdir -p "$FAKE_DOTFILES/packages"
    ln -s "$FAKE_DOTFILES_MASTER/packages/sync.sh" "$FAKE_DOTFILES/packages/sync.sh"

    # Mock chezmoi/.chezmoidata/{omp,agy}.yaml registries — empty plugin sets
    mkdir -p "$FAKE_DOTFILES/chezmoi/.chezmoidata"
    printf 'omp:\n  plugins: {}\n' > "$FAKE_DOTFILES/chezmoi/.chezmoidata/omp.yaml"
    printf 'agy:\n  plugins: {}\n' > "$FAKE_DOTFILES/chezmoi/.chezmoidata/agy.yaml"
    mkdir -p "$FAKE_DOTFILES/chezmoi/lib"
    ln -s "$REAL_DOTFILES_DIR/chezmoi/lib/agy-plugin-reconcile.sh" \
        "$FAKE_DOTFILES/chezmoi/lib/agy-plugin-reconcile.sh"

    export PATH="$MOCK_BIN:$PATH"
}

teardown() {
    teardown_test_env
}

mock_prek_install() {
    rm -f "$MOCK_BIN/prek"
    export PREK_CALLS_LOG="$TEST_HOME/prek-calls.log"
    cat > "$MOCK_BIN/prek" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$PREK_CALLS_LOG"
case "$MOCK_PREK_MODE:$*" in
    success:install)
        printf 'hooks installed\n'
        exit 0 ;;
    scope:install|retry-fail:install)
        printf 'error: Worktree-scoped hooks require Git 2.54 or later. To install for all worktrees, run `prek install --scope repo`.\n' >&2
        exit 2 ;;
    scope:install\ --scope\ repo)
        printf 'repository hooks installed\n'
        exit 0 ;;
    retry-fail:install\ --scope\ repo)
        printf 'repository install failed\n' >&2
        exit 7 ;;
    unrelated:install)
        printf 'unrelated install error\n' >&2
        exit 3 ;;
esac
exit 99
MOCK
    chmod +x "$MOCK_BIN/prek"
}

@test "prek hook install succeeds without a retry" {
    mock_prek_install
    export MOCK_PREK_MODE=success
    run call-sync-fn install_prek_hooks
    assert_success
    [[ "$output" == *"hooks installed"* ]]
    [[ "$(cat "$PREK_CALLS_LOG")" == "install" ]]
}

@test "prek hook install retries only the worktree scope diagnostic without pipefail" {
    mock_prek_install
    export MOCK_PREK_MODE=scope CALL_SYNC_NO_PIPEFAIL=1
    run call-sync-fn install_prek_hooks
    assert_success
    [[ "$output" == *"Worktree-scoped hooks require Git 2.54 or later"* ]]
    [[ "$output" == *"repository hooks installed"* ]]
    [[ "$(cat "$PREK_CALLS_LOG")" == $'install\ninstall --scope repo' ]]
}

@test "prek hook install propagates a scoped retry failure" {
    mock_prek_install
    export MOCK_PREK_MODE=retry-fail
    run call-sync-fn install_prek_hooks
    [[ "$status" -eq 7 ]]
    [[ "$output" == *"Worktree-scoped hooks require Git 2.54 or later"* ]]
    [[ "$output" == *"repository install failed"* ]]
    [[ "$(cat "$PREK_CALLS_LOG")" == $'install\ninstall --scope repo' ]]
}

@test "prek hook install propagates unrelated failures without retry" {
    mock_prek_install
    export MOCK_PREK_MODE=unrelated
    run call-sync-fn install_prek_hooks
    [[ "$status" -eq 3 ]]
    [[ "$output" == *"unrelated install error"* ]]
    [[ "$(cat "$PREK_CALLS_LOG")" == "install" ]]
}

assert_explicit_provider_package_handoff() {
    local provider="$1" expected="$2" token_file
    cd "$FAKE_DOTFILES" || return
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    mkdir -p "$FAKE_DOTFILES/bin/lib"
    cp "$REAL_DOTFILES_DIR/bin/lib/vault.sh" "$FAKE_DOTFILES/bin/lib/vault.sh"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" <<'MOCK'
#!/bin/bash
printf 'BITWARDEN_DISABLED=%s\n' "${BITWARDEN_DISABLED:-unset}" > "$PACKAGE_HANDOFF_LOG"
MOCK
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    export PACKAGE_HANDOFF_LOG="$HOME/package-handoff.log"

    rm -f "$MOCK_BIN/op" "$MOCK_BIN/bws" "$MOCK_BIN/security"
    case "$provider" in
        onepassword)
            printf 'DOTFILES_VAULT_PROVIDER=onepassword\nDOTFILES_OP_ITEM=op://Employee/dotfiles\n' > "$FAKE_DOTFILES/.env"
            cat > "$MOCK_BIN/op" <<'MOCK'
#!/bin/bash
[[ "$*" == "item get dotfiles --vault Employee --format json" ]]
MOCK
            printf '#!/bin/bash\nexit 1\n' > "$MOCK_BIN/bws"
            ;;
        bitwarden)
            printf 'DOTFILES_VAULT_PROVIDER=bitwarden\nBWS_PROJECT_ID=project-active\n' > "$FAKE_DOTFILES/.env"
            printf '#!/bin/bash\nexit 1\n' > "$MOCK_BIN/op"
            printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN/bws"
            printf '#!/bin/bash\nprintf "test-token\\n"\n' > "$MOCK_BIN/security"
            token_file="${XDG_CONFIG_HOME:-$HOME/.config}/dotfiles/bws-token"
            mkdir -p "${token_file%/*}"
            printf 'test-token\n' > "$token_file"
            chmod 600 "$token_file"
            ;;
    esac
    chmod +x "$MOCK_BIN/op" "$MOCK_BIN/bws"
    [[ ! -e "$MOCK_BIN/security" ]] || chmod +x "$MOCK_BIN/security"

    run bash "$SYNC_SCRIPT"

    assert_success
    run cat "$PACKAGE_HANDOFF_LOG"
    assert_success
    [[ "$output" == "BITWARDEN_DISABLED=$expected" ]]
}


@test "record_sync_time writes timestamp" {
    run call-sync-fn record_sync_time
    assert_success
    assert_file_exists "$TEST_HOME/.local/state/dotfiles/last_sync"
    local ts
    ts=$(cat "$TEST_HOME/.local/state/dotfiles/last_sync")
    [[ "$ts" =~ ^[0-9]+$ ]]
}

# Mock git that reports a fixed 40-hex HEAD, with or without "-C <dir>".
mock_git_head() {
    rm -f "$MOCK_BIN/git"
    cat > "$MOCK_BIN/git" <<'MOCK'
#!/bin/bash
[[ "$1" == "-C" ]] && shift 2
case "$1" in
    rev-parse) echo "0123456789abcdef0123456789abcdef01234567" ;;
    *) exit 0 ;;
esac
MOCK
    chmod +x "$MOCK_BIN/git"
}

@test "sync history appends one line with epoch and 40-hex sha" {
    mock_git_head
    run call-sync-fn record_sync_history
    assert_success
    local log="$TEST_HOME/.local/state/dotfiles/sync-history.log"
    assert_file_exists "$log"
    [[ "$(wc -l < "$log" | tr -d ' ')" == "1" ]]
    [[ "$(cat "$log")" =~ ^[0-9]+\ [0-9a-f]{40}$ ]]
}

@test "sync history repeated calls append and never truncate" {
    mock_git_head
    local log="$TEST_HOME/.local/state/dotfiles/sync-history.log"
    mkdir -p "${log%/*}"
    printf '1 %s\n' "$(printf 'f%.0s' {1..40})" > "$log"
    run call-sync-fn record_sync_history
    assert_success
    run call-sync-fn record_sync_history
    assert_success
    [[ "$(wc -l < "$log" | tr -d ' ')" == "3" ]]
    [[ "$(head -n1 "$log")" == "1 $(printf 'f%.0s' {1..40})" ]]
}

@test "sync history skips with a warning when HEAD is unreadable" {
    rm -f "$MOCK_BIN/git"
    printf '#!/bin/bash\nexit 128\n' > "$MOCK_BIN/git"
    chmod +x "$MOCK_BIN/git"
    run call-sync-fn record_sync_history
    assert_success
    assert_output_contains "skipping sync history entry"
    [[ ! -e "$TEST_HOME/.local/state/dotfiles/sync-history.log" ]]
}

mock_tilth_version() {
    rm -f "$MOCK_BIN/tilth"
    cat > "$MOCK_BIN/tilth" <<MOCK
#!/bin/bash
[[ "\$1" == "--version" ]] && echo "$1"
exit 0
MOCK
    chmod +x "$MOCK_BIN/tilth"
}

@test "tilth history appends the epoch and the build commit of the installed tilth" {
    mock_tilth_version "tilth 0.0.0-experimental+742b612"
    run call-sync-fn record_tilth_history
    assert_success
    run call-sync-fn record_tilth_history
    assert_success
    local log="$TEST_HOME/.local/state/dotfiles/tilth-history.log"
    [[ "$(wc -l < "$log" | tr -d ' ')" == "2" ]]
    [[ "$(head -n1 "$log")" =~ ^[0-9]+\ 742b612$ ]]
}

@test "tilth history records an unknown build when the version names no commit" {
    local version log="$TEST_HOME/.local/state/dotfiles/tilth-history.log"
    for version in "tilth 0.0.0-experimental" "tilth 0.8.4+not-a-sha" ""; do
        mock_tilth_version "$version"
        run call-sync-fn record_tilth_history
        assert_success
        assert_output_contains "recording an unknown tilth build"
    done
    [[ "$(wc -l < "$log" | tr -d ' ')" == "3" ]]
    run grep -cE '^[0-9]+ unknown$' "$log"
    [[ "$output" == "3" ]]
}

@test "tilth history records an unknown build when the version command fails" {
    rm -f "$MOCK_BIN/tilth"
    printf '#!/bin/bash\nexit 127\n' > "$MOCK_BIN/tilth"
    chmod +x "$MOCK_BIN/tilth"
    run call-sync-fn record_tilth_history
    assert_success
    assert_output_contains "recording an unknown tilth build"
    [[ "$(cat "$TEST_HOME/.local/state/dotfiles/tilth-history.log")" =~ ^[0-9]+\ unknown$ ]]
}

@test "tilth history is silent when tilth is not installed" {
    rm -f "$MOCK_BIN/tilth"
    PATH="$MOCK_BIN:/usr/bin:/bin" run call-sync-fn record_tilth_history
    assert_success
    [[ -z "$output" ]]
    [[ ! -e "$TEST_HOME/.local/state/dotfiles/tilth-history.log" ]]
}

@test "direct .sync rejects unsupported arguments without creating state" {
    cd "$FAKE_DOTFILES"
    run bash "$SYNC_SCRIPT" --dry-run
    assert_failure
    assert_output_contains "Unsupported sync argument: --dry-run"
    [ ! -e "$TEST_HOME/.local/state/dotfiles/last_sync" ]
    [ ! -e "$TEST_HOME/.local/state/dotfiles/tilth-history.log" ]
    [ ! -e "$TEST_HOME/.dotfiles.bak" ]
}

@test "direct .sync help leaves state untouched" {
    cd "$FAKE_DOTFILES"
    run bash "$SYNC_SCRIPT" --help
    assert_success
    assert_output_contains "Usage:"
    [ ! -e "$TEST_HOME/.local/state/dotfiles/last_sync" ]
    [ ! -e "$TEST_HOME/.local/state/dotfiles/tilth-history.log" ]
    [ ! -e "$TEST_HOME/.dotfiles.bak" ]
}

@test "tilth history: successful sync run appends one line" {
    mock_git_head
    mock_tilth_version "tilth 0.0.0-experimental+742b612"
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$(cat "$TEST_HOME/.local/state/dotfiles/tilth-history.log")" =~ ^[0-9]+\ 742b612$ ]]
}

@test "tilth history: run with SYNC_FAILURES still appends one line" {
    mock_git_head
    mock_tilth_version "tilth 0.0.0-experimental+742b612"
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$MOCK_BIN/pi"
    cat > "$MOCK_BIN/pi" <<'MOCK'
#!/bin/bash
case "$1" in
    --version) printf '%s\n' "$PI_VER" ;;
    update) exit 1 ;;
esac
MOCK
    chmod +x "$MOCK_BIN/pi"
    run bash "$SYNC_SCRIPT"
    assert_failure
    assert_output_contains "Sync completed with FAILURES in: pi-packages"
    [[ "$(cat "$TEST_HOME/.local/state/dotfiles/tilth-history.log")" =~ ^[0-9]+\ 742b612$ ]]
}

@test "tilth history: a sync that aborts in the package step still appends one line" {
    mock_git_head
    mock_tilth_version "tilth 0.0.0-experimental+742b612"
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    printf '#!/bin/bash\nexit 1\n' > "$FAKE_DOTFILES/packages/sync.sh"
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    run bash "$SYNC_SCRIPT"
    assert_failure
    [[ "$output" != *"Sync completed"* ]]
    [[ "$(cat "$TEST_HOME/.local/state/dotfiles/tilth-history.log")" =~ ^[0-9]+\ 742b612$ ]]
}

@test "sync history: successful sync run appends one line" {
    mock_git_head
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT"
    assert_success
    local log="$TEST_HOME/.local/state/dotfiles/sync-history.log"
    [[ "$(wc -l < "$log" | tr -d ' ')" == "1" ]]
    [[ "$(cat "$log")" =~ ^[0-9]+\ [0-9a-f]{40}$ ]]
    assert_file_exists "$TEST_HOME/.local/state/dotfiles/last_sync"
}

@test "sync history: run with SYNC_FAILURES appends no line" {
    mock_git_head
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$MOCK_BIN/pi"
    cat > "$MOCK_BIN/pi" <<'MOCK'
#!/bin/bash
case "$1" in
    --version) printf '%s\n' "$PI_VER" ;;
    update) exit 1 ;;
esac
MOCK
    chmod +x "$MOCK_BIN/pi"
    run bash "$SYNC_SCRIPT"
    assert_failure
    assert_output_contains "Sync completed with FAILURES in: pi-packages"
    [[ ! -e "$TEST_HOME/.local/state/dotfiles/sync-history.log" ]]
    assert_file_exists "$TEST_HOME/.local/state/dotfiles/last_sync"
}

@test "agy plugin reconcile failure reaches the sync summary" {
    mock_git_head
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$MOCK_BIN/agy"
    cat > "$MOCK_BIN/agy" <<'MOCK'
#!/bin/bash
[[ "$1 $2" == "plugin list" ]] && exit 1
exit 0
MOCK
    chmod +x "$MOCK_BIN/agy"

    run bash "$SYNC_SCRIPT"
    assert_failure
    assert_output_contains "Sync completed with FAILURES in: agy-plugins"
}


@test "Pi package reconcile updates configured extensions" {
    rm -f "$MOCK_BIN/pi"
    export PI_LOG="$TEST_HOME/pi.log"
    cat > "$MOCK_BIN/pi" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$PI_LOG"
MOCK
    chmod +x "$MOCK_BIN/pi"

    run call-sync-fn sync_pi_packages
    assert_success
    [ "$(cat "$PI_LOG")" = "update --extensions" ]
}

@test "Pi package reconcile failure reaches the sync summary" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$MOCK_BIN/pi"
    cat > "$MOCK_BIN/pi" <<'MOCK'
#!/bin/bash
case "$1" in
    --version) printf '%s\n' "$PI_VER" ;;
    update) exit 1 ;;
esac
MOCK
    chmod +x "$MOCK_BIN/pi"

    run bash "$SYNC_SCRIPT"
    assert_failure
    assert_output_contains "Sync completed with FAILURES in: pi-packages"
}

@test "Pi version mismatch fails the harness gate" {
    rm -f "$MOCK_BIN/pi"
    cat > "$MOCK_BIN/pi" <<'MOCK'
#!/bin/bash
[[ "$1" == "--version" ]] && printf '0.85.1\n'
MOCK
    chmod +x "$MOCK_BIN/pi"

    run call-sync-fn verify_harness_versions "after package convergence"
    assert_failure
    assert_output_contains "pi version mismatch after package convergence: expected $PI_VER, got 0.85.1"
}

@test "harness gate passes when every harness matches its installer pin" {
    run call-sync-fn verify_harness_versions "after package convergence"
    assert_success
}

@test "Codex version mismatch names the mise pin" {
    rm -f "$MOCK_BIN/codex"
    cat > "$MOCK_BIN/codex" <<'MOCK'
#!/bin/bash
[[ "$1" == "--version" ]] && printf 'codex-cli 0.0.1\n'
MOCK
    chmod +x "$MOCK_BIN/codex"

    run call-sync-fn verify_harness_versions "after package convergence"
    assert_failure
    assert_output_contains "codex version mismatch after package convergence: expected codex-cli $CODEX_VER, got codex-cli 0.0.1"
}

@test "harness gate follows the pins under HARNESS_PIN_ROOT" {
    local root="$TEST_HOME/pins"
    mkdir -p "$root/packages" "$root/chezmoi/dot_config/mise"
    printf 'OMP_PIN="v%s"\n' "$OMP_VER" > "$root/packages/sync.sh"
    printf '"aqua:openai/codex" = "v%s"\n' "$CODEX_VER" > "$root/chezmoi/dot_config/mise/config.toml"
    printf '  - pi: { source: npm, pkg: "p", version: "9.9.9", flags: [] }\n' > "$root/packages/packages.yaml"

    run bash -c 'source "$1/.sync-lib.sh"; HARNESS_PIN_ROOT="$2" verify_harness_versions "after package convergence"' \
        _ "$REAL_DOTFILES_DIR" "$root"
    assert_failure
    assert_output_contains "expected 9.9.9, got $PI_VER"
}

@test "harness gate fails loudly when a pin cannot be read" {
    local root="$TEST_HOME/nopins"
    mkdir -p "$root"
    run bash -c 'source "$1/.sync-lib.sh"; HARNESS_PIN_ROOT="$2" verify_harness_versions' \
        _ "$REAL_DOTFILES_DIR" "$root"
    assert_failure
    assert_output_contains "cannot read harness pins under $root"
}

@test "report_harness_drift repeats recorded settings drift" {
    local state="$TEST_HOME/.local/state/dotfiles/harness-drift"
    mkdir -p "$state"
    printf 'preserved modelSettings.new-model\n' > "$state/claude-settings"
    : > "$state/omp-config"

    # .sync derives DOTFILES_DIR from the working directory.
    cd "$REAL_DOTFILES_DIR"
    run call-sync-fn report_harness_drift
    assert_success
    assert_output_contains "Unfolded harness settings in claude-settings"
    assert_output_contains "preserved modelSettings.new-model"
    [[ "$output" != *"omp-config"* ]]
}

@test "report_harness_drift is silent without recorded drift" {
    cd "$REAL_DOTFILES_DIR"
    run call-sync-fn report_harness_drift
    assert_success
    [[ -z "$output" ]]
}

@test "full sync run repeats recorded harness settings drift" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    mkdir -p "$FAKE_DOTFILES/chezmoi/lib"
    ln -sf "$REAL_DOTFILES_DIR/chezmoi/lib/drift-gate.sh" "$FAKE_DOTFILES/chezmoi/lib/drift-gate.sh"
    mkdir -p "$TEST_HOME/.local/state/dotfiles/harness-drift"
    printf 'preserved modelSettings.new-model\n' > "$TEST_HOME/.local/state/dotfiles/harness-drift/claude-settings"

    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "Unfolded harness settings in claude-settings (kept or dropped; see below):"
    assert_output_contains "preserved modelSettings.new-model"
}

@test "no args syncs without provisioning daily-user credentials" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    mkdir -p "$FAKE_DOTFILES/bin/lib"
    cp "$REAL_DOTFILES_DIR/bin/lib/vault.sh" "$FAKE_DOTFILES/bin/lib/vault.sh"
    for cmd in op bws; do
        printf '#!/bin/bash\nexit 1\n' > "$MOCK_BIN/$cmd"
        chmod +x "$MOCK_BIN/$cmd"
    done
    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "Sync completed successfully"
}
@test "invalid provider sync removes a stale vault cache before failing" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    printf 'DOTFILES_VAULT_PROVIDER=typo\n' > "$FAKE_DOTFILES/.env"
    mkdir -p "$FAKE_DOTFILES/bin/lib" "$HOME/.cache/dotfiles"
    cp "$REAL_DOTFILES_DIR/bin/lib/vault.sh" "$FAKE_DOTFILES/bin/lib/vault.sh"
    local cache="$HOME/.cache/dotfiles/secrets.env"
    printf '# vault-provider=onepassword\n# vault-source=op://Employee/dotfiles\nFOO_KEY=stale\n' > "$cache"

    run bash "$SYNC_SCRIPT"

    assert_failure
    assert_output_contains "auto, onepassword, or bitwarden"
    [ ! -e "$cache" ]
}


@test "active checkout settings override stale inherited provider without secret reads" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    printf 'DOTFILES_VAULT_PROVIDER=onepassword\nDOTFILES_OP_ITEM=op://Employee/dotfiles\n' > "$FAKE_DOTFILES/.env"
    mkdir -p "$FAKE_DOTFILES/bin/lib"
    cp "$REAL_DOTFILES_DIR/bin/lib/vault.sh" "$FAKE_DOTFILES/bin/lib/vault.sh"
    export OP_LOG="$HOME/op.log"
    export BWS_LOG="$HOME/bws.log"
    rm -f "$MOCK_BIN/op" "$MOCK_BIN/bws"
    cat > "$MOCK_BIN/op" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$OP_LOG"
[[ "$*" == "item get dotfiles --vault Employee --format json" ]]
MOCK
    cat > "$MOCK_BIN/bws" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$BWS_LOG"
exit 65
MOCK
    chmod +x "$MOCK_BIN/op" "$MOCK_BIN/bws"

    export DOTFILES_VAULT_PROVIDER=bitwarden
    export DOTFILES_OP_ITEM=op://Private/dotfiles
    export BWS_PROJECT_ID=project-stale
    run bash "$SYNC_SCRIPT"

    assert_success
    [[ ! -e "$OP_LOG" ]]
    [[ ! -e "$BWS_LOG" ]]
    [[ ! -e "$HOME/materialize-provider" ]]
}

@test "sync exports the onepassword package policy handoff" {
    assert_explicit_provider_package_handoff onepassword true
}

@test "sync exports the bitwarden package policy handoff" {
    assert_explicit_provider_package_handoff bitwarden false
}

@test "dev argument sets DOTFILES_DEV=true" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT" dev
    assert_success
    assert_output_contains "Setting dev=true"
}

@test "refresh argument sets FORCE_PACKAGES=true" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT" refresh
    assert_success
    assert_output_contains "Setting force_packages=true"
}


@test ".git directory is not symlinked" {
    cd "$FAKE_DOTFILES"
    mkdir -p "$FAKE_DOTFILES/.git"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT"
    assert_success
    [[ ! -L "$TEST_HOME/.git" ]]
}

@test "reference directory is not symlinked" {
    cd "$FAKE_DOTFILES"
    mkdir -p "$FAKE_DOTFILES/reference"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT"
    assert_success
    [[ ! -L "$TEST_HOME/.reference" ]]
}

@test "packages directory is not symlinked" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT"
    assert_success
    [[ ! -L "$TEST_HOME/.packages" ]]
}

# cursor stays in the skip list: the ignored cursor/ dir holds leftover
# runtime state, and a whole-dir symlink would leak it back into the repo.
@test "cursor directory is not symlinked into ~/.cursor" {
    cd "$FAKE_DOTFILES"
    mkdir -p "$FAKE_DOTFILES/cursor"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT"
    assert_success
    [[ ! -L "$TEST_HOME/.cursor" ]]
}

@test "regular dotfiles ARE processed as symlinks" {
    cd "$FAKE_DOTFILES"
    echo "alias foo=bar" > "$FAKE_DOTFILES/myaliases"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT"
    assert_success
    # The sync script resolves pwd, so check for symlink existence
    # using resolved paths (macOS: /tmp -> /private/tmp)
    local resolved_home
    resolved_home=$(cd "$TEST_HOME" && pwd -P)
    [[ -L "$resolved_home/.myaliases" ]]
    # Verify symlink points to a file containing our content
    [[ -f "$resolved_home/.myaliases" ]]
    grep -q "alias foo=bar" "$resolved_home/.myaliases"
}

@test "sync removes the home link of an entry that the repo dropped" {
    cd "$FAKE_DOTFILES"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    ln -s "$FAKE_DOTFILES/profiles" "$TEST_HOME/.profiles"
    run bash "$SYNC_SCRIPT"
    assert_success
    [[ ! -L "$TEST_HOME/.profiles" ]]
}
@test ".sync scripts in subdirectories are executed" {
    cd "$FAKE_DOTFILES"
    mkdir -p "$FAKE_DOTFILES/mysubdir"
    cat > "$FAKE_DOTFILES/mysubdir/.sync" << 'SCRIPT'
#!/bin/bash
printf 'SUBDIR_SYNC_PHASE=%s\n' "${CHEZMOI_SYNC_PHASE:-unset}"
SCRIPT
    chmod +x "$FAKE_DOTFILES/mysubdir/.sync"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"
    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "Running .sync for mysubdir"
    assert_output_contains "SUBDIR_SYNC_PHASE=unset"
}

@test "package sync, pre-apply probes, final chezmoi apply, and post-apply probes run in order" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi/dot_config/mise"
    printf '[tools]\n' > "$FAKE_DOTFILES/chezmoi/dot_config/mise/config.toml"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
case "${CHEZMOI_SYNC_PHASE:-default}" in
    prepare) printf 'chezmoi-prepare\n' >> "$SYNC_EVENTS" ;;
    final) printf 'chezmoi-final-apply\n' >> "$SYNC_EVENTS" ;;
    *)
        printf 'unexpected-chezmoi-phase=%s\n' "${CHEZMOI_SYNC_PHASE:-default}" >> "$SYNC_EVENTS"
        exit 64
        ;;
esac
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
[[ "$MISE_CONFIG_FILE" == "$PWD/chezmoi/dot_config/mise/config.toml" ]] || exit 65
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    rm -f "$MOCK_BIN/omp"
    cat > "$MOCK_BIN/omp" << 'SCRIPT'
#!/bin/bash
if [[ "$1" == "--version" ]]; then
    version="omp/$OMP_VER"
    printf 'omp-version=%s\n' "$version" >> "$SYNC_EVENTS"
    printf '%s\n' "$version"
fi
SCRIPT
    chmod +x "$MOCK_BIN/omp"
    rm -f "$MOCK_BIN/codex"
    cat > "$MOCK_BIN/codex" << 'SCRIPT'
#!/bin/bash
if [[ "$1" == "--version" ]]; then
    version="codex-cli $CODEX_VER"
    printf 'codex-version=%s\n' "$version" >> "$SYNC_EVENTS"
    printf '%s\n' "$version"
fi
SCRIPT
    chmod +x "$MOCK_BIN/codex"


    run bash "$SYNC_SCRIPT"
    assert_success
    run cat "$SYNC_EVENTS"
    local expected_events
    expected_events=$(printf 'chezmoi-prepare\npackages-sync\nomp-version=omp/%s\ncodex-version=codex-cli %s\nchezmoi-final-apply\nomp-version=omp/%s\ncodex-version=codex-cli %s' "$OMP_VER" "$CODEX_VER" "$OMP_VER" "$CODEX_VER")
    [[ "$output" == "$expected_events" ]]
}
@test "post-apply harness version failure retains upgraded package state and reports failure" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
count_file="$TEST_HOME/chezmoi-apply-count"
count=0
[[ -f "$count_file" ]] && count=$(<"$count_file")
count=$((count + 1))
printf '%s\n' "$count" > "$count_file"
if [[ "$count" -eq 2 ]]; then
    printf 'chezmoi-final-apply-complete\n' >> "$SYNC_EVENTS"
else
    printf 'chezmoi-apply-%s\n' "$count" >> "$SYNC_EVENTS"
fi
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
printf 'omp=%s codex=%s\n' "$OMP_VER" "$CODEX_VER" > "$TEST_HOME/upgraded-binaries"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    rm -f "$MOCK_BIN/omp"
    cat > "$MOCK_BIN/omp" << 'SCRIPT'
#!/bin/bash
if [[ "$1" == "--version" ]]; then
    count_file="$TEST_HOME/omp-probe-count"
    count=0
    [[ -f "$count_file" ]] && count=$(<"$count_file")
    count=$((count + 1))
    printf '%s\n' "$count" > "$count_file"
    if [[ "$count" -eq 2 ]]; then
        version='omp/17.1.3'
    else
        version="omp/$OMP_VER"
    fi
    printf 'omp-version=%s\n' "$version" >> "$SYNC_EVENTS"
    printf '%s\n' "$version"
fi
SCRIPT
    chmod +x "$MOCK_BIN/omp"
    rm -f "$MOCK_BIN/codex"
    cat > "$MOCK_BIN/codex" << 'SCRIPT'
#!/bin/bash
if [[ "$1" == "--version" ]]; then
    version="codex-cli $CODEX_VER"
    printf 'codex-version=%s\n' "$version" >> "$SYNC_EVENTS"
    printf '%s\n' "$version"
fi
SCRIPT
    chmod +x "$MOCK_BIN/codex"

    run bash "$SYNC_SCRIPT"
    assert_failure
    local sync_output="$output"
    run cat "$SYNC_EVENTS"
    local expected
    expected=$(printf 'chezmoi-apply-1\npackages-sync\nomp-version=omp/%s\ncodex-version=codex-cli %s\nchezmoi-final-apply-complete\nomp-version=omp/17.1.3' "$OMP_VER" "$CODEX_VER")
    [[ "$output" == "$expected" ]]
    [[ "$(<"$TEST_HOME/upgraded-binaries")" == "omp=$OMP_VER codex=$CODEX_VER" ]]
    [[ "$sync_output" == *"omp version mismatch after final chezmoi apply"* ]]
    [[ "$sync_output" == *"harness-versions"* ]]
}

@test "final chezmoi apply failure retains upgraded package state and reports failure" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
case "${CHEZMOI_SYNC_PHASE:-default}" in
    prepare)
        printf 'chezmoi-prepare\n' >> "$SYNC_EVENTS"
        ;;
    final)
        printf 'chezmoi-final-apply-failed\n' >> "$SYNC_EVENTS"
        exit 1
        ;;
    *)
        printf 'unexpected-chezmoi-phase=%s\n' "${CHEZMOI_SYNC_PHASE:-default}" >> "$SYNC_EVENTS"
        exit 64
        ;;
esac
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
printf 'omp=%s codex=%s\n' "$OMP_VER" "$CODEX_VER" > "$TEST_HOME/upgraded-binaries"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    rm -f "$MOCK_BIN/omp"
    cat > "$MOCK_BIN/omp" << 'SCRIPT'
#!/bin/bash
if [[ "$1" == "--version" ]]; then
    printf 'omp-version=omp/%s\n' "$OMP_VER" >> "$SYNC_EVENTS"
    printf 'omp/%s\n' "$OMP_VER"
fi
SCRIPT
    chmod +x "$MOCK_BIN/omp"
    rm -f "$MOCK_BIN/codex"
    cat > "$MOCK_BIN/codex" << 'SCRIPT'
#!/bin/bash
if [[ "$1" == "--version" ]]; then
    printf 'codex-version=codex-cli %s\n' "$CODEX_VER" >> "$SYNC_EVENTS"
    printf 'codex-cli %s\n' "$CODEX_VER"
fi
SCRIPT
    chmod +x "$MOCK_BIN/codex"

    run bash "$SYNC_SCRIPT"
    assert_failure
    local sync_output="$output"
    local sync_stderr="$stderr"
    run cat "$SYNC_EVENTS"
    local expected
    expected=$(printf 'chezmoi-prepare\npackages-sync\nomp-version=omp/%s\ncodex-version=codex-cli %s\nchezmoi-final-apply-failed' "$OMP_VER" "$CODEX_VER")
    [[ "$output" == "$expected" ]]
    [[ "$(<"$TEST_HOME/upgraded-binaries")" == "omp=$OMP_VER codex=$CODEX_VER" ]]
    [[ "$sync_output" == *"Sync completed with FAILURES in: chezmoi"* ||
        "$sync_stderr" == *"Sync completed with FAILURES in: chezmoi"* ]]
}

@test "missing final chezmoi runner fails closed with its expected path" {
    cd "$FAKE_DOTFILES"
    rm -f "$FAKE_DOTFILES/chezmoi/.sync"

    run bash "$SYNC_SCRIPT"
    assert_failure
    local expected_runner="$(pwd)/chezmoi/.sync"
    [[ "$output" == *"final chezmoi runner missing: $expected_runner"* ]]
    [[ "$output" == *"Sync completed with FAILURES in: chezmoi"* ]]
}
@test "harness version mismatch fails closed before final chezmoi apply" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
count_file="$TEST_HOME/chezmoi-apply-count"
count=0
[[ -f "$count_file" ]] && count=$(<"$count_file")
count=$((count + 1))
printf '%s\n' "$count" > "$count_file"
printf 'chezmoi-apply-%s\n' "$count" >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
printf 'omp=%s codex=%s\n' "$OMP_VER" "$CODEX_VER" > "$TEST_HOME/upgraded-binaries"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    rm -f "$MOCK_BIN/omp"
    cat > "$MOCK_BIN/omp" << 'SCRIPT'
#!/bin/bash
[[ "$1" == "--version" ]] && printf 'omp/%s\n' "$OMP_VER"
SCRIPT
    chmod +x "$MOCK_BIN/omp"
    rm -f "$MOCK_BIN/codex"
    cat > "$MOCK_BIN/codex" << 'SCRIPT'
#!/bin/bash
[[ "$1" == "--version" ]] && printf 'codex-cli 0.145.0\n'
SCRIPT
    chmod +x "$MOCK_BIN/codex"

    run bash "$SYNC_SCRIPT"
    assert_failure
    local sync_output="$output"
    run cat "$SYNC_EVENTS"
    [[ "$output" == $'chezmoi-apply-1\npackages-sync' ]]
    [[ "$(<"$TEST_HOME/upgraded-binaries")" == "omp=$OMP_VER codex=$CODEX_VER" ]]
    [[ "$sync_output" == *"codex version mismatch"* ]]
}
@test "final harness verification prefers the post-package mise shim" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi" "$TEST_HOME/stale-bin"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
[[ "${CHEZMOI_SYNC_PHASE:-}" == "final" ]] || exit 0
printf 'final-codex=%s %s\n' "$(command -v codex)" "$(codex --version)" >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"

    cat > "$TEST_HOME/stale-bin/codex" << 'SCRIPT'
#!/bin/bash
[[ "$1" == "--version" ]] && printf 'codex-cli 0.145.0\n'
SCRIPT
    chmod +x "$TEST_HOME/stale-bin/codex"

    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
shim_dir="${XDG_DATA_HOME:-$HOME/.local/share}/mise/shims"
mkdir -p "$shim_dir"
cat > "$shim_dir/codex" << 'SHIM'
#!/bin/bash
[[ "$1" == "--version" ]] && printf 'codex-cli %s\n' "$CODEX_VER"
SHIM
chmod +x "$shim_dir/codex"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"

    PATH="$TEST_HOME/stale-bin:$PATH" run bash "$SYNC_SCRIPT"
    assert_success

    run cat "$SYNC_EVENTS"
    [[ "$output" == "packages-sync"$'\nfinal-codex='"$TEST_HOME/.local/share/mise/shims/codex codex-cli $CODEX_VER" ]]
}

@test "missing OMP after package convergence fails closed before final apply" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
printf 'chezmoi-apply\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
printf 'omp=17.2.5 codex=%s\n' "$CODEX_VER" > "$TEST_HOME/upgraded-binaries"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"

    local clean_path codex_only
    clean_path=$(tr ':' '\n' <<<"$PATH" | while IFS= read -r d; do
        [[ -x "$d/omp" ]] || printf '%s:' "$d"
    done)
    codex_only="$TEST_HOME/codex-only"
    mkdir -p "$codex_only"
    ln -s "$MOCK_BIN/codex" "$codex_only/codex"
    PATH="$codex_only:${clean_path%:}" run bash "$SYNC_SCRIPT"
    assert_failure
    local sync_output="$output"
    run cat "$SYNC_EVENTS"
    [[ "$output" == $'chezmoi-apply\npackages-sync' ]]
    [[ "$(<"$TEST_HOME/upgraded-binaries")" == "omp=17.2.5 codex=$CODEX_VER" ]]
    [[ "$sync_output" == *"omp unavailable after package convergence"* ]]
}

@test "OMP version command failure fails closed before final apply" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
printf 'chezmoi-apply\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
printf 'omp=17.2.5 codex=%s\n' "$CODEX_VER" > "$TEST_HOME/upgraded-binaries"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    rm -f "$MOCK_BIN/omp"
    cat > "$MOCK_BIN/omp" << 'SCRIPT'
#!/bin/bash
if [[ "$1" == "--version" ]]; then
    printf 'omp probe exploded: fixture diagnostic\n' >&2
    exit 7
fi
SCRIPT
    chmod +x "$MOCK_BIN/omp"

    run --separate-stderr bash "$SYNC_SCRIPT"
    assert_failure
    local sync_output="$output"
    local sync_stderr="$stderr"
    run cat "$SYNC_EVENTS"
    [[ "$output" == $'chezmoi-apply\npackages-sync' ]]
    [[ "$(<"$TEST_HOME/upgraded-binaries")" == "omp=17.2.5 codex=$CODEX_VER" ]]
    [[ "$sync_output" == *"omp --version failed after package convergence"* ]]
    [[ "$sync_stderr" == *"omp probe exploded: fixture diagnostic"* ]]
}
@test "OMP version mismatch fails closed before final apply" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
printf 'chezmoi-apply\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
printf 'omp=17.1.3 codex=%s\n' "$CODEX_VER" > "$TEST_HOME/upgraded-binaries"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    rm -f "$MOCK_BIN/omp"
    cat > "$MOCK_BIN/omp" << 'SCRIPT'
#!/bin/bash
[[ "$1" == "--version" ]] && printf 'omp/17.1.3\n'
SCRIPT
    chmod +x "$MOCK_BIN/omp"

    run bash "$SYNC_SCRIPT"
    assert_failure
    local sync_output="$output"
    run cat "$SYNC_EVENTS"
    [[ "$output" == $'chezmoi-apply\npackages-sync' ]]
    [[ "$(<"$TEST_HOME/upgraded-binaries")" == "omp=17.1.3 codex=$CODEX_VER" ]]
    [[ "$sync_output" == *"omp version mismatch"* ]]
}

@test "missing Codex after package convergence fails closed before final apply" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
printf 'chezmoi-apply\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
printf 'omp=17.2.5 codex=%s\n' "$CODEX_VER" > "$TEST_HOME/upgraded-binaries"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"

    local clean_path omp_only
    clean_path=$(tr ':' '\n' <<<"$PATH" | while IFS= read -r d; do
        [[ -x "$d/codex" ]] || printf '%s:' "$d"
    done)
    omp_only="$TEST_HOME/omp-only"
    mkdir -p "$omp_only"
    ln -s "$MOCK_BIN/omp" "$omp_only/omp"
    PATH="$omp_only:${clean_path%:}" run bash "$SYNC_SCRIPT"
    assert_failure
    local sync_output="$output"
    run cat "$SYNC_EVENTS"
    [[ "$output" == $'chezmoi-apply\npackages-sync' ]]
    [[ "$(<"$TEST_HOME/upgraded-binaries")" == "omp=17.2.5 codex=$CODEX_VER" ]]
    [[ "$sync_output" == *"codex unavailable after package convergence"* ]]
}

@test "Codex version command failure fails closed before final apply" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/chezmoi"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
printf 'chezmoi-apply\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
printf 'omp=17.2.5 codex=%s\n' "$CODEX_VER" > "$TEST_HOME/upgraded-binaries"
printf 'packages-sync\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"
    rm -f "$MOCK_BIN/codex"
    cat > "$MOCK_BIN/codex" << 'SCRIPT'
#!/bin/bash
if [[ "$1" == "--version" ]]; then
    printf 'codex probe exploded: fixture diagnostic\n' >&2
    exit 7
fi
SCRIPT
    chmod +x "$MOCK_BIN/codex"

    run --separate-stderr bash "$SYNC_SCRIPT"
    assert_failure
    local sync_output="$output"
    local sync_stderr="$stderr"
    run cat "$SYNC_EVENTS"
    [[ "$output" == $'chezmoi-apply\npackages-sync' ]]
    [[ "$(<"$TEST_HOME/upgraded-binaries")" == "omp=17.2.5 codex=$CODEX_VER" ]]
    [[ "$sync_output" == *"codex --version failed after package convergence"* ]]
    [[ "$sync_stderr" == *"codex probe exploded: fixture diagnostic"* ]]
}



@test "fresh machine bootstraps mise tools before chezmoi then converges packages" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    rm -f "$MOCK_BIN/chezmoi"
    mkdir -p "$FAKE_DOTFILES/chezmoi/dot_config/mise"
    printf '[tools]\n' > "$FAKE_DOTFILES/chezmoi/dot_config/mise/config.toml"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" << 'SCRIPT'
#!/bin/bash
printf 'chezmoi-apply\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" << 'SCRIPT'
#!/bin/bash
if [[ "${PACKAGES_BOOTSTRAP_ONLY:-false}" == "true" ]]; then
    printf 'packages-bootstrap\n' >> "$SYNC_EVENTS"
    cat > "$MOCK_BIN/chezmoi" << 'MOCK'
#!/bin/bash
exit 0
MOCK
    chmod +x "$MOCK_BIN/chezmoi"
else
    printf 'packages-sync\n' >> "$SYNC_EVENTS"
fi
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"

    # A real fresh machine has no chezmoi anywhere. Removing only the MOCK_BIN
    # copy is not enough when a host chezmoi is on PATH (dev machines, and CI
    # installs one to /usr/local/bin) — that satisfies `command -v chezmoi` and
    # skips the bootstrap branch. Strip every PATH dir holding a chezmoi binary
    # so the fresh-machine bootstrap fires deterministically.
    local clean_path
    clean_path=$(tr ':' '\n' <<<"$PATH" | while IFS= read -r d; do
        [[ -x "$d/chezmoi" ]] || printf '%s:' "$d"
    done)
    PATH="${clean_path%:}" run bash "$SYNC_SCRIPT"
    assert_success
    run cat "$SYNC_EVENTS"
    local bootstrap_line apply_line sync_line
    bootstrap_line=$(printf '%s\n' "$output" | awk '/packages-bootstrap/{print NR; exit}')
    apply_line=$(printf '%s\n' "$output" | awk '/chezmoi-apply/{print NR; exit}')
    sync_line=$(printf '%s\n' "$output" | awk '/packages-sync/{print NR; exit}')
    [[ -n "$bootstrap_line" && -n "$apply_line" && -n "$sync_line" ]]
    [[ "$bootstrap_line" -lt "$apply_line" ]]
    [[ "$apply_line" -lt "$sync_line" ]]
}

@test "sync runs hidden directory scripts after visible ones" {
    cd "$FAKE_DOTFILES"
    mkdir -p "$FAKE_DOTFILES/mysubdir" "$FAKE_DOTFILES/.hidden"
    cat > "$FAKE_DOTFILES/mysubdir/.sync" << 'SCRIPT'
#!/bin/bash
printf 'VISIBLE_SYNC_RAN\n'
SCRIPT
    chmod +x "$FAKE_DOTFILES/mysubdir/.sync"
    cat > "$FAKE_DOTFILES/.hidden/.sync" << 'SCRIPT'
#!/bin/bash
printf 'HIDDEN_SYNC_RAN\n'
SCRIPT
    chmod +x "$FAKE_DOTFILES/.hidden/.sync"
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DOTFILES/chezmoi/.sync"

    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "Running .sync for mysubdir"
    assert_output_contains "Running .sync for .hidden"

    local clean_output
    clean_output=$(strip_colors "$output")

    local visible_line
    visible_line=$(printf '%s\n' "$clean_output" | awk '/VISIBLE_SYNC_RAN/{print NR; exit}')

    local hidden_line
    hidden_line=$(printf '%s\n' "$clean_output" | awk '/HIDDEN_SYNC_RAN/{print NR; exit}')

    [[ -n "$visible_line" ]]
    [[ -n "$hidden_line" ]]
    [[ "$visible_line" -lt "$hidden_line" ]]
}

@test "package upgrade and ordinary config run between chezmoi phases" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/mysubdir"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" <<'SCRIPT'
#!/bin/bash
printf 'chezmoi-%s\n' "${CHEZMOI_SYNC_PHASE:-unknown}" >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    cat > "$FAKE_DOTFILES/mysubdir/.sync" <<'SCRIPT'
#!/bin/bash
printf 'ordinary-config\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/mysubdir/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" <<'SCRIPT'
#!/bin/bash
printf 'packages-upgrade=%s\n' "$UPGRADE_MODE" >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"

    run bash "$SYNC_SCRIPT"
    assert_success
    run cat "$SYNC_EVENTS"
    [ "$output" = $'chezmoi-prepare\npackages-upgrade=true\nordinary-config\nchezmoi-final' ]
}

@test "--no-upgrade overrides inherited upgrade mode" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/mysubdir"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" <<'SCRIPT'
#!/bin/bash
printf 'chezmoi-%s\n' "${CHEZMOI_SYNC_PHASE:-unknown}" >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    cat > "$FAKE_DOTFILES/mysubdir/.sync" <<'SCRIPT'
#!/bin/bash
printf 'ordinary-config\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/mysubdir/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" <<'SCRIPT'
#!/bin/bash
printf 'packages-upgrade=%s\n' "$UPGRADE_MODE" >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT" --no-upgrade
    assert_success
    run cat "$SYNC_EVENTS"
    [ "$output" = $'chezmoi-prepare\npackages-upgrade=false\nordinary-config\nchezmoi-final' ]
}

@test "package failure prevents ordinary config and final chezmoi apply" {
    cd "$FAKE_DOTFILES"
    export SYNC_EVENTS="$TEST_HOME/sync-events.log"
    mkdir -p "$FAKE_DOTFILES/mysubdir"
    cat > "$FAKE_DOTFILES/chezmoi/.sync" <<'SCRIPT'
#!/bin/bash
printf 'chezmoi-%s\n' "${CHEZMOI_SYNC_PHASE:-unknown}" >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/chezmoi/.sync"
    cat > "$FAKE_DOTFILES/mysubdir/.sync" <<'SCRIPT'
#!/bin/bash
printf 'ordinary-config\n' >> "$SYNC_EVENTS"
SCRIPT
    chmod +x "$FAKE_DOTFILES/mysubdir/.sync"
    rm -f "$FAKE_DOTFILES/packages/sync.sh"
    cat > "$FAKE_DOTFILES/packages/sync.sh" <<'SCRIPT'
#!/bin/bash
printf 'packages-failed\n' >> "$SYNC_EVENTS"
exit 7
SCRIPT
    chmod +x "$FAKE_DOTFILES/packages/sync.sh"

    run bash "$SYNC_SCRIPT"
    assert_failure
    run cat "$SYNC_EVENTS"
    [ "$output" = $'chezmoi-prepare\npackages-failed' ]
}

# --- press: record_sync_history attacks ---

# Run record_sync_history with an explicit state dir and dotfiles dir.
press_history() {
    HOME="$TEST_HOME" bash -c '
        set -euo pipefail
        eval "$(awk "/^########## Main\$/{exit} {print}" "$SYNC_SCRIPT")"
        DOTFILES_STATE_DIR="$1"
        dir="$2"
        record_sync_history
    ' _ "$1" "$2"
}

press_real_repo() {
    local repo="$1"
    rm -f "$MOCK_BIN/git"
    mkdir -p "$repo"
    git init -q "$repo"
    git -C "$repo" -c user.email=a@b.c -c user.name=n -c commit.gpgsign=false commit -q --allow-empty -m one
}

@test "press: sync history writes under a state dir that contains spaces" {
    local repo="$TEST_HOME/my dotfiles"
    press_real_repo "$repo"
    run press_history "$TEST_HOME/state dir/with space" "$repo"
    assert_success
    [[ "$(cat "$TEST_HOME/state dir/with space/sync-history.log")" == "$(date +%s | cut -c1-6)"*" $(git -C "$repo" rev-parse HEAD)" ]]
}

@test "press: sync history records the commit of a detached HEAD" {
    local repo="$TEST_HOME/repo"
    press_real_repo "$repo"
    git -C "$repo" -c user.email=a@b.c -c user.name=n commit -q --allow-empty -m two
    git -C "$repo" checkout -q --detach HEAD~1
    run press_history "$TEST_HOME/state" "$repo"
    assert_success
    [[ "$(cut -d' ' -f2 "$TEST_HOME/state/sync-history.log")" == "$(git -C "$repo" rev-parse HEAD)" ]]
}

@test "press: sync history marks a dirty working tree" {
    local repo="$TEST_HOME/repo"
    press_real_repo "$repo"
    echo change > "$repo/untracked"
    run press_history "$TEST_HOME/state" "$repo"
    assert_success
    [[ "$(cat "$TEST_HOME/state/sync-history.log")" =~ ^[0-9]+\ [0-9a-f]{40}\ dirty$ ]]
}

@test "press: sync history leaves a clean working tree unmarked" {
    local repo="$TEST_HOME/repo"
    press_real_repo "$repo"
    run press_history "$TEST_HOME/state" "$repo"
    assert_success
    [[ "$(cat "$TEST_HOME/state/sync-history.log")" =~ ^[0-9]+\ [0-9a-f]{40}$ ]]
}

# Print DOTFILES_STATE_DIR as .sync resolves it under the given environment.
sync_state_dir() {
    # shellcheck disable=SC2016  # the inner bash expands these, not this shell
    env -u DOTFILES_STATE_DIR "$@" bash -c '
        eval "$(awk "/^########## Main\$/{exit} {print}" "$SYNC_SCRIPT")"
        printf "%s" "$DOTFILES_STATE_DIR"
    '
}

@test "sync state dir honours an exported DOTFILES_STATE_DIR" {
    run sync_state_dir HOME="$TEST_HOME" DOTFILES_STATE_DIR="$TEST_HOME/custom"
    assert_success
    [[ "$output" == "$TEST_HOME/custom" ]]
}

@test "sync default state dir matches the harness-climb history default" {
    run sync_state_dir HOME="$TEST_HOME"
    assert_success
    local sync_dir="$output"
    run env -u DOTFILES_STATE_DIR HOME="$TEST_HOME" python3 -I -c '
import sys
sys.path.insert(0, sys.argv[1])
import hc_git
print(hc_git.default_history_path())
' "$REAL_DOTFILES_DIR/skills/harness-climb/scripts"
    assert_success
    [[ "$output" == "$sync_dir/sync-history.log" ]]
}

@test "press: sync history skips with a warning when the dotfiles dir is not a git repo" {
    rm -f "$MOCK_BIN/git"
    mkdir -p "$TEST_HOME/plain"
    run press_history "$TEST_HOME/state" "$TEST_HOME/plain"
    assert_success
    assert_output_contains "skipping sync history entry"
    [[ ! -e "$TEST_HOME/state/sync-history.log" ]]
}

@test "press: sync history skips cleanly for a repo with no commits" {
    rm -f "$MOCK_BIN/git"
    git init -q "$TEST_HOME/unborn"
    run press_history "$TEST_HOME/state" "$TEST_HOME/unborn"
    assert_success
    assert_output_contains "skipping sync history entry"
    [[ ! -s "$TEST_HOME/state/sync-history.log" ]]
}

@test "press: sync history never fails the sync when the state dir is a file" {
    press_real_repo "$TEST_HOME/repo"
    : > "$TEST_HOME/state-is-a-file"
    run press_history "$TEST_HOME/state-is-a-file" "$TEST_HOME/repo"
    assert_success
}

@test "press: sync history never fails the sync when the log is unwritable" {
    press_real_repo "$TEST_HOME/repo"
    mkdir -p "$TEST_HOME/state/sync-history.log"
    run press_history "$TEST_HOME/state" "$TEST_HOME/repo"
    assert_success
    assert_output_contains "Cannot write sync history entry"
}

@test "press: sync history keeps every line intact under parallel appends" {
    press_real_repo "$TEST_HOME/repo"
    local _
    for _ in $(seq 1 20); do
        press_history "$TEST_HOME/state" "$TEST_HOME/repo" >/dev/null 2>&1 &
    done
    wait
    [[ "$(wc -l < "$TEST_HOME/state/sync-history.log" | tr -d ' ')" == "20" ]]
    run grep -cvE '^[0-9]+ [0-9a-f]{40}$' "$TEST_HOME/state/sync-history.log"
    [[ "$output" == "0" ]]
}

@test "press: sync history sha is the checked-out HEAD even when the tree is dirty" {
    press_real_repo "$TEST_HOME/repo"
    printf 'dirty\n' > "$TEST_HOME/repo/untracked.txt"
    run press_history "$TEST_HOME/state" "$TEST_HOME/repo"
    assert_success
    [[ "$(cut -d' ' -f2 "$TEST_HOME/state/sync-history.log")" == "$(git -C "$TEST_HOME/repo" rev-parse HEAD)" ]]
}

@test "press: sync history epoch is a plain integer that tracks the clock" {
    press_real_repo "$TEST_HOME/repo"
    local before after got
    before=$(date +%s)
    run press_history "$TEST_HOME/state" "$TEST_HOME/repo"
    after=$(date +%s)
    got=$(cut -d' ' -f1 "$TEST_HOME/state/sync-history.log")
    [[ "$got" =~ ^[0-9]+$ ]]
    (( got >= before && got <= after ))
}
