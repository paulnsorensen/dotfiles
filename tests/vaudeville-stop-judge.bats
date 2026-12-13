#!/usr/bin/env bats
# Tests for the dotfiles-only shadow Stop checks: the chezmoi gate, the
# ~/.vaudeville/config project entry, the three project rules, and their
# cleanup. Each test applies a copy of the real source to the sandbox home.

load test_helper

setup() {
    setup_test_env
    unset VAUDEVILLE
    command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
}

teardown() { teardown_test_env; }

# These helpers run in command substitutions, where Bash clears errexit.
# Each I/O step returns nonzero so a broken fixture fails the test.
vaudeville_source() {
    local source_dir="$TEST_HOME/vaudeville-source" entry
    mkdir -p "$source_dir" || return 1
    for entry in dot_vaudeville .chezmoiignore .chezmoitemplates Dev; do
        cp -R "$REAL_DOTFILES_DIR/chezmoi/$entry" "$source_dir/" || return 1
    done
    echo "$source_dir"
}

# vaudeville_config SOURCE_DIR [DATA_LINES]: write the sandbox chezmoi config.
vaudeville_config() {
    local source_dir="$1" data="${2:-}"
    mkdir -p "$HOME/.config/chezmoi" || return 1
    printf 'sourceDir = "%s"\n\n[data]\n%s\n' "$source_dir" "$data" \
        > "$HOME/.config/chezmoi/chezmoi.toml" || return 1
}

# vaudeville_apply SOURCE_DIR [PLUGIN_PATH]: apply with the opt-in set or unset.
vaudeville_apply() {
    local source_dir="$1" plugin="${2:-}"
    vaudeville_config "$source_dir" "${plugin:+dotfilesStopJudgePlugin = \"$plugin\"}" || return 1
    chezmoi --source "$source_dir" apply --force
}

vaudeville_project() {
    mkdir -p "$HOME/Dev/dotfiles/.git"
}

vaudeville_plugin() {
    local plugin="$TEST_HOME/installed-vaudeville"
    mkdir -p "$plugin/vaudeville/server/hook" || return 1
    : > "$plugin/vaudeville/server/hook/stop_judge.py" || return 1
    echo "$plugin"
}

vaudeville_expected_default() {
    cat > "$TEST_HOME/expected-config" <<'EOF'
default_model: typesafe:jev-1.13
providers:
  typesafe:
    base_url: https://openrouter.ai/api
    key_file_env: VAUDEVILLE_API_KEY_FILE
  openrouter:
    key_file_env: VAUDEVILLE_API_KEY_FILE
EOF
}

# Assert that cleanup removed the project approval and all four owned outputs.
vaudeville_assert_cleaned() {
    local project="$HOME/Dev/dotfiles/.vaudeville" owned
    vaudeville_expected_default
    diff -u "$TEST_HOME/expected-config" "$HOME/.vaudeville/config" || return 1
    for owned in dotfiles-stop-judge.receipt rules/stop-deferred-work.yaml \
        rules/stop-missed-instruction.yaml rules/stop-recoverable-blocker.yaml; do
        if [[ -e "$project/$owned" ]]; then
            echo "owned output remains after cleanup: $owned" >&2
            return 1
        fi
    done
}

@test "Vaudeville default config renders unchanged and leaves no project tree" {
    local source_dir
    source_dir=$(vaudeville_source)
    vaudeville_expected_default
    run vaudeville_apply "$source_dir"
    [ "$status" -eq 0 ]
    run diff -u "$TEST_HOME/expected-config" "$HOME/.vaudeville/config"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/Dev" ]
}

@test "Vaudeville shadow without project approval deploys no Stop rules" {
    local source_dir plugin rules
    source_dir=$(vaudeville_source)
    plugin=$(vaudeville_plugin)
    vaudeville_project
    export VAUDEVILLE=true
    rules="$HOME/Dev/dotfiles/.vaudeville/rules"
    mkdir -p "$rules"
    printf 'name: unrelated\n' > "$rules/unrelated.yaml"
    run vaudeville_apply "$source_dir"
    [ "$status" -eq 0 ]
    vaudeville_assert_cleaned
    [ "$(cat "$rules/unrelated.yaml")" = "name: unrelated" ]
    [ ! -e "$HOME/.vaudeville/rules" ]
}

@test "Vaudeville shadow requires the installed feature and canonical Git root" {
    local source_dir plugin
    source_dir=$(vaudeville_source)
    plugin=$(vaudeville_plugin)
    vaudeville_expected_default
    export VAUDEVILLE=true
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/Dev" ]
    vaudeville_project
    rm "$plugin/vaudeville/server/hook/stop_judge.py"
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/Dev/dotfiles/.vaudeville" ]
    run diff -u "$TEST_HOME/expected-config" "$HOME/.vaudeville/config"
    [ "$status" -eq 0 ]
}

@test "Vaudeville shadow rejects a relative installed plugin path" {
    local source_dir plugin
    source_dir=$(vaudeville_source)
    plugin=$(vaudeville_plugin)
    vaudeville_project
    vaudeville_expected_default
    export VAUDEVILLE=true
    run vaudeville_apply "$source_dir" "installed-vaudeville"
    [ "$status" -eq 0 ]
    run diff -u "$TEST_HOME/expected-config" "$HOME/.vaudeville/config"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/Dev/dotfiles/.vaudeville" ]
}

@test "Vaudeville shadow stays off for a non-string plugin value" {
    local source_dir
    source_dir=$(vaudeville_source)
    vaudeville_project
    vaudeville_expected_default
    export VAUDEVILLE=true
    # A wrong type must leave the gate off. It must not fail every apply.
    vaudeville_config "$source_dir" 'dotfilesStopJudgePlugin = true'
    run chezmoi --source "$source_dir" apply --force
    [ "$status" -eq 0 ]
    run diff -u "$TEST_HOME/expected-config" "$HOME/.vaudeville/config"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/Dev/dotfiles/.vaudeville" ]
}

@test "Vaudeville shadow deploys only three approved project rules" {
    local source_dir plugin rules
    source_dir=$(vaudeville_source)
    plugin=$(vaudeville_plugin)
    vaudeville_expected_default
    export VAUDEVILLE=true
    vaudeville_project
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    run python3 -c 'import pathlib,sys; s=pathlib.Path(sys.argv[1]).read_text(); p=sys.argv[2]; expected=f"stop_judge:\n  projects:\n    - root: {p}\n      route: openrouter_jev\n      tier: shadow\n      provider:\n        key_file_env: VAUDEVILLE_API_KEY_FILE\n      batch_rules:\n        - stop-deferred-work\n        - stop-missed-instruction\n        - stop-recoverable-blocker\n"; assert s==pathlib.Path(sys.argv[3]).read_text()+expected, (s, expected)' "$HOME/.vaudeville/config" "$HOME/Dev/dotfiles" "$TEST_HOME/expected-config"
    [ "$status" -eq 0 ]
    rules="$HOME/Dev/dotfiles/.vaudeville/rules"
    [ -e "$HOME/Dev/dotfiles/.vaudeville/dotfiles-stop-judge.receipt" ]
    [ ! -e "$HOME/.vaudeville/rules" ]
    run python3 -c 'import pathlib,sys; p=pathlib.Path(sys.argv[1]); names={"stop-deferred-work","stop-missed-instruction","stop-recoverable-blocker"}; fs=list(p.iterdir()); assert {x.stem for x in fs}==names; text=[x.read_text() for x in fs]; assert all("type: decide\nevent: Stop\nmodel: typesafe:jev-1.14.0\n" in s and "tier: shadow\n" in s and "test_cases:" not in s and "action: block\n" in s for s in text)' "$rules"
    [ "$status" -eq 0 ]
}

@test "Vaudeville shadow opt-out removes owned rules and keeps unrelated guards" {
    local source_dir plugin rules
    source_dir=$(vaudeville_source)
    plugin=$(vaudeville_plugin)
    export VAUDEVILLE=true
    vaudeville_project
    rules="$HOME/Dev/dotfiles/.vaudeville/rules"
    mkdir -p "$rules"
    printf 'name: unrelated\n' > "$rules/unrelated.yaml"
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    [ -e "$rules/stop-deferred-work.yaml" ]
    run vaudeville_apply "$source_dir"
    [ "$status" -eq 0 ]
    vaudeville_assert_cleaned
    [ "$(cat "$rules/unrelated.yaml")" = "name: unrelated" ]
}

@test "Vaudeville shadow opt-out completes after an apply that removed only the receipt" {
    local source_dir plugin rules
    source_dir=$(vaudeville_source)
    plugin=$(vaudeville_plugin)
    export VAUDEVILLE=true
    vaudeville_project
    rules="$HOME/Dev/dotfiles/.vaudeville/rules"
    mkdir -p "$rules"
    printf 'name: unrelated\n' > "$rules/unrelated.yaml"
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    [ -e "$rules/stop-deferred-work.yaml" ]
    # Chezmoi removes the receipt before the rules. Model an opt-out apply
    # that stopped between those removals: the rules must not stay deployed.
    rm "$HOME/Dev/dotfiles/.vaudeville/dotfiles-stop-judge.receipt"
    run vaudeville_apply "$source_dir"
    [ "$status" -eq 0 ]
    vaudeville_assert_cleaned
    [ "$(cat "$rules/unrelated.yaml")" = "name: unrelated" ]
}

@test "Vaudeville shadow feature loss removes owned rules" {
    local source_dir plugin rules
    source_dir=$(vaudeville_source)
    plugin=$(vaudeville_plugin)
    export VAUDEVILLE=true
    vaudeville_project
    rules="$HOME/Dev/dotfiles/.vaudeville/rules"
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    [ -e "$rules/stop-deferred-work.yaml" ]
    rm "$plugin/vaudeville/server/hook/stop_judge.py"
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    vaudeville_assert_cleaned
}

@test "Vaudeville shadow gate loss removes owned rules" {
    local source_dir plugin rules
    source_dir=$(vaudeville_source)
    plugin=$(vaudeville_plugin)
    vaudeville_project
    rules="$HOME/Dev/dotfiles/.vaudeville/rules"
    export VAUDEVILLE=true
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    [ -e "$rules/stop-deferred-work.yaml" ]
    VAUDEVILLE=false
    run vaudeville_apply "$source_dir" "$plugin"
    [ "$status" -eq 0 ]
    vaudeville_assert_cleaned
}

@test ".chezmoiignore names every owned Stop-check output" {
    local ignore="$REAL_DOTFILES_DIR/chezmoi/.chezmoiignore"
    local tree="$REAL_DOTFILES_DIR/chezmoi/Dev/dotfiles/dot_vaudeville" tmpl name count=0
    # An output that the ignore condition does not name can stay deployed
    # after an opt-out apply that stops midway.
    while IFS= read -r tmpl; do
        name="${tmpl#"$tree"/}"
        name="${name%.tmpl}"
        if ! grep -qF "\"$name\"" "$ignore"; then
            echo "owned output missing from .chezmoiignore: $name" >&2
            return 1
        fi
        count=$((count + 1))
    done < <(find "$tree" -type f -name '*.tmpl' | sort)
    [ "$count" -gt 0 ]
}

@test ".chezmoi.toml.tmpl carries dotfilesStopJudgePlugin through a config rebuild" {
    local source_dir="$REAL_DOTFILES_DIR/chezmoi" data
    data=$'email = "test@example.com"\nlocalLLM = false'
    # Unset key: the rebuilt config must not gain the opt-in.
    vaudeville_config "$source_dir" "$data"
    run chezmoi --source "$source_dir" execute-template --init \
        < "$source_dir/.chezmoi.toml.tmpl"
    [ "$status" -eq 0 ]
    [[ "$output" != *dotfilesStopJudgePlugin* ]]
    # Set key: the rebuilt config keeps the same quoted path.
    vaudeville_config "$source_dir" "$data"$'\ndotfilesStopJudgePlugin = "/opt/vaudeville plugin"'
    run chezmoi --source "$source_dir" execute-template --init \
        < "$source_dir/.chezmoi.toml.tmpl"
    [ "$status" -eq 0 ]
    grep -qxF 'dotfilesStopJudgePlugin = "/opt/vaudeville plugin"' <<<"$output"
}
