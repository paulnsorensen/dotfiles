#!/usr/bin/env bats
# shellcheck disable=SC1090,SC2016,SC2034,SC2317
# Tests for chezmoi/lib/install-agents-doc.sh — copies a single shared agents
# doc to one or more harness-specific target paths, replacing any pre-existing
# symlink (legacy claude/.sync layout) with a real file.

load test_helper

setup() {
    setup_test_env
    INSTALLER="$REAL_DOTFILES_DIR/chezmoi/lib/install-agents-doc.sh"
    SRC="$TEST_HOME/agents/AGENTS.md"
    mkdir -p "$TEST_HOME/agents"
    cat > "$SRC" <<'DOC'
# Shared agent preferences
This file is the source of truth.
DOC
}

teardown() { teardown_test_env; }

@test "install-agents-doc.sh prints usage and exits 2 with < 2 args" {
    run bash "$INSTALLER"
    [[ "$status" -eq 2 ]]
    assert_output_contains "Usage:"
    run bash "$INSTALLER" "$SRC"
    [[ "$status" -eq 2 ]]
}

@test "install-agents-doc.sh fails when source file is missing" {
    run bash "$INSTALLER" "$TEST_HOME/does-not-exist.md" "$TEST_HOME/.claude/CLAUDE.md"
    assert_failure
    assert_output_contains "source not found"
}

@test "install-agents-doc.sh copies to a single target path" {
    local target="$TEST_HOME/.claude/CLAUDE.md"
    run bash "$INSTALLER" "$SRC" "$target"
    assert_success
    assert_output_contains "Copied AGENTS.md -> $target"
    assert_file_exists "$target"
    [[ ! -L "$target" ]]   # plain file, not a symlink
    grep -q 'source of truth' "$target"
}

@test "install-agents-doc.sh fans out to multiple targets in one call" {
    local t1="$TEST_HOME/.claude/CLAUDE.md"
    local t2="$TEST_HOME/.codex/AGENTS.md"
    run bash "$INSTALLER" "$SRC" "$t1" "$t2"
    assert_success
    assert_file_exists "$t1"
    assert_file_exists "$t2"
    diff -q "$t1" "$t2"      # identical content in both targets
}

@test "install-agents-doc.sh replaces a legacy symlink with a real copy" {
    local target="$TEST_HOME/.claude/CLAUDE.md"
    local legacy="$TEST_HOME/legacy-source.md"
    echo "# legacy source" > "$legacy"
    mkdir -p "$(dirname "$target")"
    ln -s "$legacy" "$target"
    [[ -L "$target" ]]
    run bash "$INSTALLER" "$SRC" "$target"
    assert_success
    [[ ! -L "$target" ]]                             # symlink replaced
    grep -q 'source of truth' "$target"              # contents come from SRC
    grep -q 'legacy source'   "$legacy"              # legacy source untouched
}

@test "install-agents-doc.sh overwrites an existing real file" {
    local target="$TEST_HOME/.claude/CLAUDE.md"
    mkdir -p "$(dirname "$target")"
    echo "stale content" > "$target"
    run bash "$INSTALLER" "$SRC" "$target"
    assert_success
    grep -q 'source of truth' "$target"
    ! grep -q 'stale content' "$target"
}

@test "install-agents-doc.sh creates the parent directory if missing" {
    local target="$TEST_HOME/freshly-created/sub/CLAUDE.md"
    [[ ! -d "$(dirname "$target")" ]]
    run bash "$INSTALLER" "$SRC" "$target"
    assert_success
    assert_file_exists "$target"
}

@test "rendered run-on-change installs shared instructions for all five harnesses" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    local cfg="$TEST_HOME/chezmoi.toml"
    local destination="$TEST_HOME/home"
    local rendered="$TEST_HOME/install-agents-doc.sh"
    local template="$REAL_DOTFILES_DIR/chezmoi/.chezmoiscripts/run_onchange_after_install-agents-doc.sh.tmpl"
    mkdir -p "$destination/.gemini" "$destination/.agents/reference"
    touch "$destination/.agents/reference/"{sliced-bread,other}.md
    # A user-written ~/.gemini/AGENTS.md is kept as a backup, then replaced by the symlink.
    printf '# my own gemini rules\n' > "$destination/.gemini/AGENTS.md"
    cat > "$cfg" <<TOML
sourceDir = "$REAL_DOTFILES_DIR/chezmoi"
destDir = "$destination"
TOML

    chezmoi --config "$cfg" --source "$REAL_DOTFILES_DIR/chezmoi" execute-template < "$template" > "$rendered"
    run env HOME="$destination" bash "$rendered"
    assert_success
    cmp -s "$REAL_DOTFILES_DIR/agents/AGENTS.md" "$destination/.claude/CLAUDE.md"
    cmp -s "$REAL_DOTFILES_DIR/agents/AGENTS.md" "$destination/.codex/AGENTS.md"
    cmp -s "$REAL_DOTFILES_DIR/agents/AGENTS.md" "$destination/.pi/agent/AGENTS.md"
    cmp -s "$REAL_DOTFILES_DIR/agents/AGENTS.md" "$destination/.config/opencode/AGENTS.md"
    cmp -s "$REAL_DOTFILES_DIR/agents/AGENTS.md" "$destination/.gemini/config/AGENTS.md"
    [[ ! -L "$destination/.gemini/config/AGENTS.md" ]]
    [[ -L "$destination/.gemini/AGENTS.md" ]]
    [ "$(readlink "$destination/.gemini/AGENTS.md")" = "config/AGENTS.md" ]
    cmp -s "$REAL_DOTFILES_DIR/agents/AGENTS.md" "$destination/.gemini/AGENTS.md"
    # The retired Sliced Bread copy goes; other files under ~/.agents stay.
    [[ ! -e "$destination/.agents/reference/sliced-bread.md" ]]
    [[ -f "$destination/.agents/reference/other.md" ]]
    local backups=("$destination"/.gemini/AGENTS.md.bak.*)
    [ "${#backups[@]}" -eq 1 ]
    [ "$(cat "${backups[0]}")" = "# my own gemini rules" ]

    # A file identical to config/AGENTS.md is replaced without a backup.
    rm -f "$destination/.gemini/AGENTS.md" "${backups[0]}"
    cp "$destination/.gemini/config/AGENTS.md" "$destination/.gemini/AGENTS.md"
    run env HOME="$destination" bash "$rendered"
    assert_success
    [[ -L "$destination/.gemini/AGENTS.md" ]]
    backups=("$destination"/.gemini/AGENTS.md.bak.*)
    [ ! -e "${backups[0]}" ]
}

# The Sliced Bread guide ships in the sliced-bread-review skill, so the docs must
# name that installed file and the registry must keep installing it everywhere.
@test "agents docs name the Sliced Bread guide that sliced-bread-architecture installs" {
    local guide='.agents/skills/sliced-bread-review/references/sliced-bread.md'
    local retired='.agents/reference/sliced-bread.md'
    local doc

    for doc in agents/AGENTS.md chezmoi/dot_omp/private_agent/APPEND_SYSTEM.md; do
        grep -Fq "$guide" "$REAL_DOTFILES_DIR/$doc"
        run grep -Fq "$retired" "$REAL_DOTFILES_DIR/$doc"
        assert_failure
    done
    run yq -r '.sources."paulnsorensen/sliced-bread-architecture" | has("skills") or has("harnesses") or has("hosts")' \
        "$REAL_DOTFILES_DIR/skills/_registry.yaml"
    assert_success
    [ "$output" = "false" ]
}
