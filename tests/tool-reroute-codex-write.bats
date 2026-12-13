#!/usr/bin/env bats
# Codex tilth_write boundary tests for the real tool-reroute hook.
#   agents/lib/tool-reroute/native.js — Codex write-boundary decisions
#   tests/tool-reroute-fixture.bash   — shared deployed hook and scratch repo

load test_helper
load tool-reroute-fixture

# ── Codex: tilth_write out-of-tree block ──────────────────────────────────

@test "codex tilth_write: a path outside the checkout denies and names it" {
    hook codex mcp__tilth__tilth_write "$(tilth_write_input /etc/x)"
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == */etc/x* ]]
    [[ "$(reason)" == *"Allowed roots"* ]]
    [[ "$(reason)" == *"$REPO"* ]]
}

@test "codex tilth_write: a path in the checkout allows" {
    hook codex mcp__tilth__tilth_write "$(tilth_write_input "$REPO/src/a.txt")"
    [ -z "$output" ]
}

@test "codex tilth_write: a symlink in the checkout that points outside denies" {
    ln -s /etc "$REPO/etc-link"
    hook codex mcp__tilth__tilth_write "$(tilth_write_input "$REPO/etc-link/x")"
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == *etc-link/x* ]]
}

@test "codex tilth_write: a relative path resolves against input cwd" {
    local j
    j=$(jq -nc --arg c "$REPO" '{cwd:$c, edits:[{path:"a.txt", ops:[]}]}')
    hook codex mcp__tilth__tilth_write "$j"
    [ -z "$output" ]
    j=$(jq -nc '{cwd:"/etc", edits:[{path:"a.txt", ops:[]}]}')
    hook codex mcp__tilth__tilth_write "$j"
    [ "$(decision)" = "deny" ]
}

@test "codex tilth_write: /tmp, .cheese, and the cheese data dir allow" {
    local p
    for p in /tmp/x /private/tmp/x "$REPO/../elsewhere/.cheese/spec.md" "$HOME/.local/share/cheese/r/x.md"; do
        hook codex mcp__tilth__tilth_write "$(tilth_write_input "$p")"
        [ -z "$output" ] || { echo "expected allow: $p" >&2; return 1; }
    done
}

@test "codex tilth_write: a move_file destination outside the checkout denies" {
    local j
    j=$(jq -nc --arg p "$REPO/a.txt" '{cwd:"/", edits:[{path:$p, ops:[{op:"move_file", dest:"/etc/b"}]}]}')
    hook codex mcp__tilth__tilth_write "$j"
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == */etc/b* ]]
}

@test "codex tilth_write: DOTFILES_WRITE_GUARD_ALLOW opens an extra root" {
    export DOTFILES_WRITE_GUARD_ALLOW="/etc/allowed,/usr/other"
    hook codex mcp__tilth__tilth_write "$(tilth_write_input /etc/allowed/x)"
    [ -z "$output" ]
    hook codex mcp__tilth__tilth_write "$(tilth_write_input /etc/not-allowed/x)"
    [ "$(decision)" = "deny" ]
}

@test "codex tilth_write: out-of-tree deny names roots and requires user approval" {
    hook codex mcp__tilth__tilth_write "$(tilth_write_input /etc/blocked/x)"
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == *"Allowed roots:"* ]]
    [[ "$(reason)" == *"ask the user for explicit approval"* ]]
    local r rest
    r="$(reason)"
    [[ "$r" == *"report the block to the caller"* ]]
    # The sentence appears once: APPROVAL_HINT supplies it, not the module reason.
    rest="${r#*report the block to the caller}"
    [[ "$rest" != *"report the block to the caller"* ]]
    [[ "$(reason)" != *"DOTFILES_WRITE_GUARD_ALLOW"* ]]
}

@test "claude tilth_write is untouched (worktree-guard owns it)" {
    hook claude mcp__tilth__tilth_write "$(tilth_write_input /etc/x)"
    [ -z "$output" ]
}

# ── Codex: the Codex shell temp dir is an allowed root ────────────────────
#
# codex.yaml sets TMPDIR for the Codex shell only, so the hook process never
# sees it. On Linux the sandbox HOME is under /tmp, which is already an allowed
# root. FAKE_HOME is a HOME outside every other root. The hook only resolves
# paths, so that directory does not need to exist.


@test "codex tilth_write: the Codex temp dir allows when TMPDIR is unset" {
    unset TMPDIR
    HOME="$FAKE_HOME" hook codex mcp__tilth__tilth_write \
        "$(tilth_write_input "$FAKE_HOME/.cache/codex-tmp/tmp.abc/x.py")"
    [ -z "$output" ]
}

@test "codex tilth_write: paths beside the Codex temp dir still deny" {
    unset TMPDIR
    local p j
    for p in "$FAKE_HOME/.cache/other/x" "$FAKE_HOME/.cache/codex-tmp-evil/x" "$FAKE_HOME/.cache/x"; do
        HOME="$FAKE_HOME" hook codex mcp__tilth__tilth_write "$(tilth_write_input "$p")"
        [ "$(decision)" = "deny" ] || { echo "expected deny: $p" >&2; return 1; }
    done
    j=$(jq -nc --arg p "$FAKE_HOME/.cache/codex-tmp/a.txt" \
        '{cwd:"/", edits:[{path:$p, ops:[{op:"move_file", dest:"/etc/b"}]}]}')
    HOME="$FAKE_HOME" hook codex mcp__tilth__tilth_write "$j"
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == *"outside the checkout: /etc/b."* ]]
}

@test "codex tilth_write: a symlink in the Codex temp dir that points outside denies" {
    unset TMPDIR
    local root="$HOME/.cache/codex-tmp"
    mkdir -p "$root"
    ln -s /etc "$root/etc-link"
    hook codex mcp__tilth__tilth_write "$(tilth_write_input "$root/etc-link/x")"
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == *etc-link/x* ]]
}

@test "claude tilth_write: the Codex temp dir cases stay untouched" {
    unset TMPDIR
    local p
    for p in "$FAKE_HOME/.cache/codex-tmp/tmp.abc/x.py" "$FAKE_HOME/.cache/other/x" "$FAKE_HOME/.cache/codex-tmp-evil/x"; do
        HOME="$FAKE_HOME" hook claude mcp__tilth__tilth_write "$(tilth_write_input "$p")"
        [ -z "$output" ] || { echo "expected no output: $p" >&2; return 1; }
    done
}
