#!/usr/bin/env bats

load test_helper

setup() {
    setup_test_env
    command -v jq >/dev/null || skip "jq not installed"
    export PLUGIN_LIB="$REAL_DOTFILES_DIR/bin/lib/hallouminate-plugin-sync.sh"
    export UPSTREAM="$TEST_HOME/upstream"
    export CACHE="$HOME/.cache/ap/plugins/hallouminate"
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

@test "sync fast-forwards the Claude marketplace and updates only its user install" {
    run bash -ec 'source "$PLUGIN_LIB"; hallouminate_refresh_clone "$UPSTREAM" main; hallouminate_update_claude'
    [ "$status" -eq 0 ]
    git -C "$UPSTREAM" -c user.name=test -c user.email=test@example.test commit -qm release --allow-empty
    run bash -ec 'source "$PLUGIN_LIB"; hallouminate_refresh_clone "$UPSTREAM" main; hallouminate_update_claude'
    [ "$status" -eq 0 ]
    [ "$(git -C "$CACHE" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
    [ "$(sort -u "$CALLS")" = "claude plugin update hallouminate@hallouminate --scope user --json" ]
}

@test "sync leaves a cache with local edits intact" {
    git clone -q "$UPSTREAM" "$CACHE"
    touch "$CACHE/local"
    run bash -ec 'source "$PLUGIN_LIB"; hallouminate_refresh_clone "$UPSTREAM" main; hallouminate_update_claude'
    [ "$status" -ne 0 ]
    [[ "$output" == *"local changes"* ]]
    [ -f "$CACHE/local" ]
    [ ! -e "$CALLS" ]
}

@test "sync installs from Git on first Codex use" {
    run bash -ec 'source "$PLUGIN_LIB"; hallouminate_update_codex https://example.test/hallouminate main'
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "$(printf '%s\n' 'codex plugin marketplace list --json' 'codex plugin marketplace add https://example.test/hallouminate --ref main --json' 'codex plugin add hallouminate@hallouminate --json')" ]
}

@test "sync refreshes the existing Git marketplace before updating Codex" {
    echo '{"marketplaces":[{"name":"hallouminate","marketplaceSource":{"sourceType":"git","source":"https://example.test/hallouminate.git"}}]}' > "$TEST_HOME/marketplaces.json"
    run bash -ec 'source "$PLUGIN_LIB"; hallouminate_update_codex https://example.test/hallouminate main'
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "$(printf '%s\n' 'codex plugin marketplace list --json' 'codex plugin marketplace upgrade hallouminate --json' 'codex plugin add hallouminate@hallouminate --json')" ]
}

@test "sync refreshes the legacy local Codex marketplace without replacing its registration" {
    jq -n --arg path "$CACHE" '{marketplaces:[{name:"hallouminate",marketplaceSource:{sourceType:"local",source:$path}}]}' > "$TEST_HOME/marketplaces.json"
    run bash -ec 'source "$PLUGIN_LIB"; hallouminate_update_codex "$UPSTREAM" main'
    [ "$status" -eq 0 ]
    [ "$(git -C "$CACHE" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
    [ "$(cat "$CALLS")" = "$(printf '%s\n' 'codex plugin marketplace list --json' 'codex plugin add hallouminate@hallouminate --json')" ]
}
