#!/usr/bin/env bats
# Tests for bin/lib/tilth-nightly.sh — the binary-revision check of the tilth
# nightly installer. The end-to-end installer cases live in
# tests/chezmoi-wiring.bats ("tilth installer: binary revision").
#
# WHY these matter: each helper decides between "refresh", "keep with a
# warning", and "fail the sync". A wrong platform target, tag parse, or asset
# status turns a stale binary into a silent keep, or a network blip into a
# failed `dots sync`.

bats_require_minimum_version 1.5.0

DOTFILES_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"

setup() {
    source "$DOTFILES_DIR/bin/lib/tilth-nightly.sh"
    STUBS="$(mktemp -d "${TMPDIR:-/tmp}/tilthnightly.XXXXXX")"
    PATH="$STUBS:$PATH"
}

teardown() {
    [[ -n "${STUBS:-}" ]] || return 0
    rm -rf "$STUBS"
}

# stub <name> <body> — put an executable <name> with <body> first on PATH.
stub() {
    printf '#!/bin/bash\n%s\n' "$2" > "$STUBS/$1"
    chmod +x "$STUBS/$1"
}

# stub_uname <kernel> <machine>
stub_uname() {
    stub uname "case \"\$1\" in -s) echo $1 ;; -m) echo $2 ;; esac"
}

@test "platform target matches the install.js PLATFORM_MAP" {
    local row kernel machine expected
    for row in "Linux x86_64 x86_64-unknown-linux-musl" \
               "Linux aarch64 aarch64-unknown-linux-musl" \
               "Linux arm64 aarch64-unknown-linux-musl" \
               "Darwin x86_64 x86_64-apple-darwin" \
               "Darwin arm64 aarch64-apple-darwin"; do
        read -r kernel machine expected <<< "$row"
        stub_uname "$kernel" "$machine"
        run tilth_nightly_platform_target
        [ "$status" -eq 0 ]
        [ "$output" = "$expected" ]
    done
}

@test "platform target fails on an unsupported host" {
    stub_uname FreeBSD amd64
    run tilth_nightly_platform_target
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "binary revision reads the +sha suffix" {
    stub fake-tilth 'echo "tilth 0.0.0-experimental+bb20967"'
    run tilth_nightly_binary_revision "$STUBS/fake-tilth"
    [ "$output" = bb20967 ]
}

@test "binary revision is empty without a suffix or a binary" {
    stub fake-tilth 'echo "tilth 0.8.4"'
    run tilth_nightly_binary_revision "$STUBS/fake-tilth"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run tilth_nightly_binary_revision "$STUBS/missing-tilth"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "binary revision rejects output that is not the tilth version line" {
    stub fake-tilth 'echo "unrelated +bb20967 diagnostic"'
    run tilth_nightly_binary_revision "$STUBS/fake-tilth"
    [ -z "$output" ]
    stub fake-tilth 'echo "tilth 0.0.0-experimental+bb20967oops"'
    run tilth_nightly_binary_revision "$STUBS/fake-tilth"
    [ -z "$output" ]
    stub fake-tilth 'printf "tilth 0.0.0-experimental+bb20967\nextra\n"'
    run tilth_nightly_binary_revision "$STUBS/fake-tilth"
    [ -z "$output" ]
}

@test "binary works only when it runs --version" {
    run tilth_nightly_binary_works "$STUBS/missing-tilth"
    [ "$status" -ne 0 ]
    printf '#!/bin/bash\necho "tilth 0.8.4"\n' > "$STUBS/plain-file"
    run tilth_nightly_binary_works "$STUBS/plain-file"
    [ "$status" -ne 0 ]
    stub broken-tilth 'exit 1'
    run tilth_nightly_binary_works "$STUBS/broken-tilth"
    [ "$status" -ne 0 ]
    stub fake-tilth 'echo "tilth 0.8.4"'
    run tilth_nightly_binary_works "$STUBS/fake-tilth"
    [ "$status" -eq 0 ]
}

@test "release commit reads a lightweight nightly tag" {
    stub git 'printf "%s\trefs/tags/nightly\n" bb2096762fdcfb6ef63293683f7bae2feba660b0'
    run tilth_nightly_release_commit
    [ "$status" -eq 0 ]
    [ "$output" = bb2096762fdcfb6ef63293683f7bae2feba660b0 ]
}

@test "release commit requests and prefers the peeled commit of an annotated tag" {
    # Like git ls-remote: the peeled line appears only when its ref is asked for.
    # shellcheck disable=SC2016 # the stub body expands at stub run time
    stub git 'printf "%s\trefs/tags/nightly\n" 1111111111111111111111111111111111111111
for arg in "$@"; do
    [[ "$arg" != "refs/tags/nightly^{}" ]] || printf "%s\trefs/tags/nightly^{}\n" bb2096762fdcfb6ef63293683f7bae2feba660b0
done'
    run tilth_nightly_release_commit
    [ "$output" = bb2096762fdcfb6ef63293683f7bae2feba660b0 ]
}

@test "release commit returns 2 when only staging tags exist" {
    stub git 'printf "%s\trefs/tags/nightly-staging-1-1\n" bb2096762fdcfb6ef63293683f7bae2feba660b0'
    run tilth_nightly_release_commit
    [ "$status" -eq 2 ]
    [ -z "$output" ]
}

@test "release commit returns 1 when git cannot reach the remote" {
    stub git 'exit 128'
    run tilth_nightly_release_commit
    [ "$status" -eq 1 ]
}

@test "archive check: 302 present, 404 absent, no answer unreachable" {
    stub curl 'printf 302'
    run tilth_nightly_release_has_archive x86_64-unknown-linux-musl
    [ "$status" -eq 0 ]
    stub curl 'printf 404'
    run tilth_nightly_release_has_archive x86_64-unknown-linux-musl
    [ "$status" -eq 1 ]
    stub curl 'printf 000; exit 6'
    run tilth_nightly_release_has_archive x86_64-unknown-linux-musl
    [ "$status" -eq 2 ]
}

@test "archive check needs the checksum sidecar as well" {
    # shellcheck disable=SC2016 # the stub body expands at stub run time
    stub curl 'case "${@: -1}" in *.sha256) printf 404 ;; *) printf 302 ;; esac'
    run tilth_nightly_release_has_archive x86_64-unknown-linux-musl
    [ "$status" -eq 1 ]
}

@test "sync warns and keeps the binary on an unsupported host" {
    stub_uname FreeBSD amd64
    stub git 'printf "%s\trefs/tags/nightly\n" bb2096762fdcfb6ef63293683f7bae2feba660b0'
    stub node 'echo "node must not run" >&2; exit 99'
    mkdir -p "$STUBS/pkg/bin"
    printf '#!/bin/bash\necho "tilth 0.0.0-experimental+e569815"\n' > "$STUBS/pkg/bin/tilth"
    chmod +x "$STUBS/pkg/bin/tilth"
    run tilth_nightly_sync_binary "$STUBS/pkg"
    [ "$status" -eq 0 ]
    [[ "$output" == *"tilth nightly has no build for FreeBSD amd64 — keeping binary e569815"* ]]
}

@test "sync warns and keeps the binary when the archive check is unreachable" {
    stub_uname Linux x86_64
    stub git 'printf "%s\trefs/tags/nightly\n" bb2096762fdcfb6ef63293683f7bae2feba660b0'
    stub curl 'printf 000; exit 6'
    stub node 'echo "node must not run" >&2; exit 99'
    mkdir -p "$STUBS/pkg/bin"
    printf '#!/bin/bash\necho "tilth 0.0.0-experimental+e569815"\n' > "$STUBS/pkg/bin/tilth"
    chmod +x "$STUBS/pkg/bin/tilth"
    run tilth_nightly_sync_binary "$STUBS/pkg"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not reach the tilth nightly release assets (offline?) — keeping binary e569815"* ]]
}

@test "check skips with a warning when npm has no global root" {
    stub npm 'exit 1'
    run tilth_nightly_check_installed @paulnsorensen/tilth-nightly
    [ "$status" -eq 0 ]
    [[ "$output" == *"not found under the npm global root — skipping the binary revision check"* ]]
}

@test "check skips with a warning when the package is not installed" {
    stub npm "echo $STUBS/root"
    run tilth_nightly_check_installed @paulnsorensen/tilth-nightly
    [ "$status" -eq 0 ]
    [[ "$output" == *"not found under the npm global root"* ]]
}

@test "check runs the binary sync on the installed package" {
    mkdir -p "$STUBS/root/@paulnsorensen/tilth-nightly/bin"
    stub npm "echo $STUBS/root"
    stub git 'exit 128'
    run tilth_nightly_check_installed @paulnsorensen/tilth-nightly
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not read the tilth nightly tag (offline?) — keeping binary unknown"* ]]
}

@test "check fails when no working binary remains after a refresh" {
    mkdir -p "$STUBS/root/@paulnsorensen/tilth-nightly/bin"
    stub npm "echo $STUBS/root"
    stub_uname Linux x86_64
    stub git 'printf "%s\trefs/tags/nightly\n" bb2096762fdcfb6ef63293683f7bae2feba660b0'
    stub curl 'printf 302'
    stub node 'exit 1'
    run tilth_nightly_check_installed @paulnsorensen/tilth-nightly
    [ "$status" -eq 1 ]
    [[ "$output" == *"no working tilth binary remains"* ]]
}
