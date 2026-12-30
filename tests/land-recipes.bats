#!/usr/bin/env bats

ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
RECIPES="$ROOT/skills/land/references/gh-recipes.md"

setup() {
    export TEST_TMP="${BATS_TEST_TMPDIR}/land"
    export MOCK_BIN="$TEST_TMP/bin"
    export GH_LOG="$TEST_TMP/gh.log"
    export GH_COUNT="$TEST_TMP/gh-count"
    mkdir -p "$MOCK_BIN"
    : > "$GH_LOG"
    printf '0\n' > "$GH_COUNT"
    cat > "$MOCK_BIN/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
[[ "$*" == *"--arg"* ]] && exit 98
if [[ "$1" == api && "$2" == graphql && "$*" == *reviewThreads* ]]; then
    [[ "${GH_MODE:-}" == graphql-api-error ]] && exit 42
    printf '%s\n' '{"id":"thread-1"}' '{"id":"thread-2"}'
    exit 0
fi
if [[ "$1" == api && "$*" == *"/reviews"* ]]; then
    printf '%s\n' "$(($(<"$GH_COUNT") + 1))" > "$GH_COUNT"
    [[ "${GH_MODE:-}" == review-api-error || "${GH_MODE:-}" == inventory-review-error ]] && exit 42
    case "${GH_MODE:-}" in
        review-success) printf '%s\n' '2026-09-12T00:01:00Z HEADSHA' ;;
        review-wrong-sha) printf '%s\n' '2026-09-12T00:01:00Z OLDSHA' ;;
        inventory-success) printf '%s\n' '{"id":2,"login":"other[bot]","body":"finding"}' ;;
    esac
    exit 0
fi
if [[ "$1" == api && "$*" == *"/issues/"* && "$*" == *"/comments"* ]]; then
    case "${GH_MODE:-}" in
        inventory-issue-error) exit 42 ;;
        inventory-success) printf '%s\n' '{"id":1,"login":"app","body":"finding"}' ;;
    esac
    exit 0
fi
if [[ "$1" == api && "$*" == *"/compare/"* ]]; then
    [[ "${GH_MODE:-}" == base-api-error ]] && exit 42
    printf '%s\n' "${GH_COMPARE_STATUS:-ahead}"
    exit 0
fi
if [[ "$1" == pr && "$2" == view && "$*" == *baseRefName* ]]; then
    [[ "${GH_MODE:-}" == base-view-error ]] && exit 42
    printf '%s\n' "${GH_PR_BASE:?missing fake PR base}"
    exit 0
fi
if [[ "$1" == pr && "$2" == checks ]]; then
    # gh exits 8 while a check is pending.
    count="$(<"$GH_COUNT")"
    printf '%s\n' "$((count + 1))" > "$GH_COUNT"
    printf 'unit-tests\t%s\n' "$GH_MODE"
    [[ "$GH_MODE" == ci-stuck ]] || ((count < 2)) || exit "$([[ "$GH_MODE" == ci-pass ]]; echo $?)"
    exit 8
fi
if [[ "$1" == pr && "$2" == comment ]]; then
    exit 0
fi
exit 99
MOCK
    chmod +x "$MOCK_BIN/gh"
    cat > "$MOCK_BIN/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
    chmod +x "$MOCK_BIN/sleep"
    cat > "$MOCK_BIN/date" <<'MOCK'
#!/usr/bin/env bash
# The epoch clock moves 30 seconds for each poll of the checks or the reviews.
if [[ "$1" == +%s ]]; then
    printf '%s\n' "$((1000 + 30 * $(<"$GH_COUNT")))"
else
    printf '2026-09-12T00:00:00Z\n'
fi
MOCK
    chmod +x "$MOCK_BIN/date"
    export PATH="$MOCK_BIN:$PATH"
    export HEAD_SHA=HEADSHA
    export LAND_SKILL_DIR="$ROOT/skills/land"
    export PR_URL=https://github.com/acme/dotfiles/pull/42
    # The mock clock starts at 1000, so this is the 20-minute limit of the review wait.
    export WAIT_UNTIL=2200
    unset GH_COMPARE_STATUS
}

extract_example() {
    local marker="$1"
    awk -v marker="$marker" '
        substr($0, 1, 3) == sprintf("%c%c%c", 96, 96, 96) && substr($0, 4) == "bash" {
            in_block=1; found=0; body=""; next
        }
        in_block && substr($0, 1, 3) == sprintf("%c%c%c", 96, 96, 96) {
            if (found) printf "%s", body
            in_block=0; next
        }
        in_block {
            if (index($0, marker)) found=1
            body=body $0 "\n"
        }
    ' "$RECIPES"
}

run_example() {
    local marker="$1" mode="$2" script
    export GH_MODE="$mode"
    script="$(extract_example "$marker")"
    script="$(printf '%s\n' "$script" | sed \
        -e 's#<n>#42#g' \
        -e 's#{o}#acme#g' \
        -e 's#{r}#dotfiles#g' \
        -e 's#<sha>#HEADSHA#g')"
    if [[ "${RECIPE_SHELL:-bash}" == zsh ]]; then
        zsh -fc "$script"
    else
        eval "$script"
    fi
}

@test "inventory keeps issue comments and reviews of people and bots without truncation" {
    run run_example "# TEST: feedback-inventory" inventory-success
    [ "$status" -eq 0 ]
    [[ "$output" == *'"id":1'* && "$output" == *'"id":2'* ]]
    grep -Fq 'association: .author_association' "$GH_LOG"
    # Bats ignores a failed `! command` before the last line.
    run grep -Eq 'select\(|\[0:[0-9]+\]' "$GH_LOG"
    [ "$status" -eq 1 ]
    [ "$(awk 'END {print NR}' "$GH_LOG")" -eq 2 ]
}

@test "inventory fails closed on either API error" {
    run run_example "# TEST: feedback-inventory" inventory-issue-error
    [ "$status" -eq 1 ]
    [[ "$output" == *'issue comments'* ]]
    [ "$(awk 'END {print NR}' "$GH_LOG")" -eq 1 ]
    run run_example "# TEST: feedback-inventory" inventory-review-error
    [ "$status" -eq 1 ]
    [[ "$output" == *'fetching reviews'* ]]
}

make_policy_repo() {
    local repo="$1"
    git init -q -b main "$repo"
    git -C "$repo" config user.name test
    git -C "$repo" config user.email test@example.test
    git -C "$repo" config commit.gpgsign false
    git -C "$repo" config core.hooksPath /dev/null
    git -C "$repo" commit -q --allow-empty -m start
    mkdir -p "$repo/sub"
    echo 'Use the merge queue.' > "$repo/AGENTS.md"
    touch "$repo/sub/keep"
    git -C "$repo" add .
    git -C "$repo" commit -qm policy
}

@test "policy discovery uses only SSH remotes matching the pinned repository" {
    export PR_URL=https://forge.example.org/acme/dotfiles/pull/42 LANDING_BRANCH=main
    export POLICY_REPO="$TEST_TMP/policy" GIT_SSH="$MOCK_BIN/ssh" GIT_SSH_VARIANT=simple
    make_policy_repo "$POLICY_REPO"
    git init -q "$TEST_TMP/client"
    cd "$TEST_TMP/client"
    git remote add mirror git@other.example.org:acme/dotfiles.git
    git remote add origin git@forge.example.org:fork/dotfiles.git
    git remote add upstream git@forge.example.org:acme/dotfiles.git
    cat > "$GIT_SSH" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" == git@forge.example.org && "$2" == "git-upload-pack 'acme/dotfiles.git'" ]] || exit 42
exec git-upload-pack "$POLICY_REPO"
MOCK
    chmod +x "$GIT_SSH"
    # No HTTPS credentials or network: only the local SSH stand-in can work.
    export GIT_ALLOW_PROTOCOL=ssh
    run run_example "# TEST: policy-discovery" policy
    [ "$status" -eq 0 ]
    [[ "$output" == *"$(git -C "$POLICY_REPO" rev-parse main):AGENTS.md"* ]]
}

@test "policy discovery distinguishes missing inputs from no policy" {
    unset LANDING_BRANCH
    run run_example "# TEST: policy-discovery" policy
    [ "$status" -eq 2 ]
    unset LAND_SKILL_DIR
    export LANDING_BRANCH=main GIT_ALLOW_PROTOCOL=file
    run run_example "# TEST: policy-discovery" policy
    [ "$status" -eq 2 ]
}

@test "ancestry stops before gh if the trusted skill library is unavailable" {
    export LAND_SKILL_DIR="$TEST_TMP/missing" MERGE_SHA=MERGESHA LANDING_BRANCH=main GH_PR_BASE=main
    run run_example "# TEST: base-ancestry" base-compare
    [ "$status" -ne 0 ]
    [ ! -s "$GH_LOG" ]
}

@test "policy discovery reads the repository of the pull request and never a stale copy" {
    local repo="$TEST_TMP/acme/dotfiles" fork="$TEST_TMP/me/dotfiles" clone="$TEST_TMP/clone"
    make_policy_repo "$repo"
    git -C "$repo" branch feature HEAD^
    git clone -q --bare --single-branch -b feature "file://$repo" "$fork"
    # Git prefers a tag over a branch with the same name.
    git -C "$repo" tag main feature
    # `origin` is a fork without the policy, and the clone has no `main`.
    git clone -q --single-branch -b feature "file://$fork" "$clone"
    # A remote can have the same owner and repo on another host.
    git -C "$clone" remote add mirror "file://$TEST_TMP/other/acme/dotfiles"
    git -C "$clone" remote add upstream "file://$repo"
    export PR_URL="file://$repo/pull/42" LANDING_BRANCH=main
    mkdir "$clone/sub"
    cd "$clone/sub"
    run run_example "# TEST: policy-discovery" policy
    [ "$status" -eq 0 ]
    [[ "$output" == *"$(git -C "$repo" rev-parse refs/heads/main):AGENTS.md"* ]]
    git -C "$repo" rm -q AGENTS.md
    git -C "$repo" commit -qm 'no policy'
    run run_example "# TEST: policy-discovery" policy
    [ "$status" -eq 1 ]
    rm -rf "$repo"
    run run_example "# TEST: policy-discovery" policy
    [ "$status" -eq 2 ]
    [[ "$output" != *':AGENTS.md'* ]]
}

@test "review poll requires newer review on validated SHA" {
    export REQUESTED_AT=2026-09-12T00:00:00Z
    run run_example "# TEST: review-completion-poll" review-success
    [ "$status" -eq 0 ]
    [[ "$output" == *'validated head'* ]]
}

@test "review poll initializes request time" {
    unset REQUESTED_AT
    run run_example "# TEST: review-completion-poll" review-success
    [ "$status" -eq 0 ]
}

@test "review poll rejects another SHA and summary-only signal" {
    export REQUESTED_AT=2026-09-12T00:00:00Z
    run run_example "# TEST: review-completion-poll" review-wrong-sha
    [ "$status" -eq 1 ]
    [[ "$output" == *'another SHA'* ]]
    [ "$(awk 'END {print NR}' "$GH_LOG")" -eq 40 ]
    # A second wait under the same end time reads the reviews one time only.
    : > "$GH_LOG"
    run run_example "# TEST: review-completion-poll" review-wrong-sha
    [ "$status" -eq 1 ]
    [ "$(awk 'END {print NR}' "$GH_LOG")" -eq 1 ]
    run run_example "# TEST: review-completion-poll" review-summary
    [ "$status" -eq 1 ]
    [[ "$output" == *'timed out'* ]]
}

@test "review poll bounds API error and timeout" {
    run run_example "# TEST: review-completion-poll" review-api-error
    [ "$status" -eq 1 ]
    [[ "$output" == *'API error'* ]]
    run run_example "# TEST: review-completion-poll" review-timeout
    [ "$status" -eq 1 ]
    [[ "$output" == *'timed out'* ]]
}

@test "review threads paginate without first-comment author filter" {
    run run_example "# TEST: review-thread-pagination" graphql-pagination
    [ "$status" -eq 0 ]
    [[ "$output" == *'thread-1'* && "$output" == *'thread-2'* ]]
    grep -Fq -- '--paginate' "$GH_LOG"
    grep -Fq "after:\$endCursor" "$GH_LOG"
    run grep -Fq 'select(' "$GH_LOG"
    [ "$status" -eq 1 ]
    grep -Fq 'comments(first:100)' "$RECIPES"
    grep -Fq 'pageInfo{ hasNextPage endCursor }' "$RECIPES"
}

@test "review thread pagination fails on API error" {
    run run_example "# TEST: review-thread-pagination" graphql-api-error
    [ "$status" -eq 1 ]
    [[ "$output" == *'API error'* ]]
}

@test "merge policy unittest suite passes through the Bats gate" {
    run python3 -m unittest discover -s "$ROOT/tests/land" -t "$ROOT/tests" -p 'test_*.py'
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}

@test "ancestry accepts identical and ahead, not divergent or behind" {
    export MERGE_SHA=MERGESHA LANDING_BRANCH=trunk GH_PR_BASE=trunk
    local relation
    for relation in identical ahead; do
        export GH_COMPARE_STATUS="$relation"
        run run_example "# TEST: base-ancestry" base-compare
        [ "$status" -eq 0 ]
        [[ "$output" == *'merged into trunk'* ]]
    done
    for relation in diverged behind; do
        export GH_COMPARE_STATUS="$relation"
        run run_example "# TEST: base-ancestry" base-compare
        [ "$status" -eq 1 ]
        [[ "$output" == *'not in trunk'* ]]
    done
    grep -Fq '/compare/MERGESHA...trunk' "$GH_LOG"
}

@test "ancestry fails on API error" {
    export MERGE_SHA=MERGESHA LANDING_BRANCH=trunk GH_PR_BASE=trunk
    run run_example "# TEST: base-ancestry" base-view-error
    [ "$status" -eq 1 ]
    [[ "$output" == *'API error while checking the PR base'* ]]
    run grep -F '/compare/' "$GH_LOG"
    [ "$status" -eq 1 ]

    run run_example "# TEST: base-ancestry" base-api-error
    [ "$status" -eq 1 ]
    [[ "$output" == *'API error while checking ancestry'* ]]
}

@test "ancestry checks the source landing branch, not the actual default" {
    export MERGE_SHA=MERGESHA DEFAULT_BRANCH=dist LANDING_BRANCH=main GH_PR_BASE=main
    run run_example "# TEST: base-ancestry" base-compare
    [ "$status" -eq 0 ]
    [[ "$output" == *'merged into main'* ]]
    grep -Fq "pr view $PR_URL " "$GH_LOG"
    grep -Fq -- '--hostname github.com' "$GH_LOG"
    grep -Fq '/compare/MERGESHA...main' "$GH_LOG"
    run grep -F '/compare/MERGESHA...dist' "$GH_LOG"
    [ "$status" -eq 1 ]
}

@test "ancestry halts on a fresh base mismatch before comparing" {
    export MERGE_SHA=MERGESHA DEFAULT_BRANCH=dist LANDING_BRANCH=main GH_PR_BASE=dist
    run run_example "# TEST: base-ancestry" base-compare
    [ "$status" -eq 1 ]
    [[ "$output" == *'expected main'* ]]
    run grep -F '/compare/' "$GH_LOG"
    [ "$status" -eq 1 ]
}

@test "CI wait ends with the checks and keeps its end time after a restart" {
    export WAIT_UNTIL=4600
    run run_example "# TEST: ci-wait" ci-pass
    [ "$status" -eq 0 ]
    [ "$(grep -c '^pr checks 42' "$GH_LOG")" -eq 3 ]
    # Only the last table is of use, so the wait does not print each poll.
    [ "$(grep -c '^unit-tests' <<< "$output")" -eq 1 ]
    printf '0\n' > "$GH_COUNT"
    run run_example "# TEST: ci-wait" ci-fail
    [ "$status" -eq 1 ]
    [[ "$output" == *'unit-tests'* && "$output" != *'still pending'* ]]
    printf '0\n' > "$GH_COUNT"
    : > "$GH_LOG"
    run run_example "# TEST: ci-wait" ci-stuck
    [ "$status" -eq 8 ]
    [[ "$output" == *'still pending'* ]]
    [ "$(grep -c '^pr checks 42' "$GH_LOG")" -eq 120 ]
    # A second wait under the same end time reads the checks one time only.
    : > "$GH_LOG"
    run run_example "# TEST: ci-wait" ci-stuck
    [ "$status" -eq 8 ]
    [ "$(grep -c '^pr checks 42' "$GH_LOG")" -eq 1 ]
    unset WAIT_UNTIL
    run run_example "# TEST: ci-wait" ci-pass
    [[ "$status" -ne 0 && "$output" == *'WAIT_UNTIL'* ]]
}

@test "CI wait also runs in zsh, where status is a read-only variable" {
    command -v zsh &>/dev/null || skip "zsh not installed"
    export RECIPE_SHELL=zsh WAIT_UNTIL=4600
    run run_example "# TEST: ci-wait" ci-pass
    [ "$status" -eq 0 ]
    [ "$(grep -c '^pr checks 42' "$GH_LOG")" -eq 3 ]
    printf '0\n' > "$GH_COUNT"
    run run_example "# TEST: ci-wait" ci-fail
    [ "$status" -eq 1 ]
    [[ "$output" == *'unit-tests'* && "$output" != *'read-only'* ]]
}

@test "top-level bot findings get a linked signed PR reply" {
    export SOURCE_URL=https://example.test/findings/7 RESPONSE='Fixed in HEADSHA' RESPOND_GH_HANDLE=paul
    run run_example "# TEST: top-level-reply" reply-success
    [ "$status" -eq 0 ]
    grep -Fq 'Regarding https://example.test/findings/7: Fixed in HEADSHA.' "$GH_LOG"
    grep -Fq 'agent on behalf of paul' "$GH_LOG"
    grep -Fq 'pr comment 42 -R acme/dotfiles' "$GH_LOG"
}

@test "top-level reply rejects missing source link" {
    unset SOURCE_URL
    export RESPONSE='Not applied' RESPOND_GH_HANDLE=paul
    run run_example "# TEST: top-level-reply" reply-success
    [ "$status" -ne 0 ]
    ! grep -Fq 'pr comment' "$GH_LOG"
}
