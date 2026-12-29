#!/usr/bin/env bats
# Tests for the dots command

load test_helper

setup() {
    setup_test_env
    # `dots doctor` runs bin-doctor, which runs `cargo install --list`. With
    # MISE_DATA_DIR sandboxed, the mise cargo shim holds its cache lock while
    # it runs the mise rustup shim, which waits on that lock forever. A stub
    # cargo keeps the doctor tests off the host toolchain.
    stub_bin="$TEST_HOME/stub-bin"
    mkdir -p "$stub_bin"
    printf '#!/bin/bash\nexit 0\n' > "$stub_bin/cargo"
    chmod +x "$stub_bin/cargo"
    PATH="$stub_bin:$PATH"
}

teardown() {
    teardown_test_env
}

@test "dots command exists and is executable" {
    [[ -x "$DOTFILES_DIR/bin/dots" ]]
}

@test "dots help displays usage information" {
    run dots help
    assert_success
    assert_output_contains "Usage: dots [command] [args]"
    assert_output_contains "update"
    assert_output_contains "sync"
    assert_output_contains "upgrade"
    assert_output_contains "rollback"
}

# Stub a dotfiles tree wired for `dots upgrade`: git and .sync record their
# invocations so the pull-before-sync order and upgrade scope are observable.
stub_upgrade_dotfiles() {
    local stub_dir="$1"
    mkdir -p "$stub_dir/packages" "$stub_dir/bin" "$stub_dir/chezmoi/lib" "$stub_dir/skills"
    cp "$DOTFILES_DIR/bin/dots" "$stub_dir/bin/dots"
    cp "$DOTFILES_DIR/.sync-lib.sh" "$stub_dir/.sync-lib.sh"
    : > "$stub_dir/skills/_registry.yaml"
    cat > "$stub_dir/.sync" <<'STUB'
#!/bin/bash
echo "stub-dotsync args=$*"
source "$(dirname "$0")/.sync-lib.sh"
parse_sync_args "$@"
bash "$(dirname "$0")/packages/sync.sh"
STUB
    cat > "$stub_dir/packages/sync.sh" <<'STUB'
#!/bin/bash
echo "stub-sync UPGRADE_MODE=${UPGRADE_MODE:-unset}"
STUB
    cat > "$stub_dir/chezmoi/lib/install-external.sh" <<'STUB'
#!/bin/bash
echo "stub-skill-sync args=[$*] exclude=${SKILL_EXCLUDE_AGENTS:-unset}"
STUB
    cat > "$stub_dir/bin/git" <<'STUB'
#!/bin/bash
echo "stub-git $*"
if [[ "$1" == "pull" && "${GIT_PULL_FAIL:-false}" == "true" ]]; then
    exit 1
fi
STUB
    chmod +x "$stub_dir/.sync" "$stub_dir/packages/sync.sh" "$stub_dir/chezmoi/lib/install-external.sh" "$stub_dir/bin/git"
}

# Source the real pin library in the stub tree, so the subshell log helpers and
# the library's readonly names are exercised.
stub_real_pin_library() {
    cp "$DOTFILES_DIR/packages/lib-mise-pins.sh" "$1/packages/lib-mise-pins.sh"
    mkdir -p "$1/chezmoi/dot_config/mise"
    git init -q -b main "$1"
    printf '[tools]\n' > "$1/chezmoi/dot_config/mise/config.toml"
    git -C "$1" add chezmoi/dot_config/mise/config.toml
    git -C "$1" -c user.name=T -c user.email=t@example.com commit -qm init
}

@test "dots upgrade pulls before an upgrade sync and refreshes remote skills" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" upgrade
    assert_success
    assert_output_contains "stub-git pull --rebase --autostash"
    assert_output_contains "stub-dotsync args="
    assert_output_contains "stub-sync UPGRADE_MODE=true"
    assert_output_contains "stub-skill-sync args=[$stub_dir/skills/_registry.yaml --force] exclude=claude-code"
    assert_output_not_contains "args=refresh"

    local pull_line sync_line
    pull_line=$(printf '%s\n' "$output" | grep -n 'stub-git pull --rebase --autostash' | head -1 | cut -d: -f1)
    sync_line=$(printf '%s\n' "$output" | grep -n 'stub-dotsync args=' | head -1 | cut -d: -f1)
    [[ "$pull_line" -lt "$sync_line" ]] || {
        echo "Expected git pull before upgrade sync; got pull=$pull_line sync=$sync_line" >&2
        return 1
    }
}

@test "dots up forwards --no-upgrade to sync" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" up --no-upgrade
    assert_success
    assert_output_contains "stub-dotsync args=--no-upgrade"
    assert_output_contains "stub-sync UPGRADE_MODE=false"
}

@test "dots up shorthand uses the same pull, sync, and skill-refresh flow" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" up
    assert_success
    assert_output_contains "stub-git pull --rebase --autostash"
    assert_output_contains "stub-sync UPGRADE_MODE=true"
    assert_output_contains "stub-skill-sync args=[$stub_dir/skills/_registry.yaml --force] exclude=claude-code"
    assert_output_not_contains "args=refresh"
}

@test "dots upgrade stops before sync when git pull fails" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    GIT_PULL_FAIL=true PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" upgrade
    assert_failure
    assert_output_contains "stub-git pull --rebase --autostash"
    assert_output_not_contains "stub-dotsync"
}

@test "dots sync refreshes non-Claude skills" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync
    assert_success
    assert_output_contains "stub-skill-sync args=[$stub_dir/skills/_registry.yaml --force] exclude=claude-code"
}

@test "dots sync preserves caller skill exclusions" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    SKILL_EXCLUDE_AGENTS=codex PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync
    assert_success
    assert_output_contains "exclude=codex claude-code"
}

# A stub pin library records the settle call, so its order against .sync shows.
stub_pin_settle() {
    cat > "$1/packages/lib-mise-pins.sh" <<'STUB'
settle_mise_pin_bump() { echo "stub-settle manifest=$1"; log_success "settled"; }
STUB
}

@test "dots sync settles a merged mise pin PR before .sync runs" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    stub_pin_settle "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync
    assert_success
    assert_output_contains "stub-settle manifest=$stub_dir/chezmoi/dot_config/mise/config.toml"
    assert_output_contains "[dots]"

    local settle_line sync_line
    settle_line=$(printf '%s\n' "$output" | grep -n 'stub-settle' | head -1 | cut -d: -f1)
    sync_line=$(printf '%s\n' "$output" | grep -n 'stub-dotsync args=' | head -1 | cut -d: -f1)
    [[ "$settle_line" -lt "$sync_line" ]]
}

@test "dots sync puts help first so preceding options cannot trigger a sync" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    stub_pin_settle "$stub_dir"
    DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync --no-upgrade --help
    assert_success
    assert_output_contains "stub-dotsync args=--help"
    assert_output_not_contains "stub-settle"
    assert_output_not_contains "stub-skill-sync"
}

@test "dots sync --dry-run fails before settling the mise pin PR" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    stub_pin_settle "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync --dry-run
    assert_failure
    assert_output_contains "Unsupported sync argument: --dry-run"
    assert_output_not_contains "stub-settle"
    assert_output_not_contains "stub-dotsync"
}

@test "dots sync still runs .sync when the settle step fails" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    cat > "$stub_dir/packages/lib-mise-pins.sh" <<'STUB'
settle_mise_pin_bump() { echo "stub-settle-broken $UNSET_BY_DESIGN"; return 1; }
STUB
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync
    assert_success
    assert_output_contains "stub-dotsync args="
}

@test "dots sync runs the real pin library as a no-op on a clean manifest" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    rm "$stub_dir/bin/git"
    stub_real_pin_library "$stub_dir"
    DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync
    assert_success
    assert_output_contains "stub-dotsync args="
    assert_output_not_contains "[dots]"
    [[ -z "$(git -C "$stub_dir" status --porcelain -- chezmoi/dot_config/mise/config.toml)" ]]
}

# stub_bin_doctor <stub-dir> [exit-code] — records the cleanup call.
stub_bin_doctor() {
    printf '#!/bin/bash\necho "stub-bin-doctor $*"\nexit %s\n' "${2:-0}" > "$1/bin/bin-doctor"
    chmod +x "$1/bin/bin-doctor"
}

@test "dots sync runs bin-doctor clean --sync after the skill refresh" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    stub_bin_doctor "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync
    assert_success
    assert_output_contains "stub-bin-doctor clean --sync"

    local skill_line clean_line
    skill_line=$(printf '%s\n' "$output" | grep -n 'stub-skill-sync' | head -1 | cut -d: -f1)
    clean_line=$(printf '%s\n' "$output" | grep -n 'stub-bin-doctor' | head -1 | cut -d: -f1)
    [[ "$skill_line" -lt "$clean_line" ]]
}

@test "dots sync succeeds with a warning when the cleanup fails" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    stub_bin_doctor "$stub_dir" 1
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync
    assert_success
    assert_output_contains "cleanup"
}

@test "dots sync --dry-run fails before cleanup" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    stub_bin_doctor "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync --dry-run
    assert_failure
    assert_output_not_contains "stub-bin-doctor"
    assert_output_not_contains "stub-dotsync"
}

@test "dots sync --dry-run fails before skill refresh" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync --dry-run
    assert_failure
    assert_output_not_contains "stub-skill-sync"
    assert_output_not_contains "stub-dotsync"
}

@test "dots sync, up, and update reject unsupported arguments before work" {
    local stub_dir="$TEST_HOME/stub-dotfiles" command arg
    stub_upgrade_dotfiles "$stub_dir"
    stub_pin_settle "$stub_dir"
    for command in sync up update; do
        for arg in --dry-run --accept-agent-drift unexpected; do
            PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" "$command" "$arg"
            assert_failure
            assert_output_contains "Unsupported sync argument: $arg"
            assert_output_not_contains "stub-git"
            assert_output_not_contains "stub-settle"
            assert_output_not_contains "stub-dotsync"
            assert_output_not_contains "stub-skill-sync"
        done
    done
}

@test "dots up help is informational before git pull" {
    local stub_dir="$TEST_HOME/stub-dotfiles"
    stub_upgrade_dotfiles "$stub_dir"
    PATH="$stub_dir/bin:$PATH" DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" up --help
    assert_success
    assert_output_contains "stub-dotsync args=--help"
    assert_output_not_contains "stub-git"
    assert_output_not_contains "stub-skill-sync"
}

@test "dots update forwards sync options after pulling from upstream" {
    local upstream="$TEST_HOME/upstream" checkout="$TEST_HOME/checkout" base tip
    git init -q -b main "$upstream"
    mkdir -p "$upstream/bin"
    cp "$DOTFILES_DIR/bin/dots" "$upstream/bin/dots"
    cp "$DOTFILES_DIR/.sync-lib.sh" "$upstream/.sync-lib.sh"
    printf '#!/bin/bash\nexit 1\n' > "$upstream/.sync"
    chmod +x "$upstream/.sync"
    git -C "$upstream" add .
    git -C "$upstream" -c user.name=T -c user.email=t@example.com commit -qm base
    base=$(git -C "$upstream" rev-parse HEAD)
    git clone -q "$upstream" "$checkout"

    cat > "$upstream/.sync" <<'STUB'
#!/bin/bash
printf 'sync arg=<%s>\n' "$@"
STUB
    git -C "$upstream" -c user.name=T -c user.email=t@example.com commit -qam recorder
    tip=$(git -C "$upstream" rev-parse HEAD)

    [[ "$(git -C "$checkout" rev-parse HEAD)" == "$base" ]]
    DOTFILES_DIR="$checkout" run "$checkout/bin/dots" update --no-upgrade refresh
    assert_success
    [[ "$(git -C "$checkout" rev-parse HEAD)" == "$tip" ]]
    [[ "$(printf '%s\n' "$output" | awk '/^sync arg=/')" == $'sync arg=<--no-upgrade>\nsync arg=<refresh>' ]]
}

@test "direct .sync validates once before starting sync" {
    cd "$TEST_HOME"
    local blocked="$TEST_HOME/not-a-directory"
    : > "$blocked"
    # Stop at the first state write, before any package or configuration work.
    DOTFILES_STATE_DIR="$blocked" run bash -x "$DOTFILES_DIR/.sync" --no-upgrade refresh
    assert_failure
    assert_output_contains "record_sync_time"
    assert_output_contains "Setting upgrade=false"
    assert_output_contains "Setting force_packages=true"
    [[ "$(printf '%s\n' "$output" | grep -c '^+ validate_sync_args ')" -eq 1 ]]
}

@test "direct .sync rejects unsupported options before work, even with help" {
    cd "$TEST_HOME"
    local state="$TEST_HOME/unwritten"
    DOTFILES_STATE_DIR="$state" run "$DOTFILES_DIR/.sync" --help --dry-run
    [[ "$status" -eq 2 ]]
    assert_output_contains "Unsupported sync argument: --dry-run"
    assert_output_not_contains "Usage:"
    [[ ! -e "$state" ]]
}

@test "direct .sync help does not start sync" {
    cd "$TEST_HOME"
    local state="$TEST_HOME/unwritten"
    DOTFILES_STATE_DIR="$state" run "$DOTFILES_DIR/.sync" --no-upgrade --help
    assert_success
    assert_output_contains "Usage:"
    assert_output_not_contains "Setting upgrade=false"
    [[ ! -e "$state" ]]
}

@test "dots with no arguments shows status" {
    # Don't try to create repo in actual dotfiles dir - it already exists
    # Just run the command
    run dots
    assert_success
    assert_output_contains "Dotfiles Status"
}

@test "dots accepts shorthand commands" {
    run dots h
    assert_success
    assert_output_contains "Usage: dots"
}

@test "dots doctor performs health checks and profiling" {
    run dots doctor
    assert_success
    assert_output_contains "Dotfiles Health Check"
    assert_output_contains "Checking symlinks"
    assert_output_contains "Checking dependencies"
    assert_output_contains "Profiling shell startup"
}

@test "dots doctor reports unfolded harness settings drift" {
    mkdir -p "$DOTFILES_STATE_DIR/harness-drift"
    printf 'preserved futureSetting\n' > "$DOTFILES_STATE_DIR/harness-drift/pi-settings"
    run dots doctor
    assert_output_contains "Unfolded harness settings in pi-settings (kept or dropped; see below):"
    assert_output_contains "preserved futureSetting"
}

@test "dots doctor issue count grows with each recorded drift file" {
    # Pin the shell-startup timing check in `dots doctor` so it never adds its
    # own issue. The check times three `zsh -i` runs with `date`. Under heavy
    # load, even a stub zsh plus the `date` forks can average over 500ms and
    # count as slow. A stub zsh and a constant clock make the measured time
    # zero. setup() already put $stub_bin on PATH.
    cat > "$stub_bin/zsh" <<'STUB'
#!/bin/bash
exit 0
STUB
    cat > "$stub_bin/date" <<'STUB'
#!/bin/bash
echo 0
STUB
    chmod +x "$stub_bin/zsh" "$stub_bin/date"
    # Run doctor from a minimal dotfiles tree. Host-dependent checks never run
    # there: bin-doctor, the broker inventory, and VS Code have no files in the
    # tree. A stub chezmoi pins the chezmoi health check. A tree without .git
    # pins the prek hook check to the installed prek binary alone.
    local tree="$TEST_HOME/doctor-tree"
    mkdir -p "$tree/chezmoi/lib"
    cp "$DOTFILES_DIR/chezmoi/lib/drift-gate.sh" "$tree/chezmoi/lib/drift-gate.sh"
    printf '#!/bin/bash\nexit 0\n' > "$stub_bin/chezmoi"
    chmod +x "$stub_bin/chezmoi"
    cd "$tree"
    export DOTFILES_DIR="$tree"

    run dots doctor
    local before=0
    if [[ "$output" =~ Found\ ([0-9]+)\ issue ]]; then before="${BASH_REMATCH[1]}"; fi

    mkdir -p "$DOTFILES_STATE_DIR/harness-drift"
    printf 'preserved a\n' > "$DOTFILES_STATE_DIR/harness-drift/claude-settings"
    printf 'preserved b\n' > "$DOTFILES_STATE_DIR/harness-drift/pi-settings"
    run dots doctor
    local after=0
    if [[ "$output" =~ Found\ ([0-9]+)\ issue ]]; then after="${BASH_REMATCH[1]}"; fi

    [ "$after" -eq $((before + 2)) ]
}

@test "dots doctor reports no harness settings drift when none is recorded" {
    run dots doctor
    assert_output_contains "No unfolded harness settings"
}

@test "dots doctor ignores broken links in the Trash but reports others" {
    mkdir -p "$HOME/.Trash" "$HOME/links"
    ln -s "$HOME/gone" "$HOME/.Trash/latest"
    ln -s "$HOME/gone" "$HOME/links/dead"

    run dots doctor
    assert_output_contains "Broken: $HOME/links/dead"
    assert_output_not_contains ".Trash/latest"
}

@test "dots doctor finds the prek hook from outside the dotfiles checkout" {
    local tree="$TEST_HOME/hook-tree"
    git init -q "$tree"
    printf '#!/bin/sh\n# installed by prek\n' > "$tree/.git/hooks/pre-commit"
    cd "$TEST_HOME"

    DOTFILES_DIR="$tree" run dots doctor
    assert_output_contains "prek hooks installed"
}

@test "dots handles unknown commands gracefully" {
    run dots nonexistent
    assert_failure
    assert_output_contains "Unknown command"
}

@test "dots update shorthand works" {
    local stub_dir="$TEST_HOME/update-dotfiles"
    create_mock_repo "$stub_dir"
    mkdir -p "$stub_dir/bin"
    cp "$DOTFILES_DIR/bin/dots" "$stub_dir/bin/dots"
    cp "$DOTFILES_DIR/.sync-lib.sh" "$stub_dir/.sync-lib.sh"

    DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" u 2>&1
    assert_success
    assert_output_contains "Updating"
}

@test "dots sync shorthand works" {
    run dots s --help 2>&1
    [[ "$output" != *"Unknown command"* ]]
    assert_output_contains "Usage"
}

@test "dots test shorthand works" {
    run dots t --help
    assert_success
}

@test "dots backups command is retired" {
    run dots backups
    assert_failure
    assert_output_contains "Unknown command"
}

@test "dots clean command is retired" {
    run dots clean
    assert_failure
    assert_output_contains "Unknown command"
}

@test "dots rollback points at the git-revert undo path" {
    run dots rollback
    assert_success
    assert_output_contains "git revert"
    assert_output_contains "dots sync"
}

@test "dots sync with no args dispatches to .sync with no extra args" {
    local stub_dir="$TEST_HOME/sync-dotfiles"
    mkdir -p "$stub_dir/bin" "$stub_dir/chezmoi/lib" "$stub_dir/skills"
    cp "$DOTFILES_DIR/bin/dots" "$stub_dir/bin/dots"
    cp "$DOTFILES_DIR/.sync-lib.sh" "$stub_dir/.sync-lib.sh"
    : > "$stub_dir/skills/_registry.yaml"
    cat > "$stub_dir/.sync" <<'STUB'
#!/bin/bash
echo "stub-dotsync argc=$# args=[$*]"
STUB
    cat > "$stub_dir/chezmoi/lib/install-external.sh" <<'STUB'
#!/bin/bash
exit 0
STUB
    chmod +x "$stub_dir/.sync" "$stub_dir/chezmoi/lib/install-external.sh"

    DOTFILES_DIR="$stub_dir" run "$stub_dir/bin/dots" sync
    assert_success
    assert_output_contains "stub-dotsync argc=0 args=[]"
}

# Stub a dotfiles tree + a fake chezmoi on PATH for `dots claude diff`.
# The chezmoi stub echoes its args (or the given body) so tests can assert the
# targets/flags and drive the empty/nonzero code paths.
stub_claude_diff() {
    local stub_dir="$1" chezmoi_body="$2"
    mkdir -p "$stub_dir/bin" "$stub_dir/chezmoi" "$TEST_HOME/fake-bin"
    cp "$DOTFILES_DIR/bin/dots" "$stub_dir/bin/dots"
    printf '#!/bin/bash\n%s\n' "$chezmoi_body" > "$TEST_HOME/fake-bin/chezmoi"
    chmod +x "$TEST_HOME/fake-bin/chezmoi"
}

@test "dots claude diff invokes chezmoi diff on ~/.claude with the repo source" {
    local stub_dir="$TEST_HOME/claude-diff"
    stub_claude_diff "$stub_dir" 'echo "chezmoi-args=[$*]"'
    DOTFILES_DIR="$stub_dir" PATH="$TEST_HOME/fake-bin:$PATH" run "$stub_dir/bin/dots" claude diff
    assert_success
    assert_output_contains "--source $stub_dir/chezmoi diff $HOME/.claude"
}

@test "dots claude diff prints in-sync message when chezmoi diff is empty" {
    local stub_dir="$TEST_HOME/claude-diff"
    stub_claude_diff "$stub_dir" 'exit 0'  # no output, exit 0 == in sync
    DOTFILES_DIR="$stub_dir" PATH="$TEST_HOME/fake-bin:$PATH" run "$stub_dir/bin/dots" claude diff
    assert_success
    assert_output_contains "in sync with the chezmoi source"
}

@test "dots claude diff propagates a nonzero chezmoi exit" {
    local stub_dir="$TEST_HOME/claude-diff"
    stub_claude_diff "$stub_dir" 'exit 3'
    DOTFILES_DIR="$stub_dir" PATH="$TEST_HOME/fake-bin:$PATH" run "$stub_dir/bin/dots" claude diff
    [[ "$status" -eq 3 ]]
    assert_output_contains "chezmoi diff failed (exit 3)"
}

# Plant a modify_settings.json gate + a live settings.json so `dots claude diff`
# runs the halt gate. $2 is the gate script body (controls its exit code).
stub_claude_gate() {
    local stub_dir="$1" gate_body="$2"
    mkdir -p "$stub_dir/chezmoi/dot_claude" "$HOME/.claude"
    printf '#!/bin/sh\n%s\n' "$gate_body" \
        > "$stub_dir/chezmoi/dot_claude/modify_settings.json"
    echo '{}' > "$HOME/.claude/settings.json"
}

@test "dots claude diff surfaces a would-be halt the diff itself cannot see" {
    local stub_dir="$TEST_HOME/claude-diff"
    stub_claude_diff "$stub_dir" 'exit 0'  # chezmoi diff reports "in sync"
    stub_claude_gate "$stub_dir" 'echo "unknown key: env.SSL_CERT_FILE" >&2; exit 1'
    DOTFILES_DIR="$stub_dir" PATH="$TEST_HOME/fake-bin:$PATH" run "$stub_dir/bin/dots" claude diff
    assert_failure
    assert_output_contains "would HALT the next sync"
    assert_output_contains "unknown key: env.SSL_CERT_FILE"
}

@test "dots claude diff repeats the gate's unknown-key warnings" {
    local stub_dir="$TEST_HOME/claude-diff"
    stub_claude_diff "$stub_dir" 'exit 0'
    stub_claude_gate "$stub_dir" 'cat >/dev/null; echo "WARNING: newKey" >&2; exit 0'
    DOTFILES_DIR="$stub_dir" PATH="$TEST_HOME/fake-bin:$PATH" run "$stub_dir/bin/dots" claude diff
    assert_success
    assert_output_contains "WARNING: newKey"
    assert_output_contains "in sync with the chezmoi source"
}

@test "dots claude diff passes the gate then reports in-sync" {
    local stub_dir="$TEST_HOME/claude-diff"
    stub_claude_diff "$stub_dir" 'exit 0'
    stub_claude_gate "$stub_dir" 'cat >/dev/null; exit 0'  # gate OK
    DOTFILES_DIR="$stub_dir" PATH="$TEST_HOME/fake-bin:$PATH" run "$stub_dir/bin/dots" claude diff
    assert_success
    assert_output_contains "in sync with the chezmoi source"
}

@test "dots claude with an unknown action fails with usage" {
    run dots claude bogus
    assert_failure
    assert_output_contains "Usage: dots claude diff"
}

@test "dots claude help mentions ~/.claude.json MCP drift is not covered" {
    run dots help
    assert_success
    assert_output_contains "claude diff"
    assert_output_contains ".claude.json"
}

@test "sync parser upgrades by default and honors --no-upgrade over inherited mode" {
    run bash -c "source '$REAL_DOTFILES_DIR/.sync-lib.sh'; parse_sync_args; printf 'default=%s\\n' \"\$UPGRADE_MODE\"; export UPGRADE_MODE=true; parse_sync_args --no-upgrade; printf 'optout=%s\\n' \"\$UPGRADE_MODE\""
    assert_success
    assert_output_contains "default=true"
    assert_output_contains "optout=false"
}

@test "sync parser leaves inherited settings alone for help" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    DOTFILES_DEV=false
    UPGRADE_MODE=false
    FORCE_PACKAGES=false
    parse_sync_args dev refresh --help
    [[ "$SYNC_HELP" == true ]]
    [[ "$DOTFILES_DEV" == false ]]
    [[ "$UPGRADE_MODE" == false ]]
    [[ "$FORCE_PACKAGES" == false ]]
}
