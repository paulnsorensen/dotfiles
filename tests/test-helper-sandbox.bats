#!/usr/bin/env bats
# Tests for the sandbox paths tests/test_helper.bash exports.
#
# WHY this matters: TEST_HOME is built from $TMPDIR, and macOS exports TMPDIR
# with a trailing slash. The resulting double slash survives in TEST_HOME but
# is collapsed by anything that normalizes a path (bash `cd` rewriting PWD,
# Python's os.path.abspath), so any test comparing normalized output against a
# raw "$TEST_HOME/..." literal failed on macOS and passed on CI. Two
# session-analytics tests sat red locally for exactly this reason.
#
# The tests that regressed only exercise this on macOS, so they cannot guard it
# on Linux CI. This file asserts the invariant directly, on every platform.

setup() {
    # Run every sweep against this test's fixtures only.
    export TMPDIR="$BATS_TEST_TMPDIR"
    export BATS_RUN_TMPDIR="$BATS_TEST_TMPDIR"
    load test_helper
}

@test "sandbox: TEST_HOME contains no doubled separator" {
    [[ "$TEST_HOME" != *//* ]] || {
        echo "TEST_HOME is not normalized: $TEST_HOME" >&2
        return 1
    }
}

@test "sandbox: TEST_HOME survives cd unchanged" {
    # The property the session-analytics resolvers depend on: a path built from
    # $TEST_HOME and the same path after normalization are byte-identical.
    setup_test_env
    local seen
    seen="$(cd "$TEST_HOME" && pwd)"
    [ "$seen" = "$TEST_HOME" ]
    teardown_test_env
}

@test "sandbox: a trailing-slash TMPDIR still yields a normalized TEST_HOME" {
    # Reproduce the macOS export shape on any platform.
    local computed
    computed="$(BATS_TEST_TMPDIR='' TMPDIR="/var/folders/ab/cd/T/" bash -c '
        source "'"$REAL_DOTFILES_DIR"'/tests/test_helper.bash" >/dev/null 2>&1
        printf "%s" "$TEST_HOME"
    ')"
    [[ "$computed" != *//* ]] || {
        echo "trailing-slash TMPDIR leaked a doubled separator: $computed" >&2
        return 1
    }
    [[ "$computed" == /var/folders/ab/cd/T/dotfiles-test-* ]] || {
        echo "unexpected TEST_HOME shape: $computed" >&2
        return 1
    }
}

@test "sandbox: a sweep cannot remove a live home when the owner PID is invisible" {
    setup_test_env
    touch "$TEST_HOME/live"
    # Simulate kill -0 in another PID namespace without requiring Linux.
    bash -e -c '
        source "$1"
        kill() { return 1; }
        _sweep_stale_test_homes
    ' bash "$BATS_TEST_DIRNAME/test_helper.bash"
    [ -f "$TEST_HOME/live" ]
    teardown_test_env
    [ ! -e "$TEST_HOME" ]
}

@test "sandbox: two owners with the same PID get separate homes" {
    setup_test_env
    local first="$TEST_HOME"
    touch "$first/live"
    (
        # Bash subshells keep the parent's $$.
        load test_helper
        setup_test_env
        [ "$TEST_HOME" != "$first" ]
        [ -d "$DOTFILES_STATE_DIR" ]
        teardown_test_env
        [ ! -e "$TEST_HOME" ]
    )
    [ -f "$first/live" ]
    teardown_test_env
}

@test "sandbox: teardown after a failed claim leaves the existing home alone" {
    mkdir "$TEST_HOME"
    touch "$TEST_HOME/live"
    if setup_test_env; then
        return 1
    fi
    teardown_test_env
    [ -f "$TEST_HOME/live" ]
}

@test "sandbox: cleanup reclaims abandoned homes but leaves unmarked siblings alone" {
    if (( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 401 )) || ! command -v flock >/dev/null; then
        skip "requires Bash 4.1 and flock"
    fi
    local abandoned legacy="$TMPDIR/dotfiles-test-99999999" unmarked="$TMPDIR/dotfiles-test-1.2.3"
    mkdir "$legacy" "$unmarked"
    abandoned="$(BATS_RUN_TMPDIR='' bash -e -c '
        source "$1"
        setup_test_env
        mkdir "$TEST_HOME/locked"
        touch "$TEST_HOME/locked/file"
        chmod 555 "$TEST_HOME/locked"
        printf "%s" "$TEST_HOME"
    ' bash "$BATS_TEST_DIRNAME/test_helper.bash")"
    [ -f "$abandoned/locked/file" ]
    setup_test_env
    [ ! -e "$abandoned" ]
    [ -d "$legacy" ]
    [ -d "$unmarked" ]
    teardown_test_env
}

@test "sandbox: without flock, use the Bats test directory and leave siblings alone" {
    local bin="$BATS_TEST_TMPDIR/bin" tool
    mkdir -p "$bin" "$TMPDIR/shared/dotfiles-test-99999999"
    for tool in bash dirname mkdir rm; do
        ln -s "$(command -v "$tool")" "$bin/$tool"
    done
    PATH="$bin" TMPDIR="$TMPDIR/shared" bash -e -c '
        source "$1"
        setup_test_env
        [[ ${TEST_HOME%/*} == "$BATS_TEST_TMPDIR" ]]
        teardown_test_env
        [[ ! -e $TEST_HOME ]]
    ' bash "$BATS_TEST_DIRNAME/test_helper.bash"
    [ -d "$TMPDIR/shared/dotfiles-test-99999999" ]
}
