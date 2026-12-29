#!/usr/bin/env bats
# Guard: sync_entry must never repoint global home symlinks (~/.zshrc, …) when
# run from a *linked* git worktree. Syncing from an ephemeral Conductor/ccw
# worktree otherwise hijacks the home symlink to a path that dangles the moment
# the worktree is removed, silently breaking the shell (DOTFILES_DIR resolves
# to a dead path → bin/ off PATH). Covers dir_is_linked_worktree + sync_entry.

load test_helper

setup() {
    setup_test_env
    command -v git >/dev/null 2>&1 || skip "git not installed"

    # Primary clone with a tracked home-dotfile source.
    PRIMARY="$TEST_HOME/dotfiles"
    mkdir -p "$PRIMARY"
    echo "export FROM=primary" > "$PRIMARY/zshrc"
    git -C "$PRIMARY" init -q
    git -C "$PRIMARY" -c user.email=t@t -c user.name=t add -A
    git -C "$PRIMARY" -c user.email=t@t -c user.name=t commit -qm init

    # Linked worktree of the same repo (the Conductor/ccw case).
    WORKTREE="$TEST_HOME/wt"
    git -C "$PRIMARY" worktree add --detach -q "$WORKTREE" >/dev/null 2>&1
    echo "export FROM=worktree" > "$WORKTREE/zshrc"

    OLDDIR="$TEST_HOME/bak"
    mkdir -p "$OLDDIR"
    export PRIMARY WORKTREE OLDDIR
}

teardown() { teardown_test_env; }

# Run sync_entry with the sync globals it depends on ($dir, $olddir).
run_sync_entry() {
    local d="$1" file="$2"
    run bash -c "source '$REAL_DOTFILES_DIR/.sync-lib.sh'; dir='$d'; olddir='$OLDDIR'; SYNC_FAILURES=(); sync_entry '$file'"
}

@test "sync_entry creates the home symlink when run from the primary clone" {
    run_sync_entry "$PRIMARY" zshrc
    assert_success
    [[ -L "$TEST_HOME/.zshrc" ]]
    [[ "$(readlink "$TEST_HOME/.zshrc")" == "$PRIMARY/zshrc" ]]
}

@test "sync_entry refuses to create a home symlink from a linked worktree" {
    run_sync_entry "$WORKTREE" zshrc
    assert_success
    [[ ! -e "$TEST_HOME/.zshrc" ]]
    assert_output_contains "linked git worktree"
}

@test "sync_entry from a worktree leaves an existing primary-pointing link intact" {
    ln -s "$PRIMARY/zshrc" "$TEST_HOME/.zshrc"   # the good, primary-pointing link
    run_sync_entry "$WORKTREE" zshrc
    assert_success
    # Not removed, not repointed at the worktree.
    [[ -L "$TEST_HOME/.zshrc" ]]
    [[ "$(readlink "$TEST_HOME/.zshrc")" == "$PRIMARY/zshrc" ]]
}

# Run prune_dead_home_links as .sync does: from $dir, under `set -e`.
run_prune_dead_links() {
    run bash -c "set -euo pipefail; source '$REAL_DOTFILES_DIR/.sync-lib.sh'; dir='$1'; cd \"\$dir\"; prune_dead_home_links"
}

@test "prune_dead_home_links removes the link of an entry that the repo dropped" {
    ln -s "$PRIMARY/profiles" "$TEST_HOME/.profiles"   # profiles is gone from the repo
    ln -s "$PRIMARY/zshrc" "$TEST_HOME/.zshrc"
    run_prune_dead_links "$PRIMARY"
    assert_success
    # bash 3.2 (macOS) ignores a failed [[ ]] that is not the last command.
    [[ ! -L "$TEST_HOME/.profiles" ]] || false
    [[ -L "$TEST_HOME/.zshrc" ]] || false
    assert_output_contains "Removing dead link ~/.profiles"
}

@test "prune_dead_home_links matches a link made through another path to the clone" {
    ln -s "$PRIMARY" "$TEST_HOME/alias"
    ln -s "$PRIMARY/profiles" "$TEST_HOME/.profiles"
    run_prune_dead_links "$TEST_HOME/alias"
    assert_success
    [[ ! -L "$TEST_HOME/.profiles" ]]
}

@test "prune_dead_home_links keeps dead links that sync did not make" {
    ln -s "$TEST_HOME/unmounted/data" "$TEST_HOME/.data"    # outside the clone
    ln -s "$PRIMARY/old/name" "$TEST_HOME/.name"            # not a top-level entry
    ln -s "$PRIMARY/profiles" "$TEST_HOME/.other"           # name differs
    ln -s "./gone" "$TEST_HOME/.gone"                       # relative
    ln -s nowhere "$PRIMARY/entry"                          # the entry exists, but is a dead link
    ln -s "$PRIMARY/entry" "$TEST_HOME/.entry"
    run_prune_dead_links "$PRIMARY"
    assert_success
    [[ -L "$TEST_HOME/.data" && -L "$TEST_HOME/.name" ]] || false
    [[ -L "$TEST_HOME/.other" && -L "$TEST_HOME/.gone" ]] || false
    [[ -L "$TEST_HOME/.entry" ]]
}

@test "prune_dead_home_links does nothing from a linked worktree" {
    ln -s "$WORKTREE/profiles" "$TEST_HOME/.profiles"
    run_prune_dead_links "$WORKTREE"
    assert_success
    [[ -L "$TEST_HOME/.profiles" ]]
}

@test "dir_is_linked_worktree: true for a linked worktree, false for the primary clone" {
    run bash -c "source '$REAL_DOTFILES_DIR/.sync-lib.sh'; dir_is_linked_worktree '$WORKTREE'"
    assert_success
    run bash -c "source '$REAL_DOTFILES_DIR/.sync-lib.sh'; dir_is_linked_worktree '$PRIMARY'"
    assert_failure
}

@test "dir_is_linked_worktree: false (fails open) outside any git repo" {
    local nonrepo="$TEST_HOME/plain"
    mkdir -p "$nonrepo"
    run bash -c "source '$REAL_DOTFILES_DIR/.sync-lib.sh'; dir_is_linked_worktree '$nonrepo'"
    assert_failure
}
