#!/usr/bin/env bats
# Unit tests for settle_mise_pin_bump and publish_mise_pin_bump in
# packages/lib-mise-pins.sh
#
# `dots sync` publishes a mise pin bump as an auto-merge PR and leaves the
# bumped manifest dirty. After the PR merges, the next `dots sync` must
# fast-forward main so the checkout is clean, and must never lose local work.

load test_helper
bats_require_minimum_version 1.5.0

LIB="$REAL_DOTFILES_DIR/packages/lib-mise-pins.sh"
BUMPED=$'[tools]\n"aqua:example/tool" = "2.0.0"\n'

# shellcheck disable=SC2329  # log_* stubs run inside the sourced lib.
setup() {
    setup_test_env
    log_info() { echo "INFO $1"; }
    log_success() { echo "OK $1"; }
    log_warning() { echo "WARN $1" >&2; }
    log_error() { echo "ERR $1" >&2; }
    # shellcheck disable=SC1090
    source "$LIB"

    export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com
    export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
    ORIGIN="$TEST_HOME/origin.git"
    WORK="$TEST_HOME/work"
    UPSTREAM="$TEST_HOME/upstream"
    MANIFEST="$WORK/mise-config.toml"

    git init -q --bare -b main "$ORIGIN"
    git init -q -b main "$WORK"
    printf '[tools]\n' > "$MANIFEST"
    printf 'x\n' > "$WORK/other.txt"
    git -C "$WORK" add .
    git -C "$WORK" commit -qm init
    git -C "$WORK" remote add origin "$ORIGIN"
    git -C "$WORK" push -q -u origin main
    git clone -q "$ORIGIN" "$UPSTREAM"
}

teardown() {
    teardown_test_env
}

# Commit <content> to <file> on origin/main, as a merged PR would.
# The optional third argument is the commit subject.
land_upstream() {
    printf '%s' "$2" > "$UPSTREAM/$1"
    git -C "$UPSTREAM" add -- "$1"
    git -C "$UPSTREAM" commit -qm "${3:-land $1}"
    git -C "$UPSTREAM" push -q origin main
}

# The state publish_mise_pin_bump leaves: the bump sits dirty in the checkout.
dirty_bump() {
    printf '%s' "$BUMPED" > "$MANIFEST"
}

# Push the bump to the pin branch off the current origin/main, as publish does.
push_pin_branch() {
    git -C "$UPSTREAM" checkout -q -b chore/mise-pins
    printf '%s' "$BUMPED" > "$UPSTREAM/mise-config.toml"
    git -C "$UPSTREAM" commit -qam "chore(mise): bump pins"
    git -C "$UPSTREAM" push -q origin chore/mise-pins
    git -C "$UPSTREAM" checkout -q main
}

# Record the current manifest blob as this machine's own bump, as
# bump_mise_manifest does. It writes the state file directly, so the test
# does not depend on the helper under test.
record_own_bump() {
    mkdir -p "$DOTFILES_STATE_DIR"
    git -C "$WORK" hash-object --path=mise-config.toml -- "$MANIFEST" >> "$DOTFILES_STATE_DIR/mise-pin-own-bumps"
}

@test "a merged pin PR fast-forwards main and cleans the checkout" {
    dirty_bump
    land_upstream mise-config.toml "$BUMPED"
    land_upstream later.txt $'later\n'

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"main fast-forwarded to origin/main"* ]]
    [[ -z "$(git -C "$WORK" status --porcelain)" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$(git -C "$WORK" rev-parse origin/main)" ]]
    [[ -f "$WORK/later.txt" ]]
}

@test "an open pin PR leaves the checkout as it was" {
    push_pin_branch
    dirty_bump
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"
    land_upstream other.txt $'y\n'

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ -z "$output" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(git -C "$WORK" status --porcelain)" == " M mise-config.toml" ]]
}

@test "a clean manifest returns before any fetch" {
    git -C "$WORK" remote set-url origin "$TEST_HOME/no-such-remote.git"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ -z "$output" ]]
}

@test "a checkout off main is left alone" {
    dirty_bump
    land_upstream mise-config.toml "$BUMPED"
    git -C "$WORK" checkout -q -b feature

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ -z "$output" ]]
    [[ "$(git -C "$WORK" branch --show-current)" == "feature" ]]
    [[ "$(git -C "$WORK" status --porcelain)" == " M mise-config.toml" ]]
}

@test "local commits that origin/main lacks block the fast-forward" {
    printf 'local\n' > "$WORK/local.txt"
    git -C "$WORK" add local.txt
    git -C "$WORK" commit -qm local
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"
    dirty_bump
    land_upstream mise-config.toml "$BUMPED"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"local main has commits origin/main lacks"* ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(git -C "$WORK" status --porcelain)" == " M mise-config.toml" ]]
}

@test "a local edit that the fast-forward would overwrite blocks it and stays" {
    dirty_bump
    land_upstream mise-config.toml "$BUMPED"
    land_upstream other.txt $'upstream\n'
    printf 'mine\n' > "$WORK/other.txt"
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"local edits block the fast-forward"* ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(cat "$WORK/other.txt")" == "mine" ]]
    # The manifest is dirty again, not left staged.
    git -C "$WORK" diff --cached --quiet
    [[ "$(cat "$MANIFEST")" == "$(printf '%s' "$BUMPED")" ]]
}

@test "an unrelated local edit survives the fast-forward" {
    dirty_bump
    land_upstream mise-config.toml "$BUMPED"
    printf 'mine\n' > "$WORK/other.txt"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"main fast-forwarded"* ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$(git -C "$WORK" rev-parse origin/main)" ]]
    [[ "$(git -C "$WORK" status --porcelain)" == " M other.txt" ]]
}

@test "a failed fetch warns and leaves the checkout as it was" {
    dirty_bump
    git -C "$WORK" remote set-url origin "$TEST_HOME/no-such-remote.git"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"fetch of origin/main failed"* ]]
    [[ "$(git -C "$WORK" status --porcelain)" == " M mise-config.toml" ]]
}

@test "a pin PR that origin/main moved past is dropped so main can fast-forward" {
    push_pin_branch
    dirty_bump
    land_upstream mise-config.toml $'[tools]\n"aqua:example/upstream" = "9.0.0"\n'

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"moved past the open mise pin PR"* ]]
    [[ -z "$(git -C "$WORK" status --porcelain)" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$(git -C "$WORK" rev-parse origin/main)" ]]
    grep -q 'aqua:example/upstream' "$MANIFEST"
}

@test "a current pin PR keeps its bump in the checkout" {
    push_pin_branch
    dirty_bump
    land_upstream other.txt $'y\n'
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ -z "$output" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(git -C "$WORK" status --porcelain)" == " M mise-config.toml" ]]
}

@test "a parent attributes symlink does not warn or change a current pin PR" {
    push_pin_branch
    dirty_bump
    land_upstream other.txt $'y\n'
    printf "# fixture\n" > "$TEST_HOME/attributes"
    ln -s "$TEST_HOME/attributes" "$TEST_HOME/.gitattributes"
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ -z "$output" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(git -C "$WORK" status --porcelain)" == " M mise-config.toml" ]]
    [[ "$(cat "$MANIFEST")" == "$(printf '%s' "$BUMPED")" ]]
}

@test "publish with a parent attributes symlink pushes the bump without a warning" {
    local pre_blob
    pre_blob="$(git -C "$WORK" rev-parse origin/main:mise-config.toml)"
    dirty_bump
    printf "# fixture\n" > "$TEST_HOME/attributes"
    ln -s "$TEST_HOME/attributes" "$TEST_HOME/.gitattributes"
    gh() { return 1; }

    run publish_mise_pin_bump "$MANIFEST" "$pre_blob"
    assert_success
    [[ "$output" != *"unable to access"* ]]
    [[ "$(git -C "$ORIGIN" show chore/mise-pins:mise-config.toml)" == "$(printf '%s' "$BUMPED")" ]]
}

@test "a dropped stale bump comes back when local edits block the fast-forward" {
    push_pin_branch
    dirty_bump
    land_upstream mise-config.toml $'[tools]\n"aqua:example/upstream" = "9.0.0"\n'
    land_upstream other.txt $'upstream\n'
    printf 'mine\n' > "$WORK/other.txt"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"local edits block the fast-forward"* ]]
    git -C "$WORK" diff --cached --quiet
    [[ "$(cat "$MANIFEST")" == "$(printf '%s' "$BUMPED")" ]]
    [[ "$(cat "$WORK/other.txt")" == "mine" ]]
}

@test "a merged pin PR followed by an upstream manifest edit still settles" {
    dirty_bump
    land_upstream mise-config.toml "$BUMPED" "chore(mise): bump pins (#7)"
    land_upstream mise-config.toml $'[tools]\n"aqua:example/upstream" = "9.0.0"\n'

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"edited the manifest since"* ]]
    [[ -z "$(git -C "$WORK" status --porcelain)" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$(git -C "$WORK" rev-parse origin/main)" ]]
    grep -q 'aqua:example/upstream' "$MANIFEST"
}

@test "a local edit equal to a non-pin incoming manifest is kept with a warning" {
    local older=$'[tools]\n"aqua:example/older" = "1.0.0"\n'
    printf '%s' "$older" > "$MANIFEST"
    land_upstream mise-config.toml "$older" "feat: unrelated manifest change"
    land_upstream mise-config.toml $'[tools]\n"aqua:example/upstream" = "9.0.0"\n'
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"matches no public mise pin bump"* ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(cat "$MANIFEST")" == "$(printf '%s' "$older")" ]]
}

@test "an own manifest edit on an up-to-date main stays quiet" {
    printf 'mine\n' > "$MANIFEST"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ -z "$output" ]]
    [[ "$(cat "$MANIFEST")" == "mine" ]]
}

@test "a manifest that matches no public pin bump warns and stays" {
    printf 'mine\n' > "$MANIFEST"
    land_upstream mise-config.toml "$BUMPED"
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"matches no public mise pin bump"* ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(cat "$MANIFEST")" == "mine" ]]
}

@test "a manifest the user staged is left alone" {
    dirty_bump
    git -C "$WORK" add mise-config.toml
    land_upstream mise-config.toml "$BUMPED"
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ -z "$output" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(git -C "$WORK" status --porcelain)" == "M  mise-config.toml" ]]
}

@test "a staged unrelated edit survives the fast-forward" {
    dirty_bump
    land_upstream mise-config.toml "$BUMPED"
    printf 'staged\n' > "$WORK/notes.txt"
    git -C "$WORK" add notes.txt

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"main fast-forwarded"* ]]
    [[ "$(git -C "$WORK" status --porcelain)" == "A  notes.txt" ]]
}

@test "a detached HEAD is left alone" {
    dirty_bump
    land_upstream mise-config.toml "$BUMPED"
    git -C "$WORK" checkout -q --detach

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ -z "$output" ]]
    [[ "$(git -C "$WORK" status --porcelain)" == " M mise-config.toml" ]]
}

# Two machines publish to the same pin branch. WORK is machine A and
# UPSTREAM is machine B. A bumps to $BUMPED and publishes; B then bumps to
# newer versions and its publish replaces A's bump on the pin branch.
BUMPED_B=$'[tools]\n"aqua:example/tool" = "3.0.0"\n'
two_machine_bumps() {
    local main_blob
    main_blob="$(git -C "$WORK" rev-parse origin/main:mise-config.toml)"
    dirty_bump
    record_own_bump
    publish_mise_pin_bump "$MANIFEST" "$main_blob" >/dev/null 2>&1
    [[ "$(git -C "$ORIGIN" show chore/mise-pins:mise-config.toml)" == "$(printf '%s' "$BUMPED")" ]]
    printf '%s' "$BUMPED_B" > "$UPSTREAM/mise-config.toml"
    DOTFILES_STATE_DIR="$TEST_HOME/machine-b" \
        publish_mise_pin_bump "$UPSTREAM/mise-config.toml" "$main_blob" >/dev/null 2>&1
    [[ "$(git -C "$ORIGIN" show chore/mise-pins:mise-config.toml)" == "$(printf '%s' "$BUMPED_B")" ]]
    git -C "$UPSTREAM" checkout -q -- mise-config.toml
}

@test "two machines: a bump the other machine replaced settles after the PR merges" {
    gh() { return 1; }
    two_machine_bumps
    # The PR squash-merges machine B's bump, and other work lands after it.
    land_upstream mise-config.toml "$BUMPED_B" "chore(mise): bump pins (#5)"
    land_upstream later.txt $'later\n'

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"not public — dropped"* ]]
    [[ -z "$(git -C "$WORK" status --porcelain)" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$(git -C "$WORK" rev-parse origin/main)" ]]
    [[ "$(cat "$MANIFEST")" == "$(printf '%s' "$BUMPED_B")" ]]
    [[ -f "$WORK/later.txt" ]]
}

@test "two machines: a replaced bump on an up-to-date main is dropped and the same rebump pushes nothing" {
    gh() { return 1; }
    two_machine_bumps
    local main_blob tip
    main_blob="$(git -C "$WORK" rev-parse origin/main:mise-config.toml)"
    tip="$(git -C "$ORIGIN" rev-parse chore/mise-pins)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"not public — dropped"* ]]
    [[ -z "$(git -C "$WORK" status --porcelain)" ]]

    # The same sync bumps again from main and reaches machine B's versions.
    printf '%s' "$BUMPED_B" > "$MANIFEST"
    run publish_mise_pin_bump "$MANIFEST" "$main_blob"
    assert_success
    [[ "$output" == *"already holds this bump — nothing to push"* ]]
    [[ "$output" != *"not published"* ]]
    [[ "$(git -C "$ORIGIN" rev-parse chore/mise-pins)" == "$tip" ]]
}

@test "an own bump that matches nothing public is dropped so main can fast-forward" {
    dirty_bump
    record_own_bump
    land_upstream mise-config.toml $'[tools]\n"aqua:example/upstream" = "9.0.0"\n'

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"not public — dropped"* ]]
    [[ -z "$(git -C "$WORK" status --porcelain)" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$(git -C "$WORK" rev-parse origin/main)" ]]
    grep -q 'aqua:example/upstream' "$MANIFEST"
}

@test "an own bump on an up-to-date main is dropped" {
    dirty_bump
    record_own_bump
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"not public — dropped"* ]]
    [[ -z "$(git -C "$WORK" status --porcelain)" ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
}

@test "a hand edit that is not a recorded own bump still warns and stays" {
    dirty_bump
    record_own_bump
    printf 'mine\n' > "$MANIFEST"
    land_upstream mise-config.toml $'[tools]\n"aqua:example/upstream" = "9.0.0"\n'
    local head
    head="$(git -C "$WORK" rev-parse HEAD)"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"matches no public mise pin bump"* ]]
    [[ "$(git -C "$WORK" rev-parse HEAD)" == "$head" ]]
    [[ "$(cat "$MANIFEST")" == "mine" ]]
}

@test "a dropped own bump comes back when local edits block the fast-forward" {
    dirty_bump
    record_own_bump
    land_upstream mise-config.toml $'[tools]\n"aqua:example/upstream" = "9.0.0"\n'
    land_upstream other.txt $'upstream\n'
    printf 'mine\n' > "$WORK/other.txt"

    run settle_mise_pin_bump "$MANIFEST"
    assert_success
    [[ "$output" == *"local edits block the fast-forward"* ]]
    git -C "$WORK" diff --cached --quiet
    [[ "$(cat "$MANIFEST")" == "$(printf '%s' "$BUMPED")" ]]
    [[ "$(cat "$WORK/other.txt")" == "mine" ]]
}

@test "publish skips the push when the open pin branch already holds the bump" {
    local pre_blob tip gh_log="$TEST_HOME/gh.log"
    pre_blob="$(git -C "$WORK" rev-parse origin/main:mise-config.toml)"
    push_pin_branch
    tip="$(git -C "$ORIGIN" rev-parse chore/mise-pins)"
    dirty_bump
    gh() { echo "gh $*" >> "$gh_log"; }

    run publish_mise_pin_bump "$MANIFEST" "$pre_blob"
    assert_success
    [[ "$output" == *"already holds this bump — nothing to push"* ]]
    [[ "$(git -C "$ORIGIN" rev-parse chore/mise-pins)" == "$tip" ]]
    [[ ! -e "$gh_log" ]]
}

@test "publish pushes when the pin branch holds the same bump on a stale parent" {
    local pre_blob tip
    push_pin_branch
    tip="$(git -C "$ORIGIN" rev-parse chore/mise-pins)"
    land_upstream other.txt $'y\n'
    git -C "$WORK" fetch -q origin main
    git -C "$WORK" merge -q --ff-only origin/main
    pre_blob="$(git -C "$WORK" rev-parse origin/main:mise-config.toml)"
    dirty_bump
    gh() { return 1; }

    run publish_mise_pin_bump "$MANIFEST" "$pre_blob"
    assert_success
    [[ "$output" != *"nothing to push"* ]]
    [[ "$(git -C "$ORIGIN" rev-parse chore/mise-pins)" != "$tip" ]]
    [[ "$(git -C "$ORIGIN" rev-parse chore/mise-pins^)" == "$(git -C "$ORIGIN" rev-parse main)" ]]
}

@test "record_own keeps the last 20 blob ids" {
    local i own
    for i in $(seq 1 25); do
        mise_pin_record_own "blob$i"
    done
    own="$(mise_pin_own_file)"
    [[ "$own" == "$DOTFILES_STATE_DIR/mise-pin-own-bumps" ]]
    [[ "$(wc -l < "$own")" -eq 20 ]]
    [[ "$(head -n 1 "$own")" == "blob6" ]]
    [[ "$(tail -n 1 "$own")" == "blob25" ]]
    mise_pin_is_own blob25
    ! mise_pin_is_own blob5
    ! mise_pin_is_own blob2
}

@test "record_own warns and returns 0 when the state dir cannot be written" {
    printf 'x\n' > "$TEST_HOME/not-a-dir"
    DOTFILES_STATE_DIR="$TEST_HOME/not-a-dir/state"

    run mise_pin_record_own blob1
    assert_success
    [[ "$output" == *"WARN"* ]]
}
