#!/usr/bin/env bats
# shellcheck disable=SC1090,SC2034,SC2317
# Tests for the shared sync helpers and Claude plugin sync.

load test_helper

SYNC_COMMON="$REAL_DOTFILES_DIR/claude/lib/sync-common.sh"
PLUGIN_SYNC="$REAL_DOTFILES_DIR/claude/plugins/sync.sh"

setup() {
    setup_test_env
    # sync.sh resolves the live settings via CLAUDE_SETTINGS_FILE — start each
    # test clean so a fixture path can't leak across tests.
    unset CLAUDE_SETTINGS_FILE
    export MOCK_BIN="$TEST_HOME/bin"
    mkdir -p "$MOCK_BIN"
    export CLAUDE_LOG="$TEST_HOME/claude.log"
    cat > "$MOCK_BIN/claude" << 'MOCK'
#!/bin/bash
echo "claude $*" >> "${CLAUDE_LOG:-/dev/null}"
exit 0
MOCK
    chmod +x "$MOCK_BIN/claude"
    export PATH="$MOCK_BIN:$PATH"
}

teardown() { teardown_test_env; }


create_mock_sync_dir() {
    local src_script="$1" name="$2"
    local mock_dir="$TEST_HOME/$name"
    mkdir -p "$mock_dir" "$mock_dir/../lib"
    cp "$SYNC_COMMON" "$mock_dir/../lib/sync-common.sh"
    cp "$src_script" "$mock_dir/sync.sh"
    echo "$mock_dir"
}

write_plugin_fixtures() {
    cat > "$TEST_HOME/plugin-registry.yaml" << 'YAML'
plugins:
  formatter@official:
    description: Code formatter
    scope: user
    load: true
  linter@community:
    description: Code linter
    scope: user
    load: false
YAML
    cat > "$TEST_HOME/settings.json" << 'JSON'
{ "enabledPlugins": {} }
JSON
}


@test "sync_parse_args sets DRY_RUN=true with --dry-run" {
    source "$SYNC_COMMON"
    DRY_RUN=false
    sync_parse_args --dry-run
    [[ "$DRY_RUN" == "true" ]]
}

@test "sync_parse_args sets FORCE=true with --force" {
    source "$SYNC_COMMON"
    FORCE=false
    sync_parse_args --force
    [[ "$FORCE" == "true" ]]
}

@test "sync_parse_args --help exits 0 with usage" {
    source "$SYNC_COMMON"
    run sync_parse_args --help
    assert_success
    assert_output_contains "Usage:"
    assert_output_contains "--dry-run"
}


@test "sync_check_deps fails when claude is missing" {
    rm -f "$MOCK_BIN/claude"
    ln -sf "$(command -v yq)" "$MOCK_BIN/yq"
    ln -sf "$(command -v jq)" "$MOCK_BIN/jq"
    PATH="$MOCK_BIN:/usr/bin:/bin" run bash -c "source '$SYNC_COMMON' && sync_check_deps"
    assert_failure
    assert_output_contains "claude not found"
}

@test "sync_check_deps fails when yq is missing" {
    source "$SYNC_COMMON"
    local d="$TEST_HOME/deps-bin" && mkdir -p "$d"
    cp "$MOCK_BIN/claude" "$d/claude"
    ln -sf "$(command -v jq)" "$d/jq"
    PATH="$d" run sync_check_deps
    assert_failure
    assert_output_contains "yq not found"
}

@test "sync_check_deps fails when jq is missing" {
    source "$SYNC_COMMON"
    local d="$TEST_HOME/deps-bin" && mkdir -p "$d"
    cp "$MOCK_BIN/claude" "$d/claude"
    ln -sf "$(command -v yq)" "$d/yq"
    PATH="$d" run sync_check_deps
    assert_failure
    assert_output_contains "jq not found"
}

@test "sync_check_deps passes when all deps present" {
    source "$SYNC_COMMON"
    run sync_check_deps
    assert_success
}


@test "sync_compute_diff correctly computes TO_ADD" {
    source "$SYNC_COMMON"
    DESIRED_NAMES=$'alpha\nbeta\ngamma'; CURRENT_NAMES=$'alpha'
    sync_compute_diff
    [[ "$TO_ADD" == *"beta"* && "$TO_ADD" == *"gamma"* && "$TO_ADD" != *"alpha"* ]]
}

@test "sync_compute_diff correctly computes TO_REMOVE" {
    source "$SYNC_COMMON"
    DESIRED_NAMES=$'alpha'; CURRENT_NAMES=$'alpha\nobsolete'
    sync_compute_diff
    [[ "$TO_REMOVE" == *"obsolete"* && "$TO_REMOVE" != *"alpha"* ]]
}

@test "sync_compute_diff correctly computes EXISTING" {
    source "$SYNC_COMMON"
    DESIRED_NAMES=$'alpha\nbeta'; CURRENT_NAMES=$'alpha\nbeta\nextra'
    sync_compute_diff
    [[ "$EXISTING" == *"alpha"* && "$EXISTING" == *"beta"* ]]
}

@test "sync_compute_diff sets correct counts" {
    source "$SYNC_COMMON"
    DESIRED_NAMES=$'alpha\nbeta\ngamma'; CURRENT_NAMES=$'beta\ndelta'
    sync_compute_diff
    [[ "$desired_count" -eq 3 && "$current_count" -eq 2 ]]
    [[ "$add_count" -eq 2 && "$remove_count" -eq 1 ]]
}


@test "sync_show_plan returns 1 when everything in sync" {
    source "$SYNC_COMMON"
    TO_ADD=""; TO_REMOVE=""; EXISTING="alpha"
    desired_count=1; current_count=1
    run sync_show_plan "items"
    assert_failure
    assert_output_contains "Everything in sync"
}

@test "sync_show_plan returns 0 and shows add/remove when diff exists" {
    source "$SYNC_COMMON"
    TO_ADD="newone"; TO_REMOVE="oldone"; EXISTING=""
    desired_count=1; current_count=1; add_count=1; remove_count=1
    get_description() { echo "test desc"; }
    export -f get_description
    run sync_show_plan "items"
    assert_success
    assert_output_contains "To add"
    assert_output_contains "newone"
    assert_output_contains "Not in registry"
    assert_output_contains "oldone"
}


@test "sync_handle_removals with force+dry-run shows [dry-run]" {
    source "$SYNC_COMMON"
    FORCE=true; DRY_RUN=true; TO_REMOVE="stale-mcp"
    get_item_scope() { echo "user"; }
    remove_item() { return 0; }
    run sync_handle_removals "MCPs"
    assert_success
    assert_output_contains "[dry-run]"
    assert_output_contains "Would remove"
    assert_output_contains "stale-mcp"
}

@test "sync_handle_removals with force removes items" {
    source "$SYNC_COMMON"
    FORCE=true; DRY_RUN=false; TO_REMOVE="stale-mcp"
    get_item_scope() { echo "user"; }
    remove_item() { return 0; }
    run sync_handle_removals "MCPs"
    assert_success
    assert_output_contains "Removing stale-mcp"
    assert_output_contains "done"
}

@test "sync_handle_removals without force skips in non-interactive" {
    run bash -c "
        source '$SYNC_COMMON'
        FORCE=false; DRY_RUN=false; TO_REMOVE='stale-mcp'
        get_item_scope() { echo 'user'; }
        remove_item() { return 0; }
        sync_handle_removals 'MCPs' </dev/null
    "
    assert_success
    assert_output_contains "Keeping stale-mcp"
}


write_local_plugin_fixtures() {
    local dotfiles_root="$1"
    local plugin_dir="$dotfiles_root/claude/plugins/local/my-plugin"
    mkdir -p "$plugin_dir/.claude-plugin"
    echo '{"name": "my-plugin"}' > "$plugin_dir/.claude-plugin/plugin.json"

    cat > "$dotfiles_root/claude/plugins/registry.yaml" << 'YAML'
plugins:
  formatter@official:
    description: Code formatter
    scope: user
    load: true
  my-plugin@my-plugin:
    description: Local test plugin
    scope: user
    load: true
    path: claude/plugins/local/my-plugin
YAML

    cat > "$dotfiles_root/claude/settings.json" << 'JSON'
{
  "enabledPlugins": {},
  "extraKnownMarketplaces": {}
}
JSON
    # sync.sh now targets the live ~/.claude/settings.json; point that at the
    # fixture so the test stays hermetic.
    export CLAUDE_SETTINGS_FILE="$dotfiles_root/claude/settings.json"
}


# NOTE: marketplace path resolution WRITING to settings.json moved to
# modify_settings.json (covered by claude-settings.bats). sync.sh now only
# registers the marketplace with the CLI — see the "registered with the CLI"
# test below and tests/plugin-sync.bats.

@test "plugin sync: local marketplace dry-run does not modify settings" {
    local dotfiles_root
    dotfiles_root="$(mkdir -p "$TEST_HOME/dotfiles" && cd "$TEST_HOME/dotfiles" && pwd -P)"
    local claude_dir="$dotfiles_root/claude"
    local mock_dir="$claude_dir/plugins"
    mkdir -p "$mock_dir" "$claude_dir/lib"
    cp "$SYNC_COMMON" "$claude_dir/lib/sync-common.sh"
    cp "$PLUGIN_SYNC" "$mock_dir/sync.sh"

    write_local_plugin_fixtures "$dotfiles_root"

    run bash "$mock_dir/sync.sh" --dry-run
    assert_success
    assert_output_contains "[dry-run]"
    assert_output_contains "my-plugin"

    local actual_path
    actual_path=$(jq -r '.extraKnownMarketplaces["my-plugin"].source.path // "missing"' "$claude_dir/settings.json")
    [[ "$actual_path" == "missing" ]]
}

# NOTE: "corrects wrong path" / "skips when path already correct" tested the
# settings.json marketplace-write path, which moved to modify_settings.json.
# sync.sh no longer reconciles settings.json — it registers idempotently with
# the CLI on every run (next test).

@test "plugin sync: local marketplace is registered with the CLI (marketplace add)" {
    # Regression: jq-writing extraKnownMarketplaces alone does NOT make a
    # marketplace installable — the sync must also run `claude plugin
    # marketplace add <path>` so the CLI fetches/registers it. Without this a
    # freshly-added local plugin (milknado) fails to install on first sync.
    local dotfiles_root
    dotfiles_root="$(mkdir -p "$TEST_HOME/dotfiles" && cd "$TEST_HOME/dotfiles" && pwd -P)"
    local claude_dir="$dotfiles_root/claude"
    local mock_dir="$claude_dir/plugins"
    mkdir -p "$mock_dir" "$claude_dir/lib"
    cp "$SYNC_COMMON" "$claude_dir/lib/sync-common.sh"
    cp "$PLUGIN_SYNC" "$mock_dir/sync.sh"

    write_local_plugin_fixtures "$dotfiles_root"

    run bash "$mock_dir/sync.sh"
    assert_success

    local mp_path="$dotfiles_root/claude/plugins/local/my-plugin"
    grep -qF "plugin marketplace add $mp_path" "$CLAUDE_LOG"
}

@test "plugin sync: local marketplace dry-run skips CLI registration" {
    local dotfiles_root
    dotfiles_root="$(mkdir -p "$TEST_HOME/dotfiles" && cd "$TEST_HOME/dotfiles" && pwd -P)"
    local claude_dir="$dotfiles_root/claude"
    local mock_dir="$claude_dir/plugins"
    mkdir -p "$mock_dir" "$claude_dir/lib"
    cp "$SYNC_COMMON" "$claude_dir/lib/sync-common.sh"
    cp "$PLUGIN_SYNC" "$mock_dir/sync.sh"

    write_local_plugin_fixtures "$dotfiles_root"

    run bash "$mock_dir/sync.sh" --dry-run
    assert_success
    [ ! -f "$CLAUDE_LOG" ] || ! grep -q "plugin marketplace add" "$CLAUDE_LOG"
}

@test "plugin sync: registers a path marketplace whose marketplace.json names it" {
    # Regression: vaudeville@paulnsorensen — the plugin and marketplace names
    # differ, but the source dir's marketplace.json names the marketplace.
    # A path entry with no matching marketplace.json (a shared name such as
    # `local`) stays unregistered.
    local dotfiles_root
    dotfiles_root="$(mkdir -p "$TEST_HOME/dotfiles" && cd "$TEST_HOME/dotfiles" && pwd -P)"
    local claude_dir="$dotfiles_root/claude"
    local mock_dir="$claude_dir/plugins"
    mkdir -p "$mock_dir" "$claude_dir/lib"
    cp "$SYNC_COMMON" "$claude_dir/lib/sync-common.sh"
    cp "$PLUGIN_SYNC" "$mock_dir/sync.sh"

    local named="$dotfiles_root/src/widget" shared="$dotfiles_root/src/shared"
    mkdir -p "$named/.claude-plugin" "$shared/.claude-plugin"
    echo '{"name": "acme", "plugins": [{"name": "widget"}]}' > "$named/.claude-plugin/marketplace.json"
    cat > "$mock_dir/registry.yaml" << 'YAML'
plugins:
  widget@acme:
    scope: user
    load: true
    path: src/widget
  gadget@local:
    scope: user
    load: true
    path: src/shared
YAML

    run bash "$mock_dir/sync.sh"
    assert_success

    grep -qF "plugin marketplace add $named" "$CLAUDE_LOG"
    ! grep -qF "plugin marketplace add $shared" "$CLAUDE_LOG"
}


@test "plugin sync: missing registry file exits with error" {
    local mock_dir
    mock_dir=$(create_mock_sync_dir "$PLUGIN_SYNC" "plugin-noreg")
    run bash "$mock_dir/sync.sh"
    assert_failure
    assert_output_contains "Registry file not found"
}

@test "plugin sync: dry-run shows plan without executing" {
    write_plugin_fixtures
    local claude_dir="$TEST_HOME/mock-claude"
    local mock_dir="$claude_dir/plugins"
    mkdir -p "$mock_dir" "$claude_dir/lib"
    cp "$SYNC_COMMON" "$claude_dir/lib/sync-common.sh"
    cp "$PLUGIN_SYNC" "$mock_dir/sync.sh"
    cp "$TEST_HOME/plugin-registry.yaml" "$mock_dir/registry.yaml"
    cp "$TEST_HOME/settings.json" "$claude_dir/settings.json"
    export CLAUDE_SETTINGS_FILE="$claude_dir/settings.json"
    run bash "$mock_dir/sync.sh" --dry-run
    assert_success
    assert_output_contains "[dry-run]"
    assert_output_contains "formatter@official"
    assert_output_contains "linter@community"
    [ ! -f "$CLAUDE_LOG" ] || ! grep -q "claude plugin install" "$CLAUDE_LOG"
}


# NOTE: gated-plugin enabledPlugins composition and gated-off marketplace
# cleanup moved to modify_settings.json (the single writer of settings.json
# plugin keys). Gate-filtered enabledPlugins/extraKnownMarketplaces composition
# is covered by tests/claude-settings.bats; sync.sh's gate-filtered CLI
# registration + installed_plugins.json removal diff by tests/plugin-sync.bats.
