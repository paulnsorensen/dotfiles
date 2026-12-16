#!/usr/bin/env bats

qrun_queue_tests() {
    # Resolve mise before the suite switches to disposable home directories.
    local just_bin
    just_bin=$(command -v just)
    if [[ "$just_bin" == */mise/shims/just ]]; then
        just_bin=$(mise which just)
    fi
    JUST_BIN="$just_bin" python3 "$BATS_TEST_DIRNAME/lib/test_qrun.py" -v "$@"
}

@test "qrun and qjust share bounded foreground slots across repositories" {
    qrun_queue_tests QueueTest
}

@test "qrun keeps its lock under a Codex writable root" {
    # The process test checks this path with controlled resource readings.
    qrun_queue_tests QueueTest.test_lock_path
    dir='.cache/codex-tmp' yq -e \
        '.codex.config.sandbox_workspace_write.writable_roots[] | select(. == "~/" + strenv(dir))' \
        "$BATS_TEST_DIRNAME/../chezmoi/.chezmoidata/codex.yaml" >/dev/null
}

@test "the macOS queue test pins the dotfiles Just version" {
    local root="$BATS_TEST_DIRNAME/.." workflow mise pinned
    workflow="$root/.github/workflows/qrun-macos.yml"
    mise=$(yq -p=toml -r '.tools."aqua:casey/just"' "$root/chezmoi/dot_config/mise/config.toml")
    pinned=$(yq -r '.jobs["qrun-macos"].steps[] | select(.uses == "extractions/setup-just@*") | .with["just-version"]' "$workflow")
    [ -n "$mise" ] && [ "$pinned" = "$mise" ]
    # Renovate bumps both pins in one group.
    grep -B1 'just-version:' "$workflow" | grep -qF '# renovate: datasource=github-releases depName=casey/just'
    grep -qF '"matchDepNames": ["aqua:casey/just", "casey/just"]' "$root/renovate.json5"
}
