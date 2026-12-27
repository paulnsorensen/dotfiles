#!/usr/bin/env bats
# shellcheck disable=SC1090,SC2016,SC2034,SC2317
# Tests for the phase-agent body contracts in
# agents/agent_definitions/{explorer,researcher,reviewer,coder}.md.
# Locks the four-field handoff schema across every body that carries it,
# plus the coder's role-owned workflow and tool-surface contracts.

load test_helper

AGENTS_DIR=""
PREAMBLE=""

setup() {
    AGENTS_DIR="$REAL_DOTFILES_DIR/agents"
    PREAMBLE="$AGENTS_DIR/preamble.md"
}

# Extract the four-line handoff block (status/next/artifact/orientation) and
# hash it, so two files agree only when the block is byte-identical.
block_sha() {
    local block
    block=$(grep -A3 '^status: ok | blocked:' "$1" | head -4)
    # shasum of empty input is a non-empty SHA, which would let a block removed
    # from every file slip past the -n guard below. Emit nothing when grep
    # matched nothing so the guard (and the equality checks) catch a missing block.
    [[ -n "$block" ]] || return 0
    printf '%s\n' "$block" | shasum | awk '{print $1}'
}

@test "handoff block is byte-identical across the four phase-agent bodies" {
    local exp res rev cod
    exp=$(block_sha "$AGENTS_DIR/agent_definitions/explorer.md")
    res=$(block_sha "$AGENTS_DIR/agent_definitions/researcher.md")
    rev=$(block_sha "$AGENTS_DIR/agent_definitions/reviewer.md")
    cod=$(block_sha "$AGENTS_DIR/agent_definitions/coder.md")

    # Explorer is the reference body; a non-empty hash proves the block exists.
    [[ -n "$exp" ]] || { echo "no handoff block in explorer.md" >&2; return 1; }
    [[ "$res" == "$exp" ]] || { echo "researcher block drifted from explorer ($res != $exp)" >&2; return 1; }
    [[ "$rev" == "$exp" ]] || { echo "reviewer block drifted from explorer ($rev != $exp)" >&2; return 1; }
    [[ "$cod" == "$exp" ]] || { echo "coder block drifted from explorer ($cod != $exp)" >&2; return 1; }
}

@test "all four phase-agent bodies carry a Handoff section" {
    for agent in explorer researcher reviewer coder; do
        run grep -q '^## Handoff' "$AGENTS_DIR/agent_definitions/$agent.md"
        assert_success
    done
}

@test "coder body documents the scoped-slice contract" {
    run grep -qi 'scoped .slice.' "$AGENTS_DIR/agent_definitions/coder.md"
    assert_success
}

@test "coder routes workspace file operations through tilth directly" {
    local coder="$AGENTS_DIR/agent_definitions/coder.md"

    for tool in tilth_search tilth_read tilth_write; do
        run grep -Fq "\`$tool\`" "$coder"
        assert_success
    done
    for retired in cheez-search cheez-read cheez-write; do
        run grep -Fq "$retired" "$coder"
        assert_failure
    done
}

@test "agent and skill prompts name only the tilth tools and parameters that exist" {
    local roots=("$AGENTS_DIR" "$REAL_DOTFILES_DIR/claude/agents" "$REAL_DOTFILES_DIR/skills")
    local names stale

    # A letter must follow `tilth_`, so an MCP name such as mcp__tilth__tilth_read yields tilth_read.
    names=$(grep -rnoE --include='*.md' 'tilth_[a-z][[:alnum:]_]*' "${roots[@]}")
    # A scan that finds nothing would pass without checking anything.
    [[ "$names" == *:tilth_search* ]] || { echo "scan found no tilth tool names" >&2; return 1; }
    # The server offers search, read, and write. An agent that calls another name fails.
    stale=$(grep -vE ':tilth_(search|read|write)$' <<<"$names" || true)
    [[ -z "$stale" ]] || { echo "retired tilth tools: $stale" >&2; return 1; }
    # tilth_search takes queries and follow targets; the kind parameter is gone.
    stale=$(grep -rnE --include='*.md' 'kind["'"'"']?[[:space:]]*[=:][[:space:]]*["'"'"'](any|callers|content|regex|symbol)["'"'"']' "${roots[@]}" || true)
    [[ -z "$stale" ]] || { echo "retired tilth_search kind parameter: $stale" >&2; return 1; }
}

@test "phase-agent compaction windows are owned by the registry and role bodies" {
    local registry="$AGENTS_DIR/registry.yaml"

    # Haiku agents compact at 150k, every other agent at 175k; no agent keeps a turn cap.
    [[ "$(yq -r '[.agents[] | select(.models.claude == "haiku") | .autoCompactWindow] | unique | join(",")' "$registry")" == "150000" ]]
    [[ "$(yq -r '[.agents[] | select(.models.claude != "haiku") | .autoCompactWindow] | unique | join(",")' "$registry")" == "175000" ]]
    [[ "$(yq -r '[.agents[] | select(has("maxTurns"))] | length' "$registry")" == "0" ]]
    run grep -Fq 'The registry'"'"'s `.agents.reviewer.autoCompactWindow` sets the context size' "$AGENTS_DIR/agent_definitions/reviewer.md"
    assert_success
    run grep -Fq 'compacts your context at the registry'"'"'s `.agents.coder.autoCompactWindow`' "$AGENTS_DIR/agent_definitions/coder.md"
    assert_success
    # The registry owns the number; the role body must not repeat it.
    run grep -Eq '(150|175)(k|000)' "$AGENTS_DIR/agent_definitions/coder.md"
    assert_failure
    run grep -Fq 'maxTurns' "$AGENTS_DIR/agent_definitions/coder.md"
    assert_failure
    # Compaction handles a full context, so no role body tells its agent to stop at a token count.
    run grep -rniE '(^|[^0-9])[0-9]{2,3}(k|,?000)([^[:alnum:]]|$)' "$AGENTS_DIR/agent_definitions"
    assert_failure
}

@test "runtime phase prompts keep rules but not dispatch analytics" {
    local prompt
    for prompt in "$PREAMBLE" "$AGENTS_DIR/agent_definitions/coder.md"; do
        for metric in '207 real dispatches' 'Measured coverage today' '37% of real coder runs' 'Real runs route only half'; do
            run grep -Fq "$metric" "$prompt"
            assert_failure
        done
    done
}

@test "preamble carries named-role and bounded-fork policy" {
    run grep -Fq 'Use named specialists instead of generic inherited roles' "$PREAMBLE"
    assert_success
    run grep -Fq 'Codex dispatches set `fork_turns` to `none` or a positive integer string' "$PREAMBLE"
    assert_success
}

@test "coder owns its sizing heuristics and concrete-split blocking rule" {
    local coder="$AGENTS_DIR/agent_definitions/coder.md"

    run grep -Fq '**Sizing heuristics.**' "$coder"
    assert_success
    run grep -Fq 'only when you can name a concrete natural split' "$coder"
    assert_success
    run grep -Fq 'it will not fit' "$coder"
    assert_failure
}

@test "coder defers qualifying taste-tests with a self-contained reviewer handoff" {
    local coder="$AGENTS_DIR/agent_definitions/coder.md"

    for contract in '>1 file or adds public surface' \
        'taste_test: deferred-to-orchestrator' \
        'phase-owned handoff rules below take precedence' \
        'Review mode: taste-test' \
        'contract, diff, cut-test list, and locked decisions' \
        'do not return `next: done` while deferred'; do
        run grep -Fqi "$contract" "$coder"
        assert_success
    done
    run grep -Fq '.cheese/cook/<slug>.md' "$coder"
    assert_success
    run grep -Fq -- '- Production path: pass | revise' "$coder"
    assert_failure
    run grep -Fq 'two-round cap' "$coder"
    assert_failure
}

@test "reviewer mode gate is mechanical: verbatim blocked block and a taste-test round cap" {
    local reviewer="$AGENTS_DIR/agent_definitions/reviewer.md"

    # The blocked handoff is spelled out so an unlabeled dispatch has nothing to compose.
    run grep -Fq 'Before any tool call, scan the prompt for the literal string `Review mode:`' "$reviewer"
    assert_success
    run grep -Fq 'status: blocked: missing-contract — dispatch prompt has no `Review mode: severity-report | taste-test` line' "$reviewer"
    assert_success
    run grep -Fq 'return this block verbatim as your entire final message and stop' "$reviewer"
    assert_success
    # Taste-test is a check, not a loop: round 3 blocks instead of re-running lenses.
    run grep -Fq 'status: blocked: taste-loop' "$reviewer"
    assert_success
    run grep -Fq 'Two rounds are the ceiling' "$reviewer"
    assert_success
    # Tier vocabulary is harness-neutral (easy-cheese routing-policy); no model names in the generic body.
    run grep -Fq '`default` power at `medium` effort is sufficient; the dedicated `taste-tester` agent' "$reviewer"
    assert_success
    run grep -Eq 'Opus-tier|Sonnet-tier' "$reviewer"
    assert_failure
}

@test "taste-tester is the default-tier taste-test agent on every harness" {
    local registry="$AGENTS_DIR/registry.yaml"
    local body="$AGENTS_DIR/agent_definitions/taste-tester.md"
    local omp="$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/agents/taste-tester.md"

    # Pinned at default / medium: Claude sonnet, Codex Sol, OMP @balanced.
    [[ "$(yq -r '.agents.taste-tester.models.claude' "$registry")" == sonnet ]]
    [[ "$(yq -r '.agents.taste-tester.models.codex' "$registry")" == gpt-6.2-sol ]]
    [[ "$(yq -r '.agents.taste-tester.effort' "$registry")" == medium ]]
    [[ "$(yq --front-matter=extract -r '.model' "$omp")" == '@balanced' ]]
    # Every harness selects it.
    run yq -e '.claude.agents[] | select(. == "taste-tester")' "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/claude.yaml"
    assert_success
    run yq -e '.codex.agents[] | select(. == "taste-tester")' "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/codex.yaml"
    assert_success
    # Single mode: a severity-report dispatch is refused, the round cap holds, the seven lenses are named.
    run grep -Fq 'status: blocked: missing-contract — taste-test needs an artifact and a contract; severity-report belongs to `reviewer`' "$body"
    assert_success
    run grep -Fq 'status: blocked: taste-loop' "$body"
    assert_success
    for lens in Drift Readability Scope Simplify 'Production path' 'Wired callers' 'Locked decision'; do
        run grep -Fq -- "- $lens: pass |" "$body"
        assert_success
        run grep -Fq -- "- $lens: pass |" "$omp"
        assert_success
    done
    run yq -e '.agents.taste-tester.disallowedTools[] | select(. == "Write")' "$registry"
    assert_success
}

@test "judge is a read-only powerful-tier agent with a mechanical mode gate on every harness" {
    local registry="$AGENTS_DIR/registry.yaml"
    local body="$AGENTS_DIR/agent_definitions/judge.md"
    local omp="$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/agents/judge.md"
    local gate='status: blocked: missing-contract — dispatch prompt has no `Judge mode: advise | verify` line'

    [[ "$(yq -r '.agents.judge.models.claude' "$registry")" == opus ]]
    [[ "$(yq -r '.agents.judge.models.codex' "$registry")" == gpt-6.3-astra ]]
    [[ "$(yq -r '.agents.judge.effort' "$registry")" == high ]]
    [[ "$(yq --front-matter=extract -r '.model' "$omp")" == '@strong' ]]
    run yq -e '.claude.agents[] | select(. == "judge")' "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/claude.yaml"
    assert_success
    run yq -e '.codex.agents[] | select(. == "judge")' "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/codex.yaml"
    assert_success
    # Allowlist with no edit or write tool.
    [[ "$(yq -r '.agents.judge.tools | join(",")' "$registry")" == 'Bash,ToolSearch,mcp__tilth__tilth_read,mcp__tilth__tilth_search' ]]
    [[ "$(yq -r '.agents.judge.disallowedTools // "" | length' "$registry")" == 0 ]]
    [[ "$(yq --front-matter=extract -r '.tools' "$omp")" == 'read,grep,glob,bash' ]]
    for file in "$body" "$omp"; do
        run grep -Fq -- "$gate" "$file"
        assert_success
        run grep -Fq -- 'Judge mode: advise' "$file"
        assert_success
        run grep -Fq -- 'Judge mode: verify' "$file"
        assert_success
        # Verify mode keeps the single-check form and documents the batched list form.
        run grep -Fq -- 'one `criterion.check`' "$file"
        assert_success
        run grep -Fq -- 'a `checks` list' "$file"
        assert_success
        run grep -Fq -- 'one verdict per check `id`' "$file"
        assert_success
    done
}

@test "runner and formatter are narrow sonnet agents with exact tool grants on every harness" {
    local registry="$AGENTS_DIR/registry.yaml"
    local lib="$REAL_DOTFILES_DIR/.sync-lib.sh"
    local out="$BATS_TEST_TMPDIR"
    local name

    [[ "$(yq -r '.agents.runner.tools | join(",")' "$registry")" == 'Bash,ToolSearch,mcp__tilth__tilth_read' ]]
    [[ "$(yq -r '.agents.formatter | has("tools")' "$registry")" == true ]]
    [[ "$(yq -r '.agents.formatter.tools | length' "$registry")" == 0 ]]
    for name in runner formatter; do
        [[ "$(yq -r ".agents.$name.models.claude" "$registry")" == sonnet ]]
        [[ "$(yq -r ".agents.$name.disallowedTools // \"\" | length" "$registry")" == 0 ]]
        run yq -e ".claude.agents[] | select(. == \"$name\")" "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/claude.yaml"
        assert_success
        run yq -e ".codex.agents[] | select(. == \"$name\")" "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/codex.yaml"
        assert_success
        run bash -c 'source "$1"; _cz_render_claude_agent "$2" "$3" "$4" "$5"' bash "$lib" "$registry" "$name" "$REAL_DOTFILES_DIR" "$out/$name.md"
        assert_success
        run bash -c 'source "$1"; _cz_render_codex_agent "$2" "$3" "$4" "$5"' bash "$lib" "$registry" "$name" "$REAL_DOTFILES_DIR" "$out/$name.toml"
        assert_success
    done
    [[ "$(yq --front-matter=extract -r '.tools' "$out/runner.md")" == 'Bash, ToolSearch, mcp__tilth__tilth_read' ]]
    # An explicit empty list grants no tools; an omitted key would inherit every tool.
    [[ "$(yq --front-matter=extract -o=json -c '.tools' "$out/formatter.md")" == '[]' ]]
    run grep -Fxq 'sandbox_mode = "read-only"' "$out/formatter.toml"
    assert_success

    run bash -c 'source "$1"; _cz_opencode_agents_json "$2" "$3"' bash "$lib" "$registry" "$REAL_DOTFILES_DIR"
    assert_success
    jq -e '.formatter.permission == {"*": "deny", "task": "deny"}' <<<"$output"
    jq -e '.runner.permission | .["*"] == "deny" and .bash != null and .tilth_tilth_read == "allow" and .tilth_tilth_search == null and .tilth_tilth_write == null' <<<"$output"
}

@test "coder refuses a dispatch missing both Done means and Scope fence" {
    local coder="$AGENTS_DIR/agent_definitions/coder.md"

    run grep -Fq 'status: blocked: missing-contract — dispatch prompt has neither `Done means` nor `Scope fence`' "$coder"
    assert_success
    run grep -Fq 'If exactly one of the two is missing, ask for it before starting work' "$coder"
    assert_success
    # The resume brief records the worktree so a resumed coder does not pay a cold install.
    run grep -Fq 'record the absolute worktree path and base SHA' "$coder"
    assert_success
}

@test "coder active-phase context handoff stays phase-owned and compact" {
    local coder="$AGENTS_DIR/agent_definitions/coder.md"

    for contract in 'status: needs-context' 'phase-owned handoff' 'checkpoint observations' 'completed edits' 'exact remaining behavior' 'targeted file ranges' 'gate results' 'worktree+base' 'locked decisions' 'parent persists'; do
        run grep -Fqi "$contract" "$coder"
        assert_success
    done
    run grep -Fq '.cheese/notes/' "$coder"
    assert_failure
    run grep -Fq 'next: reviewer' "$coder"
    assert_failure
    run grep -Fq 'next: cook' "$coder"
    assert_failure
}

@test "delegation names phase-owned context recovery" {
    for contract in 'active phase' 'phase-owned' 'status: needs-context' 'parent persists' 'until the phase is done' 'completes no new edit'; do
        run grep -Fqi "$contract" "$PREAMBLE"
        assert_success
    done
    # Recovery has no fixed retry cap; a no-progress stop replaces it.
    run grep -Fq 'completes no new edit' "$AGENTS_DIR/agent_definitions/coder.md"
    assert_success
    for prompt in "$PREAMBLE" "$AGENTS_DIR/agent_definitions/coder.md"; do
        run grep -Eqi '(one|single) (fresh )?(retry|continuation)' "$prompt"
        assert_failure
    done
}

@test "coder handoffs carry section reads, not bare files" {
    local coder="$AGENTS_DIR/agent_definitions/coder.md"

    # Dispatch sites and the needs-context brief both name path#start-end sections,
    # so a fresh coder starts at the edit site instead of re-reading whole files.
    run grep -Fq 'one `path#start-end` section per edit site' "$coder"
    assert_success
    run grep -Fq 'Give the coder a `path#start-end` section for each edit site.' "$PREAMBLE"
    assert_success
    for section in 'Already read — do not re-read' 'Read next, in order' 'Do not read a range listed under **Already read**'; do
        run grep -Fq "$section" "$coder"
        assert_success
    done
    # Every code-reading prompt leaves tilth_read on its auto-expanding default.
    # The parent gets this rule from the tilth preamble, not agents/preamble.md.
    for agent in coder explorer reviewer taste-tester generalist roquefort-wrecker; do
        run grep -Fq 'Pass `mode: full` only when a section cannot answer the question' "$AGENTS_DIR/agent_definitions/$agent.md"
        assert_success
    done
    # Read discipline that keeps a coder under the context ceiling.
    for rule in 'Pass `mode: full` only when a section cannot answer the question' 'at most 3 paths in one `tilth_read` call' 'Do not read a range again'; do
        run grep -Fq "$rule" "$coder"
        assert_success
    done
}

@test "workers batch reads and trust dispatch-supplied sections" {
    # Parents hand over what they already read; workers read it once, in parallel.
    run grep -Fq 'Batch independent calls in one turn.' "$PREAMBLE"
    assert_success
    run grep -Fq 'already-read `path#start-end` sections with key facts.' "$PREAMBLE"
    assert_success
    for agent in coder explorer reviewer taste-tester generalist roquefort-wrecker; do
        for rule in 'Issue independent searches and reads as parallel calls in one turn.' 'Treat sections and facts from the dispatch as already read.' 'Do not read a range again that is already in your context'; do
            run grep -Fq "$rule" "$AGENTS_DIR/agent_definitions/$agent.md"
            assert_success
        done
    done
}
@test "reviewer may write only its own artifact through tilth_write" {
    local registry="$AGENTS_DIR/registry.yaml"

    run yq -e '.agents.reviewer.disallowedTools[] | select(. == "Write")' "$registry"
    assert_success
    run grep -Fq 'write only your own `.cheese/` artifact through `tilth_write`' "$AGENTS_DIR/agent_definitions/reviewer.md"
    assert_success
    # The retired cheez-write skill must not return as the reviewer's write path.
    run grep -Fq 'cheez-write' "$AGENTS_DIR/agent_definitions/reviewer.md"
    assert_failure
}

# The descriptions promise read-only phase agents that cannot recurse, and a
# coder that edits only through tilth. Lock those tool-surface contracts in the
# registry so they cannot silently drift. Claude and Codex consume the model
# metadata.
@test "phase agents declare model intent for model-aware harnesses" {
    local registry="$AGENTS_DIR/registry.yaml"
    for agent in explorer researcher reviewer coder; do
        for harness in claude codex; do
            run yq ".agents.${agent}.models.${harness}" "$registry"
            assert_success
            [[ "$output" != "null" ]] || { echo "$agent missing $harness model" >&2; return 1; }
        done
    done
}

@test "phase-agent skill references use installed names and stay scoped" {
    local registry="$AGENTS_DIR/registry.yaml"

    # explorer carries no frontmatter skills. Its two former entries
    # (cheez-search, cheez-read) named skills that no longer exist on disk.
    run yq '.agents.explorer.skills | join(" ")' "$registry"
    assert_success
    [[ -z "$output" ]] || { echo "explorer skills drifted: $output" >&2; return 1; }

    # Researcher denies the Skill tool, so its single routing skill must remain
    # preloaded or the body loses the framework it assumes is already present.
    run yq -e '(.agents.researcher.skills | length) == 1 and .agents.researcher.skills[0] == "briesearch"' "$registry"
    assert_success
    run yq -e '.agents.researcher.disallowedTools[] | select(. == "Skill")' "$registry"
    assert_success

    # Retired names must never reappear in ANY agent's skills list. They cost
    # nothing while the file is absent — but frontmatter skills are auto-invoked
    # at spawn, so the day someone adds a skill under one of these names, every
    # agent still listing it silently starts pasting that entire SKILL.md into
    # its context on every dispatch. A fleet-wide context regression would be
    # near-impossible to trace back to a stale registry entry, so guard the
    # names directly rather than trusting them to stay unresolvable.
    for dead in cheez-search cheez-read cheez-write commit scout; do
        run yq -e ".agents[].skills[] | select(. == \"$dead\")" "$registry"
        [[ "$status" -ne 0 ]] || { echo "retired skill '$dead' is back in an agent skills list" >&2; return 1; }
    done

    run yq -r '.agents[].skills[]' "$registry"
    assert_success
    [[ "$output" != *cheese-flow:* ]] || { echo "a cheese-flow: prefixed skill is back in an agent skills list" >&2; return 1; }

    # The coder carries NO frontmatter skills. Claude Code auto-invokes every
    # listed skill at spawn, pasting each full SKILL.md body in as a user
    # message before the agent reads its task — it is an auto-invoke list, not
    # an availability list. Measured at 32,740 tokens for the old six-skill
    # list: 52% of the then-130k context ceiling burned before the first tool call.
    # Required role discipline is inlined in the body; Skill stays ungranted.
    run yq '.agents.coder.skills | join(" ")' "$registry"
    assert_success
    [[ -z "$output" ]] || { echo "coder must carry no frontmatter skills (auto-invoked at spawn, costs context): $output" >&2; return 1; }
}


@test "only reviewer retains Skill; no subagent retains Agent" {
    local registry="$AGENTS_DIR/registry.yaml"
    local skill_grants agent_grants
    skill_grants=$(yq -oj '.agents' "$registry" | jq -r '
        to_entries[]
        | select(
            if (.value.tools != null) then
                ((.value.tools | index("Skill")) != null)
            else
                (((.value.disallowedTools // []) | index("Skill")) == null)
            end
        )
        | .key')
    [[ "$skill_grants" == "reviewer" ]] || {
        echo "unexpected Skill grants: $skill_grants" >&2
        return 1
    }

    agent_grants=$(yq -oj '.agents' "$registry" | jq -r '
        to_entries[]
        | select(
            if (.value.tools != null) then
                ((.value.tools | index("Agent")) != null)
            else
                (((.value.disallowedTools // []) | index("Agent")) == null)
            end
        )
        | .key')
    [[ -z "$agent_grants" ]] || {
        echo "subagents must not retain Agent: $agent_grants" >&2
        return 1
    }
}

@test "source-read-only phase agents deny native code edits and subagent fan-out in the registry" {
    local registry="$AGENTS_DIR/registry.yaml"
    # Explorer and reviewer deny native Write and subagent fan-out. Explorer keeps tilth_write reachable because MCP has no per-path restriction.
    for agent in explorer reviewer; do
        run yq ".agents.${agent}.disallowedTools" "$registry"
        assert_success
        [[ "$output" == *Write* ]] || { echo "$agent must deny Write" >&2; return 1; }
        [[ "$output" == *Agent* ]] || { echo "$agent must deny Agent (no subagent fan-out)" >&2; return 1; }
    done
    # researcher intentionally keeps Write (it writes .cheese/research/), but
    # must still deny code edits and fan-out.
    run yq '.agents.researcher.disallowedTools' "$registry"
    assert_success
    [[ "$output" == *Agent* ]] || { echo "researcher must deny Agent (no subagent fan-out)" >&2; return 1; }
    # Exact membership: a substring check for Edit would match NotebookEdit.
    run yq -e '.agents.researcher.disallowedTools[] | select(. == "Edit")' "$registry"
    [[ "$status" -eq 0 ]] || { echo "researcher must deny Edit" >&2; return 1; }
}

@test "coder denies native edit/search tools and subagent fan-out in the registry" {
    local registry="$AGENTS_DIR/registry.yaml"
    # The coder may express its grant as either a `tools` allowlist or a
    # `disallowedTools` denylist. Assert the invariant, not the shape: a tool is
    # withheld when it is absent from the allowlist, or named in the denylist.
    run yq -e '.agents.coder.tools' "$registry"
    local has_allowlist=$([[ "$status" -eq 0 ]] && echo yes || echo no)

    # Exact membership per tool: a substring check for Edit would match NotebookEdit.
    for tool in Edit Write NotebookEdit Grep Glob Agent; do
        if [[ "$has_allowlist" == yes ]]; then
            run yq -e ".agents.coder.tools[] | select(. == \"$tool\")" "$registry"
            [[ "$status" -ne 0 ]] || { echo "coder must not grant $tool (workspace file operations go through tilth)" >&2; return 1; }
        else
            run yq -e ".agents.coder.disallowedTools[] | select(. == \"$tool\")" "$registry"
            [[ "$status" -eq 0 ]] || { echo "coder must deny $tool (workspace file operations go through tilth)" >&2; return 1; }
        fi
    done

    # The harness may expose native Read, but the coder body routes reads through tilth_read.
    if [[ "$has_allowlist" == yes ]]; then
        run yq -e '.agents.coder.tools[] | select(. == "Read")' "$registry"
        [[ "$status" -eq 0 ]] || { echo "coder must keep native Read available" >&2; return 1; }
    else
        run yq -e '.agents.coder.disallowedTools[] | select(. == "Read")' "$registry"
        [[ "$status" -ne 0 ]] || { echo "coder must keep native Read available" >&2; return 1; }
    fi

    # Positive grants matter as much as the denied native fallbacks: without the
    # server and its writer, the body cannot perform its only mutation path.
    if [[ "$has_allowlist" == yes ]]; then
        for tool in Bash ToolSearch mcp__tilth mcp__tilth__tilth_write; do
            run yq -e ".agents.coder.tools[] | select(. == \"$tool\")" "$registry"
            [[ "$status" -eq 0 ]] || { echo "coder must grant $tool" >&2; return 1; }
        done
    fi
}

@test "an agent allowlisting an MCP server also grants ToolSearch" {
    local registry="$AGENTS_DIR/registry.yaml"
    # Claude Code disables deferred MCP tool loading outright when ToolSearch is
    # absent from an agent's pool, so every MCP schema loads eagerly instead of
    # by name. An allowlist naming an mcp__ server without ToolSearch therefore
    # costs more context than granting no allowlist at all.
    local offenders
    offenders=$(yq -r '
        .agents | to_entries[]
        | select(.value.tools != null)
        | select([.value.tools[] | select(test("^mcp__"))] | length > 0)
        | select([.value.tools[] | select(. == "ToolSearch")] | length == 0)
        | .key' "$registry")
    [[ -z "$offenders" ]] || {
        echo "these agents allowlist an mcp__ server without ToolSearch, which disables MCP deferral:" >&2
        echo "$offenders" >&2
        return 1
    }
}


@test "roquefort wrecker keeps its structural tilth grant" {
    local registry="$AGENTS_DIR/registry.yaml"
    for tool in ToolSearch mcp__tilth; do
        run yq -e ".agents.roquefort-wrecker.tools[] | select(. == \"$tool\")" "$registry"
        [[ "$status" -eq 0 ]] || { echo "roquefort-wrecker must grant $tool" >&2; return 1; }
    done
}

@test "explorer denies native mutation while retaining optional tilth artifact capability" {
    local registry="$AGENTS_DIR/registry.yaml"
    local explorer="$AGENTS_DIR/agent_definitions/explorer.md"
    local omp_explorer="$REAL_DOTFILES_DIR/chezmoi/dot_omp/private_agent/agents/explorer.md"

    for tool in Edit Write MultiEdit NotebookEdit Agent; do
        run yq -e ".agents.explorer.disallowedTools[] | select(. == \"$tool\")" "$registry"
        assert_success
    done
    run yq -e '.agents.explorer.disallowedTools[] | select(. == "mcp__tilth__tilth_write")' "$registry"
    assert_failure

    for contract in 'source-read-only' '.cheese/explore/<slug>.md' 'canonical report' 'caller permits artifact writes' 'read-only or no-write dispatch' 'permission_enforcement: prompt-only' 'degraded: true' 'OS enforcement'; do
        run grep -Fqi "$contract" "$explorer"
        [[ "$status" -eq 0 ]] || { echo "explorer body missing contract: $contract" >&2; return 1; }
    done
    run grep -Fqi 'no dedicated artifact writer' "$omp_explorer"
    assert_success
    run grep -Fqi 'does not mutate through Bash' "$omp_explorer"
    assert_success
}

@test "completion maps the requested outcome beyond green tests" {
    local root="$AGENTS_DIR/AGENTS.md"
    local contract
    for contract in \
        'Before you start work, ask: “What must be true for this to be 100% done?”' \
        'Before you claim that something is done or true, ask: “What must be true for this to be 100% true?”' \
        'The goal is working behavior, not passing tests or a PR' \
        'Define an acceptance check that rejects the current broken behavior' \
        'Run the acceptance check against the final artifact' \
        'Show that the check rejects a relevant broken case' \
        'unexpected error, or infrastructure failure is not a pass' \
        'Do not dismiss a failing test as flaky' \
        'For simplification, compare net diff and remaining complexity'; do
        run grep -Fq "$contract" "$root"
        assert_success
    done
}

@test "verification is proportional and carries reusable evidence" {
    local root="$REAL_DOTFILES_DIR/AGENTS.md"
    local coder="$AGENTS_DIR/agent_definitions/coder.md"

    for contract in \
        'run focused checks for changed scope in foreground' \
        'The parent owns the integrated final full gates' \
        'Reuse successful gate evidence only when tested code, configuration, dependencies, and environment are unchanged' \
        'Carry the command, tree or revision, and result' \
        'Revalidate changed relevant inputs and failed or incomplete runs' \
        'Skip code test suites for read-only analysis and unchanged handoffs'; do
        run grep -Fq "$contract" "$coder"
        assert_success
    done
    run grep -Fq 'Docs-only edits still run relevant lint, deploy checks, and repository-specific gates' "$root"
    assert_success
}

@test "parent dispatches carry review mode and coder contract" {
    for contract in \
        'Review mode: severity-report' \
        'Review mode: taste-test' \
        'Done means' \
        'Scope fence'; do
        run grep -Fq "$contract" "$PREAMBLE"
        assert_success
    done
    run grep -Fq 'Do not reopen a completed review on unchanged scope without new concrete evidence' "$PREAMBLE"
    assert_success
}

@test "preamble keeps the safety rules that the tilth preamble no longer carries" {
    # tilth#492 limits its preamble to tool use, so these rules live only here.
    for rule in \
        'Never skip hooks or safety checks to make a command pass.' \
        'Do not guess URLs.' \
        'Do not write code that harms systems or people.'; do
        run grep -Fq "$rule" "$PREAMBLE"
        assert_success
    done
}
@test "coder reports exact gate results without treating skips as total failure" {
    local coder="$AGENTS_DIR/agent_definitions/coder.md"
    run grep -Fq 'Map the requested outcome to evidence; green tests do not prove goal completion' "$coder"
    assert_success
    run grep -Fq 'Report exact pass, fail, and skipped results' "$coder"
    assert_success
    run grep -Fq 'A skip does not invalidate unrelated passing tests' "$coder"
    assert_success
    run grep -Fq '"Tests pass" is false if any test was skipped' "$coder"
    assert_failure
}
