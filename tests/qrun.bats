#!/usr/bin/env bats

@test "qrun and qjust share bounded foreground slots across repositories" {
    # Resolve mise before the suite switches to disposable home directories.
    local just_bin
    just_bin=$(command -v just)
    if [[ "$just_bin" == */mise/shims/just ]]; then
        just_bin=$(mise which just)
    fi
    JUST_BIN="$just_bin" python3 "$BATS_TEST_DIRNAME/lib/test_qrun.py" -v
}

@test "qrun keeps its lock under a Codex writable root" {
    # chezmoi/.chezmoidata/codex.yaml owns the directory. Codex agents can
    # take the lock only while it stays in sandbox_workspace_write.writable_roots.
    local root="$BATS_TEST_DIRNAME/.." home lock
    home=$(mktemp -d "$BATS_TEST_TMPDIR/home.XXXXXX")
    env -u QRUN_ACTIVE HOME="$home" "$root/bin/qrun" true
    lock=$(cd "$home" && find . -name qrun.lock)
    [ -n "$lock" ]
    lock=${lock#./}
    # writable_roots spells the home directory as a literal ~.
    dir=${lock%/qrun.lock} yq -e \
        '.codex.config.sandbox_workspace_write.writable_roots[] | select(. == "~/" + strenv(dir))' \
        "$root/chezmoi/.chezmoidata/codex.yaml" >/dev/null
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
