#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
    export HOME="$BATS_TEST_TMPDIR/home with spaces"
    export MISE_DATA_DIR="$HOME/.local/share/mise"
    export MISE_CONFIG_DIR="$HOME/.config/mise"
    local stale="$BATS_TEST_TMPDIR/old"
    pin="$MISE_DATA_DIR/installs/aqua-astral-sh-uv/1.2.3"
    mkdir -p "$pin/.mise-bins" "$pin/uv-test" "$MISE_CONFIG_DIR" "$stale"
    printf '%s\n' '[tools]' '"aqua:astral-sh/uv" = "1.2.3"' > "$MISE_CONFIG_DIR/config.toml"
    for cmd in uv uvx; do
        ln -s "$BATS_TEST_TMPDIR/old/$cmd" "$pin/.mise-bins/$cmd"
        printf '#!/bin/sh\nexit 99\n' > "$stale/$cmd"
        chmod +x "$stale/$cmd"
    done
    export PATH="$stale:$PATH"
    source "$BATS_TEST_DIRNAME/../bin/lib/managed-uv.sh"
}

@test "uv and uvx resolve the deployed pin before changing HOME, not PATH or a project pin" {
    cd "$BATS_TEST_TMPDIR"
    printf '%s\n' '[tools]' '"aqua:astral-sh/uv" = "9.9.9"' > mise.toml
    local cmd
    for cmd in uv uvx; do
        printf '#!/bin/sh\nexit 0\n' > "$pin/uv-test/$cmd"
        chmod +x "$pin/uv-test/$cmd"
        ln -sf "../uv-test/$cmd" "$pin/.mise-bins/$cmd"
        run managed_uv_binary "$cmd"
        [ "$status" -eq 0 ]
        [ "$output" = "$(realpath "$pin/uv-test/$cmd")" ]
    done
}

@test "a managed host never runs an escaping symlink, a missing pin or an imprecise version" {
    run managed_uv_binary uv
    [ "$status" -eq 1 ]
    [[ "$output" == *"1.2.3"* ]]
    printf '%s\n' '[tools]' '"aqua:astral-sh/uv" = "1.2.4"' > "$MISE_CONFIG_DIR/config.toml"
    run managed_uv_binary uvx --allow-unmanaged
    [ "$status" -eq 1 ]
    [[ "$output" == *"1.2.4"* ]]
    printf '%s\n' '[tools]' '"aqua:astral-sh/uv" = "latest"' > "$MISE_CONFIG_DIR/config.toml"
    run managed_uv_binary uv
    [ "$status" -eq 1 ]
}

@test "only an unmanaged test host may use setup-uv without a mise config" {
    export MISE_CONFIG_DIR="$HOME/absent"
    run ! managed_uv_binary uv
    [[ "$status" == 1 || "$status" == 127 ]]
    run managed_uv_binary uvx --allow-unmanaged
    [ "$status" -eq 0 ]
    [ "$output" = "$BATS_TEST_TMPDIR/old/uvx" ]
}

@test "a symlinked installation tree cannot redirect the managed binary" {
    printf '#!/bin/sh\nexit 0\n' > "$pin/uv-test/uv"
    chmod +x "$pin/uv-test/uv"
    ln -sf ../uv-test/uv "$pin/.mise-bins/uv"
    mv "$MISE_DATA_DIR/installs" "$HOME/elsewhere"
    ln -s "$HOME/elsewhere" "$MISE_DATA_DIR/installs"
    run managed_uv_binary uv
    [ "$status" -eq 1 ]
}
