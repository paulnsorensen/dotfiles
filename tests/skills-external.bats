#!/usr/bin/env bats
#
# Tests for chezmoi/lib/install-external.sh and skills/_registry.yaml.
#
# Strategy: copy install-external.sh + the shared sync-common.sh into a fake
# dotfiles tree under $TEST_HOME, write a per-test registry and .env, then run
# the script with a mocked `npx` on $PATH. yq and jq are real.
#
# The skills CLI is invoked as `npx --yes skills add <repo>[@pin] --skill ...
# --agent ... -g --copy -y` — one clone per source repo, installed to every
# harness via repeated --agent. The mock logs every invocation.
#
# The helper takes the registry path as its first argument:
#   install-external.sh <registry_path>

load test_helper

setup() {
    setup_test_env

    export MOCK_DOTFILES="$TEST_HOME/mock-dotfiles"
    export MOCK_SKILLS_DIR="$MOCK_DOTFILES/chezmoi/lib"
    export MOCK_REGISTRY_DIR="$MOCK_DOTFILES/skills"
    export MOCK_REGISTRY_FILE="$MOCK_REGISTRY_DIR/_registry.yaml"
    export MOCK_LIB_DIR="$MOCK_DOTFILES/claude/lib"
    export MOCK_BIN="$TEST_HOME/bin"
    export NPX_LOG="$TEST_HOME/npx.log"

    mkdir -p "$MOCK_SKILLS_DIR" "$MOCK_REGISTRY_DIR" "$MOCK_LIB_DIR" "$MOCK_BIN" \
             "$MOCK_DOTFILES/agent-profile/agent_profile"

    cp "$REAL_DOTFILES_DIR/chezmoi/lib/install-external.sh" "$MOCK_SKILLS_DIR/install-external.sh"
    cp "$REAL_DOTFILES_DIR/claude/lib/sync-common.sh" "$MOCK_LIB_DIR/sync-common.sh"
    # Canonical agent-IDs file — shared source of truth between fetch.py and
    # install-external.sh. The shell installer reads $DOTFILES_DIR/agent-profile/
    # agent_profile/skill_agents.txt and aborts loud if it's missing, so the
    # mock tree needs it too.
    cp "$REAL_DOTFILES_DIR/agent-profile/agent_profile/skill_agents.txt" \
       "$MOCK_DOTFILES/agent-profile/agent_profile/skill_agents.txt"
    chmod +x "$MOCK_SKILLS_DIR/install-external.sh"

    # Mocked `npx` — every invocation is logged. Default: succeed.
    # Behavior is configured per-test via $NPX_BEHAVIOR:
    #   ok        - exit 0 for everything (default)
    #   fail-add  - `npx ... skills add ...` exits 1
    # NPX_LIST_JSON_AFTER_ADD simulates the CLI dropping retired ownership
    # metadata when an add refreshes its lock file.
    cat > "$MOCK_BIN/npx" << 'MOCK'
#!/bin/bash
printf 'npx %s\n' "$*" >> "${NPX_LOG:-/dev/null}"

if [[ "$*" == *" skills list --global --json"* ]]; then
    if [[ -n "${NPX_LIST_JSON_AFTER_ADD:-}" ]] && grep -q 'skills add' "${NPX_LOG:-/dev/null}"; then
        list_payload="$NPX_LIST_JSON_AFTER_ADD"
    else
        list_payload="${NPX_LIST_JSON:-[]}"
    fi
    # The real CLI writes its payload to a non-blocking pipe and can exit
    # before the pipe drains, truncating silently at the pipe buffer. A
    # regular-file stdout is a blocking write and keeps the whole payload.
    if [[ -n "${NPX_LIST_TRUNCATE_ON_PIPE:-}" && -p /dev/stdout ]]; then
        printf '%s' "${list_payload:0:$NPX_LIST_TRUNCATE_ON_PIPE}"
        exit 0
    fi
    printf '%s\n' "$list_payload"
    exit 0
fi

# skills 1.7.0 `remove --global` also deletes <cwd>/.agents/skills/<name> for
# agents that have no global skills dir. Mirror that so tests catch a remove
# that runs inside a project checkout.
if [[ "$*" == *" skills remove "* ]]; then
    for a in "${@:4}"; do
        [[ "$a" == -* ]] || rm -rf "$PWD/.agents/skills/$a"
    done
    exit 0
fi

# Args look like: --yes skills add <spec> --skill ... --agent ... -g --copy -y
for a in "$@"; do
    if [[ "$a" == "add" ]]; then
        if [[ "${NPX_BEHAVIOR:-ok}" == "fail-add" ||
              ( "${NPX_BEHAVIOR:-ok}" == "fail-local" && "$*" == *"$MOCK_DOTFILES/skills"* ) ]]; then
            echo "mock npx skills: add failed for $*" >&2
            exit 1
        fi
        exit 0
    fi
done
exit 0
MOCK
    chmod +x "$MOCK_BIN/npx"

    export PATH="$MOCK_BIN:$PATH"
    : > "$NPX_LOG"
}

teardown() {
    teardown_test_env
}

# Build a minimal registry with a single source.
write_registry() {
    local repo="${1:-acme/widgets}"
    local body="${2:-}"
    cat > "$MOCK_REGISTRY_FILE" <<EOF
sources:
  $repo:
    description: test source
$body
EOF
}

write_env() {
    local harnesses="$1"
    cat > "$MOCK_DOTFILES/.env" <<EOF
SKILL_HARNESSES="$harnesses"
EOF
}

run_sync() {
    run bash "$MOCK_SKILLS_DIR/install-external.sh" "$MOCK_REGISTRY_FILE" "$@"
}

# ─── empty harness behavior ────────────────────────────────────────────

@test "skill sync: empty SKILL_HARNESSES is a no-op with guidance" {
    write_registry
    write_env ""

    run_sync
    assert_success
    assert_output_contains "SKILL_HARNESSES is empty"
    assert_output_contains "SKILL_HARNESSES=\"claude-code codex\""

    # Crucially: no skills add calls were made.
    run grep -c 'skills add' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: missing .env still no-ops if SKILL_HARNESSES unset in shell" {
    write_registry
    # No .env file at all.
    unset SKILL_HARNESSES

    run_sync
    assert_success
    assert_output_contains "SKILL_HARNESSES is empty"
}

@test "skill sync: unsupported SKILL_HARNESSES agent is skipped, supported ones still install" {
    # SKILL_HARNESSES can name agents unsupported by the `skills` CLI. An
    # unsupported entry must be skipped with a loud warning, not abort the
    # whole refresh.
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code bogus-agent"

    run_sync
    assert_success
    assert_output_contains "Skipping SKILL_HARNESSES agents"
    assert_output_contains "bogus-agent"
    # The supported agent still reached npx with its --agent flag.
    run grep -c -- '--agent claude-code' "$NPX_LOG"
    [[ "$output" != "0" ]]
    # The unsupported agent was never passed to npx.
    run grep -c 'bogus-agent' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: all-unsupported SKILL_HARNESSES is a no-op (warn, exit 0, no npx)" {
    # When every configured agent is unsupported, there is nothing to install
    # into — warn and exit 0 (matching empty-SKILL_HARNESSES), don't fail the
    # caller (the `dots upgrade` skills-refresh step).
    write_registry
    write_env "bogus-agent another-bogus"

    run_sync
    assert_success
    assert_output_contains "No supported SKILL_HARNESSES agents"
    run grep -c 'skills add' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: SKILL_EXCLUDE_AGENTS subtracts a harness from the install fan-out" {
    # `dots upgrade` passes SKILL_EXCLUDE_AGENTS="claude-code": ~/.claude/skills
    # is chezmoi-managed (exact_), so a live install there would be deleted on
    # the next apply (spec: chezmoi-authoritative-claude). If this filter
    # regressed, upgrade would silently reintroduce the live-install path.
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code github-copilot"

    SKILL_EXCLUDE_AGENTS="claude-code" run_sync
    assert_success
    assert_output_contains "Excluding harness: claude-code"
    # github-copilot still installs; claude-code never reaches npx.
    run grep -c -- '--agent github-copilot' "$NPX_LOG"
    [[ "$output" != "0" ]]
    run grep -c -- '--agent claude-code' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: SKILL_EXCLUDE_AGENTS covering every harness is a clean no-op" {
    write_registry
    write_env "claude-code"

    SKILL_EXCLUDE_AGENTS="claude-code" run_sync
    assert_success
    run grep -c 'skills add' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

# ─── local skills tree leg ─────────────────────────────────────────────
# skills/<name>/SKILL.md in this repo is chezmoi-authoritative for Claude
# only; every other CLI harness (codex, github-copilot) has no other
# path to those 28 local skills, so install-external.sh installs the local
# tree itself via `npx skills add <dotfiles>/skills`.

@test "skill sync: local skills tree installs into every non-excluded harness" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code codex github-copilot"

    SKILL_EXCLUDE_AGENTS="claude-code" run_sync
    assert_success

    run grep -F "skills add $MOCK_DOTFILES/skills" "$NPX_LOG"
    assert_success
    [[ "$output" == "npx --yes skills add $MOCK_DOTFILES/skills --skill * --agent codex --agent github-copilot -g --copy -y" ]]

    # claude-code never reaches the local-tree npx invocation.
    run grep -F "skills add $MOCK_DOTFILES/skills --skill * --agent claude-code" "$NPX_LOG"
    assert_failure
}

@test "skill sync: --dry-run prints the local-tree command and makes no npx add call" {
    write_registry
    write_env "github-copilot"

    run_sync --dry-run
    assert_success
    assert_output_contains "[dry-run] npx --yes skills add $MOCK_DOTFILES/skills --skill * --agent github-copilot -g --copy -y"

    run grep -c -- "skills add $MOCK_DOTFILES/skills" "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: a failed local-tree npx add propagates exit 1 (PR #196 invariant)" {
    write_registry
    write_env "github-copilot"
    export NPX_BEHAVIOR="fail-add"

    run_sync
    assert_failure
    local stripped
    stripped=$(strip_colors "$output")
    [[ "$stripped" == *"✗ local skills → github-copilot"* ]]
}

# ─── registry parsing ──────────────────────────────────────────────────

@test "skill sync: missing registry.yaml fails fast" {
    write_env "claude-code"
    rm -f "$MOCK_REGISTRY_FILE"

    run_sync
    assert_failure
    assert_output_contains "Registry file not found"
}

@test "skill sync: empty sources map still installs local skills" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "claude-code"

    run_sync
    assert_success
    assert_output_contains "No sources defined in registry"
    run grep -F "skills add $MOCK_DOTFILES/skills --skill * --agent claude-code -g --copy -y" "$NPX_LOG"
    assert_success
}

@test "skill sync: empty sources local failure exits 1" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "github-copilot"
    export NPX_BEHAVIOR="fail-local"

    run_sync
    assert_failure
    [[ "$status" -eq 1 ]]
    assert_output_contains "local skills"
    [[ ! -f "$HOME/.local/state/dotfiles/skill-external-hash" ]]
}

# ─── --skill '*' (auto-discovery) vs explicit skill list ───────────────

@test "skill sync: no explicit list installs all skills via --skill '*'" {
    write_registry "acme/widgets"
    write_env "claude-code"

    run_sync --dry-run
    assert_success
    # Repo-level source → one `skills add` with `--skill *`.
    assert_output_contains "npx --yes skills add acme/widgets --skill * --agent claude-code -g --copy -y"
}

@test "skill sync: explicit skills: list becomes repeated --skill flags" {
    write_registry "acme/widgets" "    skills:
      - just-this-one
      - and-this"
    write_env "claude-code"

    run_sync --dry-run
    assert_success
    assert_output_contains "npx --yes skills add acme/widgets --skill just-this-one --skill and-this --agent claude-code -g --copy -y"
    # No `--skill *` when an explicit list is present.
    run grep -F 'skills add acme/widgets --skill *' "$NPX_LOG"
    assert_failure
}

@test "skill sync: wildcard source removes source-owned skills absent from vendor cache" {
    write_registry "acme/widgets"
    write_env "codex github-copilot"

    local repo_cache="$HOME/.cache/dotfiles/claude-skill-sources/acme__widgets"
    mkdir -p "$repo_cache/skills/current" "$repo_cache/.agents/skills/alternate"
    printf '%s\n' '# current' > "$repo_cache/skills/current/SKILL.md"
    printf '%s\n' '# alternate' > "$repo_cache/.agents/skills/alternate/SKILL.md"
    export NPX_LIST_JSON='[
      {"name":"current","source":"acme/widgets"},
      {"name":"alternate","source":"acme/widgets"},
      {"name":"retired","source":"acme/widgets"},
      {"name":"foreign","source":"other/source"}
    ]'

    run_sync
    assert_success
    run grep -F 'skills remove' "$NPX_LOG"
    assert_success
    [[ "$output" == "npx --yes skills remove retired --global -y" ]]
}

@test "skill sync: retired-skill removal keeps same-named skills in the cwd project" {
    write_registry "acme/widgets"
    write_env "codex"

    local repo_cache="$HOME/.cache/dotfiles/claude-skill-sources/acme__widgets"
    mkdir -p "$repo_cache/skills/current" "$MOCK_DOTFILES/.agents/skills/retired"
    printf '%s\n' '# current' > "$repo_cache/skills/current/SKILL.md"
    printf '%s\n' '# repo-local' > "$MOCK_DOTFILES/.agents/skills/retired/SKILL.md"
    export NPX_LIST_JSON='[
      {"name":"current","source":"acme/widgets"},
      {"name":"retired","source":"acme/widgets"}
    ]'

    cd "$MOCK_DOTFILES"
    run_sync
    assert_success
    run grep -F 'skills remove retired' "$NPX_LOG"
    assert_success
    [[ -f "$MOCK_DOTFILES/.agents/skills/retired/SKILL.md" ]]
}

@test "skill sync: reads the installed list without pipe truncation" {
    write_registry "acme/widgets"
    write_env "codex"

    local repo_cache="$HOME/.cache/dotfiles/claude-skill-sources/acme__widgets"
    mkdir -p "$repo_cache/skills/current"
    printf '%s\n' '# current' > "$repo_cache/skills/current/SKILL.md"

    # Pad past the pipe buffer so a pipe-truncated read is unparseable JSON
    # and the retired entry falls beyond the cut.
    local padding
    padding=$(printf 'p%.0s' {1..9000})
    export NPX_LIST_JSON="[
      {\"name\":\"current\",\"source\":\"acme/widgets\",\"note\":\"$padding\"},
      {\"name\":\"retired\",\"source\":\"acme/widgets\"}
    ]"
    export NPX_LIST_TRUNCATE_ON_PIPE=8192

    run_sync
    assert_success
    run grep -F 'skills remove' "$NPX_LOG"
    assert_success
    [[ "$output" == "npx --yes skills remove retired --global -y" ]]
}

@test "skill sync: snapshots retired ownership before add rewrites the CLI lock" {
    write_registry "acme/widgets"
    write_env "codex"

    local repo_cache="$HOME/.cache/dotfiles/claude-skill-sources/acme__widgets"
    mkdir -p "$repo_cache/skills/current"
    printf '%s\n' '# current' > "$repo_cache/skills/current/SKILL.md"
    export NPX_LIST_JSON='[
      {"name":"current","source":"acme/widgets"},
      {"name":"retired","source":"acme/widgets"}
    ]'
    export NPX_LIST_JSON_AFTER_ADD='[
      {"name":"current","source":"acme/widgets"},
      {"name":"retired","source":null}
    ]'

    run_sync
    assert_success
    run grep -F 'skills remove' "$NPX_LOG"
    assert_success
    [[ "$output" == "npx --yes skills remove retired --global -y" ]]
}

# ─── legacy Codex skill mirror eviction ────────────────────────────────
# ~/.codex/skills is a frozen skills-CLI-era mirror. The current CLI installs
# the codex agent into the shared ~/.agents/skills, so this root only serves
# stale copies that Codex still reads. Sync removes it wholesale.

@test "skill sync: evicts the legacy ~/.codex/skills mirror" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "github-copilot"

    mkdir -p "$HOME/.codex/skills/age"
    printf '# stale age\n' > "$HOME/.codex/skills/age/SKILL.md"

    run_sync
    assert_success
    [[ ! -e "$HOME/.codex/skills" ]]
    assert_output_contains "Removed legacy Codex skill mirror"
}

@test "skill sync: no legacy Codex mirror is a silent no-op" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "github-copilot"

    run_sync
    assert_success
    [[ ! -e "$HOME/.codex/skills" ]]
    run grep -F "Removed legacy Codex skill mirror" <<<"$output"
    assert_failure
}

@test "skill sync: --dry-run reports but keeps the legacy Codex mirror" {
    write_registry
    write_env "github-copilot"

    mkdir -p "$HOME/.codex/skills/age"
    printf '# stale age\n' > "$HOME/.codex/skills/age/SKILL.md"

    run_sync --dry-run
    assert_success
    [[ -d "$HOME/.codex/skills/age" ]]
    assert_output_contains "[dry-run] rm -rf"
}

# ─── superseded native skill copies ────────────────────────────────────
# A retired leg copied a tree into ~/.pi/agent/skills. Pi reads the shared
# ~/.agents/skills, so a same-name copy there is a frozen duplicate.

@test "skill sync: evicts native copies that ~/.agents/skills supersedes" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "github-copilot"

    mkdir -p "$HOME/.agents/skills/cook" "$HOME/.pi/agent/skills/cook"
    printf '# fresh\n' > "$HOME/.agents/skills/cook/SKILL.md"
    printf '# stale\n' > "$HOME/.pi/agent/skills/cook/SKILL.md"

    run_sync
    assert_success
    [[ ! -e "$HOME/.pi/agent/skills/cook" ]]
    assert_output_contains "Removed superseded pi skill copies: cook"
}

@test "skill sync: keeps manifest-owned and harness-only native skill copies" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "github-copilot"

    mkdir -p "$HOME/.agents/skills/xray" "$HOME/.pi/agent/skills/xray" "$HOME/.pi/agent/skills/only-here"
    printf '# shared\n' > "$HOME/.agents/skills/xray/SKILL.md"
    printf '# managed\n' > "$HOME/.pi/agent/skills/xray/SKILL.md"
    printf 'xray\n' > "$HOME/.pi/agent/skills/.dotfiles-managed"
    printf '# native\n' > "$HOME/.pi/agent/skills/only-here/SKILL.md"

    run_sync
    assert_success
    [[ -f "$HOME/.pi/agent/skills/xray/SKILL.md" ]]
    [[ -f "$HOME/.pi/agent/skills/only-here/SKILL.md" ]]
    run grep -F "Removed superseded" <<<"$output"
    assert_failure
}

@test "skill sync: --dry-run reports but keeps superseded native copies" {
    write_registry
    write_env "github-copilot"

    mkdir -p "$HOME/.agents/skills/cook" "$HOME/.pi/agent/skills/cook"
    printf '# fresh\n' > "$HOME/.agents/skills/cook/SKILL.md"
    printf '# stale\n' > "$HOME/.pi/agent/skills/cook/SKILL.md"

    run_sync --dry-run
    assert_success
    [[ -f "$HOME/.pi/agent/skills/cook/SKILL.md" ]]
    assert_output_contains "superseded by"
}

@test "skill sync: an unreadable manifest skips eviction for that root" {
    [[ $EUID -ne 0 ]] || skip "root ignores file modes"
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "github-copilot"

    mkdir -p "$HOME/.agents/skills/cook" "$HOME/.pi/agent/skills/cook"
    printf '# fresh\n' > "$HOME/.agents/skills/cook/SKILL.md"
    printf '# stale\n' > "$HOME/.pi/agent/skills/cook/SKILL.md"
    printf 'cook\n' > "$HOME/.pi/agent/skills/.dotfiles-managed"
    chmod 000 "$HOME/.pi/agent/skills/.dotfiles-managed"

    run_sync
    chmod 644 "$HOME/.pi/agent/skills/.dotfiles-managed"
    assert_success
    [[ -f "$HOME/.pi/agent/skills/cook/SKILL.md" ]]
    assert_output_contains "Cannot read"
}

# ─── retired local-skill reconciliation ────────────────────────────────
# install_local_tree copies the repo's skills/ tree into the shared agents
# root. The CLI never removes a name dropped from that source, so a manifest
# tracks exactly what we installed and prunes only our own retired names.

@test "skill sync: removes a local skill dropped from the source, keeps current + foreign" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "github-copilot"

    # Source now ships only `keep`.
    mkdir -p "$MOCK_DOTFILES/skills/keep"
    printf '# keep\n' > "$MOCK_DOTFILES/skills/keep/SKILL.md"

    # Target already holds a previously-managed pair plus a foreign skill.
    local target="$HOME/.agents/skills"
    mkdir -p "$target/keep" "$target/dropped" "$target/foreign"
    printf 'keep\ndropped\n' > "$target/.dotfiles-local-managed"

    run_sync
    assert_success
    [[ -d "$target/keep" ]]
    [[ ! -e "$target/dropped" ]]
    [[ -d "$target/foreign" ]]
    assert_output_contains "Removed retired local skill: dropped"

    # Manifest now records only the current source set.
    run cat "$target/.dotfiles-local-managed"
    [[ "$output" == "keep" ]]
}

@test "skill sync: keeps a retired local skill that an external source now provides" {
    write_registry "acme/widgets"
    write_env "github-copilot"

    # The external source now ships `moved`; the local tree ships only `keep`.
    local repo_cache="$HOME/.cache/dotfiles/claude-skill-sources/acme__widgets"
    mkdir -p "$repo_cache/skills/moved"
    printf '# moved\n' > "$repo_cache/skills/moved/SKILL.md"
    mkdir -p "$MOCK_DOTFILES/skills/keep"
    printf '# keep\n' > "$MOCK_DOTFILES/skills/keep/SKILL.md"

    local target="$HOME/.agents/skills"
    mkdir -p "$target/keep" "$target/moved" "$target/dropped"
    printf 'dropped\nkeep\nmoved\n' > "$target/.dotfiles-local-managed"

    run_sync
    assert_success
    [[ -d "$target/moved" ]]
    [[ ! -e "$target/dropped" ]]
    assert_output_contains "Retired local skill now external, kept: moved"
    run cat "$target/.dotfiles-local-managed"
    [[ "$output" == "keep" ]]
}

@test "skill sync: unresolvable source skips retired local cleanup and keeps the manifest" {
    write_registry "acme/widgets"
    write_env "github-copilot"

    mkdir -p "$MOCK_DOTFILES/skills/keep"
    printf '# keep\n' > "$MOCK_DOTFILES/skills/keep/SKILL.md"

    local target="$HOME/.agents/skills"
    mkdir -p "$target/dropped"
    printf 'dropped\nkeep\n' > "$target/.dotfiles-local-managed"

    # No vendor cache: the wildcard source cannot be resolved.
    run_sync
    [[ -d "$target/dropped" ]]
    assert_output_contains "Skipping retired local skill cleanup"
    run cat "$target/.dotfiles-local-managed"
    [[ "$output" == "dropped
keep" ]]
}
@test "skill sync: first run records the local manifest without deleting anything" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources: {}
EOF
    write_env "github-copilot"

    mkdir -p "$MOCK_DOTFILES/skills/alpha" "$MOCK_DOTFILES/skills/beta"
    printf '# a\n' > "$MOCK_DOTFILES/skills/alpha/SKILL.md"
    printf '# b\n' > "$MOCK_DOTFILES/skills/beta/SKILL.md"

    local target="$HOME/.agents/skills"
    mkdir -p "$target/unrelated"

    run_sync
    assert_success
    # No prior manifest → nothing pruned.
    [[ -d "$target/unrelated" ]]
    run grep -F "Removed retired local skill" <<<"$output"
    assert_failure
    # Manifest captures the current source set, sorted.
    run cat "$target/.dotfiles-local-managed"
    [[ "$output" == "alpha
beta" ]]
}

@test "skill sync: wildcard source without vendor cache fails without caching partial convergence" {
    write_registry "acme/widgets"
    write_env "github-copilot"

    run_sync
    assert_failure
    assert_output_contains "Cannot reconcile retired skills for acme/widgets"
    assert_output_contains "cleanup failed"
    [[ ! -f "$HOME/.local/state/dotfiles/skill-external-hash" ]]
}

# ─── install fan-out (one call per repo, repeated --agent) ─────────────

@test "skill sync: dry-run prints the planned npx command without invoking npx skills add" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code github-copilot"

    run_sync --dry-run
    assert_success
    assert_output_contains "[dry-run]"
    # One call covers both harnesses via repeated --agent.
    assert_output_contains "npx --yes skills add acme/widgets --skill alpha --agent claude-code --agent github-copilot -g --copy -y"

    # No real add calls.
    run grep -c 'skills add' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: real run invokes one npx skills add per source, all harnesses at once" {
    write_registry "acme/widgets" "    skills:
      - alpha
      - bravo"
    write_env "claude-code github-copilot codex"

    run_sync
    assert_success

    # Exactly ONE `skills add` for the single source (not per skill, not per harness).
    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "1" ]]

    # That one call carries both explicit skills and all three agents.
    run grep -F 'skills add acme/widgets --skill alpha --skill bravo --agent claude-code --agent github-copilot --agent codex -g --copy -y' "$NPX_LOG"
    assert_success
}

@test "skill sync: pin field appends @<ref> to the repo spec" {
    write_registry "acme/widgets" "    pin: v1.2.3
    skills:
      - alpha"
    write_env "claude-code"

    run_sync --dry-run
    assert_success
    assert_output_contains "npx --yes skills add acme/widgets@v1.2.3 --skill alpha --agent claude-code -g --copy -y"
}

@test "skill sync: a failed source propagates exit 1 (PR #196 invariant)" {
    # install-external.sh must propagate non-zero on any failure so the chezmoi
    # run_onchange records the apply as failed and reruns next sync. Pre-#196
    # this exited 0, silently marking the apply successful → no retry.
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code"
    export NPX_BEHAVIOR="fail-add"

    run_sync
    assert_failure
    local stripped
    stripped=$(strip_colors "$output")
    [[ "$stripped" == *"✗ acme/widgets → claude-code"* ]]
}

@test "skill sync: local install follows external install" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "github-copilot"

    run_sync
    assert_success
    run awk '
        /skills add acme\/widgets / { external = NR }
        /skills add .*\/skills --skill/ { local = NR }
        END { exit !(external > 0 && local > external) }
    ' "$NPX_LOG"
    assert_success
}

# ─── multi-source registry ─────────────────────────────────────────────

@test "skill sync: handles multiple sources" {
    cat > "$MOCK_REGISTRY_FILE" <<'EOF'
sources:
  acme/widgets:
    description: first
    skills:
      - alpha
  beta/gadgets:
    description: second
    skills:
      - zulu
EOF
    write_env "claude-code"

    run_sync
    assert_success
    assert_output_contains "Source: acme/widgets"
    assert_output_contains "Source: beta/gadgets"

    run grep -F 'skills add acme/widgets --skill alpha --agent claude-code' "$NPX_LOG"
    assert_success
    run grep -F 'skills add beta/gadgets --skill zulu --agent claude-code' "$NPX_LOG"
    assert_success
}

# ─── .env loader edge cases ────────────────────────────────────────────
# The loader is naive by design (spec PR #1 Group A): it strips an optional
# `export ` prefix and strips surrounding double quotes. These tests lock
# that contract so a future "simplification" can't silently break harness
# installs.

@test "skill sync: .env loader honors 'export ' prefix" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    cat > "$MOCK_DOTFILES/.env" <<'EOF'
export SKILL_HARNESSES="claude-code github-copilot"
EOF
    unset SKILL_HARNESSES

    run_sync --dry-run
    assert_success
    assert_output_contains "Harnesses: claude-code github-copilot"
    assert_output_contains "skills add acme/widgets --skill alpha --agent claude-code --agent github-copilot"
}

@test "skill sync: .env loader accepts unquoted value" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    cat > "$MOCK_DOTFILES/.env" <<'EOF'
SKILL_HARNESSES=claude-code
EOF
    unset SKILL_HARNESSES

    run_sync --dry-run
    assert_success
    assert_output_contains "Harnesses: claude-code"
    assert_output_contains "skills add acme/widgets --skill alpha --agent claude-code"
}

@test "skill sync: .env loader skips comment lines and blank lines" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    cat > "$MOCK_DOTFILES/.env" <<'EOF'
# This is a comment

SKILL_HARNESSES="claude-code"
# Trailing comment
EOF
    unset SKILL_HARNESSES

    run_sync --dry-run
    assert_success
    assert_output_contains "Harnesses: claude-code"
}

# ─── cache: skip-if-unchanged ──────────────────────────────────────────
# install-external.sh writes $XDG_STATE_HOME/dotfiles/skill-external-hash
# (or ~/.local/state/...) after a successful run.
# A matching digest skips external sources; the local tree always refreshes.

@test "skill sync: second run with unchanged registry+harnesses skips external but installs local" {
    write_registry "acme/widgets" "    skills:
      - alpha
      - bravo"
    write_env "claude-code"

    run_sync
    assert_success

    # First run did a real install (one source + the local skills tree).
    run grep -c 'skills add' "$NPX_LOG"
    [[ "$output" == "2" ]]

    # Cache file was written
    assert_file_exists "$HOME/.local/state/dotfiles/skill-external-hash"

    # Reset log, then run again with no changes.
    : > "$NPX_LOG"
    run_sync
    assert_success
    assert_output_contains "unchanged since last sync"

    # The cache skips external work, but local skills always refresh.
    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "0" ]]
    run grep -c "skills add $MOCK_DOTFILES/skills" "$NPX_LOG"
    [[ "$output" == "1" ]]
}

@test "skill sync: local skill changes on cache hit run only local install with filtered harnesses" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code github-copilot codex"
    SKILL_EXCLUDE_AGENTS="claude-code" run_sync
    assert_success

    mkdir -p "$MOCK_REGISTRY_DIR/new-skill"
    printf '%s\n' '# changed' > "$MOCK_REGISTRY_DIR/new-skill/SKILL.md"
    : > "$NPX_LOG"

    SKILL_EXCLUDE_AGENTS="claude-code" run_sync
    assert_success
    assert_output_contains "unchanged since last sync"

    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "0" ]]
    run grep -c 'skills list --global --json' "$NPX_LOG"
    [[ "$output" == "0" ]]
    run grep -c 'skills remove' "$NPX_LOG"
    [[ "$output" == "0" ]]
    run grep -F "skills add $MOCK_DOTFILES/skills --skill * --agent github-copilot --agent codex -g --copy -y" "$NPX_LOG"
    assert_success
}

@test "skill sync: local failure on cache hit exits 1 and retries without external work" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "github-copilot"
    run_sync
    assert_success
    local cache_file="$HOME/.local/state/dotfiles/skill-external-hash"
    local cached_digest
    cached_digest=$(cat "$cache_file")
    : > "$NPX_LOG"

    export NPX_BEHAVIOR="fail-local"
    run_sync
    assert_failure
    [[ "$status" -eq 1 ]]
    assert_output_contains "local skills"
    [[ "$(cat "$cache_file")" == "$cached_digest" ]]
    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "0" ]]

    unset NPX_BEHAVIOR
    : > "$NPX_LOG"
    run_sync
    assert_success
    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "0" ]]
    run grep -c "skills add $MOCK_DOTFILES/skills" "$NPX_LOG"
    [[ "$output" == "1" ]]
}

@test "skill sync: --force bypasses the cache even when registry is unchanged" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code"

    # Prime the cache via a first successful run.
    run_sync
    assert_success

    # Second run with --force should re-install despite matching cache.
    : > "$NPX_LOG"
    run_sync --force
    assert_success
    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "1" ]]
}

@test "skill sync: registry change busts the cache (re-installs)" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code"

    run_sync
    assert_success

    # Change the registry — add a second skill.
    write_registry "acme/widgets" "    skills:
      - alpha
      - bravo"

    : > "$NPX_LOG"
    run_sync
    assert_success
    # Cache invalidated, real install happens again (source + local tree).
    run grep -c 'skills add' "$NPX_LOG"
    [[ "$output" == "2" ]]
}

@test "skill sync: harness change busts the cache" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code"

    run_sync
    assert_success

    # Same registry, different harness set
    write_env "claude-code github-copilot"

    : > "$NPX_LOG"
    run_sync
    assert_success
    run grep -c 'skills add' "$NPX_LOG"
    [[ "$output" == "2" ]]
}

@test "skill sync: --dry-run does not write the cache file" {
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code"

    run_sync --dry-run
    assert_success

    if [[ -f "$HOME/.local/state/dotfiles/skill-external-hash" ]]; then
        echo "dry-run wrote the cache file" >&2
        return 1
    fi
}

@test "skill sync: failed installs do not write the cache (and propagate exit 1)" {
    # PR #196 finding 3: cache must stay un-written on any failure, AND
    # the script must exit non-zero so the run_onchange retries.
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code"
    export NPX_BEHAVIOR="fail-add"

    run_sync
    assert_failure  # PR #196: failure propagates exit 1

    if [[ -f "$HOME/.local/state/dotfiles/skill-external-hash" ]]; then
        echo "cache written despite failures" >&2
        return 1
    fi
    assert_output_contains "source(s) failed"
    assert_output_contains "cache not updated"
}

@test "skill sync: cache digest is sha256(sha256(registry) + LF + harnesses + LF)" {
    # Locks down the exact digest formula. If a refactor changes the
    # algorithm, this test fails and forces a conscious decision about
    # cache invalidation across machines.
    write_registry "acme/widgets" "    skills:
      - alpha"
    write_env "claude-code github-copilot"

    run_sync
    assert_success

    local cache_file="$HOME/.local/state/dotfiles/skill-external-hash"
    assert_file_exists "$cache_file"

    local registry_digest combined_digest actual
    registry_digest=$(shasum -a 256 "$MOCK_REGISTRY_FILE" | awk '{print $1}')
    combined_digest=$(printf '%s\n%s\n' "$registry_digest" "claude-code github-copilot" \
        | shasum -a 256 | awk '{print $1}')
    actual=$(cat "$cache_file")

    [[ "$actual" == "$combined_digest" ]] || {
        echo "Cache digest mismatch" >&2
        echo "  expected: $combined_digest" >&2
        echo "  actual:   $actual" >&2
        return 1
    }
}

@test "skill sync: --force re-runs the add (the documented upstream-refresh workaround)" {
    # The cache is keyed on registry+harnesses, so it is blind to upstream
    # skill-set changes (a new skill added to a source repo). The documented
    # escape hatch is --force, which re-runs `skills add --skill '*'` and lets
    # the CLI pull whatever is now in the repo.
    write_registry "acme/widgets"  # --skill '*'
    write_env "claude-code"
    local skill="$HOME/.cache/dotfiles/claude-skill-sources/acme__widgets/skills/alpha"
    mkdir -p "$skill"
    printf '%s\n' '# alpha' > "$skill/SKILL.md"

    run_sync
    assert_success

    : > "$NPX_LOG"
    run_sync --force
    assert_success
    run grep -F 'skills add acme/widgets --skill * --agent claude-code' "$NPX_LOG"
    assert_success
}

# ─── per-repo harnesses: filtering ────────────────────────────────────

@test "skill sync: per-repo harnesses: restricts install to that subset" {
    # Source declares harnesses: [claude] (ap name) → only claude-code gets
    # the --agent flag, even though SKILL_HARNESSES includes github-copilot too.
    write_registry "acme/widgets" "    harnesses:
      - claude"
    write_env "claude-code github-copilot"

    run_sync --dry-run
    assert_success
    assert_output_contains "--agent claude-code"
    # Scope to the acme/widgets line: the local-skills-tree leg (a separate,
    # unrestricted call) legitimately targets github-copilot too.
    run grep -F 'skills add acme/widgets' <<< "$output"
    assert_success
    [[ "$output" != *"--agent github-copilot"* ]]
}

@test "skill sync: per-repo harnesses honor SKILL_EXCLUDE_AGENTS" {
    write_registry "acme/widgets" "    harnesses:
      - claude"
    write_env "claude-code github-copilot"

    SKILL_EXCLUDE_AGENTS="claude-code" run_sync --dry-run
    assert_success
    local blue=$'\033[0;34m'
    [[ "$output" == *"${blue}Excluding harness 'claude' (claude-code)"* ]]
    [[ "$output" == *"${blue}acme/widgets → nothing for this leg"* ]]
    assert_output_not_contains "No valid harnesses for acme/widgets"
    run grep -F 'skills add acme/widgets' <<< "$output"
    assert_failure
}

@test "skill sync: source without harnesses: still installs into all SKILL_HARNESSES" {
    write_registry "acme/widgets"
    write_env "claude-code github-copilot"

    run_sync --dry-run
    assert_success
    assert_output_contains "--agent claude-code"
    assert_output_contains "--agent github-copilot"
}

@test "skill sync: unknown ap harness name in harnesses: warns and skips that harness" {
    write_registry "acme/widgets" "    harnesses:
      - claude
      - bogus-ap-name"
    write_env "claude-code"

    run_sync --dry-run
    assert_success
    assert_output_contains "Skipping unknown harness 'bogus-ap-name'"
    assert_output_contains "--agent claude-code"
}

@test "skill sync: all-invalid harnesses: entries skips that source entirely (exit 0)" {
    write_registry "acme/widgets" "    harnesses:
      - not-a-real-harness"
    write_env "claude-code"

    run_sync
    assert_success
    assert_output_contains "No valid harnesses for acme/widgets"
    # Source was skipped — no skills add call for it.
    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: harnesses: uses ap name → cli-id mapping (claude → claude-code)" {
    write_registry "acme/widgets" "    harnesses:
      - claude
    skills:
      - alpha"
    write_env "claude-code codex github-copilot"

    run_sync
    assert_success
    # npx was called with claude-code, not the raw ap name 'claude'.
    # Scope to the acme/widgets line: the local-skills-tree leg (a separate,
    # unrestricted call) legitimately targets codex and github-copilot too.
    run grep -F 'skills add acme/widgets' "$NPX_LOG"
    assert_success
    [[ "$output" == *'--agent claude-code'* ]]
    [[ "$output" != *'--agent codex'* ]]
    [[ "$output" != *'--agent github-copilot'* ]]
}

# ─── per-source hosts: filter ──────────────────────────────────────────
# hosts: lists short hostnames. A source whose list omits the current host
# is skipped whole: no add, no stale listing, no removal, no failure.

@test "skill sync: hosts: without this host skips the source entirely" {
    write_registry "acme/widgets" "    hosts: [otherhost]
    skills: [alpha]"
    write_env "codex github-copilot"

    DOTFILES_HOSTNAME=thishost run_sync
    assert_success
    assert_output_contains "acme/widgets"
    assert_output_contains "not listed in hosts"
    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "0" ]]
    run grep -c 'skills list' "$NPX_LOG"
    [[ "$output" == "0" ]]
    run grep -c 'skills remove' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: host-skipped source keeps installed skills and does not fail" {
    # Registry outside a skills/ tree, so the local-tree leg has nothing to
    # add and fail-add can only hit an external source.
    local registry="$TEST_HOME/registry.yaml"
    cat > "$registry" <<'EOF'
sources:
  acme/widgets:
    description: test source
    hosts: [otherhost]
    skills: [alpha]
EOF
    rm -rf "$MOCK_REGISTRY_DIR"
    write_env "codex github-copilot"
    export NPX_BEHAVIOR="fail-add"
    export NPX_LIST_JSON='[
      {"name":"alpha","source":"acme/widgets"},
      {"name":"retired","source":"acme/widgets"}
    ]'

    DOTFILES_HOSTNAME=thishost run bash "$MOCK_SKILLS_DIR/install-external.sh" "$registry"
    assert_success
    run grep -c 'skills add acme/widgets' "$NPX_LOG"
    [[ "$output" == "0" ]]
    run grep -c 'skills remove' "$NPX_LOG"
    [[ "$output" == "0" ]]
}

@test "skill sync: hosts: listing this host installs the source" {
    write_registry "acme/widgets" "    hosts: [otherhost, thishost]
    skills: [alpha]"
    write_env "codex github-copilot"

    DOTFILES_HOSTNAME=thishost run_sync
    assert_success
    run grep -F 'skills add acme/widgets --skill alpha' "$NPX_LOG"
    assert_success
}

@test "skill sync: source without hosts: installs on any host" {
    write_registry "acme/widgets" "    skills: [alpha]"
    write_env "codex github-copilot"

    DOTFILES_HOSTNAME=thishost run_sync
    assert_success
    run grep -F 'skills add acme/widgets --skill alpha' "$NPX_LOG"
    assert_success
}

@test "skill sync: host-skipped wildcard source does not block retired local cleanup" {
    # No vendor cache exists for a host-skipped wildcard source, because the
    # chezmoi leg never clones it. Local cleanup must not try to resolve it.
    write_registry "acme/widgets" "    hosts: [otherhost]"
    write_env "github-copilot"

    mkdir -p "$MOCK_DOTFILES/skills/keep"
    printf '# keep\n' > "$MOCK_DOTFILES/skills/keep/SKILL.md"

    local target="$HOME/.agents/skills"
    mkdir -p "$target/keep" "$target/dropped"
    printf 'dropped\nkeep\n' > "$target/.dotfiles-local-managed"

    DOTFILES_HOSTNAME=thishost run_sync
    assert_success
    [[ ! -e "$target/dropped" ]]
    assert_output_contains "Removed retired local skill: dropped"
    assert_output_not_contains "Skipping retired local skill cleanup"
}

@test "registry.yaml: real registry parses cleanly with yq" {
    run yq '.sources | keys' "$REAL_DOTFILES_DIR/skills/_registry.yaml"
    assert_success
    [[ -n "$output" ]]
}

@test "registry.yaml: every source key matches OWNER/REPO format" {
    run yq -r '.sources | keys | .[]' "$REAL_DOTFILES_DIR/skills/_registry.yaml"
    assert_success
    [[ -n "$output" ]]

    while IFS= read -r repo; do
        [[ -z "$repo" ]] && continue
        if [[ ! "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
            echo "Source '$repo' is not OWNER/REPO format" >&2
            return 1
        fi
    done <<< "$output"
}

@test "registry.yaml: top-level shape is exactly { sources: ... }" {
    run yq -r 'keys | .[]' "$REAL_DOTFILES_DIR/skills/_registry.yaml"
    assert_success
    [[ "$output" == "sources" ]]
}

@test "registry.yaml: optional fields (skills, pin, description) parse to expected types" {
    # If a source declares 'skills', it must be a sequence of scalars.
    # If it declares 'pin', it must be a scalar.
    # If it declares 'description', it must be a scalar.
    run yq -r '
      .sources
      | to_entries
      | map(
          .value
          | (
              ((.skills // []) | type) + " " +
              ((.pin // "") | type) + " " +
              ((.description // "") | type)
            )
        )
      | .[]
    ' "$REAL_DOTFILES_DIR/skills/_registry.yaml"
    assert_success
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        # Expected: "!!seq !!str !!str"
        local skills_t pin_t desc_t
        read -r skills_t pin_t desc_t <<< "$line"
        [[ "$skills_t" == "!!seq" ]] || { echo "skills not seq: $line" >&2; return 1; }
        [[ "$pin_t" == "!!str" ]] || { echo "pin not str: $line" >&2; return 1; }
        [[ "$desc_t" == "!!str" ]] || { echo "description not str: $line" >&2; return 1; }
    done <<< "$output"
}
