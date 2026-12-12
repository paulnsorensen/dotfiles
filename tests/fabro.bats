#!/usr/bin/env bats

load test_helper

setup() {
    FABRO="$(command -v fabro || true)"
    if [[ "$FABRO" == */mise/shims/* ]]; then
        FABRO="$(mise which fabro || true)"
    fi
    setup_test_env
    export FABRO_HOME="$HOME/.fabro"
    mkdir -p "$FABRO_HOME/workflows/mine"
    touch "$FABRO_HOME/workflows/mine/keep"
    chezmoi --source "$REAL_DOTFILES_DIR/chezmoi" apply --exclude=scripts "$FABRO_HOME/workflows"
}

teardown() {
    teardown_test_env
}

@test "chezmoi installs report-only workflows without replacing personal workflows" {
    [[ -e "$FABRO_HOME/workflows/mine/keep" ]]
    for source in "$REAL_DOTFILES_DIR/chezmoi/dot_fabro/workflows/"*; do
        installed="$FABRO_HOME/workflows/${source##*/}"
        for asset in workflow.toml review.prompt review.json; do
            cmp "$source/$asset" "$installed/$asset"
        done
        yq -p=toml -o=json -e '
            .workflow.graph == "workflow.fabro" and
            .run.run_branch.enabled == false and .run.run_branch.push == false and
            .run.pull_request.enabled == false
        ' "$installed/workflow.toml"
        jq -e '.type == "object" and .additionalProperties == false' "$installed/review.json"
    done
}

@test "rendered Fabro stages enforce branch coverage, citations and triage limits" {
    run python3 "$REAL_DOTFILES_DIR/tests/lib/test_fabro.py"
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}

@test "Fabro resolves and validates each installed workflow by name" {
    [[ -x "$FABRO" ]] || skip "Fabro CLI not installed"
    cd "$HOME"
    for workflow in sliced-bread-audit triage-sweep; do
        run "$FABRO" --no-upgrade-check validate "$workflow" --json
        [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
        [[ "$output" == *'"valid": true'* ]]
    done
}
