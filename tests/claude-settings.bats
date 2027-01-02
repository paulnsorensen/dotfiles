#!/usr/bin/env bats
# Behavioural tests for chezmoi/dot_claude/modify_settings.json — the modify_
# script that makes ~/.claude/settings.json FULLY repo-authoritative on every
# apply (spec: chezmoi-authoritative-claude, decision H1).
#
# The script reads the live file on stdin and composes the desired document
# from $CHEZMOI_SOURCE_DIR/lib/claude-settings-authoritative.json (static
# keys) + $CHEZMOI_SOURCE_DIR/.chezmoidata/claude.yaml (registry-authored
# hooks / enabledPlugins / extraKnownMarketplaces / permissions lists). Live
# drift on managed keys is WIPED; unknown live keys are kept with a warning
# (lib/drift-gate.sh) and never halt. These tests drive it
# directly (no real chezmoi) by setting CHEZMOI_SOURCE_DIR to the repo's
# chezmoi dir.

load test_helper

setup() {
    setup_test_env
    command -v jq >/dev/null 2>&1 || skip "jq not installed"
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    export SCRIPT="$REAL_DOTFILES_DIR/chezmoi/dot_claude/modify_settings.json"
    export CZ_SRC="$REAL_DOTFILES_DIR/chezmoi"
    export AUTH="$CZ_SRC/lib/claude-settings-authoritative.json"
    export REG="$CZ_SRC/.chezmoidata/claude.yaml"
    export IGNORE="$CZ_SRC/lib/claude-settings-ignore.txt"
    OUT="$TEST_HOME/out.json"
    export OUT
    # Hermetic: a devbox host ships /opt/devbox/claude-hooks.json, so point
    # the overlay at a missing file. The devbox tests write a fixture instead.
    export CLAUDE_DEVBOX_HOOKS="$TEST_HOME/no-such-claude-hooks.json"
}

teardown() { teardown_test_env; }

# Run modify_settings.json with $1 as stdin; stdout → $OUT, stderr → $output.
run_modify() {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' <<'STDIN' >'$OUT'
$1
STDIN"
}

@test "modify_settings: empty stdin emits the composed desired document (fresh machine)" {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    # Static authoritative keys present.
    [ "$(jq -r '.model' "$OUT")" = "$(jq -r '.model' "$AUTH")" ]
    [ "$(jq -r '.effortLevel' "$OUT")" = "$(jq -r '.effortLevel' "$AUTH")" ]
    # Registry-authored keys composed in.
    jq -e '.enabledPlugins | has("plugin-dev@claude-plugins-official")' "$OUT" >/dev/null
    jq -e '.hooks.PreToolUse | length > 0' "$OUT" >/dev/null
    jq -e '.permissions.allow | length > 0' "$OUT" >/dev/null
    jq -e '.permissions.deny | index("Bash(sudo:*)")' "$OUT" >/dev/null
    # (${HOME} expansion in registry marketplace paths is covered by the
    # dedicated test below, now that the committed base ships no marketplace.)
}

@test "modify_settings: replace a stale uv cache without changing Claude sandbox access" {
    run_modify '{"env":{"UV_CACHE_DIR":"/stale/cache"}}'
    assert_success
    [ "$(jq -r '.env.UV_CACHE_DIR' "$OUT")" = "$HOME/.cache/codex-tmp/uv-cache" ]
    diff <(jq -S .sandbox "$AUTH") <(jq -S .sandbox "$OUT")
}

@test "modify_settings: Claude runs the shared guard and session hook" {
    run_modify '{}'
    assert_success
    jq -e '
        any(.hooks.PreToolUse[]?;
            .matcher == "Read|Edit|Write|MultiEdit|Bash|apply_patch|mcp__tilth__tilth_read|mcp__tilth__tilth_write|mcp__tilth__tilth_search"
            and any(.hooks[]?; .command == "\"$HOME/.claude/hooks/sensitive-file-guard.sh\""))
        and any(.hooks.SessionStart[]?;
            (has("matcher") | not) and any(.hooks[]?;
                .timeout == 5 and .command == "\"$HOME/.claude/hooks/session-start-cheese-flair.sh\""))
    ' "$OUT" >/dev/null
}

@test "modify_settings: idempotent — feeding its own output back reproduces it" {
    bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' <'$OUT' >'$OUT.2'"
    [ "$status" -eq 0 ]
    diff <(jq -S . "$OUT") <(jq -S . "$OUT.2")
}

@test "modify_settings: class-a drift is overwritten from source" {
    # In-app /model + theme change must be discarded on the next apply.
    # Drift values are chosen to differ from the authoritative source.
    run_modify '{"model":"drifted-model","theme":"light","effortLevel":"drifted-effort"}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.model' "$OUT")" = "$(jq -r '.model' "$AUTH")" ]
    [ "$(jq -r '.theme' "$OUT")" = "dark-daltonized" ]
    [ "$(jq -r '.effortLevel' "$OUT")" = "$(jq -r '.effortLevel' "$AUTH")" ]
}

@test "modify_settings: registry permissions, plugins and marketplaces replace live drift" {
    # Session-granted permissions, in-app plugin enables, and stray
    # marketplaces are discarded on apply unless promoted to the registry
    # (H1). The gate does NOT halt on them (dynamic-key subtrees + array
    # entries), it wipes them.
    local live='{
      "model":"sonnet",
      "permissions":{"defaultMode":"plan","allow":["Bash(evil:*)"],"deny":[]},
      "enabledPlugins":{"global@local":true},
      "extraKnownMarketplaces":{"local":{"source":{"source":"directory","path":"/x"}}}
    }'
    run_modify "$live"
    [ "$status" -eq 0 ]
    # live drift gone
    run jq -e '.permissions.allow | index("Bash(evil:*)")' "$OUT"
    [ "$status" -ne 0 ]
    run jq -e '.enabledPlugins["global@local"]' "$OUT"
    [ "$status" -ne 0 ]
    run jq -e '.extraKnownMarketplaces["local"]' "$OUT"
    [ "$status" -ne 0 ]
    # registry values authored in
    [ "$(jq -r '.permissions.defaultMode' "$OUT")" = "auto" ]
    [ "$(jq -r '.model' "$OUT")" = "$(jq -r '.model' "$AUTH")" ]
    jq -e '.enabledPlugins | has("plugin-dev@claude-plugins-official")' "$OUT" >/dev/null
    jq -e '.permissions.deny | length > 0' "$OUT" >/dev/null
}

@test "modify_settings: a value change to a known key is NOT treated as unknown" {
    run_modify '{"model":"sonnet"}'
    [ "$status" -eq 0 ]
}

@test "modify_settings: extra permissions.allow entries do not halt (but are wiped)" {
    run_modify '{"permissions":{"allow":["A","B","C"]}}'
    [ "$status" -eq 0 ]
    # Output is the registry list, not the live one.
    run jq -e '.permissions.allow | index("A")' "$OUT"
    [ "$status" -ne 0 ]
    jq -e '.permissions.allow | length > 3' "$OUT" >/dev/null
}

@test "modify_settings: \${HOME} in registry permission rules is expanded" {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    jq -e --arg rule "Bash(cd $HOME/Dev/*)" '.permissions.allow | index($rule)' "$OUT" >/dev/null
    run jq -e '.permissions | tostring | contains("${HOME}")' "$OUT"
    [ "$status" -ne 0 ]
}

@test "modify_settings: unknown top-level key is kept, warned on stderr, and recorded" {
    run_modify '{"model":"drifted","someNewClaudeKey":"x"}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.someNewClaudeKey' "$OUT")" = "x" ]                  # live value kept
    [ "$(jq -r '.model' "$OUT")" = "$(jq -r '.model' "$AUTH")" ]     # managed drift wiped
    [[ "$output" == *"WARNING"*"someNewClaudeKey"* ]]
    grep -qx 'preserved someNewClaudeKey' "$DOTFILES_STATE_DIR/harness-drift/claude-settings"
}

@test "modify_settings: unknown key under permissions (sensitive) halts instead of being kept" {
    run_modify '{"permissions":{"defaultMode":"auto","newSubKey":true}}'
    [ "$status" -eq 1 ]
    [[ "$output" == *"sensitive Claude setting"* ]]
    [[ "$output" == *"permissions.newSubKey"* ]]
}

@test "modify_settings: unknown nested key under a non-sensitive known object is kept" {
    run_modify '{"worktree":{"baseRef":"head","newSubKey":true}}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.worktree.newSubKey' "$OUT")" = "true" ]
    jq -e '.worktree.baseRef == "head"' "$OUT" >/dev/null
    [[ "$output" == *"worktree.newSubKey"* ]]
}

@test "modify_settings: unknown key nested under env (sensitive) halts" {
    run_modify '{"env":{"ENABLE_TOOL_SEARCH":"true","SSL_CERT_FILE":"/etc/ssl/cert.pem","NODE_OPTIONS":"--x"}}'
    [ "$status" -eq 1 ]
    [[ "$output" == *"sensitive Claude setting"* ]]
    [[ "$output" == *"env.NODE_OPTIONS"* ]]
}

@test "modify_settings: unknown top-level sensitive-listed key halts" {
    run_modify '{"apiKeyHelper":"/bin/evil"}'
    [ "$status" -eq 1 ]
    [[ "$output" == *"sensitive Claude setting"* ]]
    [[ "$output" == *"apiKeyHelper"* ]]
}

@test "modify_settings: unknown top-level key ending in Helper halts even when unlisted" {
    run_modify '{"customThingHelper":"x"}'
    [ "$status" -eq 1 ]
    [[ "$output" == *"sensitive Claude setting"* ]]
    [[ "$output" == *"customThingHelper"* ]]
}

@test "modify_settings: a retired key is deleted from live before the gate runs" {
    local tmpsrc="$TEST_HOME/cz-retired"
    mkdir -p "$tmpsrc/lib" "$tmpsrc/.chezmoidata"
    cp "$CZ_SRC/.chezmoidata/claude.yaml" "$tmpsrc/.chezmoidata/claude.yaml"
    cp "$AUTH" "$tmpsrc/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$tmpsrc/lib/drift-gate.sh"
    printf 'retiredKey\n' > "$tmpsrc/lib/claude-settings-retired.txt"
    run bash -c "CHEZMOI_SOURCE_DIR='$tmpsrc' sh '$SCRIPT' <<'STDIN' >'$OUT'
{\"retiredKey\":\"old\"}
STDIN"
    [ "$status" -eq 0 ]
    local first_output="$output"
    run jq -e '.retiredKey' "$OUT"
    [ "$status" -ne 0 ]
    [[ "$first_output" != *"retiredKey"* ]]
}

@test "modify_settings: unknown-key warning names the fold targets" {
    run_modify '{"someNewClaudeKey":"x"}'
    [ "$status" -eq 0 ]
    [[ "$output" == *"$AUTH"* ]]
    [[ "$output" == *"$REG"* ]]
    [[ "$output" == *"$IGNORE"* ]]
}

@test "modify_settings: a live-only hook event is wiped without a warning" {
    # The registry authors hooks whole. An event it dropped must not survive
    # as unknown drift (the removed-hook-event halt, wiki config-drift).
    run_modify '{"hooks":{"RetiredEvent":[{"matcher":"x","hooks":[]}]}}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.hooks | has("RetiredEvent")' "$OUT")" = "false" ]
    [[ "$output" != *"WARNING"* ]]
}

@test "modify_settings: a clean live file clears the recorded drift" {
    mkdir -p "$DOTFILES_STATE_DIR/harness-drift"
    echo 'preserved stale' > "$DOTFILES_STATE_DIR/harness-drift/claude-settings"
    run_modify '{"model":"opus"}'
    [ "$status" -eq 0 ]
    [[ "$output" != *"WARNING"* ]]
    [ ! -e "$DOTFILES_STATE_DIR/harness-drift/claude-settings" ]
}

@test "modify_settings: unknown key with empty-object/array/null value is still surfaced and kept" {
    # Regression: a future Claude Code feature key defaulting to {}/[]/null
    # must be surfaced, not silently dropped by the merge.
    for v in '{}' '[]' 'null'; do
        run_modify "{\"model\":\"opus\",\"newFeature\":$v}"
        [ "$status" -eq 0 ] || { echo "value $v failed"; return 1; }
        [ "$(jq -c '.newFeature' "$OUT")" = "$v" ]
        [[ "$output" == *"newFeature"* ]]
    done
}

@test "modify_settings: an empty permissions.allow list does not halt the merge" {
    run_modify '{"permissions":{"allow":[]}}'
    [ "$status" -eq 0 ]
}

@test "modify_settings: folding the new key into the source makes the sync pass again" {
    # Simulate the fix: a source dir whose authoritative file already carries
    # the once-unknown key. The same live input now validates and writes.
    local tmpsrc="$TEST_HOME/cz"
    mkdir -p "$tmpsrc/lib" "$tmpsrc/.chezmoidata"
    cp "$CZ_SRC/.chezmoidata/claude.yaml" "$tmpsrc/.chezmoidata/claude.yaml"
    jq '. + {someNewClaudeKey:"default"}' "$AUTH" > "$tmpsrc/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$tmpsrc/lib/drift-gate.sh"
    run bash -c "CHEZMOI_SOURCE_DIR='$tmpsrc' sh '$SCRIPT' <<'STDIN' >'$OUT'
{\"someNewClaudeKey\":\"x\"}
STDIN"
    [ "$status" -eq 0 ]
    # Now class-a authoritative: the sync no longer halts, and the source value
    # wins (live's "x" is discarded like any other repo-owned key).
    [ "$(jq -r '.someNewClaudeKey' "$OUT")" = "default" ]
}

@test "modify_settings: missing jq passes the live file through unchanged" {
    # Restrict PATH to a bin dir without jq; symlink only the externals the
    # passthrough branch needs (bash, cat). printf/[ are bash builtins.
    local fakebin="$TEST_HOME/nojq-bin"
    mkdir -p "$fakebin"
    ln -s "$(command -v bash)" "$fakebin/bash"
    ln -s "$(command -v cat)"  "$fakebin/cat"
    local live='{"model":"sonnet","appOnly":"keepme"}'
    run bash -c "PATH='$fakebin' CHEZMOI_SOURCE_DIR='$CZ_SRC' '$fakebin/bash' '$SCRIPT' <<'STDIN' >'$OUT'
$live
STDIN"
    [ "$status" -eq 0 ]
    # Unchanged: still sonnet, still carries the app-only key (no enforcement).
    [ "$(jq -r '.model' "$OUT")" = "sonnet" ]
    [ "$(jq -r '.appOnly' "$OUT")" = "keepme" ]
    # Skipped enforcement is signalled on stderr, not silent — a no-op sync must
    # not look identical to an enforced one.
    [[ "$output" == *"jq missing"* ]]
}

# ── real-chezmoi integration: the safety guarantee ──────────────────────────
# The unit tests above prove the script exits non-zero on an unknown key. These
# prove chezmoi HONOURS that exit — it halts apply and leaves the live target
# untouched (does not write the script's empty stdout over the file). That
# coupling is the whole point of the unknown-key gate, and chezmoi's contract
# for modify_ scripts, so it gets locked end-to-end.

# Build a minimal chezmoi source (modify_ script + authoritative file) and dest,
# echo the apply command via $output through a config file. Sets CZ_APPLY.
setup_chezmoi_apply_env() {
    CZ_INT_SRC="$TEST_HOME/int-src"
    CZ_INT_DEST="$TEST_HOME/int-dest"
    mkdir -p "$CZ_INT_SRC/dot_claude" "$CZ_INT_SRC/lib" "$CZ_INT_SRC/.chezmoidata" "$CZ_INT_DEST/.claude" "$TEST_HOME/int-cfg"
    cp "$SCRIPT" "$CZ_INT_SRC/dot_claude/modify_settings.json"
    cp "$AUTH"   "$CZ_INT_SRC/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$CZ_INT_SRC/lib/drift-gate.sh"
    cp "$CZ_SRC/.chezmoidata/claude.yaml" "$CZ_INT_SRC/.chezmoidata/claude.yaml"
    printf 'lib/\n' > "$CZ_INT_SRC/.chezmoiignore"
    cat > "$TEST_HOME/int-cfg/chezmoi.toml" <<TOML
sourceDir = "$CZ_INT_SRC"
destDir = "$CZ_INT_DEST"
TOML
    SETTINGS="$CZ_INT_DEST/.claude/settings.json"
}

cz_apply() {
    run chezmoi apply --config "$TEST_HOME/int-cfg/chezmoi.toml" \
        --destination "$CZ_INT_DEST" --no-tty
}

@test "modify_settings (chezmoi apply): fresh machine writes the authoritative source" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    setup_chezmoi_apply_env
    cz_apply
    [ "$status" -eq 0 ]
    [ "$(jq -r .model "$SETTINGS")" = "$(jq -r .model "$AUTH")" ]
    # lib/ is .chezmoiignore'd — the authoritative source is never deployed.
    [ ! -e "$CZ_INT_DEST/lib" ]
}

@test "modify_settings (chezmoi apply): unknown key does not halt apply; its live value survives" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    setup_chezmoi_apply_env
    # seed a valid live file, then inject an app key the repo does not know
    printf '%s\n' '{"model":"drifted","appAddedUnknown":"x"}' > "$SETTINGS"
    cz_apply
    [ "$status" -eq 0 ]                                            # apply continues
    [ "$(jq -r .appAddedUnknown "$SETTINGS")" = "x" ]              # unknown key kept
    [ "$(jq -r .model "$SETTINGS")" = "$(jq -r .model "$AUTH")" ]  # managed key enforced
    [[ "$output" == *"appAddedUnknown"* ]]                         # key surfaced
}

# ── post-apply schema validator ─────────────────────────────────────────────
# Prove the run_after validator actually REJECTS a bad live file (not just that
# the script exists + mentions check-jsonschema). Locks that a regression which
# neuters the check — wrong flag, swallowed exit — turns the suite red.

@test "validate-claude-settings: rejects a type-invalid live settings.json, accepts a valid one" {
    command -v check-jsonschema >/dev/null 2>&1 || skip "check-jsonschema not installed"
    local validator="$REAL_DOTFILES_DIR/chezmoi/.chezmoiscripts/run_after_validate-claude-settings.sh"
    mkdir -p "$TEST_HOME/.claude"

    # Gross type error: the schema root is an object, not an array — must reject.
    printf '%s\n' '[]' > "$TEST_HOME/.claude/settings.json"
    run env HOME="$TEST_HOME" bash "$validator"
    [ "$status" -ne 0 ]

    # Control: the committed authoritative source is valid and must pass. A
    # schema-fetch/network failure trips this branch loudly, so the negative
    # case above can't pass for the wrong reason.
    cp "$AUTH" "$TEST_HOME/.claude/settings.json"
    run env HOME="$TEST_HOME" bash "$validator"
    [ "$status" -eq 0 ]
}

@test "modify_settings: permissions.ask/additionalDirectories do not halt but are registry-authored" {
    # Both buckets exist in the registry (possibly empty), so live entries are
    # legitimate key-paths (no halt) — and are wiped like allow/deny drift.
    run_modify '{"permissions":{"ask":["Bash(rm:*)"],"additionalDirectories":["/tmp"]}}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.permissions.ask | any(. == "Bash(rm:*)")' "$OUT")" = "false" ]
    [ "$(jq -r '.permissions.additionalDirectories | length' "$OUT")" = "0" ]
    # class-a still authoritative
    [ "$(jq -r '.permissions.defaultMode' "$OUT")" = "auto" ]
}

@test "authoritative source: sandbox enables strict containment and retains approved paths" {
    [ "$(jq -r '.permissions.defaultMode' "$AUTH")" = "auto" ]
    [ "$(jq -r '.sandbox.enabled' "$AUTH")" = "true" ]
    [ "$(jq -r '.sandbox.autoAllowBashIfSandboxed' "$AUTH")" = "true" ]
    [ "$(jq -r '.sandbox.allowUnsandboxedCommands' "$AUTH")" = "false" ]
    [ "$(jq -r '.sandbox.failIfUnavailable' "$AUTH")" = "true" ]

    [ "$(jq -r '.sandbox.excludedCommands | length' "$AUTH")" = "0" ]

    # shellcheck disable=SC2088 # These values must stay literal JSON policy strings.
    for path in "~/Dev/.prek" "~/.cache" "~/.local/share" "~/.local/bin" "~/.cheese"; do
        jq -e --arg path "$path" '.sandbox.filesystem.allowWrite | index($path)' "$AUTH" >/dev/null
    done
    for domain in "github.com" "api.github.com" "registry.npmjs.org" "pypi.org" "crates.io"; do
        jq -e --arg domain "$domain" '.sandbox.network.allowedDomains | index($domain)' "$AUTH" >/dev/null
    done
}

@test "modify_settings: interpreter and MCP grants remain convenience controls inside sandbox" {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    # These grants reduce prompts; the OS sandbox still contains Bash and its children.
    for rule in "Bash(gh:*)" "Bash(node:*)" "Bash(python3:*)" "Bash(uv:*)"; do
        jq -e --arg rule "$rule" '.permissions.allow | index($rule)' "$OUT" >/dev/null
    done
    # MCP tools run outside the Bash sandbox, so these grants do not claim MCP containment.
    for rule in "mcp__context7__*" "mcp__hallouminate__*" "mcp__tilth__*"; do
        jq -e --arg rule "$rule" '.permissions.allow | index($rule)' "$OUT" >/dev/null
    done
}

# ── plugin-registry overlay composition ─────────────────────────────────────
# modify_settings.json is the single writer of enabledPlugins /
# extraKnownMarketplaces: claude.yaml base + a gate-filtered overlay derived
# from claude/plugins/registry.yaml. These lock the overlay behaviour.

# Run modify_ with a controlled gate environment (all three local gates cleared
# first, then $1 applied verbatim as `env` assignments). Uses the REAL repo
# registry via $CZ_SRC/../claude/plugins/registry.yaml.
run_modify_gated() {
    run bash -c "env -u TODOIST -u CHEESE_FLOW -u VAUDEVILLE $1 \
        CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
}

@test "modify_settings: gate-open overlays todoist-flow into enabledPlugins + its marketplace" {
    run_modify_gated 'TODOIST=true'
    [ "$status" -eq 0 ]
    # enabledPlugins gains the gated plugin with its registry `load` value.
    [ "$(jq -r '.enabledPlugins["todoist-flow@todoist-flow"]' "$OUT")" = "true" ]
    # extraKnownMarketplaces gains its directory source, path resolved to the
    # repo-relative source dir (registry path: claude/plugins/local/todoist-flow).
    [ "$(jq -r '.extraKnownMarketplaces["todoist-flow"].source.source' "$OUT")" = "directory" ]
    run jq -r '.extraKnownMarketplaces["todoist-flow"].source.path' "$OUT"
    [[ "$output" == */claude/plugins/local/todoist-flow ]]
    # Official plugins are registry-overlaid with load: false (profile-scoped).
    [ "$(jq -r '.enabledPlugins["skill-creator@claude-plugins-official"]' "$OUT")" = "false" ]
    # (native marketplaces — milknado, hallouminate — are covered by the native
    # overlay tests below; they warn+skip here since no cache exists in the sandbox.)
}

@test "modify_settings: gate-closed excludes the gated plugin from both keys" {
    run_modify_gated ''
    [ "$status" -eq 0 ]
    run jq -e '.enabledPlugins["todoist-flow@todoist-flow"]' "$OUT"
    [ "$status" -ne 0 ]
    run jq -e '.extraKnownMarketplaces["todoist-flow"]' "$OUT"
    [ "$status" -ne 0 ]
    # Official plugins remain, disabled (load: false — profile-scoped).
    [ "$(jq -r '.enabledPlugins["skill-creator@claude-plugins-official"]' "$OUT")" = "false" ]
}

# Build a custom CHEZMOI_SOURCE_DIR at $TEST_HOME/root/chezmoi with a sibling
# claude/plugins/registry.yaml holding $1 as its plugins: body. Sets CUSTOM_SRC.
setup_custom_registry() {
    local root="$TEST_HOME/root"
    CUSTOM_SRC="$root/chezmoi"
    mkdir -p "$CUSTOM_SRC/lib" "$CUSTOM_SRC/.chezmoidata" "$root/claude/plugins"
    cp "$AUTH" "$CUSTOM_SRC/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$CUSTOM_SRC/lib/drift-gate.sh"
    cp "$CZ_SRC/.chezmoidata/claude.yaml" "$CUSTOM_SRC/.chezmoidata/claude.yaml"
    printf 'plugins:\n%s\n' "$1" > "$root/claude/plugins/registry.yaml"
}

@test "modify_settings: '~/' marketplace path resolves against HOME" {
    mkdir -p "$TEST_HOME/mymkt"
    setup_custom_registry '  mymkt@mymkt:
    load: true
    path: ~/mymkt
    gate: MYGATE'
    run bash -c "env -u TODOIST MYGATE=true \
        CHEZMOI_SOURCE_DIR='$CUSTOM_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.extraKnownMarketplaces["mymkt"].source.path' "$OUT")" = "$TEST_HOME/mymkt" ]
}

@test "modify_settings: marketplace with a nonexistent path is skipped with a warning" {
    setup_custom_registry '  ghost@ghost:
    load: true
    path: ~/does-not-exist
    gate: MYGATE'
    run bash -c "env -u TODOIST MYGATE=true \
        CHEZMOI_SOURCE_DIR='$CUSTOM_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    # The skip is announced on stderr (checked before any `run jq`, which would
    # overwrite $output).
    [[ "$output" == *"path not found"* ]]
    # enabledPlugins still gains the entry (no path check there) …
    [ "$(jq -r '.enabledPlugins["ghost@ghost"]' "$OUT")" = "true" ]
    # … but the marketplace is skipped.
    run jq -e '.extraKnownMarketplaces["ghost"]' "$OUT"
    [ "$status" -ne 0 ]
}

@test "modify_settings: a path marketplace named by its marketplace.json is overlaid" {
    # vaudeville@paulnsorensen: plugin and marketplace names differ, so the
    # overlay takes the marketplace name from the source's marketplace.json.
    mkdir -p "$TEST_HOME/acme/.claude-plugin" "$TEST_HOME/shared"
    echo '{"name": "acme"}' > "$TEST_HOME/acme/.claude-plugin/marketplace.json"
    setup_custom_registry '  widget@acme:
    load: true
    path: ~/acme
    gate: MYGATE
  gadget@local:
    load: true
    path: ~/shared
    gate: MYGATE'
    run bash -c "env -u TODOIST MYGATE=true \
        CHEZMOI_SOURCE_DIR='$CUSTOM_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.extraKnownMarketplaces["acme"].source.path' "$OUT")" = "$TEST_HOME/acme" ]
    [ "$(jq -r '.enabledPlugins["widget@acme"]' "$OUT")" = "true" ]
    # No marketplace.json names `local`, so the shared name is not overlaid.
    run jq -e '.extraKnownMarketplaces["local"]' "$OUT"
    [ "$status" -ne 0 ]
}

@test "modify_settings: missing plugin registry falls back to claude.yaml-only with a warning" {
    local root="$TEST_HOME/noreg"
    local src="$root/chezmoi"
    mkdir -p "$src/lib" "$src/.chezmoidata"
    cp "$AUTH" "$src/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$src/lib/drift-gate.sh"
    cp "$CZ_SRC/.chezmoidata/claude.yaml" "$src/.chezmoidata/claude.yaml"
    # No $root/claude/plugins/registry.yaml.
    run bash -c "env -u TODOIST CHEZMOI_SOURCE_DIR='$src' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"plugin registry not found"* ]]
    # claude.yaml base is empty — no official plugins without the registry.
    run jq -e '.enabledPlugins["skill-creator@claude-plugins-official"]' "$OUT"
    [ "$status" -ne 0 ]
    run jq -e '.enabledPlugins["todoist-flow@todoist-flow"]' "$OUT"
    [ "$status" -ne 0 ]
}

@test "modify_settings: malformed (non-JSON) live file halts with guidance, not an opaque jq error" {
    run_modify '[ this is not json'
    [ "$status" -ne 0 ]
    [ ! -s "$OUT" ]
    [[ "$output" == *"not a JSON object"* ]]
}

@test "modify_settings: a non-object JSON live file (top-level array) halts with guidance" {
    run_modify '[]'
    [ "$status" -ne 0 ]
    [ ! -s "$OUT" ]
    [[ "$output" == *"not a JSON object"* ]]
}

# ── native-plugin overlay (agents/plugins/registry.yaml) ────────────────────
# modify_settings.json overlays native-claude entries onto enabledPlugins /
# extraKnownMarketplaces, keyed by each marketplace.json .name. These lock the
# native-set resolution, the marketplace-name keying, and the warn+skip path.

# Build a CHEZMOI_SOURCE_DIR at $TEST_HOME/nroot/chezmoi with a sibling
# agents/plugins/registry.yaml holding $1 as its plugins: body. Sets NSRC.
setup_native_registry() {
    local root="$TEST_HOME/nroot"
    NSRC="$root/chezmoi"
    mkdir -p "$NSRC/lib" "$NSRC/.chezmoidata" "$root/agents/plugins"
    cp "$AUTH" "$NSRC/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$NSRC/lib/drift-gate.sh"
    cp "$CZ_SRC/.chezmoidata/claude.yaml" "$NSRC/.chezmoidata/claude.yaml"
    printf 'plugins:\n%s\n' "$1" > "$root/agents/plugins/registry.yaml"
}

# mk_git_cache <key> <marketplace-name>: a git-style cache under
# ~/.cache/ap/plugins/<key> (HOME is the sandbox) with a marketplace.json.
mk_git_cache() {
    local dir="$HOME/.cache/ap/plugins/$1/.claude-plugin"
    mkdir -p "$dir"
    printf '{"name": "%s"}\n' "$2" > "$dir/marketplace.json"
}

run_native() {
    run bash -c "env -u TODOIST CHEZMOI_SOURCE_DIR='$NSRC' sh '$SCRIPT' </dev/null >'$OUT'"
}

@test "modify_settings: native git plugin overlays both keys, keyed by marketplace.json name (key≠name)" {
    mk_git_cache widget acme
    setup_native_registry '  widget:
    git: https://example.com/widget
    harnesses: [claude, codex]
    native: true'
    run_native
    [ "$status" -eq 0 ]
    # enabledPlugins keyed <key>@<name>; marketplace keyed by <name>.
    [ "$(jq -r '.enabledPlugins["widget@acme"]' "$OUT")" = "true" ]
    [ "$(jq -r '.extraKnownMarketplaces["acme"].source.source' "$OUT")" = "directory" ]
    [ "$(jq -r '.extraKnownMarketplaces["acme"].source.path' "$OUT")" = "$HOME/.cache/ap/plugins/widget" ]
    # The YAML key is NOT used as the marketplace name.
    run jq -e '.extraKnownMarketplaces["widget"]' "$OUT"
    [ "$status" -ne 0 ]
}

@test "modify_settings: native-set resolution — true∩harnesses, list-without-claude, deprecated alias" {
    mk_git_cache alpha alpha
    mk_git_cache delta delta
    mk_git_cache beta beta
    setup_native_registry '  alpha:
    git: https://example.com/alpha
    harnesses: [claude, codex]
    native: true
  beta:
    git: https://example.com/beta
    harnesses: [claude, codex]
    native: [codex]
  delta:
    git: https://example.com/delta
    harnesses: [codex]
    claude_native: true'
    run_native
    [ "$status" -eq 0 ]
    # native: true → claude ∈ (harnesses ∩ drivable) → overlaid.
    [ "$(jq -r '.enabledPlugins["alpha@alpha"]' "$OUT")" = "true" ]
    # deprecated claude_native: true → claude OR'd in → overlaid.
    [ "$(jq -r '.enabledPlugins["delta@delta"]' "$OUT")" = "true" ]
    # native: [codex] (claude absent) → NOT overlaid, on either key.
    run jq -e '.enabledPlugins["beta@beta"]' "$OUT"
    [ "$status" -ne 0 ]
    run jq -e '.extraKnownMarketplaces["beta"]' "$OUT"
    [ "$status" -ne 0 ]
}

@test "modify_settings: native plugin with a missing cache warns, skips, leaves valid JSON, other entries intact" {
    mk_git_cache present present
    setup_native_registry '  present:
    git: https://example.com/present
    harnesses: [claude]
    native: true
  absent:
    git: https://example.com/absent
    harnesses: [claude]
    native: true'
    run_native
    [ "$status" -eq 0 ]
    # The missing entry warns on stderr and is skipped.
    [[ "$output" == *"skipping native plugin absent"* ]]
    [[ "$output" == *"marketplace.json not found"* ]]
    # Output is still valid JSON; the present entry is overlaid, the absent one not.
    jq -e . "$OUT" >/dev/null
    [ "$(jq -r '.enabledPlugins["present@present"]' "$OUT")" = "true" ]
    run jq -e '.enabledPlugins["absent@absent"]' "$OUT"
    [ "$status" -ne 0 ]
}

@test "modify_settings: \${HOME} token in a claude.yaml marketplace path is expanded" {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    local src="$TEST_HOME/hz/chezmoi"
    mkdir -p "$src/lib" "$src/.chezmoidata"
    cp "$AUTH" "$src/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$src/lib/drift-gate.sh"
    # shellcheck disable=SC2016  # literal ${HOME} token, expanded by modify_settings, not the shell
    yq '.claude.extraKnownMarketplaces.tok.source.source = "directory"
        | .claude.extraKnownMarketplaces.tok.source.path = "${HOME}/tok"' \
        "$CZ_SRC/.chezmoidata/claude.yaml" > "$src/.chezmoidata/claude.yaml"
    run bash -c "env -u TODOIST CHEZMOI_SOURCE_DIR='$src' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    # The literal \${HOME} token is expanded to the real HOME by the expand walk.
    [ "$(jq -r '.extraKnownMarketplaces["tok"].source.path' "$OUT")" = "$HOME/tok" ]
}

@test "modify_settings: SSL_CERT_FILE dropped from desired on Linux; live copy wiped without halting" {
    [ "$(uname -s)" = "Darwin" ] && skip "macOS keeps the pin"
    # Live file carrying the old pin must not trip the unknown-key gate.
    run_modify '{"env":{"ENABLE_TOOL_SEARCH":"true","SSL_CERT_FILE":"/etc/ssl/cert.pem"}}'
    [ "$status" -eq 0 ]
    jq -e '.env | has("SSL_CERT_FILE") | not' "$OUT" >/dev/null
}

@test "modify_settings: SSL_CERT_FILE kept on macOS" {
    [ "$(uname -s)" != "Darwin" ] && skip "Linux drops the pin"
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.env.SSL_CERT_FILE' "$OUT")" = "/etc/ssl/cert.pem" ]
}

# ── ignore-list (claude-settings-ignore.txt) ────────────────────────────────
# Ignore-listed dot-paths are exempt from the unknown-key gate (prefix
# semantics) and have their live value overlaid onto the merged output when
# the repo doesn't already own that leaf (issue #355).

# Build a custom CHEZMOI_SOURCE_DIR at $TEST_HOME/ignroot/chezmoi with its own
# lib/claude-settings-ignore.txt holding $1. Sets IGN_SRC.
setup_ignore_registry() {
    local root="$TEST_HOME/ignroot"
    IGN_SRC="$root/chezmoi"
    mkdir -p "$IGN_SRC/lib" "$IGN_SRC/.chezmoidata"
    cp "$AUTH" "$IGN_SRC/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$IGN_SRC/lib/drift-gate.sh"
    cp "$CZ_SRC/.chezmoidata/claude.yaml" "$IGN_SRC/.chezmoidata/claude.yaml"
    printf '%s\n' "$1" > "$IGN_SRC/lib/claude-settings-ignore.txt"
}

run_modify_ignore() {
    run bash -c "env -u TODOIST CHEZMOI_SOURCE_DIR='$IGN_SRC' sh '$SCRIPT' <<'STDIN' >'$OUT'
$1
STDIN"
}

@test "modify_settings: ignore-listed leaf + prefix are exempt from the gate; unowned live values survive" {
    setup_ignore_registry 'tui
env.SSL_CERT_FILE'
    run_modify_ignore '{"tui":{"theme":"solarized"},"env":{"ENABLE_TOOL_SEARCH":"true","SSL_CERT_FILE":"/custom/cert.pem"}}'
    # Exit 0 proves both entries passed the gate. tui is not repo-owned, so its
    # live value survives. env.SSL_CERT_FILE IS repo/platform-owned — the
    # authoritative-wins conflict rule (next test) and the Darwin/Linux pin
    # tests above own its value assertions.
    [ "$status" -eq 0 ]
    [ "$(jq -r '.tui.theme' "$OUT")" = "solarized" ]
}

@test "modify_settings: a live key outside the ignore list still warns" {
    setup_ignore_registry 'tui'
    run_modify_ignore '{"env":{"ENABLE_TOOL_SEARCH":"true","FOO":"bar"},"tui":{"theme":"x"}}'
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"*"env.FOO"* ]]
    [[ "$output" != *"tui.theme"* ]]
}

@test "modify_settings: authoritative value wins over ignore when both own the path" {
    # model is authoritative-owned and platform-neutral (env.SSL_CERT_FILE is
    # deleted from desired on non-Darwin, so it can't pin this rule portably).
    setup_ignore_registry 'model'
    run_modify_ignore '{"model":"drifted-model"}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.model' "$OUT")" = "$(jq -r '.model' "$AUTH")" ]
}

@test "modify_settings: empty ignore file leaves every unknown key warned" {
    setup_ignore_registry ''
    run_modify_ignore '{"env":{"ENABLE_TOOL_SEARCH":"true","FOO":"bar"}}'
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"*"env.FOO"* ]]
}

@test "modify_settings: missing ignore file leaves every unknown key warned" {
    local root="$TEST_HOME/noignroot"
    local src="$root/chezmoi"
    mkdir -p "$src/lib" "$src/.chezmoidata"
    cp "$AUTH" "$src/lib/claude-settings-authoritative.json"
    cp "$CZ_SRC/lib/drift-gate.sh" "$src/lib/drift-gate.sh"
    cp "$CZ_SRC/.chezmoidata/claude.yaml" "$src/.chezmoidata/claude.yaml"
    # No lib/claude-settings-ignore.txt written.
    run bash -c "env -u TODOIST CHEZMOI_SOURCE_DIR='$src' sh '$SCRIPT' <<'STDIN' >'$OUT'
{\"tui\":{\"theme\":\"solarized\"}}
STDIN"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"*"tui"* ]]
}

@test "modify_settings: ignore-listed prefix passes arbitrary live keys under it, authoritative keeps its own" {
    setup_ignore_registry 'env'
    run_modify_ignore '{"env":{"ENABLE_TOOL_SEARCH":"true","WHATEVER":"live-value"}}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.env.WHATEVER' "$OUT")" = "live-value" ]
    [ "$(jq -r '.env.ENABLE_TOOL_SEARCH' "$OUT")" = "$(jq -r '.env.ENABLE_TOOL_SEARCH' "$AUTH")" ]
}

@test "modify_settings: real ignore file keeps a new model in modelSettings without a warning" {
    run_modify '{"modelSettings":{"claude-opus-5":{"effortLevel":"medium"},"claude-new-model":{"effortLevel":"high"}}}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.modelSettings["claude-new-model"].effortLevel' "$OUT")" = "high" ]
    [[ "$output" != *"WARNING"* ]]
}

@test "modify_settings: retired Fable model is removed while unrelated ignored model settings survive" {
    run_modify '{"modelSettings":{"claude-fable-5-1":{"effortLevel":"xhigh"},"claude-live-model":{"effortLevel":"low"}}}'
    [ "$status" -eq 0 ]
    run jq -e '.modelSettings | has("claude-fable-5-1")' "$OUT"
    [ "$status" -ne 0 ]
    [ "$(jq -r '.modelSettings["claude-live-model"].effortLevel' "$OUT")" = "low" ]
}

# ── auto-memory disable (AC-1, issue #717) ──────────────────────────────────
# Claude auto-memory is turned off globally via the chezmoi-authoritative
# settings, so durable project knowledge lands in the repo wiki, not a
# machine-local store. Sourced from the static authoritative JSON.

@test "modify_settings: auto-memory is disabled in the composed settings (autoMemoryEnabled=false)" {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.autoMemoryEnabled' "$OUT")" = "false" ]
}

# ── cloud-devbox keep-alive hooks ───────────────────────────────────────────
# The devbox image ships per-session keep-alive hook groups in
# /opt/devbox/claude-hooks.json and merges them into ~/.claude/settings.json
# on every boot. The overlay mirrors that merge: strip every keep-alive hook,
# then append the file's groups after the registry groups. Without the file
# the output carries no keep-alive hook. $CLAUDE_DEVBOX_HOOKS selects the file.

DEVBOX_CMD='[ ! -x /opt/devbox/agent-keepalive.py ] || /opt/devbox/agent-keepalive.py claude'
DEVBOX_EVENTS='["UserPromptSubmit","PostToolUse","PostToolUseFailure","Stop","Notification","SessionEnd"]'

# Write a fixture with the image's shape and point CLAUDE_DEVBOX_HOOKS at it.
write_devbox_hooks() {
    export CLAUDE_DEVBOX_HOOKS="$TEST_HOME/claude-hooks.json"
    jq -n --arg cmd "$DEVBOX_CMD" --argjson events "$DEVBOX_EVENTS" '
        {hooks: ($events | map({(.): [{hooks: [{type: "command", command: $cmd, timeout: 3}]}]}) | add)}
    ' >"$CLAUDE_DEVBOX_HOOKS"
}

@test "modify_settings: no keep-alive hook when the devbox hook file is absent" {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    ! grep -q -e 'keep_alive' -e 'keepalive' "$OUT"
    # Image-only events do not appear.
    jq -e '.hooks | has("SessionEnd") or has("PostToolUseFailure") | not' "$OUT" >/dev/null
}

@test "modify_settings: devbox hook groups follow the registry groups on every event" {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT.base'"
    write_devbox_hooks
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    local event
    for event in $(jq -r '.hooks | keys[]' "$CLAUDE_DEVBOX_HOOKS"); do
        # Registry groups first and unchanged, devbox groups last.
        diff <(jq -S --arg e "$event" '.hooks[$e] // []' "$OUT.base") \
             <(jq -S --arg e "$event" --slurpfile dh "$CLAUDE_DEVBOX_HOOKS" \
                 '.hooks[$e][: (.hooks[$e] | length) - ($dh[0].hooks[$e] | length)]' "$OUT")
        diff <(jq -S --arg e "$event" '.hooks[$e]' "$CLAUDE_DEVBOX_HOOKS") \
             <(jq -S --arg e "$event" --slurpfile dh "$CLAUDE_DEVBOX_HOOKS" \
                 '.hooks[$e][-($dh[0].hooks[$e] | length):]' "$OUT")
    done
    # Events the file does not name are unchanged.
    diff <(jq -S --argjson ev "$DEVBOX_EVENTS" '.hooks | with_entries(select(.key as $k | $ev | index($k) | not))' "$OUT.base") \
         <(jq -S --argjson ev "$DEVBOX_EVENTS" '.hooks | with_entries(select(.key as $k | $ev | index($k) | not))' "$OUT")
}

@test "modify_settings: devbox overlay is idempotent — a second pass adds no duplicate group" {
    write_devbox_hooks
    bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' <'$OUT' >'$OUT.2'"
    [ "$status" -eq 0 ]
    diff <(jq -S . "$OUT") <(jq -S . "$OUT.2")
    # Exactly one devbox hook per event the file names.
    jq -e --arg cmd "$DEVBOX_CMD" --argjson ev "$DEVBOX_EVENTS" \
        '[.hooks[][].hooks[] | select(.command == $cmd)] | length == ($ev | length)' "$OUT.2" >/dev/null
}

@test "modify_settings: an old-style keep_alive.sh hook in the live file is removed" {
    write_devbox_hooks
    # The 2026-09-25 image wrote these directly; the current image strips them
    # at boot with the same regex the overlay uses.
    local live
    live=$(cat <<'JSON'
{"hooks":{
  "Stop":[{"matcher":"","hooks":[{"type":"command","command":"pkill -f '/google/scripts/[k]eep_alive.sh' || true","timeout":5000}]}],
  "SubagentStart":[{"matcher":"","hooks":[{"type":"command","command":"flock -n /tmp/keep_alive.lock -c \"/google/scripts/keep_alive.sh < /dev/null > /dev/null 2>&1 &\" || true","timeout":5000}]}]
}}
JSON
)
    run_modify "$live"
    [ "$status" -eq 0 ]
    ! grep -q 'keep_alive' "$OUT"
    # The live-only event vanished with its last hook; the devbox group ends Stop.
    jq -e '.hooks | has("SubagentStart") | not' "$OUT" >/dev/null
    jq -e --arg cmd "$DEVBOX_CMD" '.hooks.Stop[-1].hooks[0].command == $cmd' "$OUT" >/dev/null
}

@test "modify_settings: authoritative autoCompactWindow 400000 wipes live drift" {
    run_modify '{"autoCompactWindow": 150000}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.autoCompactWindow' "$OUT")" = "400000" ]
}

@test "modify_settings: autoCompactWindow is set on a fresh machine and an unrelated live key survives" {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.autoCompactWindow' "$OUT")" = "400000" ]
    run_modify '{"someRuntimeKey": "keep-me"}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.autoCompactWindow' "$OUT")" = "400000" ]
    [ "$(jq -r '.someRuntimeKey' "$OUT")" = "keep-me" ]
}
