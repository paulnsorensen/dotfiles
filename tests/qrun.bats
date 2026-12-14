#!/usr/bin/env bats

@test "qrun and qjust share one foreground slot across repositories" {
    # Resolve mise before the suite switches to disposable home directories.
    local just_bin
    just_bin=$(command -v just)
    if [[ "$just_bin" == */mise/shims/just ]]; then
        just_bin=$(mise which just)
    fi
    JUST_BIN="$just_bin" python3 "$BATS_TEST_DIRNAME/lib/test_qrun.py" -v
}
