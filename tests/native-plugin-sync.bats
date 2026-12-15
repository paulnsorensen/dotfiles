#!/usr/bin/env bats

load test_helper

setup() {
    setup_test_env
    command -v jq >/dev/null || skip "jq not installed"
    export PLUGIN_LIB="$REAL_DOTFILES_DIR/bin/lib/native-plugin-sync.sh"
    export UPSTREAM="$TEST_HOME/upstream"
    export CACHE="$HOME/.cache/ap/plugins/example"
    export CODEX_HOME="$HOME/.codex" CLAUDE_CONFIG_DIR="$HOME/.claude"
    mkdir -p "$CODEX_HOME"
    export CALLS="$TEST_HOME/calls"
    export PATH="$TEST_HOME/bin:$PATH"
    mkdir -p "$TEST_HOME/bin"
    git init -q -b main "$UPSTREAM"
    git -C "$UPSTREAM" -c user.name=test -c user.email=test@example.test commit -qm initial --allow-empty
    export GIT_ALLOW_PROTOCOL=file

    cat > "$TEST_HOME/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude $*" >> "$CALLS"
EOF
    cat > "$TEST_HOME/bin/codex" <<'EOF'
#!/usr/bin/env bash
echo "codex $*" >> "$CALLS"
if [[ $* == 'plugin marketplace list --json' ]]; then
    cat "$TEST_HOME/marketplaces.json"
fi
EOF
    chmod +x "$TEST_HOME/bin/"*
    echo '{"marketplaces":[]}' > "$TEST_HOME/marketplaces.json"
}

teardown() {
    teardown_test_env
}

@test "sync uses registry keys and harness-specific marketplace names" {
    cat > "$TEST_HOME/registry.yaml" <<EOF
plugins:
  example:
    git: "$UPSTREAM"
    branch: main
    native: true
    harnesses: [claude, codex]
  claude-only:
    path: "$TEST_HOME/path"
    native: [claude]
    harnesses: [claude, codex]
  ignored:
    git: /nonexistent
    branch: main
    native: false
    harnesses: [claude, codex]
EOF
    local root="$HOME/.cache/ap/plugins/example"
    mkdir -p "$UPSTREAM/.claude-plugin" "$UPSTREAM/.agents/plugins" "$HOME/.claude/plugins"
    echo '{"name":"claude-market","plugins":[{"name":"example"},{"name":"claude-only"}]}' > "$UPSTREAM/.claude-plugin/marketplace.json"
    echo '{"name":"codex-market","plugins":[{"name":"example"}]}' > "$UPSTREAM/.agents/plugins/marketplace.json"
    # Give the path plugin its own marketplace, as the real Claude index requires.
    mkdir -p "$TEST_HOME/path/.claude-plugin"
    echo '{"name":"path-market","plugins":[{"name":"claude-only"}]}' > "$TEST_HOME/path/.claude-plugin/marketplace.json"
    jq -n --arg path "$root" --arg local "$TEST_HOME/path" '{"claude-market":{source:{source:"directory",path:$path}},"path-market":{source:{source:"directory",path:$local}}}' > "$HOME/.claude/plugins/known_marketplaces.json"
    git -C "$UPSTREAM" add .
    git -C "$UPSTREAM" -c user.name=test -c user.email=test@example.test commit -qm manifests
    run bash -euc 'source "$PLUGIN_LIB"; native_plugins_prepare "$TEST_HOME/registry.yaml"; native_plugins_update'
    [ "$status" -eq 0 ]
    [ "$(git -C "$root" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
    [[ "$(cat "$CALLS")" == *"claude plugin install example@claude-market --scope user --json"* ]]
    [[ "$(cat "$CALLS")" == *"claude plugin install claude-only@path-market --scope user --json"* ]]
    [[ "$(cat "$CALLS")" == *"codex plugin add example@codex-market --json"* ]]
    [[ "$(cat "$CALLS")" != *"codex plugin add claude-only"* ]]
    echo '{"plugins":{"example@claude-market":[{"scope":"user"},{"scope":"project"}],"claude-only@path-market":[{"scope":"user"}]}}' > "$HOME/.claude/plugins/installed_plugins.json"
    git -C "$UPSTREAM" -c user.name=test -c user.email=test@example.test commit -qm release --allow-empty
    run bash -euc 'source "$PLUGIN_LIB"; native_plugins_prepare "$TEST_HOME/registry.yaml"; native_plugins_update'
    [ "$status" -eq 0 ]
    [ "$(git -C "$root" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
    [[ "$(cat "$CALLS")" == *"claude plugin update example@claude-market --scope user --json"* ]]
    [[ "$(cat "$CALLS")" != *"--scope project"* ]]
}

@test "sync fast-forwards a clean cache and leaves local commits and edits alone" {
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_refresh_clone "$CACHE" "$UPSTREAM" main'
    [ "$status" -eq 0 ]
    git -C "$UPSTREAM" -c user.name=test -c user.email=test@example.test commit -qm release --allow-empty
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_refresh_clone "$CACHE" "$UPSTREAM" main'
    [ "$status" -eq 0 ]
    [ "$(git -C "$CACHE" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
    git -C "$CACHE" -c user.name=test -c user.email=test@example.test commit -qm local --allow-empty
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_refresh_clone "$CACHE" "$UPSTREAM" main'
    [ "$status" -ne 0 ]
    [[ "$output" == *"local commits"* ]]
    touch "$CACHE/local"
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_refresh_clone "$CACHE" "$UPSTREAM" main'
    [ "$status" -ne 0 ]
    [[ "$output" == *"local changes"* ]]
    [ -f "$CACHE/local" ]
    [ ! -e "$CALLS" ]
}

write_codex_marketplace() {
    mkdir -p "$CACHE/.agents/plugins"
    echo '{"name":"vendor","plugins":[{"name":"example"}]}' > "$CACHE/.agents/plugins/marketplace.json"
}

@test "sync upgrades a matching Codex Git marketplace before updating its plugin" {
    write_codex_marketplace
    jq -n --arg root "$UPSTREAM" '{marketplaces:[{name:"vendor",root:$root,marketplaceSource:{sourceType:"git",source:"https://example.test/tool.git"}}]}' > "$TEST_HOME/marketplaces.json"
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_update_codex example "$CACHE" https://example.test/tool stable'
    [ "$status" -ne 0 ]
    [[ "$output" == *"not on branch stable"* ]]
    [ "$(cat "$CALLS")" = "codex plugin marketplace list --json" ]
    : > "$CALLS"
    printf '[marketplaces.vendor]\nref = "stable"\n' > "$CODEX_HOME/config.toml"
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_update_codex example "$CACHE" https://example.test/tool main'
    [ "$status" -ne 0 ]
    [[ "$output" == *"uses ref stable"* ]]
    [ "$(cat "$CALLS")" = "codex plugin marketplace list --json" ]
    : > "$CALLS"
    printf '[marketplaces.vendor]\nref = "main"\n' > "$CODEX_HOME/config.toml"
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_update_codex example "$CACHE" https://example.test/tool main'
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "$(printf '%s\n' 'codex plugin marketplace list --json' 'codex plugin marketplace upgrade vendor --json' 'codex plugin add example@vendor --json')" ]
}

@test "sync keeps a matching Codex local registration and rejects a foreign one" {
    write_codex_marketplace
    jq -n --arg path "$CACHE" '{marketplaces:[{name:"vendor",marketplaceSource:{sourceType:"local",source:$path}}]}' > "$TEST_HOME/marketplaces.json"
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_update_codex example "$CACHE" "$UPSTREAM" main'
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "$(printf '%s\n' 'codex plugin marketplace list --json' 'codex plugin add example@vendor --json')" ]
    echo '{"marketplaces":[{"name":"vendor","marketplaceSource":{"sourceType":"local","source":"/elsewhere"}}]}' > "$TEST_HOME/marketplaces.json"
    run bash -ec 'source "$PLUGIN_LIB"; native_plugin_update_codex example "$CACHE" "$UPSTREAM" main'
    [ "$status" -ne 0 ]
    [[ "$output" == *"different source"* ]]
    [ "$(sort -u "$CALLS")" = "$(printf '%s\n' 'codex plugin add example@vendor --json' 'codex plugin marketplace list --json')" ]
}
