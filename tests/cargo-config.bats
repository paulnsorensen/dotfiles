#!/usr/bin/env bats

setup() {
    sync_script="$BATS_TEST_DIRNAME/../cargo/.sync"
    fixture="$BATS_TEST_TMPDIR"
    cargo_home="$fixture/home/.cargo"
    config="$cargo_home/config.toml"
    mkdir -p "$cargo_home" "$fixture/bin" "$fixture/cache" "$fixture/config" "$fixture/data"
    # shellcheck disable=SC2016
    printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$TEST_HOST_OS"' > "$fixture/bin/uname"
    chmod +x "$fixture/bin/uname"
}

sync_for() {
    env -i HOME="$fixture/home" CARGO_HOME="$cargo_home" \
        XDG_CACHE_HOME="$fixture/cache" XDG_CONFIG_HOME="$fixture/config" \
        XDG_DATA_HOME="$fixture/data" TMPDIR="$fixture" \
        PATH="$fixture/bin:/usr/bin:/bin" TEST_HOST_OS="$1" /bin/bash "$sync_script"
}

build_policy() {
    awk '
        /^\[/ { build = ($0 == "[build]") }
        build && /^(incremental|jobs|rustc-wrapper) = / { print }
    ' "$config" | sort
}

@test "cargo sync: Linux disables incremental builds and limits jobs to six" {
    run sync_for Linux
    [ "$status" -eq 0 ]
    run build_policy
    [ "$output" = $'incremental = false\njobs = 6\nrustc-wrapper = "sccache"' ]
}

@test "cargo sync: macOS disables incremental builds without setting jobs" {
    run sync_for Darwin
    [ "$status" -eq 0 ]
    run build_policy
    [ "$output" = $'incremental = false\nrustc-wrapper = "sccache"' ]
}

@test "cargo sync: repeated deployment preserves the original config backup" {
    printf '%s\n' '# original Cargo config' > "$config"
    sync_for Linux
    sync_for Linux
    [ "$(< "$config.bak")" = '# original Cargo config' ]
    run build_policy
    [ "$output" = $'incremental = false\njobs = 6\nrustc-wrapper = "sccache"' ]
}

@test "cargo sync: existing backups prevent replacing an unmanaged config" {
    printf '%s\n' '# current Cargo config' > "$config"
    printf '%s\n' '# previous Cargo config' > "$config.bak"

    run sync_for Linux
    [ "$status" -ne 0 ]
    [ "$(< "$config")" = '# current Cargo config' ]
    [ "$(< "$config.bak")" = '# previous Cargo config' ]
}

@test "cargo sync: Linux migrates a former repo symlink without writing through it" {
    mkdir -p "$fixture/old-clone/cargo"
    old_source="$fixture/old-clone/cargo/config.toml"
    printf '%s\n' '# old dotfiles Cargo config' > "$old_source"
    ln -s "$old_source" "$config"

    sync_for Linux
    [ "$(< "$old_source")" = '# old dotfiles Cargo config' ]
    run build_policy
    [ "$output" = $'incremental = false\njobs = 6\nrustc-wrapper = "sccache"' ]
}
