#!/usr/bin/env bats
# The managed Codex execpolicy rules file
# (chezmoi/private_dot_codex/rules/dotfiles.rules, deployed to ~/.codex/rules/).
# It mirrors the Claude deny rules for sudo and the vault credential commands.

load test_helper

setup() {
    setup_test_env
    RULES="$REAL_DOTFILES_DIR/chezmoi/private_dot_codex/rules/dotfiles.rules"
}

teardown() { teardown_test_env; }

# Print the decision that the rules file gives for one command, or "none".
decision_for() {
    codex execpolicy check --rules "$RULES" -- "$@" 2>/dev/null | jq -r '.decision // "none"'
}

require_codex() {
    command -v codex >/dev/null 2>&1 || skip "codex not installed"
    command -v jq >/dev/null 2>&1 || skip "jq not installed"
}

@test "codex rules file holds no allow rule" {
    assert_file_exists "$RULES"
    # Codex runs an allowed command outside the sandbox, so an allow rule is a grant.
    run grep -Eq 'decision *= *"allow"' "$RULES"
    [ "$status" -eq 1 ]
}

@test "codex rules forbid sudo and the vault credential commands" {
    require_codex
    [ "$(decision_for sudo apt install jq)" = "forbidden" ]
    [ "$(decision_for bws secret list)" = "forbidden" ]
    [ "$(decision_for security find-generic-password -s x)" = "forbidden" ]
}

@test "codex rules leave ordinary git and gh commands alone" {
    require_codex
    [ "$(decision_for git status)" = "none" ]
    [ "$(decision_for git push origin topic)" = "none" ]
    [ "$(decision_for gh auth status)" = "none" ]
}
