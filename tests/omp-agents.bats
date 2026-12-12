#!/usr/bin/env bats

DOTFILES_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
REGISTRY="$DOTFILES_DIR/agents/registry.yaml"
OMP_AGENTS="$DOTFILES_DIR/chezmoi/dot_omp/private_agent/agents"
OMP_CONFIG="$DOTFILES_DIR/chezmoi/.chezmoidata/omp.yaml"

canonical_agents() {
    yq -oy -r '.agents | keys | .[]' "$REGISTRY"
}

omp_agent_names() {
    local file
    for file in "$OMP_AGENTS"/*.md; do
        basename "${file%.md}"
    done | sort
}

all_omp_agents() {
    {
        canonical_agents
        printf '%s\n' cheese-reviewer
    } | sort
}

frontmatter() {
    yq --front-matter=extract -oy -r "$1" "$2"
}

body() {
    awk '
        NR == 1 && $0 == "---" { in_frontmatter = 1; next }
        in_frontmatter && $0 == "---" { in_frontmatter = 0; next }
        !in_frontmatter { print }
    ' "$1"
}

expected_omp_model() {
    case "$1" in
        gpt-6.3-astra) printf '%s\n' '@strong' ;;
        gpt-6.2-sol) printf '%s\n' '@balanced' ;;
        gpt-6-luna|gpt-5.4-mini) printf '%s\n' '@fast' ;;
        *) return 1 ;;
    esac
}

expected_omp_thinking() {
    case "$1" in
        reviewer) echo xhigh ;;
        judge) echo high ;;
        ghostbuster|researcher) echo high ;;
        generalist) echo xhigh ;;
        roquefort-wrecker|coder) echo xhigh ;;
        explorer) echo high ;;
        nih-scanner|taste-tester) echo medium ;;
        duckdb-expert|whey-drainer|worktree-content-digest|runner|formatter) echo low ;;
        *) return 1 ;;
    esac
}

@test "OMP defines exactly every canonical agent plus its native reviewer" {
    local expected actual
    expected="$(
        {
            canonical_agents
            printf '%s\n' cheese-reviewer
        } | sort
    )"
    actual="$(omp_agent_names)"

    [[ "$actual" == "$expected" ]]
}

@test "OMP canonical agents use valid native frontmatter and workload routes" {
    local name file codex_model expected_model actual_model expected_thinking actual_thinking description tools tool

    while IFS= read -r name; do
        file="$OMP_AGENTS/$name.md"
        [[ "$(frontmatter '.name' "$file")" == "$name" ]]

        description="$(frontmatter '.description' "$file")"
        [[ -n "$description" && "$description" != "null" ]]

        codex_model="$(yq -oy -r ".agents.\"$name\".models.codex" "$REGISTRY")"
        expected_model="$(expected_omp_model "$codex_model")"
        actual_model="$(frontmatter '.model' "$file")"
        [[ "$actual_model" == "$expected_model" ]]

        expected_thinking="$(expected_omp_thinking "$name")"
        actual_thinking="$(frontmatter '.thinkingLevel' "$file")"
        [[ "$actual_thinking" == "$expected_thinking" ]]

        tools="$(frontmatter '.tools' "$file")"
        [[ -n "$tools" && "$tools" != "null" ]]
        IFS=',' read -r -a tool_list <<< "$tools"
        for tool in "${tool_list[@]}"; do
            case "$tool" in
                read|grep|glob|bash|edit|write|ast_grep|ast_edit|lsp|web_search) ;;
                *) echo "$name exposes unsupported OMP tool: $tool" >&2; return 1 ;;
            esac
        done
    done < <(canonical_agents)
}

@test "OMP canonical agents preserve registry mutation and network boundaries" {
    local name file denied tools

    while IFS= read -r name; do
        file="$OMP_AGENTS/$name.md"
        tools=",$(frontmatter '.tools' "$file"),"
        denied="$(yq -oy -r ".agents.\"$name\".disallowedTools[]?" "$REGISTRY")"

        if grep -qx 'Edit' <<< "$denied"; then
            [[ "$tools" != *,edit,* && "$tools" != *,ast_edit,* ]]
        fi
        if grep -qx 'Write' <<< "$denied"; then
            [[ "$tools" != *,write,* ]]
        fi
        if grep -Eq '^(WebSearch|WebFetch)$' <<< "$denied"; then
            [[ "$tools" != *,web_search,* ]]
        fi
    done < <(canonical_agents)
}

@test "OMP agents expose native structural and symbol tools by role" {
    local name file tools prompt

    for name in cheese-reviewer coder explorer generalist ghostbuster nih-scanner researcher reviewer roquefort-wrecker; do
        file="$OMP_AGENTS/$name.md"
        tools=",$(frontmatter '.tools' "$file"),"
        prompt="$(body "$file")"
        [[ "$tools" == *,ast_grep,* ]]
        [[ "$tools" == *,lsp,* ]]
        [[ "$prompt" == *ast_grep* ]]
        [[ "$prompt" == *lsp* ]]
    done

    for name in coder generalist roquefort-wrecker; do
        tools=",$(frontmatter '.tools' "$OMP_AGENTS/$name.md"),"
        [[ "$tools" == *,ast_edit,* ]]
        [[ "$(body "$OMP_AGENTS/$name.md")" == *ast_edit* ]]
    done
}

@test "OMP read-only code agents declare read-only LSP actions" {
    local name file prompt

    for name in cheese-reviewer explorer ghostbuster nih-scanner researcher reviewer; do
        file="$OMP_AGENTS/$name.md"
        prompt="$(body "$file")"
        [[ "$prompt" == *"Use only read-only LSP actions."* ]]
    done
}

@test "OMP agents contain no foreign harness tool names" {
    local name file

    while IFS= read -r name; do
        file="$OMP_AGENTS/$name.md"
        if grep -Eiq 'tilth_|mcp__tilth|(^|[^[:alnum:]_])tilth([^[:alnum:]_]|$)|ToolSearch|AskUserQuestion|NotebookEdit|MultiEdit|TodoWrite|WebFetch' "$file"; then
            echo "$name still references a foreign harness tool" >&2
            return 1
        fi
    done < <(all_omp_agents)
}

@test "OMP reviewer defaults safely and stops on parent return requests" {
    local mode_contract prompt
    mode_contract="Use \`severity-report\` unless the dispatch explicitly selects \`taste-test\`"
    prompt="$(body "$OMP_AGENTS/reviewer.md")"

    [[ "$prompt" == *"$mode_contract"* ]]
    [[ "$prompt" == *"When the parent requests an immediate return, stop all tool use"* ]]
    [[ "$prompt" != *"If the mode is missing or invalid"* ]]
}

@test "OMP custom model tiers resolve to the intended OpenAI families" {
    [[ "$(yq -oy -r '.omp.config.modelRoles.strong' "$OMP_CONFIG")" == "openai-codex/gpt-6-astra" ]]
    [[ "$(yq -oy -r '.omp.config.modelRoles.balanced' "$OMP_CONFIG")" == "openai-codex/gpt-6-sol" ]]
    [[ "$(yq -oy -r '.omp.config.modelRoles.fast' "$OMP_CONFIG")" == "openai-codex/gpt-6-luna" ]]
    [[ "$(yq -oy -r '.omp.config.modelRoles.default' "$OMP_CONFIG")" == "@balanced:medium" ]]
    [[ "$(yq -oy -r '.omp.config.modelRoles.plan' "$OMP_CONFIG")" == "@strong:xhigh" ]]
    [[ "$(yq -oy -r '.omp.config.modelRoles.task' "$OMP_CONFIG")" == "@balanced" ]]
    [[ "$(yq -oy -r '.omp.config.modelRoles.slow' "$OMP_CONFIG")" == "openai-codex/gpt-6-astra:high" ]]
    [[ "$(frontmatter '.model' "$OMP_AGENTS/cheese-reviewer.md")" == "@strong" ]]
    [[ "$(frontmatter '.thinkingLevel' "$OMP_AGENTS/cheese-reviewer.md")" == "xhigh" ]]
}

@test "every OMP sub-agent compacts at the fixed OMP window" {
    # OMP runs GPT-6 models and keeps 150000. The Claude registry window is
    # per model (175000 for sonnet and opus, 150000 for haiku), so OMP does
    # not mirror it.
    local expected actual
    expected=$({ omp_agent_names; printf '%s\n' scout security-reviewer task sonic; } | sort | paste -sd, -)
    actual=$(yq -oy -r '.omp.config.task.agentCompactionThresholdOverrides | keys | .[]' "$OMP_CONFIG" | sort | paste -sd, -)
    [[ "$actual" == "$expected" ]] || { echo "override keys drifted: $actual != $expected" >&2; return 1; }
    [[ "$(yq -oy -r '[.omp.config.task.agentCompactionThresholdOverrides[]] | unique | .[]' "$OMP_CONFIG")" == "150000" ]]
}
