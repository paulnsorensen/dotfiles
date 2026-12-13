#!/usr/bin/env bats
# Behavioural tests for the codex chezmoi source assembly
# (sync_codex_chezmoi_sources in .sync-lib.sh) and the config.toml merge script
# (chezmoi/private_dot_codex/modify_private_config.toml) — spec: chezmoi-authoritative-codex.
#
# The load-critical properties, in order of how much they'd cost to get wrong:
#   1. the merge PRESERVES Codex-CLI runtime state (projects trust, hooks.state
#      approval hashes, marketplaces, plugins) — clobbering it re-prompts every
#      hook approval and forgets every trusted project;
#   2. the merge EVICTS an MCP server dropped from the registry (the serena
#      class of bug that install-codex.sh could never fix);
#   3. hooks.json is an object with a `hooks` map and absolute commands;
#   4. the read-only predicate matches agent_profile.shared.agent_is_read_only.

load test_helper
bats_require_minimum_version 1.5.0

setup() {
    setup_test_env
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    command -v jq >/dev/null 2>&1 || skip "jq not installed"
    MERGE="$REAL_DOTFILES_DIR/chezmoi/private_dot_codex/modify_private_config.toml"
    export MERGE
    export CHEZMOI_SOURCE_DIR="$REAL_DOTFILES_DIR/chezmoi"
}

teardown() { teardown_test_env; }

# ── merge: runtime-state preservation ───────────────────────────────────────

@test "modify_config.toml preserves Codex-CLI runtime state" {
    local live="$TEST_HOME/live.toml"
    cat >"$live" <<'EOF'
model = "stale-model"
model_reasoning_effort = "low"
model_instructions_file = "/home/u/.codex/preamble.md"

[projects."/home/u/Dev/thing"]
trust_level = "trusted"

[hooks.state."/home/u/.codex/hooks.json:pre_tool_use:0:0"]
trusted_hash = "sha256:deadbeef"

[marketplaces.hallouminate]
source_type = "local"

[plugins."hallouminate@hallouminate"]
enabled = true

[tui]
input_mode = "vim"
model_availability_nux = { "gpt-5.5" = 4 }
EOF

    run --separate-stderr sh "$MERGE" <"$live"
    [ "$status" -eq 0 ]
    local out="$TEST_HOME/out.toml"
    printf '%s' "$output" >"$out"

    # Every runtime table survives untouched.
    [ "$(yq -p=toml -oy -r '.projects."/home/u/Dev/thing".trust_level' "$out")" = "trusted" ]
    [ "$(yq -p=toml -oy -r '.hooks.state."/home/u/.codex/hooks.json:pre_tool_use:0:0".trusted_hash' "$out")" = "sha256:deadbeef" ]
    [ "$(yq -p=toml -oy -r '.marketplaces.hallouminate.source_type' "$out")" = "local" ]
    [ "$(yq -p=toml -oy -r '.plugins."hallouminate@hallouminate".enabled' "$out")" = "true" ]
    # Migrate the unsupported key while retaining the CLI's own nux counters.
    [ "$(yq -p=toml -oy -r '.tui.input_mode // "ABSENT"' "$out")" = "ABSENT" ]
    [ "$(yq -p=toml -oy -r '.tui.vim_mode_default | type' "$out")" = "!!bool" ]
    [ "$(yq -p=toml -oy -r '.tui.vim_mode_default' "$out")" = "true" ]
    [ "$(yq -p=toml -oy -r '.tui.model_availability_nux."gpt-5.5"' "$out")" = "4" ]
    run --separate-stderr sh "$MERGE" <"$out"
    [ "$status" -eq 0 ]
    printf '%s' "$output" >"$TEST_HOME/twice.toml"
    cmp "$out" "$TEST_HOME/twice.toml"
    # An undeclared root scalar owned by another sync leg is preserved.
    [ "$(yq -p=toml -oy -r '.model_instructions_file' "$out")" = "/home/u/.codex/preamble.md" ]
    # Declared routing and protected execution policy stay exact.
    [ "$(yq -p=toml -oy -r '.model' "$out")" = "gpt-6.2-sol" ]
    [ "$(yq -p=toml -oy -r '.model_reasoning_effort' "$out")" = "high" ]
    [ "$(yq -p=toml -oy -r '.approval_policy' "$out")" = "on-request" ]
    [ "$(yq -p=toml -oy -r '.approvals_reviewer' "$out")" = "auto_review" ]
    [ "$(yq -p=toml -oy -r '.sandbox_mode' "$out")" = "workspace-write" ]
    [ "$(yq -p=toml -oy -r '.sandbox_workspace_write.network_access' "$out")" = "true" ]
    [ "$(yq -p=toml -oy -r '.service_tier' "$out")" = "default" ]
    # The registry sets low output verbosity for the main session and sub-agents.
    [ "$(yq -p=toml -oy -r '.model_verbosity // "ABSENT"' "$out")" = "low" ]
    # A declared key overrides live drift.
    [ "$(yq -p=toml -oy -r '.model' "$out")" != "stale-model" ]
}

@test "modify_config.toml moves the sandbox temp dir off /tmp with absolute paths" {
    local live="$TEST_HOME/live.toml"
    cat >"$live" <<'EOF'
[projects."/home/u/Dev/thing"]
trust_level = "trusted"

[shell_environment_policy.set]
UV_CACHE_DIR = "/stale/cache"

[hooks.state."/home/u/.codex/hooks.json:pre_tool_use:0:0"]
trusted_hash = "sha256:deadbeef"
EOF

    run --separate-stderr sh "$MERGE" <"$live"
    [ "$status" -eq 0 ]
    local out="$TEST_HOME/out.toml"
    printf '%s' "$output" >"$out"

    [ "$(yq -p=toml -oy -r '.sandbox_workspace_write.exclude_slash_tmp' "$out")" = "true" ]
    [ "$(yq -p=toml -oy -r '.sandbox_workspace_write.writable_roots | length' "$out")" = "1" ]
    [ "$(yq -p=toml -oy -r '.sandbox_workspace_write.writable_roots[0]' "$out")" = "$HOME/.cache/codex-tmp" ]
    [ "$(yq -p=toml -oy -r '.shell_environment_policy.set.TMPDIR' "$out")" = "$HOME/.cache/codex-tmp" ]
    [ "$(yq -p=toml -oy -r '.shell_environment_policy.set.UV_CACHE_DIR' "$out")" = "$HOME/.cache/codex-tmp/uv-cache" ]
    # TOML cannot expand `~`; no tilde may reach the live file.
    run ! grep -q '"~' "$out"
    # network_access and unrelated runtime state survive.
    [ "$(yq -p=toml -oy -r '.sandbox_workspace_write.network_access' "$out")" = "true" ]
    [ "$(yq -p=toml -oy -r '.projects."/home/u/Dev/thing".trust_level' "$out")" = "trusted" ]
    [ "$(yq -p=toml -oy -r '.hooks.state."/home/u/.codex/hooks.json:pre_tool_use:0:0".trusted_hash' "$out")" = "sha256:deadbeef" ]
}

@test "the codex temp dir source keeps ~/.cache at 0700" {
    # A plain dot_cache source would make chezmoi chmod ~/.cache to 0775.
    [ -d "$REAL_DOTFILES_DIR/chezmoi/private_dot_cache/private_codex-tmp" ]
    [ ! -e "$REAL_DOTFILES_DIR/chezmoi/dot_cache" ]
}
@test "modify_config.toml bounds runtime agents without colliding with selected agents" {
    local live="$TEST_HOME/live.toml"
    cat >"$live" <<'EOF'
[agents]
max_threads = 64
max_concurrent_threads_per_session = 12
max_depth = 4
custom_runtime_key = "keep"
EOF

    run --separate-stderr sh "$MERGE" <"$live"
    [ "$status" -eq 0 ]
    printf '%s' "$output" >"$TEST_HOME/out.toml"
    [ "$(yq -p=toml -oy -r '.agents.max_concurrent_threads_per_session' "$TEST_HOME/out.toml")" = "32" ]
    [ "$(yq -p=toml -oy -r '.agents.max_threads // "ABSENT"' "$TEST_HOME/out.toml")" = "ABSENT" ]
    [ "$(yq -p=toml -oy -r '.agents.max_depth' "$TEST_HOME/out.toml")" = "1" ]
    [ "$(yq -p=toml -oy -r '.agents.custom_runtime_key' "$TEST_HOME/out.toml")" = "keep" ]
    [ "$(yq -oy -r '.codex.agents | type' "$CHEZMOI_SOURCE_DIR/.chezmoidata/codex.yaml")" = "!!seq" ]
    [ "$(yq -p=toml -oy -r '.model_context_window // "ABSENT"' "$TEST_HOME/out.toml")" = "ABSENT" ]
    # The registry sets one global compaction limit for Codex sessions and sub-agents.
    [ "$(yq -p=toml -oy -r '.model_auto_compact_token_limit // "ABSENT"' "$TEST_HOME/out.toml")" = "150000" ]
    run --separate-stderr sh "$MERGE" <"$TEST_HOME/out.toml"
    [ "$status" -eq 0 ]
    printf '%s' "$output" >"$TEST_HOME/twice.toml"
    cmp "$TEST_HOME/out.toml" "$TEST_HOME/twice.toml"
}

@test "modify_config.toml evicts an MCP server absent from the registry" {
    local live="$TEST_HOME/live.toml"
    cat >"$live" <<'EOF'
[mcp_servers.serena]
command = "serena"
args = ["start-mcp-server"]

[mcp_servers.tilth]
command = "tilth"
EOF

    run --separate-stderr sh "$MERGE" <"$live"
    [ "$status" -eq 0 ]
    local out="$TEST_HOME/out.toml"
    printf '%s' "$output" >"$out"

    # The registry does not declare serena -> it must be gone, not backfilled.
    [ "$(yq -p=toml -oy -r '.mcp_servers.serena // "ABSENT"' "$out")" = "ABSENT" ]
    [ "$(yq -p=toml -oy -r '.mcp_servers.tilth.command' "$out")" = "tilth" ]
}

@test "modify_config.toml seeds a fresh machine from empty stdin" {
    run --separate-stderr sh "$MERGE" </dev/null
    [ "$status" -eq 0 ]
    local out="$TEST_HOME/out.toml"
    printf '%s' "$output" >"$out"
    [ "$(yq -p=toml -oy -r '.approval_policy' "$out")" = "on-request" ]
    [ "$(yq -p=toml -oy -r '.mcp_servers.tilth.command' "$out")" = "tilth" ]
}

@test "modify_config.toml pins Milknado to Python 3.13" {
    run --separate-stderr sh "$MERGE" </dev/null
    [ "$status" -eq 0 ]
    printf '%s' "$output" >"$TEST_HOME/out.toml"
    [ "$(yq -p=toml -oy -r '.mcp_servers.milknado.command' "$TEST_HOME/out.toml")" = "uvx" ]
    [ "$(yq -p=toml -oj -I=0 '.mcp_servers.milknado.args' "$TEST_HOME/out.toml")" = '["--python","3.13","--from","git+https://github.com/paulnsorensen/milknado@main","milknado-mcp"]' ]
}

@test "modify_config.toml leaves an unparseable live file untouched" {
    local live="$TEST_HOME/bad.toml"
    printf 'this is [not valid = toml\n' >"$live"
    run --separate-stderr sh "$MERGE" <"$live"
    # Fail safe: emit the original bytes rather than a partial document that
    # would cost the user their trust state.
    [ "$status" -eq 0 ]
    [[ "$output" == *"this is [not valid = toml"* ]]
    [[ "$stderr" == *"not parseable TOML"* ]]
}

@test "modify_config.toml pins npx MCP args (no floats)" {
    run --separate-stderr sh "$MERGE" </dev/null
    [ "$status" -eq 0 ]
    printf '%s' "$output" >"$TEST_HOME/out.toml"
    local args
    args=$(yq -p=toml -oj '.mcp_servers | to_entries' "$TEST_HOME/out.toml")
    # No entry may float on @latest or an unversioned npm package.
    run bash -c "printf '%s' '$args' | grep -c '@latest' || true"
    [ "$output" = "0" ]
}

@test "modify_config.toml removes managed legacy hooks without touching runtime or user hooks" {
    local live="$TEST_HOME/live.toml"
    cat >"$live" <<'EOF'
[hooks.state."/home/u/.codex/hooks.json:session_start:0:0"]
trusted_hash = "sha256:deadbeef"

[[hooks.SessionStart]]
matcher = "startup|resume"
[[hooks.SessionStart.hooks]]
type = "command"
command = "bash $HOME/.codex/hooks/session-start-cheese-flair.sh"
timeout = 5

[[hooks.SessionStart]]
matcher = "resume"
[[hooks.SessionStart.hooks]]
type = "command"
command = "bash \"$HOME/.codex/hooks/session-start-cheese-flair.sh\""

[[hooks.SessionStart]]
matcher = "startup"
[[hooks.SessionStart.hooks]]
type = "command"
command = "bash /opt/user/custom-startup.sh"

[[hooks.PreToolUse]]
matcher = "Bash"
[[hooks.PreToolUse.hooks]]
type = "command"
command = "bash \"$HOME/.codex/hooks/git-guard.sh\""

[[hooks.PreToolUse]]
matcher = "Read"
[[hooks.PreToolUse.hooks]]
type = "command"
command = "bash /opt/user/custom-pre-tool.sh"
EOF

    run --separate-stderr sh "$MERGE" <"$live"
    [ "$status" -eq 0 ]
    printf '%s' "$output" >"$TEST_HOME/out.toml"
    [ "$(yq -p=toml -oy -r '.hooks.state."/home/u/.codex/hooks.json:session_start:0:0".trusted_hash' "$TEST_HOME/out.toml")" = "sha256:deadbeef" ]
    [ "$(yq -p=toml -oy -r '.hooks.SessionStart | length' "$TEST_HOME/out.toml")" = "1" ]
    [ "$(yq -p=toml -oy -r '.hooks.SessionStart[0].hooks[0].command' "$TEST_HOME/out.toml")" = "bash /opt/user/custom-startup.sh" ]
    [ "$(yq -p=toml -oy -r '.hooks.PreToolUse | length' "$TEST_HOME/out.toml")" = "1" ]
    [ "$(yq -p=toml -oy -r '.hooks.PreToolUse[0].hooks[0].command' "$TEST_HOME/out.toml")" = "bash /opt/user/custom-pre-tool.sh" ]
}

# ── assembly: hooks.json shape ──────────────────────────────────────────────

@test "assembled hooks.json is an object with a hooks map, not a flat array" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    run _cz_codex_hooks_json "$REAL_DOTFILES_DIR/agents/hooks/registry.yaml" "/h/.codex/hooks"
    [ "$status" -eq 0 ]
    # Codex rejects a flat array even though it parses as JSON.
    [ "$(printf '%s' "$output" | jq -r 'type')" = "object" ]
    [ "$(printf '%s' "$output" | jq -r '.hooks | type')" = "object" ]
    [ "$(printf '%s' "$output" | jq -r '.hooks.PreToolUse | type')" = "array" ]
}

@test "assembled hooks.json uses absolute commands and only codex hooks" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    run _cz_codex_hooks_json "$REAL_DOTFILES_DIR/agents/hooks/registry.yaml" "/h/.codex/hooks"
    [ "$status" -eq 0 ]
    # Codex runs hook commands from the session cwd, so a relative path never
    # resolves — every command must carry an absolute `bash /…` path. The
    # `env DOTFILES_HARNESS=codex` prefix (parity with the ap renderer; see
    # wiki harnesses/codex-hooks-schema) precedes it, so match the absolute
    # bash path anywhere in the command, not just at the start.
    local relatives
    relatives=$(printf '%s' "$output" | jq -r '[.hooks[][].hooks[].command | select(test("bash /") | not)] | length')
    [ "$relatives" -eq 0 ]
    # Every codex hook command carries the harness-identity prefix so a script
    # whose output differs per harness (e.g. commit-hallouminate-reminder) knows
    # it is running under codex.
    local unprefixed
    unprefixed=$(printf '%s' "$output" | jq -r '[.hooks[][].hooks[].command | select(startswith("env DOTFILES_HARNESS=codex bash /") | not)] | length')
    [ "$unprefixed" -eq 0 ]
    # tool-reroute routes Codex file reads, writes, and searches to tilth.
    # It is a codex hook and runs after git-guard and sensitive-file-guard.
    # That order keeps their hooks.state trust hashes stable.
    local hooks_json="$output"
    run jq -r '[.hooks.PreToolUse[].hooks[0].command | split("/") | last] | join(",")' <<<"$hooks_json"
    [ "$output" = "git-guard.sh,sensitive-file-guard.sh,tool-reroute.sh,heavy-run.sh" ]
    # The rendered matcher covers Codex apply_patch and the tilth_write guard.
    local matcher
    matcher=$(jq -r '.hooks.PreToolUse[] | select(.hooks[0].command | endswith("tool-reroute.sh")) | .matcher' <<<"$hooks_json")
    [[ "$matcher" == *apply_patch* ]]
    [[ "$matcher" == *mcp__tilth__tilth_write* ]]
}

# ── assembly: read-only predicate parity ────────────────────────────────────

@test "codex read-only predicate matches agent_profile.shared" {
    command -v uv >/dev/null 2>&1 || skip "uv not installed"
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local reg="$REAL_DOTFILES_DIR/agents/registry.yaml"

    # Ground truth: the Python the renderers actually use.
    local python_out
    python_out=$(cd "$REAL_DOTFILES_DIR/agent-profile" && uv run --no-sync python -c "
import sys, yaml
sys.path.insert(0, '.')
from agent_profile.shared import agent_is_read_only
reg = yaml.safe_load(open('../agents/registry.yaml'))['agents']
sel = yaml.safe_load(open('../chezmoi/.chezmoidata/codex.yaml'))['codex']['agents']
for n in sel:
    print(f'{n} {str(agent_is_read_only(reg[n])).lower()}')
") || skip "python ground truth unavailable"

    local name expected actual toml
    while read -r name expected; do
        [ -z "$name" ] && continue
        toml="$TEST_HOME/$name.toml"
        _cz_render_codex_agent "$reg" "$name" "$REAL_DOTFILES_DIR" "$toml"
        if [ "$(yq -p=toml -oy -r '.sandbox_mode // "none"' "$toml")" = "read-only" ]; then
            actual=true
        else
            actual=false
        fi
        [ "$actual" = "$expected" ] || {
            echo "read-only drift for $name: bash=$actual python=$expected" >&2
            return 1
        }
    done <<<"$python_out"
}

@test "an agent keeping tilth_write is not sandboxed read-only" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local reg="$REAL_DOTFILES_DIR/agents/registry.yaml"
    # coder bans Edit/Write/NotebookEdit but mutates the tree through
    # mcp__tilth__tilth_write — sandboxing it read-only breaks its whole job.
    _cz_render_codex_agent "$reg" coder "$REAL_DOTFILES_DIR" "$TEST_HOME/coder.toml"
    [ "$(yq -p=toml -oy -r '.sandbox_mode // "none"' "$TEST_HOME/coder.toml")" = "none" ]
    # whey-drainer's [Bash, Read] whitelist grants no writer at all.
    _cz_render_codex_agent "$reg" whey-drainer "$REAL_DOTFILES_DIR" "$TEST_HOME/wd.toml"
    [ "$(yq -p=toml -oy -r '.sandbox_mode' "$TEST_HOME/wd.toml")" = "read-only" ]
}

@test "designated read-only agents render with Codex read-only sandboxes" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local reg="$REAL_DOTFILES_DIR/agents/registry.yaml"
    local name
    for name in ghostbuster nih-scanner; do
        _cz_render_codex_agent "$reg" "$name" "$REAL_DOTFILES_DIR" "$TEST_HOME/$name.toml"
        [ "$(yq -p=toml -oy -r '.sandbox_mode' "$TEST_HOME/$name.toml")" = "read-only" ]
    done
}

@test "read-only Codex agents receive an explicit no-edit prompt, but writers do not" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local reg="$REAL_DOTFILES_DIR/agents/registry.yaml"
    _cz_render_codex_agent "$reg" ghostbuster "$REAL_DOTFILES_DIR" "$TEST_HOME/ghostbuster.toml"
    _cz_render_codex_agent "$reg" coder "$REAL_DOTFILES_DIR" "$TEST_HOME/coder.toml"
    local read_only_body writer_body
    read_only_body=$(yq -p=toml -oy -r '.developer_instructions' "$TEST_HOME/ghostbuster.toml")
    writer_body=$(yq -p=toml -oy -r '.developer_instructions' "$TEST_HOME/coder.toml")
    [[ "$read_only_body" == *"Do not edit files or cause side effects"* ]]
    [[ "$read_only_body" == *"isolated temporary scratch"* ]]
    [[ "$writer_body" != *"Do not edit files or cause side effects"* ]]
}

@test "rendered codex agent carries the registry model and a TOML body" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local reg="$REAL_DOTFILES_DIR/agents/registry.yaml"
    _cz_render_codex_agent "$reg" whey-drainer "$REAL_DOTFILES_DIR" "$TEST_HOME/wd.toml"
    local expected
    expected=$(yq -oy -r '.agents.whey-drainer.models.codex' "$reg")
    [ "$(yq -p=toml -oy -r '.model' "$TEST_HOME/wd.toml")" = "$expected" ]
    [ "$(yq -p=toml -oy -r '.model_reasoning_effort' "$TEST_HOME/wd.toml")" = "low" ]
    [ "$(yq -p=toml -oy -r '.name' "$TEST_HOME/wd.toml")" = "whey-drainer" ]
    # The instruction body rides through as a TOML string, escaping intact.
    [ -n "$(yq -p=toml -oy -r '.developer_instructions' "$TEST_HOME/wd.toml")" ]
}

@test "codex agent omits reasoning effort when registry effort is absent" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local reg="$TEST_HOME/registry.yaml"
    cp "$REAL_DOTFILES_DIR/agents/registry.yaml" "$reg"
    yq -oy 'del(.agents."whey-drainer".effort)' "$reg" >"$reg.tmp"
    mv "$reg.tmp" "$reg"

    _cz_render_codex_agent "$reg" whey-drainer "$REAL_DOTFILES_DIR" "$TEST_HOME/wd-no-effort.toml"
    [ "$(yq -p=toml -oy -r 'has("model_reasoning_effort")' "$TEST_HOME/wd-no-effort.toml")" = "false" ]
}

@test "assembly fails loud when the registry selects an unknown agent" {
    source "$REAL_DOTFILES_DIR/.sync-lib.sh"
    local root="$TEST_HOME/dotfiles"
    mkdir -p "$root/chezmoi/.chezmoidata" "$root/agents/hooks"
    cp "$REAL_DOTFILES_DIR/agents/registry.yaml" "$root/agents/registry.yaml"
    cp "$REAL_DOTFILES_DIR/agents/hooks/registry.yaml" "$root/agents/hooks/registry.yaml"
    printf 'codex:\n  agents:\n    - no-such-agent\n' >"$root/chezmoi/.chezmoidata/codex.yaml"

    run sync_codex_chezmoi_sources "$root" "$root/chezmoi"
    [ "$status" -ne 0 ]
    [[ "$output" == *"unknown agent"* ]]
}
