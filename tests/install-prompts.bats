#!/usr/bin/env bats
# shellcheck disable=SC1090,SC2034,SC2317
# Tests for chezmoi/lib/install-prompts.sh — wires the tilth preamble plus
# agents/preamble.md as the replacement Codex system prompt.

load test_helper

setup() {
    setup_test_env
    LIB="$REAL_DOTFILES_DIR/chezmoi/lib/install-prompts.sh"
    PREAMBLE_SRC="$TEST_HOME/preamble.md"
    cat > "$PREAMBLE_SRC" <<'MD'
# Preamble — MCP tool routing

Test preamble content for assertion checks.
MD
    export CODEX_HOME="$TEST_HOME/.codex"
    # Default: no tilth, so each installed copy equals the source preamble.
    export TILTH_BIN="$TEST_HOME/no-tilth"
}

# Fake tilth with `preamble --append FILE` (tilth#475).
_fake_tilth() {
    TILTH_BIN="$TEST_HOME/tilth"
    cat > "$TILTH_BIN" <<'SH'
#!/bin/sh
[ "$1" = preamble ] && [ "$2" = --append ] || exit 2
printf '# tilth agent preamble\n\n'
cat "$3"
SH
    chmod +x "$TILTH_BIN"
}

teardown() { teardown_test_env; }

# ── usage / arg handling ─────────────────────────────────────────────────────

@test "install-prompts.sh exits 2 with no args" {
    run bash "$LIB"
    [[ "$status" -eq 2 ]]
    assert_output_contains "Usage:"
}

@test "install-prompts.sh is a no-op when preamble file is missing" {
    INSTALL_PROMPTS_HAVE_CODEX=1 \
        run bash "$LIB" "$TEST_HOME/does-not-exist.md"
    assert_success
    [[ ! -e "$CODEX_HOME/preamble.md" ]]
}

# ── Codex wiring ─────────────────────────────────────────────────────────────

@test "install-prompts.sh skips Codex when codex CLI is missing" {
    INSTALL_PROMPTS_HAVE_CODEX=0 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    assert_output_contains "Skipped Codex wiring"
    [[ ! -e "$CODEX_HOME/preamble.md" ]]
}

@test "install-prompts.sh copies preamble.md to \$CODEX_HOME/preamble.md when codex is present" {
    INSTALL_PROMPTS_HAVE_CODEX=1 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    assert_file_exists "$CODEX_HOME/preamble.md"
    diff "$PREAMBLE_SRC" "$CODEX_HOME/preamble.md"
}

@test "install-prompts.sh writes the tilth preamble plus preamble.md for Codex and OpenCode" {
    _fake_tilth
    export OPENCODE_HOME="$TEST_HOME/.config/opencode"
    INSTALL_PROMPTS_HAVE_CODEX=1 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    local dest
    for dest in "$CODEX_HOME/preamble.md" "$OPENCODE_HOME/preamble.md"; do
        [ "$(head -n1 "$dest")" = "# tilth agent preamble" ]
        diff "$PREAMBLE_SRC" <(tail -n +3 "$dest")
        [ "$(stat -c %a "$dest" 2>/dev/null || stat -f %Lp "$dest")" = 644 ]
    done
    [ -z "$(find "$CODEX_HOME" "$OPENCODE_HOME" -name 'preamble.md.*')" ]
}

@test "install-prompts.sh copies preamble.md alone when tilth lacks --append" {
    printf '#!/bin/sh\nexit 2\n' > "$TEST_HOME/old-tilth"
    chmod +x "$TEST_HOME/old-tilth"
    export TILTH_BIN="$TEST_HOME/old-tilth"
    INSTALL_PROMPTS_HAVE_CODEX=1 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    assert_output_contains "--append unavailable"
    diff "$PREAMBLE_SRC" "$CODEX_HOME/preamble.md"
    [ -z "$(find "$CODEX_HOME" -name 'preamble.md.*')" ]
}

@test "install-prompts.sh skips config.toml edit when it doesn't exist yet" {
    INSTALL_PROMPTS_HAVE_CODEX=1 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    assert_output_contains "Skipped"
    assert_output_contains "config.toml"
    [[ ! -e "$CODEX_HOME/config.toml" ]]
}

@test "install-prompts.sh sets model_instructions_file in existing config.toml" {
    mkdir -p "$CODEX_HOME"
    cat > "$CODEX_HOME/config.toml" <<'TOML'
approval_policy = "on-request"
sandbox_mode = "workspace-write"
TOML
    INSTALL_PROMPTS_HAVE_CODEX=1 INSTALL_PROMPTS_HAVE_YQ=1 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    grep -q "model_instructions_file" "$CODEX_HOME/config.toml"
    local set_path
    set_path="$(yq -p=toml '.model_instructions_file' "$CODEX_HOME/config.toml")"
    [[ "$set_path" == "$CODEX_HOME/preamble.md" ]]
    # Other keys must survive.
    grep -q 'approval_policy = "on-request"' "$CODEX_HOME/config.toml"
    grep -q 'sandbox_mode = "workspace-write"' "$CODEX_HOME/config.toml"
}

@test "install-prompts.sh is idempotent on the config.toml edit" {
    mkdir -p "$CODEX_HOME"
    cat > "$CODEX_HOME/config.toml" <<'TOML'
approval_policy = "on-request"
TOML
    INSTALL_PROMPTS_HAVE_CODEX=1 INSTALL_PROMPTS_HAVE_YQ=1 \
        bash "$LIB" "$PREAMBLE_SRC"
    local before; before=$(shasum -a 256 "$CODEX_HOME/config.toml" | awk '{print $1}')
    INSTALL_PROMPTS_HAVE_CODEX=1 INSTALL_PROMPTS_HAVE_YQ=1 \
        bash "$LIB" "$PREAMBLE_SRC"
    local after; after=$(shasum -a 256 "$CODEX_HOME/config.toml" | awk '{print $1}')
    [[ "$before" == "$after" ]]
}

@test "install-prompts.sh skips config.toml edit when yq is unavailable" {
    mkdir -p "$CODEX_HOME"
    cat > "$CODEX_HOME/config.toml" <<'TOML'
approval_policy = "on-request"
TOML
    INSTALL_PROMPTS_HAVE_CODEX=1 INSTALL_PROMPTS_HAVE_YQ=0 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    assert_output_contains "yq not installed"
    ! grep -q "model_instructions_file" "$CODEX_HOME/config.toml"
}


# ── regression: model_instructions_file must stay a root-level key (#262) ─────

@test "install-prompts.sh keeps model_instructions_file at root when config.toml ends with a [section]" {
    mkdir -p "$CODEX_HOME"
    cat > "$CODEX_HOME/config.toml" <<'TOML'
approval_policy = "on-request"

[tui.model_availability_nux]
seen = true
TOML
    INSTALL_PROMPTS_HAVE_CODEX=1 INSTALL_PROMPTS_HAVE_YQ=1 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    # Codex reads model_instructions_file as a ROOT key. The old yq -i append
    # dropped it inside the trailing [tui.*] table, so the root read returned "".
    local root_path nested_path seen_val
    root_path="$(yq -p=toml '.model_instructions_file // ""' "$CODEX_HOME/config.toml")"
    nested_path="$(yq -p=toml '.tui.model_availability_nux.model_instructions_file // ""' "$CODEX_HOME/config.toml")"
    seen_val="$(yq -p=toml '.tui.model_availability_nux.seen' "$CODEX_HOME/config.toml")"
    # Single compound assertion so ANY mismatch fails the test (bats checks only
    # the final command's status): root key set, not nested in [tui.*], table kept.
    [[ "$root_path" == "$CODEX_HOME/preamble.md" ]] \
        && [[ "$nested_path" == "" ]] \
        && [[ "$seen_val" == "true" ]]
}

@test "install-prompts.sh does not accumulate duplicate model_instructions_file across runs with a trailing [section]" {
    mkdir -p "$CODEX_HOME"
    cat > "$CODEX_HOME/config.toml" <<'TOML'
approval_policy = "on-request"

[tui.model_availability_nux]
seen = true
TOML
    for _ in 1 2 3; do
        INSTALL_PROMPTS_HAVE_CODEX=1 INSTALL_PROMPTS_HAVE_YQ=1 \
            bash "$LIB" "$PREAMBLE_SRC"
    done
    [[ "$(grep -c 'model_instructions_file' "$CODEX_HOME/config.toml")" -eq 1 ]]
}

# ── OpenCode wiring ──────────────────────────────────────────────────────────

@test "install-prompts.sh copies preamble.md to \$OPENCODE_HOME/preamble.md" {
    export OPENCODE_HOME="$TEST_HOME/.config/opencode"
    INSTALL_PROMPTS_HAVE_CODEX=0 \
        run bash "$LIB" "$PREAMBLE_SRC"
    assert_success
    assert_file_exists "$OPENCODE_HOME/preamble.md"
    diff "$PREAMBLE_SRC" "$OPENCODE_HOME/preamble.md"
}

@test "opencode instructions reference the installed preamble path" {
    # OpenCode expands the home-relative prefix itself, so compare in yq.
    run yq -e '.opencode.config.instructions[0] == "~/.config/opencode/preamble.md"' \
        "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/opencode.yaml"
    assert_success
}

# ── chezmoi script order ─────────────────────────────────────────────────────

# Build a chezmoi source in $repo with the real prompts script and a fake tilth
# in $bin. chezmoi orders scripts by name, so keep the real file names. The
# Claude reconcile is a stub that fails, because such a failure must not block
# the preambles.
_script_order_repo() {
    local real="$REAL_DOTFILES_DIR/chezmoi/.chezmoiscripts" prompts_tmpl
    prompts_tmpl="$(grep -l 'lib/install-prompts.sh"' "$real"/*)"
    assert_file_exists "$prompts_tmpl"
    assert_file_exists "$real/run_after_install-tilth.sh.tmpl"
    assert_file_exists "$real/run_onchange_after_sync-claude-mcps.sh.tmpl"
    mkdir -p "$scripts" "$repo/chezmoi/lib" "$repo/agents" "$bin"
    cp "$prompts_tmpl" "$scripts/"
    cp "$LIB" "$repo/chezmoi/lib/"
    cp "$PREAMBLE_SRC" "$repo/agents/preamble.md"
    printf '#!/bin/sh\nexit 1\n' > "$scripts/run_onchange_after_sync-claude-mcps.sh.tmpl"

    echo 0 > "$TEST_HOME/tilth-build"
    cat > "$bin/tilth" <<SH
#!/bin/sh
printf 'tilth build %s\n' "\$(cat "$TEST_HOME/tilth-build")"
cat "\$3"
SH
    chmod +x "$bin/tilth"
}

@test "each chezmoi apply installs the preamble of the tilth build that it upgrades to" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"

    local repo="$TEST_HOME/repo" bin="$TEST_HOME/bin" build
    local scripts="$repo/chezmoi/.chezmoiscripts"
    _script_order_repo
    # The second apply proves that a tilth upgrade alone re-runs the script.
    for build in 1 2; do
        printf '#!/bin/sh\necho %s > "%s"\n' "$build" "$TEST_HOME/tilth-build" \
            > "$scripts/run_after_install-tilth.sh.tmpl"
        run env -u TILTH_BIN HOME="$TEST_HOME" PATH="$bin:$PATH" \
            OPENCODE_HOME="$TEST_HOME/.config/opencode" INSTALL_PROMPTS_HAVE_CODEX=1 \
            chezmoi --source "$repo/chezmoi" --destination "$TEST_HOME" \
            --config "$TEST_HOME/chezmoi.toml" \
            --persistent-state "$TEST_HOME/chezmoistate.boltdb" \
            --cache "$TEST_HOME/chezmoi-cache" apply --force
        assert_failure
        assert_output_contains "sync-claude-mcps.sh"
        [ "$(head -n1 "$CODEX_HOME/preamble.md")" = "tilth build $build" ]
        [ "$(head -n1 "$TEST_HOME/.config/opencode/preamble.md")" = "tilth build $build" ]
    done
}
