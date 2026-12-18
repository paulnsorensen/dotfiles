#!/usr/bin/env bats
# Test the deployed hook registry and the shared asset installer.

load test_helper

setup() {
    setup_test_env
    REGISTRY_FILE="$REAL_DOTFILES_DIR/agents/hooks/registry.yaml"
}

teardown() {
    teardown_test_env
}

# ── registry ───────────────────────────────────────────────────────────

@test "registry.yaml exists and contains session-start-cheese-flair" {
    assert_file_exists "$REGISTRY_FILE"
    local names
    names=$(yq -r '.hooks | keys | .[]' "$REGISTRY_FILE")
    [[ "$names" == *"session-start-cheese-flair"* ]]
}

@test "registry entries declare supported events and one script or command" {
    local hooks
    hooks=$(yq -o=json '.hooks' "$REGISTRY_FILE")
    jq -e '
        def nonempty_string: type == "string" and length > 0;
        def supported_event:
            IN("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
               "Stop", "SubagentStop", "PermissionRequest", "PermissionDenied");

        all(to_entries[]?;
            .key as $name | .value
            | if (.event | supported_event | not) then
                error($name + ": unsupported event " + (.event | tojson))
              elif ((.script | nonempty_string) and .command == null)
                or ((.command | nonempty_string) and .script == null) then
                true
              else
                error($name + ": set exactly one nonempty script or command")
              end)
    ' <<<"$hooks" >/dev/null
}

@test "registry entry declares both harnesses, matcher, timeout, script" {
    local entry
    entry=$(yq -o=json '.hooks."session-start-cheese-flair"' "$REGISTRY_FILE")
    [[ "$(jq -r '.event'     <<<"$entry")" == "SessionStart" ]]
    [[ "$(jq -r '.script'    <<<"$entry")" == "agents/hooks/session-start-cheese-flair.sh" ]]
    [[ "$(jq -r '.matcher'   <<<"$entry")" == "startup|resume" ]]
    [[ "$(jq -r '.timeout'   <<<"$entry")" == "5" ]]
    [[ "$(jq -r '.harnesses[0]' <<<"$entry")" == "claude" ]]
    [[ "$(jq -r '.harnesses[1]' <<<"$entry")" == "codex"  ]]
}

@test "sensitive-file-guard is a claude+codex PreToolUse hook with its lib asset" {
    local entry
    entry=$(yq -o=json '.hooks."sensitive-file-guard"' "$REGISTRY_FILE")
    [[ "$(jq -r '.event'  <<<"$entry")" == "PreToolUse" ]]
    [[ "$(jq -r '.script' <<<"$entry")" == "agents/hooks/sensitive-file-guard.sh" ]]
    [[ "$(jq -r '.shared_assets[0]' <<<"$entry")" == "agents/lib/sensitive-file-guard.js" ]]
    [[ "$(jq -r '.matcher' <<<"$entry")" == *"Bash"* ]]
    [[ "$(jq -r '.matcher' <<<"$entry")" == *"apply_patch"* ]]   # codex file edits
    [[ "$(jq -r '.matcher' <<<"$entry")" == *"mcp__tilth__tilth_write"* ]]
    [[ "$(jq -r '.harnesses | length' <<<"$entry")" == "2" ]]
    [[ "$(jq -r '.harnesses | index("claude")' <<<"$entry")" != "null" ]]
    [[ "$(jq -r '.harnesses | index("codex")'  <<<"$entry")" != "null" ]]
    assert_file_exists "$REAL_DOTFILES_DIR/agents/hooks/sensitive-file-guard.sh"
    assert_file_exists "$REAL_DOTFILES_DIR/agents/lib/sensitive-file-guard.js"
}

@test "registry command entries carry no machine-specific absolute paths" {
    # Issue #263: the moshi hooks hardcoded '/home/paul/.local/bin/moshi-hook',
    # so all four fired against a nonexistent path every session on macOS.
    # command: entries must be PATH-resolved (bare) or platform-neutral —
    # never /home/* or /Users/*.
    local cmds
    cmds=$(yq -r '.hooks[] | select(has("command")) | .command' "$REGISTRY_FILE")
    run grep -E '(/home/|/Users/)' <<<"$cmds"
    if [[ "$status" -eq 0 ]]; then
        echo "machine-specific paths in registry commands:" >&2
        echo "$output" >&2
        return 1
    fi
}

@test "moshi registry entries are portable, claude-only, and complete" {
    local entry name
    for name in moshi-session-start moshi-user-prompt-submit moshi-stop; do
        entry=$(yq -o=json ".hooks.\"$name\"" "$REGISTRY_FILE")
        [[ "$(jq -r '.command' <<<"$entry")" == "moshi-hook claude-hook" ]]
        [[ "$(jq -r '.harnesses | join(",")' <<<"$entry")" == "claude" ]]
        entry=$(yq -o=json ".hooks.\"codex-$name\"" "$REGISTRY_FILE")
        [[ "$(jq -r '.command' <<<"$entry")" == "moshi-hook codex-hook" ]]
        [[ "$(jq -r '.harnesses | join(",")' <<<"$entry")" == "codex" ]]
    done
}

@test "every platform gets the moshi-hook binary via packages.yaml" {
    # Issue #263, second half: a portable command still fails if the binary
    # is never provisioned. The registry's moshi hooks rely on the brew tap
    # package, which ships macOS and Linux builds, so it has no platform limit.
    run yq -e '.packages[] | select(. == "rjyo/moshi/moshi-hook")' \
        "$REAL_DOTFILES_DIR/packages/packages.yaml"
    [[ "$status" -eq 0 ]]
}

# ── chezmoi installer ──────────────────────────────────────────────────

@test "chezmoi/lib/install-shared-assets.sh exists and is executable" {
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    assert_file_exists "$installer"
    [[ -x "$installer" ]]
}

@test "install-shared-assets.sh copies an executable to multiple targets and preserves +x" {
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    local src="$TEST_HOME/source.sh"
    cat > "$src" <<'SH'
#!/usr/bin/env bash
echo hello
SH
    chmod +x "$src"

    local t1="$TEST_HOME/target-a/foo.sh"
    local t2="$TEST_HOME/target-b/foo.sh"

    run bash "$installer" "$src" "$t1" "$t2"
    assert_success
    [[ -x "$t1" && -x "$t2" ]]
    diff -q "$src" "$t1"
    diff -q "$src" "$t2"
}

@test "install-shared-assets.sh replaces an existing symlink at the target" {
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    local src="$TEST_HOME/source.txt"
    echo "new content" > "$src"

    local target="$TEST_HOME/target/foo.txt"
    mkdir -p "$(dirname "$target")"
    ln -s /tmp/some-other-file "$target"
    [[ -L "$target" ]]

    run bash "$installer" "$src" "$target"
    assert_success
    [[ ! -L "$target" ]]
    [[ -f "$target" ]]
    grep -qF "new content" "$target"
}

@test "turn-budget guards target only Claude and declare the correct events" {
    local reg kind
    reg=$(yq -o=json '.hooks' "$REGISTRY_FILE")
    for kind in pre post stop; do
        [[ "$(jq -r --arg name "turn-budget-guard-$kind" '.[$name].harnesses | join(",")' <<<"$reg")" == claude ]]
    done
    [[ "$(jq -r '.["turn-budget-guard-pre"].event'  <<<"$reg")" == "PreToolUse"   ]]
    [[ "$(jq -r '.["turn-budget-guard-post"].event' <<<"$reg")" == "PostToolUse"  ]]
    [[ "$(jq -r '.["turn-budget-guard-stop"].event' <<<"$reg")" == "SubagentStop" ]]
    [[ "$(jq -r '.["turn-budget-guard-pre"].shared_assets[0]' <<<"$reg")" == "agents/lib/turn-budget-guard.js" ]]
}

@test "Codex renders the shared guards, session hook and Moshi bridge but not Claude-only hooks" {
    # shellcheck source=../.sync-lib.sh
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local rendered
    rendered=$(_cz_codex_hooks_json "$REGISTRY_FILE" "$HOME/.codex/hooks")
    jq -e --arg dir "$HOME/.codex/hooks" '
        any(.hooks.PreToolUse[]?;
            .matcher == "Read|Edit|Write|MultiEdit|Bash|apply_patch|mcp__tilth__tilth_read|mcp__tilth__tilth_write|mcp__tilth__tilth_search"
            and any(.hooks[]?;
                .command == ("env DOTFILES_HARNESS=codex bash " + $dir + "/sensitive-file-guard.sh")))
        and any(.hooks.SessionStart[];
            .matcher == "startup|resume" and any(.hooks[];
                .timeout == 5 and (.command | endswith("/session-start-cheese-flair.sh"))))
    ' <<<"$rendered" >/dev/null
    [[ "$rendered" != *turn-budget-guard* && "$rendered" != *claude-hook* ]]
    # Command entries render verbatim, with no script prefix.
    local event
    for event in SessionStart UserPromptSubmit Stop; do
        jq -e --arg e "$event" '
            any(.hooks[$e][]; any(.hooks[]; .command == "moshi-hook codex-hook" and .timeout == 10))
        ' <<<"$rendered" >/dev/null
    done
    # The synchronous phone-approval hook stays off (commit 1bf2f88).
    jq -e '.hooks | has("PermissionRequest") | not' <<<"$rendered" >/dev/null
}

# ── hardening: installer argument errors ───────────────────────────────

@test "install-shared-assets.sh exits 2 with usage when called with no args" {
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    run bash "$installer"
    [[ "$status" -eq 2 ]]
    assert_output_contains "Usage:"
}

@test "install-shared-assets.sh exits 2 with usage when given source only (no targets)" {
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    local src="$TEST_HOME/src.sh"
    echo "x" > "$src"
    run bash "$installer" "$src"
    [[ "$status" -eq 2 ]]
    assert_output_contains "Usage:"
}

@test "install-shared-assets.sh exits 1 with diagnostic when source is missing" {
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    run bash "$installer" "$TEST_HOME/does-not-exist" "$TEST_HOME/target"
    [[ "$status" -eq 1 ]]
    assert_output_contains "source not found"
}

@test "install-shared-assets.sh does NOT mark non-executable source +x at target" {
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    local src="$TEST_HOME/plain.md"
    echo "# bank" > "$src"
    chmod 644 "$src"
    local target="$TEST_HOME/out/plain.md"

    run bash "$installer" "$src" "$target"
    assert_success
    [[ -f "$target" ]]
    [[ ! -x "$target" ]]
}

@test "install-shared-assets.sh clears stale +x when source is no longer executable" {
    # A previous deploy left the target executable; the source has since
    # become a plain file (e.g. script demoted to data). cp -f preserves
    # the destination mode, so without an explicit chmod -x the target
    # would keep its old +x bit.
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    local src="$TEST_HOME/now-plain.md"
    echo "# bank" > "$src"
    chmod 644 "$src"
    local target="$TEST_HOME/out/now-plain.md"

    # Pre-existing executable target from a prior deploy.
    mkdir -p "$(dirname "$target")"
    echo "stale" > "$target"
    chmod 755 "$target"
    [[ -x "$target" ]]

    run bash "$installer" "$src" "$target"
    assert_success
    [[ ! -x "$target" ]]
}

@test "shared asset installer deploys each registry asset with its source mode" {
    local installer="$REAL_DOTFILES_DIR/chezmoi/lib/install-shared-assets.sh"
    local source_root="$REAL_DOTFILES_DIR"
    local registry="$source_root/agents/hooks/registry.yaml"

    local pairs deployed_count
    pairs=$(yq -p=yaml -o=json '.hooks' "$registry" | jq -r '
        to_entries[]
        | .value as $h
        | ($h.harnesses // ["claude","codex"])[] as $harness
        | (($h.script // empty), ($h.shared_assets // [])[]) as $asset
        | "\($asset)\t\($harness)"
    ' | LC_ALL=C sort -u)
    deployed_count=0
    while IFS=$'\t' read -r asset harness; do
        [[ -z "$asset" ]] && continue
        local rel="${asset#agents/}"
        local target="$HOME/.$harness/$rel"
        bash "$installer" "$source_root/$asset" "$target"
        [[ -f "$target" ]]
        # The hook script lives under hooks/ and must stay executable;
        # everything else (lib, reference bank) must be plain.
        case "$rel" in
            hooks/*) [[ -x "$target" ]] ;;
            *)       [[ ! -x "$target" ]] ;;
        esac
        deployed_count=$((deployed_count + 1))
    done <<<"$pairs"

    # cheese-flair entry contributes 3 assets × 2 harnesses = 6 today.
    # The assertion is bounded but the iteration is generic: adding a
    # second hook will increase the count without breaking the test.
    [[ "$deployed_count" -ge 6 ]]
}
