#!/usr/bin/env bats
# Behavioural tests for chezmoi/dot_omp/private_agent/modify_config.yml — the
# modify_ script that makes ~/.omp/agent/config.yml repo-authoritative on every
# apply, mirroring the claude wholesale-authoring recipe.
#
# The script reads the live file on stdin and emits the desired document
# composed from the `omp.config` subtree of
# $CHEZMOI_SOURCE_DIR/.chezmoidata/omp.yaml. Live drift on managed keys is
# WIPED; setupVersion (machine state) is preserved; unknown live keys are
# kept with a warning (lib/drift-gate.sh) and never halt.
# These tests drive it directly (no real chezmoi) by setting
# CHEZMOI_SOURCE_DIR to the repo's chezmoi dir.

load test_helper

setup() {
    setup_test_env
    command -v jq >/dev/null 2>&1 || skip "jq not installed"
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    export SCRIPT="$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/modify_config.yml"
    export CZ_SRC="$REAL_DOTFILES_DIR/chezmoi"
    OUT="$TEST_HOME/out.yml"
    export OUT
}

teardown() { teardown_test_env; }

# Run modify_config.yml with $1 as stdin; stdout → $OUT, stderr → $output.
run_modify() {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' <<'STDIN' >'$OUT'
$1
STDIN"
}

@test "omp-config: empty stdin emits the desired document (fresh machine)" {
    run bash -c "CHEZMOI_SOURCE_DIR='$CZ_SRC' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -eq 0 ]
    [ "$(yq '.symbolPreset' "$OUT")" = "nerd" ]
    [ "$(yq '.colorBlindMode' "$OUT")" = "true" ]
    [ "$(yq '.theme.dark' "$OUT")" = "chocolate-donut" ]
    [ "$(yq '.theme.light' "$OUT")" = "light" ]
    [ "$(yq '.defaultThinkingLevel' "$OUT")" = "auto" ]
    [ "$(yq '.modelRoles.strong' "$OUT")" = "openai-codex/gpt-6-astra" ]
    [ "$(yq '.modelRoles.balanced' "$OUT")" = "openai-codex/gpt-6-sol" ]
    [ "$(yq '.modelRoles.fast' "$OUT")" = "openai-codex/gpt-6-luna" ]
    [ "$(yq '.modelRoles.vision' "$OUT")" = "@balanced" ]
    [ "$(yq '.modelRoles.default' "$OUT")" = "@balanced:medium" ]
    [ "$(yq '.modelRoles.plan' "$OUT")" = "@strong:xhigh" ]
    [ "$(yq '.modelRoles.advisor' "$OUT")" = "@strong" ]
    [ "$(yq '.modelRoles.tiny' "$OUT")" = "@fast" ]
    [ "$(yq '.modelRoles.slow' "$OUT")" = "openai-codex/gpt-6-astra:high" ]
    [ "$(yq '.modelRoles.designer' "$OUT")" = "@balanced" ]
    [ "$(yq '.textVerbosity' "$OUT")" = "medium" ]
    [ "$(yq '.tools.artifactSpillThreshold' "$OUT")" = "2" ]
    [ "$(yq '.tools.artifactHeadBytes' "$OUT")" = "1" ]
    [ "$(yq '.tools.artifactTailBytes' "$OUT")" = "1" ]
    [ "$(yq '.todo.enabled' "$OUT")" = "false" ]
    [ "$(yq '.todo.reminders' "$OUT")" = "false" ]
    [ "$(yq '.read.toolResultPreview' "$OUT")" = "false" ]
    [ "$(yq '.skills.enableSkillCommands' "$OUT")" = "true" ]
    [ "$(yq '.tui.tight' "$OUT")" = "true" ]
    [ "$(yq '.tui.vimMode' "$OUT")" = "true" ]
    [ "$(yq '.composer.shape' "$OUT")" = "box" ]
    [ "$(yq '.spelling.autocomplete' "$OUT")" = "false" ]
    [ "$(yq '.startup.quiet' "$OUT")" = "true" ]
    [ "$(yq 'has("compaction") and (.compaction | has("thresholdTokens"))' "$OUT")" = "false" ]
    [ "$(yq 'has("compaction") and (.compaction | has("strategy"))' "$OUT")" = "false" ]
    [ "$(yq '.compaction.methodOrder | join(",")' "$OUT")" = "snapcompact,remote,soft" ]
    [ "$(yq '.compaction.keepRecentTokens' "$OUT")" = "20000" ]
    [ "$(yq '.compaction.midTurnEnabled' "$OUT")" = "true" ]
    [ "$(yq '.compaction.autoContinue' "$OUT")" = "true" ]
    [ "$(yq '.compaction.remoteStreamingV2Enabled' "$OUT")" = "true" ]
    [ "$(yq '.task.enableLsp' "$OUT")" = "true" ]
    [ "$(yq '.retry.modelFallback' "$OUT")" = "false" ]
    [ "$(yq '.lsp.lazy' "$OUT")" = "true" ]
    [ "$(yq '.lsp.diagnosticsOnWrite' "$OUT")" = "true" ]
    [ "$(yq '.lsp.diagnosticsOnEdit' "$OUT")" = "false" ]
    [ "$(yq '.lsp.formatOnWrite' "$OUT")" = "false" ]
    [ "$(yq '.modelRoles.smol' "$OUT")" = "@fast" ]
    [ "$(yq '.modelRoles.task' "$OUT")" = "@balanced" ]
    [ "$(yq '.modelRoles.commit' "$OUT")" = "@fast" ]
    [ "$(yq '.astGrep.enabled' "$OUT")" = "true" ]
    [ "$(yq '.disabledProviders | join(",")' "$OUT")" = "claude,codex,cursor,gemini,github,agents-md,agent-plugins" ]
    # setupVersion is machine state — never authored on a fresh machine.
    [ "$(yq 'has("setupVersion")' "$OUT")" = "false" ]
}

@test "omp-config: real CLI enables Vim only for the rendered managed config" {
    command -v omp >/dev/null 2>&1 || skip "omp not installed"
    cd "$HOME"
    [ "$(omp config path)" = "$HOME/.omp/agent" ]

    run omp config get tui.vimMode --json
    [ "$status" -eq 0 ]
    [ "$(printf '%s' "$output" | jq -r '.value')" = "false" ]

    mkdir -p "$HOME/.omp/agent"
    CHEZMOI_SOURCE_DIR="$CZ_SRC" sh "$SCRIPT" </dev/null > "$HOME/.omp/agent/config.yml"
    run omp config get tui.vimMode --json
    [ "$status" -eq 0 ]
    [ "$(printf '%s' "$output" | jq -r '.value')" = "true" ]
}

@test "omp-config: managed-key drift is wiped, setupVersion preserved" {
    # In-app symbolPreset/theme change + a hand-edited (emptied) disabledProviders
    # list must be driven back to the native-only registry values; setupVersion survives.
    run_modify 'symbolPreset: ascii
theme:
  dark: titanium
  light: dark
disabledProviders: []
todo:
  enabled: true
  reminders: true
setupVersion: 1'
    [ "$status" -eq 0 ]
    [ "$(yq '.symbolPreset' "$OUT")" = "nerd" ]
    [ "$(yq '.theme.dark' "$OUT")" = "chocolate-donut" ]
    [ "$(yq '.theme.light' "$OUT")" = "light" ]
    [ "$(yq '.disabledProviders | join(",")' "$OUT")" = "claude,codex,cursor,gemini,github,agents-md,agent-plugins" ]
    [ "$(yq '.todo.enabled' "$OUT")" = "false" ]
    [ "$(yq '.todo.reminders' "$OUT")" = "false" ]
    [ "$(yq '.setupVersion' "$OUT")" = "1" ]
}
@test "omp-config: retired thresholdTokens and shake strategy are migrated" {
    run_modify 'symbolPreset: nerd
theme:
  dark: chocolate-donut
  light: light
compaction:
  strategy: shake
  thresholdTokens: 60000
  keepRecentTokens: 20000
  midTurnEnabled: true
  autoContinue: true
setupVersion: 1'
    [ "$status" -eq 0 ]
    [ "$(yq 'has("compaction") and (.compaction | has("thresholdTokens"))' "$OUT")" = "false" ]
    [ "$(yq 'has("compaction") and (.compaction | has("strategy"))' "$OUT")" = "false" ]
    [ "$(yq '.compaction.methodOrder | join(",")' "$OUT")" = "snapcompact,remote,soft" ]
    [ "$(yq '.compaction.keepRecentTokens' "$OUT")" = "20000" ]
    [ "$(yq '.setupVersion' "$OUT")" = "1" ]
}
@test "omp-config: retired task isolation mode is migrated" {
    run_modify 'symbolPreset: nerd
theme:
  dark: chocolate-donut
  light: light
task:
  enableLsp: true
  isolation:
    enabled: true
    mode: auto
setupVersion: 1'
    [ "$status" -eq 0 ]
    [ "$(yq 'has("task") and (.task.isolation | has("mode") | not)' "$OUT")" = "true" ]
    [ "$(yq '.task.isolation.enabled' "$OUT")" = "true" ]
    [ "$(yq '.task.enableLsp' "$OUT")" = "true" ]
    [ "$(yq '.setupVersion' "$OUT")" = "1" ]
}

@test "omp-config: the retired ghostbuster compaction threshold is dropped without a warning" {
    run_modify 'task:
  agentCompactionThresholdOverrides:
    ghostbuster: 150000
    unexpected: 1
setupVersion: 1'
    [ "$status" -eq 0 ]
    [ "$(yq '.task.agentCompactionThresholdOverrides | has("ghostbuster")' "$OUT")" = "false" ]
    [ "$(yq '.task.agentCompactionThresholdOverrides.unexpected' "$OUT")" = "1" ]
    [[ "$output" != *"ghostbuster"* ]]
}

@test "omp-config: unknown task isolation key is kept with a warning" {
    run_modify 'symbolPreset: nerd
theme:
  dark: chocolate-donut
  light: light
task:
  enableLsp: true
  isolation:
    enabled: true
    unexpected: true
setupVersion: 1'
    [ "$status" -eq 0 ]
    [ "$(yq '.task.isolation.unexpected' "$OUT")" = "true" ]
    [[ "$output" == *"task.isolation.unexpected"* ]]
}
@test "omp-config: unknown compaction key is not covered by retired-key deletion" {
    run_modify 'symbolPreset: nerd
theme:
  dark: chocolate-donut
  light: light
compaction:
  strategy: shake
  keepRecentTokens: 20000
  unexpectedNewOption: true
setupVersion: 1'
    [ "$status" -eq 0 ]
    [ "$(yq '.compaction.unexpectedNewOption' "$OUT")" = "true" ]
    [ "$(yq '.compaction.strategy' "$OUT")" != "shake" ]
    [[ "$output" == *"compaction.unexpectedNewOption"* ]]
    [[ "$output" == *".chezmoidata/omp.yaml"* ]]
    [[ "$output" != *"compaction.strategy"* ]]
}


@test "omp-config: unknown key is kept, warned, and recorded; managed drift is still wiped" {
    run_modify 'symbolPreset: ascii
unexpectedThemeKnob: dark'
    [ "$status" -eq 0 ]
    [ "$(yq '.unexpectedThemeKnob' "$OUT")" = "dark" ]  # live value kept
    [ "$(yq '.symbolPreset' "$OUT")" = "nerd" ]         # managed drift wiped
    [[ "$output" == *"WARNING"*"unexpectedThemeKnob"* ]]
    [[ "$output" == *".chezmoidata/omp.yaml"* ]]        # registry path named
    grep -qx 'preserved unexpectedThemeKnob' "$DOTFILES_STATE_DIR/harness-drift/omp-config"
}

@test "omp-config: a clean live file clears the recorded drift" {
    mkdir -p "$DOTFILES_STATE_DIR/harness-drift"
    echo 'preserved stale' > "$DOTFILES_STATE_DIR/harness-drift/omp-config"
    run_modify 'symbolPreset: nerd
setupVersion: 1'
    [ "$status" -eq 0 ]
    [[ "$output" != *"WARNING"* ]]
    [ ! -e "$DOTFILES_STATE_DIR/harness-drift/omp-config" ]
}

@test "omp-config: corrupt (non-map) live file halts with guidance" {
    run_modify '[1, 2, 3]'
    [ "$status" -ne 0 ]
    [ ! -s "$OUT" ]
    [[ "$output" == *"not a YAML map"* ]]
}

@test "omp-config: unparseable live file halts with guidance" {
    run_modify 'foo: [bar'
    [ "$status" -ne 0 ]
    [ ! -s "$OUT" ]
    [[ "$output" == *"not a YAML map"* ]]
}

@test "omp-config: missing yq passes the live file through unchanged" {
    # Restrict PATH to a bin dir without yq/jq; symlink only the externals the
    # passthrough branch needs (bash, cat). printf/[ are bash builtins.
    local fakebin="$TEST_HOME/noyq-bin"
    mkdir -p "$fakebin"
    ln -s "$(command -v bash)" "$fakebin/bash"
    ln -s "$(command -v cat)"  "$fakebin/cat"
    local live='symbolPreset: ascii'
    run bash -c "PATH='$fakebin' CHEZMOI_SOURCE_DIR='$CZ_SRC' '$fakebin/bash' '$SCRIPT' <<'STDIN' >'$OUT'
$live
STDIN"
    [ "$status" -eq 0 ]
    # Unchanged: still the live ascii value, no enforcement applied.
    [ "$(cat "$OUT")" = "symbolPreset: ascii" ]
    # Skipped enforcement is signalled on stderr, not silent.
    [[ "$output" == *"yq missing"* ]]
}

@test "omp-config: missing registry file halts non-zero" {
    local tmpsrc="$TEST_HOME/no-reg"
    mkdir -p "$tmpsrc/.chezmoidata"   # exists, but omp.yaml absent
    run bash -c "CHEZMOI_SOURCE_DIR='$tmpsrc' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -ne 0 ]
    [[ "$output" == *"registry missing"* ]]
}

@test "omp-config: registry lacking .omp.config halts (schema error names registry)" {
    # Registry file present but the omp.config subtree is absent → yq yields
    # `null`. Without validation the script would write the literal `null`
    # document (fresh machine) or misattribute the null merge to the user's
    # keys (existing machine). It must halt with a registry/schema error.
    local tmpsrc="$TEST_HOME/no-config"
    mkdir -p "$tmpsrc/.chezmoidata"
    printf 'omp:\n  other: value\n' >"$tmpsrc/.chezmoidata/omp.yaml"
    run bash -c "CHEZMOI_SOURCE_DIR='$tmpsrc' sh '$SCRIPT' </dev/null >'$OUT'"
    [ "$status" -ne 0 ]
    [ ! -s "$OUT" ]                                   # nothing written
    [[ "$output" == *".omp.config"* ]]                # the missing key named
    [[ "$output" == *".chezmoidata/omp.yaml"* ]]      # registry path named
}

@test "omp-mcp: native code tools keep brokered context7 + tavily; wiki/planner are plugins" {
    local cfg="$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/mcp.json"
    local omp_reg="$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/omp.yaml"
    jq -e '.mcpServers.context7.command == "/usr/local/libexec/dotfiles/agent-secret-proxy"' "$cfg"
    jq -e '.mcpServers.context7.args == ["--socket", "/var/run/dotfiles-agent-secrets/context7.sock"]' "$cfg"
    jq -e '(.mcpServers.context7 | has("env") | not)' "$cfg"
    jq -e '(.mcpServers.context7 | has("envFile") | not)' "$cfg"
    jq -e '.mcpServers.tavily.command == "/usr/local/libexec/dotfiles/agent-secret-proxy"' "$cfg"
    jq -e '.mcpServers.tavily.args == ["--socket", "/var/run/dotfiles-agent-secrets/tavily.sock"]' "$cfg"
    jq -e '(.mcpServers.tavily | has("env") | not)' "$cfg"
    jq -e '(.mcpServers.tavily | has("envFile") | not)' "$cfg"
    jq -e '.mcpServers | keys == ["context7", "tavily"]' "$cfg"
    local retired
    for retired in \
        CONTEXT7_API_KEY TAVILY_API_KEY TODOIST_API_KEY GITHUB_APP_PRIVATE_KEY \
        SERPER_API_KEY GH_TOKEN GITHUB_PERSONAL_ACCESS_TOKEN; do
        if grep -qF "$retired" "$cfg"; then
            echo "retired secret name remains in OMP MCP config: $retired" >&2
            return 1
        fi
    done

    # hallouminate/milknado are now installed as native OMP marketplace
    # plugins (chezmoi/.chezmoidata/omp.yaml `.omp.plugins`), which supply
    # their own MCP servers. Listing them here too would duplicate the
    # server under both the bare name and OMP's plugin-scoped namespace.
    jq -e 'has("hallouminate") | not' <<<"$(jq '.mcpServers' "$cfg")"
    jq -e 'has("milknado") | not' <<<"$(jq '.mcpServers' "$cfg")"

    local duplicates
    duplicates=$(
        comm -12 \
            <(jq -r '.mcpServers | keys[]' "$cfg" | sort) \
            <(yq -r '.omp.plugins // {} | keys[]' "$omp_reg" | sort)
    )
    if [ -n "$duplicates" ]; then
        echo "dot_omp/private_agent/mcp.json duplicates a native OMP plugin MCP server:"
        printf '%s\n' "$duplicates"
        return 1
    fi
}
# --- models.yml template↔registry seam -------------------------------------
# dot_omp/private_agent/models.yml.tmpl authors ~/.omp/agent/models.yml
# WHOLESALE. `.omp.models` is the always-on custom provider map; `.omp.localModels`
# is merged only when the host opts into the loopback local-llm stack. These lock
# both renders: non-local custom providers remain possible on every host, and the
# local-llm provider only appears where the proxy is expected to exist.

@test "omp-models: localLLM off still renders the non-local custom providers" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    local cfg="$TEST_HOME/cz-off.toml"
    local tmpl="$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/models.yml.tmpl"
    cat > "$cfg" <<TOML
sourceDir = "$REAL_DOTFILES_DIR/chezmoi"

[data]
email = "test@example.com"
TOML
    run chezmoi --config "$cfg" --source "$REAL_DOTFILES_DIR/chezmoi" execute-template < "$tmpl"
    [ "$status" -eq 0 ]
    printf '%s' "$output" > "$OUT"
    ! grep -qF '{{' "$OUT"
    [ "$(yq 'has("providers")' "$OUT")" = "true" ]
    # The .omp.models custom provider map renders on every host, even with the
    # local-llm stack off. The local-llm loopback provider must NOT appear here.
    [ "$(yq '.providers | has("local-llm")' "$OUT")" = "false" ]
    [ "$(yq '.providers | has("openrouter-pareto")' "$OUT")" = "true" ]
}

# The OpenRouter Pareto Code router (openrouter/pareto-code) is not in OMP's
# bundled OpenRouter catalog, so it lives as an explicit .omp.models provider
# and must survive the wholesale models.yml render on every host (the hand-patch
# it replaces was wiped on each chezmoi apply). Pin the rendered fields.
@test "omp-models: openrouter-pareto custom provider persists through the render" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    local cfg="$TEST_HOME/cz-off.toml"
    local tmpl="$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/models.yml.tmpl"
    cat > "$cfg" <<TOML
sourceDir = "$REAL_DOTFILES_DIR/chezmoi"

[data]
email = "test@example.com"
TOML
    run chezmoi --config "$cfg" --source "$REAL_DOTFILES_DIR/chezmoi" execute-template < "$tmpl"
    [ "$status" -eq 0 ]
    printf '%s' "$output" > "$OUT"
    ! grep -qF '{{' "$OUT"
    [ "$(yq '.providers.openrouter-pareto.api' "$OUT")" = "openai-completions" ]
    [ "$(yq '.providers.openrouter-pareto.apiKey' "$OUT")" = "!printenv OPENROUTER_API_KEY" ]
    [ "$(yq '.providers.openrouter-pareto.baseUrl' "$OUT")" = "https://openrouter.ai/api/v1" ]
    # Single model entry — the router preset, referenced as
    # openrouter-pareto/openrouter/pareto-code.
    [ "$(yq '.providers.openrouter-pareto.models | length' "$OUT")" = "1" ]
    [ "$(yq '.providers.openrouter-pareto.models[0].id' "$OUT")" = "openrouter/pareto-code" ]
    [ "$(yq '.providers.openrouter-pareto.models[0].contextWindow' "$OUT")" = "200000" ]
    [ "$(yq '.providers.openrouter-pareto.models[0].maxTokens' "$OUT")" = "16384" ]
    [ "$(yq '.providers.openrouter-pareto.models[0].reasoning' "$OUT")" = "true" ]
    [ "$(yq '.providers.openrouter-pareto.models[0].input | contains(["text"])' "$OUT")" = "true" ]
    # No OpenRouter API key may be baked into the rendered file — only the
    # documented `!<command>` stdout indirection.
    ! grep -Eiq 'sk-or-|OPENROUTER_API_KEY:[[:space:]]*[A-Za-z0-9]' "$OUT"
}

@test "omp-models: localLLM on merges the pinned local-llm provider" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    local cfg="$TEST_HOME/cz-on.toml"
    local tmpl="$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/models.yml.tmpl"
    cat > "$cfg" <<TOML
sourceDir = "$REAL_DOTFILES_DIR/chezmoi"

[data]
email = "test@example.com"
localLLM = true
TOML
    run chezmoi --config "$cfg" --source "$REAL_DOTFILES_DIR/chezmoi" execute-template < "$tmpl"
    [ "$status" -eq 0 ]
    printf '%s' "$output" > "$OUT"
    ! grep -qF '{{' "$OUT"
    # The always-on .omp.models custom providers render alongside the merged
    # local-llm loopback provider.
    [ "$(yq '.providers | has("local-llm")' "$OUT")" = "true" ]
    [ "$(yq '.providers | has("openrouter-pareto")' "$OUT")" = "true" ]
    [ "$(yq '.providers.local-llm.baseUrl' "$OUT")" = "http://127.0.0.1:4000/v1" ]
    [ "$(yq '.providers.local-llm.api' "$OUT")" = "openai-completions" ]
    [ "$(yq '.providers.local-llm.auth' "$OUT")" = "none" ]
    # Exactly 4 models — omp shows this as the `local-llm (4)` group.
    [ "$(yq '.providers.local-llm.models | length' "$OUT")" = "4" ]
    # contextWindow pinned per model id to the llama-swap --ctx-size (id-keyed,
    # so a reordering of the models array cannot mask a wrong value).
    [ "$(yq '.providers.local-llm.models[] | select(.id == "local-haiku").contextWindow' "$OUT")" = "16384" ]
    [ "$(yq '.providers.local-llm.models[] | select(.id == "local-sonnet").contextWindow' "$OUT")" = "32768" ]
    [ "$(yq '.providers.local-llm.models[] | select(.id == "local-coder").contextWindow' "$OUT")" = "32768" ]
    [ "$(yq '.providers.local-llm.models[] | select(.id == "local-vision").contextWindow' "$OUT")" = "8192" ]
    # local-vision is the only image-capable model (input carries `image`).
    [ "$(yq '.providers.local-llm.models[] | select(.id == "local-vision").input | contains(["image"])' "$OUT")" = "true" ]
}

# --- models.yml localLLM opt-in gate ---------------------------------------
# models.yml itself is always managed. Only the loopback local-llm provider is
# conditional, so a non-LLM host can still carry future non-local custom provider
# overrides without advertising a dead 127.0.0.1 proxy.

@test "omp-models: .omp/agent/models.yml remains managed when localLLM is off" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    local cfg="$TEST_HOME/cz-off.toml"
    cat > "$cfg" <<TOML
sourceDir = "$REAL_DOTFILES_DIR/chezmoi"

[data]
email = "test@example.com"
TOML
    run chezmoi --config "$cfg" --source "$REAL_DOTFILES_DIR/chezmoi" \
        execute-template < "$REAL_DOTFILES_DIR/chezmoi/.chezmoiignore"
    [ "$status" -eq 0 ]
    [[ "$output" != *".omp/agent/models.yml"* ]]
    run chezmoi --config "$cfg" --source "$REAL_DOTFILES_DIR/chezmoi" managed
    [ "$status" -eq 0 ]
    [[ "$output" == *".omp/agent/models.yml"* ]]
}

# --- .chezmoiignore negation ordering -------------------------------------
# .chezmoiignore is last-match-wins: the !.omp/agent/APPEND_SYSTEM.md re-include
# only survives the global *.md ignore because it is positioned AFTER it. A
# reorder that moves the negation above *.md would silently stop deploying the
# managed prompt addendum. Pin the ordering.
@test "omp-ignore: APPEND_SYSTEM.md re-include stays after the *.md ignore" {
    local ignore="$REAL_DOTFILES_DIR/chezmoi/.chezmoiignore"
    local md_line neg_line
    md_line=$(grep -n '^\*\.md$' "$ignore" | head -1 | cut -d: -f1)
    neg_line=$(grep -n '^!\.omp/agent/APPEND_SYSTEM\.md$' "$ignore" | head -1 | cut -d: -f1)
    [ -n "$md_line" ]
    [ -n "$neg_line" ]
    # Negation must come strictly after the glob ignore (last match wins).
    [ "$neg_line" -gt "$md_line" ]
}

# --- omp extension modules are chezmoi-managed -----------------------------
# The remaining native extensions deploy to ~/.omp/agent/extensions/
# (auto-discovered by omp's extension loader). Nothing in .chezmoiignore may
# exclude them, or the extensions silently never deploy.
@test "omp-ext: managed extension modules are chezmoi-managed" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    local cfg="$TEST_HOME/cz-ext.toml"
    cat > "$cfg" <<TOML
sourceDir = "$REAL_DOTFILES_DIR/chezmoi"

[data]
email = "test@example.com"
TOML
    run chezmoi --config "$cfg" --source "$REAL_DOTFILES_DIR/chezmoi" managed
    [ "$status" -eq 0 ]
    [[ "$output" == *".omp/agent/extensions/cheese-flair.ts"* ]]
    [[ "$output" == *".omp/agent/extensions/sliced-bread-audit.ts"* ]]
    [[ "$output" == *".omp/agent/extensions/milknado-todo-guard.ts"* ]]
    [[ "$output" == *".omp/agent/extensions/commit-hallouminate-reminder.ts"* ]]
    [[ "$output" == *".omp/agent/APPEND_SYSTEM.md"* ]]
    [[ ! -e "$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/extensions/no-fork-all.ts" ]]
    grep -Fxq '.omp/agent/extensions/no-fork-all.ts' \
        "$REAL_DOTFILES_DIR/chezmoi/.chezmoiremove"
    grep -Fxq '.omp/agent/agents/ghostbuster.md' \
        "$REAL_DOTFILES_DIR/chezmoi/.chezmoiremove"
    ! grep -Eq 'assignment|fork_turns' \
        "$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/APPEND_SYSTEM.md"
}
@test "omp-ext: actual apply removes retired extension and preserves native extensions" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    local cfg="$TEST_HOME/cz-apply.toml"
    local destination="$TEST_HOME/deployed"
    local extension
    mkdir -p "$destination/.omp/agent/extensions"
    printf 'retired sentinel\n' > "$destination/.omp/agent/extensions/no-fork-all.ts"
    for extension in cheese-flair.ts sliced-bread-audit.ts milknado-todo-guard.ts commit-hallouminate-reminder.ts; do
        printf 'managed sentinel\n' > "$destination/.omp/agent/extensions/$extension"
    done
    cat > "$cfg" <<TOML
sourceDir = "$REAL_DOTFILES_DIR/chezmoi"
destDir = "$destination"

[data]
email = "test@example.com"
work = false
localLLM = false
TOML

    run env HOME="$TEST_HOME" chezmoi --config "$cfg" --source "$REAL_DOTFILES_DIR/chezmoi" apply --force --exclude=scripts
    [ "$status" -eq 0 ]
    [ ! -e "$destination/.omp/agent/extensions/no-fork-all.ts" ]
    for extension in cheese-flair.ts sliced-bread-audit.ts milknado-todo-guard.ts commit-hallouminate-reminder.ts; do
        deployed="$destination/.omp/agent/extensions/$extension"
        [ -e "$deployed" ]
        cmp -s "$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/extensions/$extension" "$deployed"
    done
}

@test "omp-ext: extension handler contracts" {
    command -v node >/dev/null 2>&1 || skip "node not installed"
    run node --test "$REAL_DOTFILES_DIR"/tests/extensions/*.test.mjs
    [ "$status" -eq 0 ]
    [[ "$output" == *"registers the command and dispatches the exact default workflow contract"* ]]
    [[ "$output" == *"blocks native todo commands and identifies Milknado as the owner"* ]]
}
