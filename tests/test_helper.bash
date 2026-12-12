#!/usr/bin/env bash
# Test helper functions for bats tests

# Get the actual dotfiles directory (where the tests are)
REAL_DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REAL_DOTFILES_DIR
export PATH="$REAL_DOTFILES_DIR/bin:$PATH"

# Tests derive paths from TEST_HOME while loading, before setup. Pick a name
# now, but claim it with mkdir only in setup. PID namespaces can repeat $$.
_tmp_base="${TMPDIR:-/tmp}"
_test_home_locks=false
if (( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 401 )) && command -v flock >/dev/null; then
    _test_home_locks=true
else
    # Without descriptor locks, leave interrupted tests to Bats' own cleanup.
    _tmp_base="${BATS_TEST_TMPDIR:-$_tmp_base}"
fi
# macOS supplies a trailing slash. Keep the path identical to cd/pwd output.
while [[ "$_tmp_base" == */ ]]; do _tmp_base="${_tmp_base%/}"; done
export TEST_HOME="$_tmp_base/dotfiles-test-$$.$RANDOM.$RANDOM"
unset _tmp_base _owned_test_home _test_home_fd

# Override DOTFILES_DIR for tests to point to the real location
export DOTFILES_DIR="$REAL_DOTFILES_DIR"
export DOTFILES_STATE_DIR="$TEST_HOME/.local/state/dotfiles"

# Colors for test output
export RED='\033[0;31m'
export GREEN='\033[0;32m'
export YELLOW='\033[1;33m'
export BLUE='\033[0;34m'
export NC='\033[0m'

_remove_test_home() {
    # Go caches can contain read-only directories. Retry only on failure.
    if [[ -d "$1" && ! -L "$1" ]] && ! rm -rf "$1" 2>/dev/null; then
        chmod -R u+w "$1" 2>/dev/null || true
        rm -rf "$1"
    fi
}

_sweep_stale_test_homes() {
    [[ $_test_home_locks == true ]] || return 0
    local dir marker
    for marker in "${TEST_HOME%/*}"/dotfiles-test-*.*.*/.dotfiles-test-home; do
        dir="${marker%/*}"
        [[ -O "$dir" && ! -L "$dir" && ! -L "$marker" ]] || continue
        # A failed kill -0 can mean the PID is hidden. Hold the directory
        # lock through removal and check the marker again under the lock.
        (
            exec 9<"$dir" || exit 1
            flock -n 9 && [[ -f "$marker" ]] && _remove_test_home "$dir"
        ) 2>/dev/null || true
    done
}

setup_test_env() {
    mkdir -m 700 "$TEST_HOME" || return 1
    _owned_test_home="$TEST_HOME"
    if [[ $_test_home_locks == true ]]; then
        # Other runs must not see the marker until we hold the lock.
        exec {_test_home_fd}<"$TEST_HOME"
        if flock -n "$_test_home_fd"; then
            : > "$TEST_HOME/.dotfiles-test-home"
        fi
        # Scan once per suite, not once per parallel test.
        if [[ -z ${BATS_RUN_TMPDIR:-} ]] || mkdir "$BATS_RUN_TMPDIR/.test-homes-swept" 2>/dev/null; then
            _sweep_stale_test_homes
        fi
    fi
    mkdir -p "$DOTFILES_STATE_DIR"

    # A mise shim fails once HOME and MISE_DATA_DIR move, so pin the real binary first.
    local cz_shim cz_real
    cz_shim="$(command -v chezmoi 2>/dev/null || true)"
    if [[ "$cz_shim" == */mise/shims/* ]] \
        && cz_real="$("$(readlink -f "$cz_shim")" which chezmoi 2>/dev/null)" && [[ -x "$cz_real" ]]; then
        mkdir -p "$TEST_HOME/.test-bin"
        ln -sf "$cz_real" "$TEST_HOME/.test-bin/chezmoi"
        export PATH="$TEST_HOME/.test-bin:$PATH"
    fi

    # Backup original HOME
    export ORIGINAL_HOME="$HOME"
    export HOME="$TEST_HOME"

    # Pin XDG_* under the sandbox. CI runners (notably ubuntu-latest) preset
    # XDG_CONFIG_HOME etc. to paths outside $HOME, which makes chezmoi look
    # for its config in the wrong place when tests write ~/.config/chezmoi/
    # under $TEST_HOME. Save the originals so teardown can restore them.
    export ORIGINAL_XDG_CONFIG_HOME="${XDG_CONFIG_HOME-__unset__}"
    export ORIGINAL_XDG_DATA_HOME="${XDG_DATA_HOME-__unset__}"
    export ORIGINAL_XDG_CACHE_HOME="${XDG_CACHE_HOME-__unset__}"
    unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME

    # Unset DOTFILES_HARNESS so the bridge falls back to its claude default
    # instead of a value inherited from the caller's shell.
    unset DOTFILES_HARNESS

    # Pin mise's config/data/cache dirs under the sandbox. mise discovers
    # its config by climbing cwd, not via $HOME, so an unset MISE_CONFIG_DIR
    # lets it find the real ~/.config/mise/config.toml and leak cache files
    # (mise/aqua-*/**/bin_paths-*.msgpack.z) into the repo root.
    export MISE_CONFIG_DIR="$TEST_HOME/.config/mise"
    export MISE_DATA_DIR="$TEST_HOME/.local/share/mise"
    export MISE_CACHE_DIR="$TEST_HOME/.cache/mise"
}

# Teardown test environment
teardown_test_env() {
    [[ -n ${_owned_test_home:-} ]] || return 0
    # Restore original HOME
    export HOME="$ORIGINAL_HOME"

    # Restore XDG_* (sentinel means it was unset on entry)
    [[ "$ORIGINAL_XDG_CONFIG_HOME" != "__unset__" ]] && export XDG_CONFIG_HOME="$ORIGINAL_XDG_CONFIG_HOME"
    [[ "$ORIGINAL_XDG_DATA_HOME"   != "__unset__" ]] && export XDG_DATA_HOME="$ORIGINAL_XDG_DATA_HOME"
    [[ "$ORIGINAL_XDG_CACHE_HOME"  != "__unset__" ]] && export XDG_CACHE_HOME="$ORIGINAL_XDG_CACHE_HOME"

    _remove_test_home "$_owned_test_home"
    if [[ -n ${_test_home_fd:-} ]]; then
        exec {_test_home_fd}<&-
    fi
    unset _owned_test_home _test_home_fd
}

# Create a mock git repository
create_mock_repo() {
    local dir="${1:-$TEST_HOME/mock-dotfiles}"
    mkdir -p "$dir"
    (
        cd "$dir" || return
        git init --quiet
        git config user.email "test@example.com"
        git config user.name "Test User"
        echo "test" > test.txt
        git add test.txt
        git commit -m "Initial commit" --quiet
    )
}

# Read the pinned oh-my-pi version from packages/sync.sh, the single
# source of truth for the native installer pin. Returns the "v"-prefixed
# tag, e.g. "v18.1.2".
omp_pin_version() {
    sed -n 's/^OMP_PIN="\([^"]*\)"/\1/p' "$REAL_DOTFILES_DIR/packages/sync.sh"
}

# Assert file exists
assert_file_exists() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        echo "File does not exist: $file" >&2
        return 1
    fi
}

# Assert directory exists
assert_dir_exists() {
    local dir="$1"
    if [[ ! -d "$dir" ]]; then
        echo "Directory does not exist: $dir" >&2
        return 1
    fi
}

# Assert symlink exists and points to target
assert_symlink() {
    local link="$1"
    local target="$2"

    if [[ ! -L "$link" ]]; then
        echo "Not a symlink: $link" >&2
        return 1
    fi

    local actual_target
    actual_target=$(readlink "$link")
    if [[ "$actual_target" != "$target" ]]; then
        echo "Symlink $link points to $actual_target, not $target" >&2
        return 1
    fi
}

# Assert command succeeds (works with bats 'run' which sets $status)
assert_success() {
    local exit_code="${status:-$?}"
    if [[ "$exit_code" -ne 0 ]]; then
        echo "Command failed with exit code $exit_code" >&2
        return 1
    fi
}

# Assert command fails (works with bats 'run' which sets $status)
assert_failure() {
    if [[ ${status:-$?} -eq 0 ]]; then
        echo "Command succeeded but should have failed" >&2
        return 1
    fi
}

# Strip ANSI color codes from text (bash 3.2 compatible, no extglob)
strip_colors() {
    printf '%s' "$1" | sed $'s/\x1b\\[[0-9;]*m//g'
}

# Assert output contains string
assert_output_contains() {
    local expected="$1"
    local actual="${2:-$output}"

    # Strip colors from actual output if not already done
    if [[ "$actual" == *$'\x1b'* ]]; then
        actual=$(strip_colors "$actual")
    fi

    if [[ "$actual" != *"$expected"* ]]; then
        echo "Output does not contain: $expected" >&2
        echo "Actual output: $actual" >&2
        return 1
    fi
}

# Assert output does not contain string
assert_output_not_contains() {
    local unexpected="$1"
    local actual="${2:-$output}"

    if [[ "$actual" == *"$unexpected"* ]]; then
        echo "Output contains unexpected: $unexpected" >&2
        echo "Actual output: $actual" >&2
        return 1
    fi
}
