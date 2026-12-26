#!/usr/bin/env bats

load test_helper
bats_require_minimum_version 1.5.0

# The T3 guard (chezmoi/dot_t3/private_userdata/modify_settings.json) merges the
# registry keys from .chezmoidata/t3.yaml into the live T3 settings.json.
# T3 rewrites that file from its UI, so the guard must preserve UI state and
# assert provider instances and the selected default model: drivers, wrapper
# binaryPaths, claudeAgent launchArgs, and Codex Sol with high reasoning.

teardown() { teardown_test_env; }

setup() {
    setup_test_env
    command -v jq >/dev/null 2>&1 || skip "jq not installed"
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    export CZ_SRC="$REAL_DOTFILES_DIR/chezmoi"
    export REGISTRY="$CZ_SRC/.chezmoidata/t3.yaml"
    export SCRIPT="$CZ_SRC/dot_t3/private_userdata/modify_settings.json"
    # The guard renders the main checkout when the tests run in a linked worktree.
    MAIN_DOTFILES_DIR="$REAL_DOTFILES_DIR"
    local common
    if common=$(git -C "$REAL_DOTFILES_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
        && [ "$(basename "$common")" = .git ]; then
        MAIN_DOTFILES_DIR=$(cd -P "$(dirname "$common")" && pwd)
    fi
    export MAIN_DOTFILES_DIR
}

@test "t3 registry forces an explicit permission mode and a settings file" {
    run yq -r '.t3.settings.providerInstances.claudeAgent.config.launchArgs' "$REGISTRY"
    [ "$status" -eq 0 ]
    [[ "$output" == *"--permission-mode auto"* ]]
    [[ "$output" == *"--settings \$HOME/.t3/userdata/claude-settings.json"* ]]
    [[ "$output" != *"bypassPermissions"* ]]
    [[ "$output" != *"dangerously-skip-permissions"* ]]
}

@test "t3 desktop package is one macOS cask with in-app updates" {
    run yq -o=json '.packages' "$REAL_DOTFILES_DIR/packages/packages.yaml"
    [ "$status" -eq 0 ]
    run jq -e '([.[] | objects | .["t3-code"]? | select(. != null)]) as $entries | ($entries | length) == 1 and $entries[0] == {"source":"cask","platform":"mac","greedy":false}' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "T3 Claude settings disable connectors and expand the agent cache path" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    run --separate-stderr chezmoi --source "$CZ_SRC" cat "$HOME/.t3/userdata/claude-settings.json"
    [ "$status" -eq 0 ]
    jq -e --arg cache "$HOME/.cache/codex-tmp/uv-cache" \
        '. == {disableClaudeAiConnectors: true, env: {UV_CACHE_DIR: $cache}}' <<<"$output"
}

@test "t3 settings render from the registry with HOME expanded" {
    run env CHEZMOI_SOURCE_DIR="$CZ_SRC" HOME=/home/tester sh "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    local rendered="$output"
    run jq -c '.defaultModelSelection' <<<"$rendered"
    [ "$output" = '{"instanceId":"codex","model":"gpt-6.2-sol","options":[{"id":"reasoningEffort","value":"high"}]}' ]
    run jq -r '.providerInstances.claudeAgent.config.launchArgs' <<<"$rendered"
    [ "$output" = "--permission-mode auto --settings /home/tester/.t3/userdata/claude-settings.json" ]
    run jq -e 'has("providers") | not' <<<"$rendered"
    [ "$status" -eq 0 ]
}

@test "t3 provider instances launch the preamble wrappers" {
    run env CHEZMOI_SOURCE_DIR="$CZ_SRC" HOME=/home/tester sh "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    run jq -c '.providerInstances | [.claudeAgent, .codex, .opencode] | map([.driver, .config.binaryPath])' <<<"$output"
    local d="$MAIN_DOTFILES_DIR"
    [ "$output" = '[["claudeAgent","'"$d"'/bin/dotsclaude"],["codex","'"$d"'/bin/dotscodex"],["opencode","'"$d"'/bin/dotsopencode"]]' ]
    for wrapper in dotsclaude dotscodex dotsopencode; do
        [ -x "$REAL_DOTFILES_DIR/bin/$wrapper" ]
    done
}

@test "t3 antigravity instance launches the dotsagy wrapper" {
    run --separate-stderr env CHEZMOI_SOURCE_DIR="$CZ_SRC" HOME=/home/tester sh "$SCRIPT" <<'JSON'
{
  "providerInstances": {
    "antigravity": { "driver": "antigravity", "enabled": true, "config": { "authMethod": "oauth-personal", "binaryPath": "", "customModels": [] } }
  }
}
JSON
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
    local d="$MAIN_DOTFILES_DIR"
    run jq -c '.providerInstances.antigravity | [.driver, .enabled, .config.authMethod, .config.binaryPath]' <<<"$output"
    [ "$output" = '["antigravity",true,"oauth-personal","'"$d"'/bin/dotsagy/agy"]' ]
    [ -x "$REAL_DOTFILES_DIR/bin/dotsagy/agy" ]
    [ "$(basename "$REAL_DOTFILES_DIR/bin/dotsagy/agy")" = "agy" ]
}

@test "t3 wrapper paths follow a clone outside ~/Dev" {
    local clone="$TEST_HOME/code/my dots"
    mkdir -p "$clone/chezmoi/lib" "$clone/chezmoi/.chezmoidata"
    # The script resolves the clone physically; macOS TMPDIR sits behind the
    # /var -> /private/var symlink, so compare against the physical path.
    clone="$(cd -P "$clone" && pwd)"
    cp "$REGISTRY" "$clone/chezmoi/.chezmoidata/t3.yaml"
    cp "$CZ_SRC"/lib/drift-gate.sh "$CZ_SRC"/lib/t3-settings-*.txt "$clone/chezmoi/lib/"
    run env CHEZMOI_SOURCE_DIR="$clone/chezmoi" HOME=/home/tester sh "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    run jq -r '.providerInstances | .claudeAgent, .codex, .opencode, .antigravity | .config.binaryPath' <<<"$output"
    [ "${lines[0]}" = "$clone/bin/dotsclaude" ]
    [ "${lines[1]}" = "$clone/bin/dotscodex" ]
    [ "${lines[2]}" = "$clone/bin/dotsopencode" ]
    [ "${lines[3]}" = "$clone/bin/dotsagy/agy" ]
}

@test "t3 wrapper paths resolve a symlinked chezmoi source to the real clone" {
    local clone="$TEST_HOME/code/my dots"
    mkdir -p "$clone/chezmoi/lib" "$clone/chezmoi/.chezmoidata" "$TEST_HOME/share"
    cp "$REGISTRY" "$clone/chezmoi/.chezmoidata/t3.yaml"
    cp "$CZ_SRC"/lib/drift-gate.sh "$CZ_SRC"/lib/t3-settings-*.txt "$clone/chezmoi/lib/"
    ln -s "$clone/chezmoi" "$TEST_HOME/share/chezmoi"
    local real
    real=$(cd -P "$clone" && pwd)
    run env CHEZMOI_SOURCE_DIR="$TEST_HOME/share/chezmoi" HOME=/home/tester sh "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    run jq -r '.providerInstances.codex.config.binaryPath' <<<"$output"
    [ "$output" = "$real/bin/dotscodex" ]
}

@test "t3 wrapper paths render the main checkout when the source is a linked worktree" {
    command -v git >/dev/null 2>&1 || skip "git not installed"
    local main="$TEST_HOME/code/main dots" wt="$TEST_HOME/code/wt dots"
    mkdir -p "$main/chezmoi/lib" "$main/chezmoi/.chezmoidata"
    cp "$REGISTRY" "$main/chezmoi/.chezmoidata/t3.yaml"
    cp "$CZ_SRC"/lib/drift-gate.sh "$CZ_SRC"/lib/t3-settings-*.txt "$main/chezmoi/lib/"
    git -C "$main" init -q
    git -C "$main" add -A
    git -C "$main" -c user.name=t -c user.email=t@example.com commit -qm init
    git -C "$main" worktree add -q -b wt-test "$wt"
    main=$(cd -P "$main" && pwd)
    wt=$(cd -P "$wt" && pwd)

    run env CHEZMOI_SOURCE_DIR="$wt/chezmoi" HOME=/home/tester sh "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    run jq -r '.providerInstances | .claudeAgent, .antigravity | .config.binaryPath' <<<"$output"
    [ "${lines[0]}" = "$main/bin/dotsclaude" ]
    [ "${lines[1]}" = "$main/bin/dotsagy/agy" ]

    # The main checkout itself still renders its own paths.
    run env CHEZMOI_SOURCE_DIR="$main/chezmoi" HOME=/home/tester sh "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    run jq -r '.providerInstances.codex.config.binaryPath' <<<"$output"
    [ "$output" = "$main/bin/dotscodex" ]
}
@test "t3 settings preserve UI state and reset managed drift" {
    run --separate-stderr env CHEZMOI_SOURCE_DIR="$CZ_SRC" HOME=/home/tester sh "$SCRIPT" <<'JSON'
{
  "projectSettingsFolded": true,
  "sidebarAutoSettleAfterDays": null,
  "defaultThreadEnvMode": "worktree",
  "defaultTheme": "dotfiles-theme",
  "defaultThemeSetAt": "2026-11-01T00:00:00.000Z",
  "defaultModelSelection": {"instanceId":"codex","model":"gpt-6.1-terra","options":[{"id":"reasoningEffort","value":"low"}]},
  "providers": {
    "claudeAgent": { "launchArgs": "--dangerously-skip-permissions" }
  },
  "providerInstances": {
    "cursor": { "driver": "cursor", "enabled": false, "config": {} },
    "opencode": { "driver": "opencode", "enabled": true, "config": { "binaryPath": "/usr/bin/opencode", "serverUrl": "" } },
    "claudeAgent": { "driver": "claudeAgent", "enabled": true, "config": { "binaryPath": "/usr/bin/claude", "launchArgs": "--dangerously-skip-permissions", "customModels": [] } }
  }
}
JSON
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
    local rendered="$output"
    run jq -c '.defaultModelSelection' <<<"$rendered"
    [ "$output" = '{"instanceId":"codex","model":"gpt-6.2-sol","options":[{"id":"reasoningEffort","value":"high"}]}' ]
    run jq -c '[.projectSettingsFolded, .sidebarAutoSettleAfterDays, .defaultThreadEnvMode, .defaultTheme, .defaultThemeSetAt, .providerInstances.cursor.enabled, .providerInstances.claudeAgent.enabled, .providerInstances.opencode.config.serverUrl, .providerInstances.claudeAgent.config.customModels]' <<<"$rendered"
    [ "$output" = '[true,null,"worktree","dotfiles-theme","2026-11-01T00:00:00.000Z",false,true,"",[]]' ]
    run jq -r '.providerInstances.claudeAgent.config.launchArgs, .providerInstances.claudeAgent.config.binaryPath, .providerInstances.opencode.config.binaryPath' <<<"$rendered"
    [ "${lines[0]}" = "--permission-mode auto --settings /home/tester/.t3/userdata/claude-settings.json" ]
    [ "${lines[1]}" = "$MAIN_DOTFILES_DIR/bin/dotsclaude" ]
    [ "${lines[2]}" = "$MAIN_DOTFILES_DIR/bin/dotsopencode" ]
    run jq -e 'has("providers") | not' <<<"$rendered"
    [ "$status" -eq 0 ]
}

@test "t3 settings keep unknown live keys with a warning" {
    run --separate-stderr env CHEZMOI_SOURCE_DIR="$CZ_SRC" sh "$SCRIPT" <<'JSON'
{"futureSetting": 1}
JSON
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"futureSetting"* ]]
    [[ "$stderr" == *"$REGISTRY"* ]]
    run jq -r '.futureSetting' <<<"$output"
    [ "$output" = "1" ]
}

@test "t3 settings keep known runtime flags without a warning" {
    run --separate-stderr env CHEZMOI_SOURCE_DIR="$CZ_SRC" sh "$SCRIPT" <<'JSON'
{"githubStarPromptDismissed": true, "providerDisplayNamesMigrated": true, "futureSetting": 1}
JSON
    [ "$status" -eq 0 ]
    [[ "$stderr" != *"githubStarPromptDismissed"* ]]
    [[ "$stderr" != *"providerDisplayNamesMigrated"* ]]
    [[ "$stderr" == *"futureSetting"* ]]
    run jq -e '.githubStarPromptDismissed == true and .providerDisplayNamesMigrated == true and .futureSetting == 1' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "t3 settings reject a corrupt live file" {
    run --separate-stderr env CHEZMOI_SOURCE_DIR="$CZ_SRC" sh "$SCRIPT" <<<'[1,2,3]'
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"not a JSON object"* ]]
    run --separate-stderr env CHEZMOI_SOURCE_DIR="$CZ_SRC" sh "$SCRIPT" <<<'{bad'
    [ "$status" -eq 1 ]
}

@test "t3 settings delete a retired key from live before the gate runs" {
    local tmpsrc="$TEST_HOME/cz-src"
    mkdir -p "$tmpsrc/lib" "$tmpsrc/.chezmoidata"
    cp "$REGISTRY" "$tmpsrc/.chezmoidata/t3.yaml"
    cp "$CZ_SRC/lib/drift-gate.sh" "$tmpsrc/lib/drift-gate.sh"
    cp "$CZ_SRC/lib/t3-settings-ignore.txt" "$tmpsrc/lib/t3-settings-ignore.txt"
    printf 'oldKey\n' > "$tmpsrc/lib/t3-settings-retired.txt"
    run --separate-stderr env CHEZMOI_SOURCE_DIR="$tmpsrc" sh "$SCRIPT" <<'JSON'
{"oldKey": "gone", "projectSettingsFolded": true}
JSON
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
    run jq -e 'has("oldKey") | not' <<<"$output"
    [ "$status" -eq 0 ]
}

# Server-behavior keys that the registry owns on every OS, as T3 writes them.
COMMON_SERVER_KEYS='{"defaultRuntimeMode":"auto","idleCompaction":"beforeCacheExpires","compactIdleThreads":true,"defaultAutoPull":true,"sidebarAutoSettleOnMerge":false,"workflowsEnabled":true,"fallbackModelSelection":{"instanceId":"codex","model":"gpt-6.2-sol","options":[{"id":"reasoningEffort","value":"high"},{"id":"serviceTier","value":"default"}]}}'
LINUX_BACKGROUND='{"backgroundActivityProfile":"performance","backgroundActivity":{"schemaVersion":1,"profile":"performance","overrides":{}},"automaticGitFetchInterval":15000,"providerHealthRefreshInterval":60000}'

# A crabbot-like live file that T3 wrote from its UI. It holds two drifted
# Linux pins, an older fallback model, and an older favorites list.
# It also holds a T3-owned storageCleanup sub-key.
linux_live() {
    cat <<'JSON'
{
  "automaticGitFetchInterval": 30000,
  "backgroundActivity": {"schemaVersion": 1, "profile": "performance", "overrides": {}},
  "backgroundActivityProfile": "balanced",
  "compactIdleThreads": true,
  "defaultAutoPull": true,
  "defaultRuntimeMode": "auto",
  "defaultThreadEnvMode": "worktree",
  "fallbackModelSelection": {"instanceId":"codex","model":"gpt-6.1-sol","options":[{"id":"reasoningEffort","value":"high"},{"id":"serviceTier","value":"default"}]},
  "favorites": [{"provider":"codex","model":"gpt-6-luna"},{"provider":"antigravity","model":"gemini-4-neon"}],
  "idleCompaction": "beforeCacheExpires",
  "projectSettingsFolded": true,
  "providerHealthRefreshInterval": 60000,
  "sidebarAutoSettleAfterDays": null,
  "sidebarAutoSettleOnMerge": false,
  "storageCleanup": {"worktreeKeepWhen": "never", "worktreeSettledAfterDays": 5, "worktreeOnDelete": true, "worktreeUnchanged": true, "browserArtifactsAfterDays": 8, "logsAfterDays": 8}
}
JSON
}

# A Mac-like live file: the same server-behavior keys, plus UI state, a theme,
# and workflows turned off.
darwin_live() {
    linux_live | jq '. + {"defaultTheme": "dotfiles-theme", "defaultThemeSetAt": "2026-11-02T05:42:26.255Z", "workflowsEnabled": false} | del(.fallbackModelSelection)'
}

# render_t3 OS: run the guard for one OS on the live JSON from stdin.
render_t3() {
    env CHEZMOI_SOURCE_DIR="$CZ_SRC" CHEZMOI_OS="$1" HOME=/home/tester DOTFILES_STATE_DIR="$TEST_HOME/state" sh "$SCRIPT"
}

@test "t3 linux settings pin the performance profile and workflows without drift" {
    run --separate-stderr render_t3 linux < <(linux_live)
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
    local rendered="$output"
    run jq -e --argjson c "$COMMON_SERVER_KEYS" --argjson b "$LINUX_BACKGROUND" \
        '. as $o | ($c + $b) | to_entries | all(.value == $o[.key])' <<<"$rendered"
    [ "$status" -eq 0 ]
    run jq -c '.storageCleanup' <<<"$rendered"
    [ "$output" = '{"worktreeSettledAfterDays":5,"worktreeOnDelete":true,"worktreeUnchanged":true,"browserArtifactsAfterDays":8,"logsAfterDays":8,"worktreeKeepWhen":"never"}' ]
    run jq -c '[.projectSettingsFolded, .sidebarAutoSettleAfterDays, .defaultThreadEnvMode]' <<<"$rendered"
    [ "$output" = '[true,null,"worktree"]' ]
}

@test "t3 darwin settings delete the background pins so T3 applies balanced" {
    run --separate-stderr render_t3 darwin < <(darwin_live)
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
    local rendered="$output"
    run jq -e --argjson c "$COMMON_SERVER_KEYS" \
        '. as $o | $c | to_entries | all(.value == $o[.key])' <<<"$rendered"
    [ "$status" -eq 0 ]
    run jq -c '[has("backgroundActivityProfile"), has("backgroundActivity"), has("automaticGitFetchInterval"), has("providerHealthRefreshInterval")]' <<<"$rendered"
    [ "$output" = '[false,false,false,false]' ]
    run jq -c '[.defaultTheme, .defaultThemeSetAt, .storageCleanup.worktreeKeepWhen]' <<<"$rendered"
    [ "$output" = '["dotfiles-theme","2026-11-02T05:42:26.255Z","never"]' ]
}

@test "t3 favorites come from the registry as provider and model pairs" {
    local want
    want=$(yq -o=json -I=0 '.t3.settings.favorites' "$REGISTRY")
    run jq -e 'all(.[]; (keys == ["model","provider"]) and (.provider | IN("claudeAgent","codex","antigravity")))' <<<"$want"
    [ "$status" -eq 0 ]
    # One favorite for each model family that the t3.yaml header names.
    run jq -e '[.[].model] as $m | ["^claude-opus-","^claude-fable-","^claude-sonnet-","^claude-haiku-","-sol$","-terra$","-luna$","-astra$","^gemini-"] | all(.[]; . as $re | $m | any(test($re)))' <<<"$want"
    [ "$status" -eq 0 ]
    for os in linux darwin; do
        run --separate-stderr render_t3 "$os" < <(linux_live)
        [ "$status" -eq 0 ]
        [ "$(jq -c '.favorites' <<<"$output")" = "$want" ]
    done
}

@test "t3 default and fallback models are registry favorites" {
    # A model bump must move the three blocks together. A selection that is
    # not a favorite shows a partial bump.
    run yq -o=json '.t3.settings' "$REGISTRY"
    [ "$status" -eq 0 ]
    run jq -e '. as $s | [.defaultModelSelection, .fallbackModelSelection] | all(.[]; . as $m | $s.favorites | any(.provider == $m.instanceId and .model == $m.model))' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "t3 OS overlays name the same top-level keys and null only top-level keys" {
    # A key that one OS pins and another OS omits stays in the live file as
    # unknown drift. A nested null under a scalar live value stops the guard.
    run yq -o=json '.t3.settings_by_os' "$REGISTRY"
    [ "$status" -eq 0 ]
    run jq -e '([.[] | keys] | unique | length == 1) and ([.[] | paths(. == null) | length] | all(. == 1))' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "t3 server settings are stable and hold no T3 default values" {
    # T3 strips keys equal to its defaults. A pinned default would come back
    # on every sync, so the rendered file must be a fixed point.
    # The list holds only the known defaults. It does not cover the two
    # interval keys, idleCompaction, storageCleanup, or the model selections.
    local defaults='{"backgroundActivityProfile":"balanced","defaultRuntimeMode":"full-access","compactIdleThreads":false,"defaultAutoPull":false,"sidebarAutoSettleOnMerge":true,"workflowsEnabled":false,"favorites":null}'
    local os first
    for os in linux darwin; do
        run --separate-stderr render_t3 "$os" </dev/null
        [ "$status" -eq 0 ]
        first="$output"
        run jq -e '.workflowsEnabled == true' <<<"$first"
        [ "$status" -eq 0 ]
        run jq -e --argjson d "$defaults" 'to_entries | all(.[]; . as $e | ($d | has($e.key) | not) or $d[$e.key] != $e.value)' <<<"$first"
        [ "$status" -eq 0 ]
        run jq -e '.backgroundActivity // {} | .profile != "balanced"' <<<"$first"
        [ "$status" -eq 0 ]
        run --separate-stderr render_t3 "$os" <<<"$first"
        [ "$status" -eq 0 ]
        [ -z "$stderr" ]
        [ "$output" = "$first" ]
    done
}

@test "chezmoi deploys T3 settings without replacing runtime state" {
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
    local cfg="$TEST_HOME/chezmoi.toml"
    local destination="$TEST_HOME/home"
    mkdir -p "$destination/.t3/userdata"
    chmod 755 "$destination/.t3/userdata"
    printf 'runtime state\n' > "$destination/.t3/userdata/state.sqlite"
    printf '{"defaultThreadEnvMode":"worktree","providerInstances":{"cursor":{"driver":"cursor","enabled":false,"config":{}}}}\n' > "$destination/.t3/userdata/settings.json"
    cat > "$cfg" <<TOML
sourceDir = "$CZ_SRC"
destDir = "$destination"

[data]
email = "test@example.com"
work = false
localLLM = false
TOML

    run env HOME="$destination" chezmoi --config "$cfg" --source "$CZ_SRC" apply --force --exclude=scripts
    [ "$status" -eq 0 ]
    [ "$(cat "$destination/.t3/userdata/state.sqlite")" = "runtime state" ]
    [ "$(stat -c %a "$destination/.t3/userdata" 2>/dev/null || stat -f %Lp "$destination/.t3/userdata")" = 700 ]
    local agent_cache="$destination/.cache/codex-tmp/uv-cache"
    jq -e --arg cache "$agent_cache" '.disableClaudeAiConnectors == true and .env.UV_CACHE_DIR == $cache' \
        "$destination/.t3/userdata/claude-settings.json"
    jq -e --arg cache "$agent_cache" '.env.UV_CACHE_DIR == $cache and .env.ENABLE_TOOL_SEARCH == "true"' \
        "$destination/.claude/settings.json"
    [ "$(yq -p=toml -r '.shell_environment_policy.set.UV_CACHE_DIR' "$destination/.codex/config.toml")" = "$agent_cache" ]
    [ "$(yq -p=toml -o=json '.sandbox_workspace_write.writable_roots' "$destination/.codex/config.toml" | jq -c .)" = "[\"$destination/.cache/codex-tmp\"]" ]
    run jq -r '.defaultThreadEnvMode, .providerInstances.cursor.enabled, .providerInstances.claudeAgent.config.launchArgs' "$destination/.t3/userdata/settings.json"
    [ "${lines[0]}" = "worktree" ]
    [ "${lines[1]}" = "false" ]
    [ "${lines[2]}" = "--permission-mode auto --settings $destination/.t3/userdata/claude-settings.json" ]

    local fresh="$TEST_HOME/fresh-home"
    mkdir -p "$fresh"
    cfg="$TEST_HOME/fresh-chezmoi.toml"
    cat > "$cfg" <<TOML
sourceDir = "$CZ_SRC"
destDir = "$fresh"

[data]
email = "test@example.com"
work = false
localLLM = false
TOML
    run env HOME="$fresh" chezmoi --config "$cfg" --source "$CZ_SRC" apply --force --exclude=scripts
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$fresh/.t3/userdata" 2>/dev/null || stat -f %Lp "$fresh/.t3/userdata")" = 700 ]
    [ -f "$fresh/.t3/userdata/settings.json" ]
}
