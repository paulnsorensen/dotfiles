#!/usr/bin/env bats
# The affected-only `just check` gate: selector unit tests and the dispatcher.

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"

setup() {
    FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/check-affected.XXXXXX")"
    mkdir -p "$FIXTURE/tests/lib" "$FIXTURE/docs" "$FIXTURE/stub"
    cp "$REPO_ROOT/tests/check-affected.sh" "$FIXTURE/tests/"
    cp "$REPO_ROOT/tests/lib/affected.py" "$FIXTURE/tests/lib/"
    printf '# Guide\n' > "$FIXTURE/docs/guide.md"
    # A stub `just` records each leg it runs; STUB_FAIL names a leg that fails.
    cat > "$FIXTURE/stub/just" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
[[ "$1" != "${STUB_FAIL:-}" ]]
EOF
    chmod +x "$FIXTURE/stub/just"
    git -C "$FIXTURE" init -q
    git -C "$FIXTURE" add .
    git -C "$FIXTURE" -c user.name=t -c user.email=t@t commit -qm fixture
    export STUB_LOG="$FIXTURE/just.log" PATH="$FIXTURE/stub:$PATH"
    # Keep the leg log out of the real home directory.
    export CHECK_LEG_LOG="$FIXTURE/legs.tsv"
    # The stub and leg logs are untracked, so keep them out of the change set.
    printf 'just.log\nlegs.tsv\n' > "$FIXTURE/.git/info/exclude"
}

teardown() {
    rm -rf "$FIXTURE"
}

@test "affected selector unittest suite passes through the Bats gate" {
    run python3 -m unittest discover -s "$REPO_ROOT/tests/lib" -t "$REPO_ROOT/tests/lib" -p 'test_affected.py'
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}

@test "check --all --plan lists every leg as a whole-leg run" {
    run "$REPO_ROOT/tests/check-affected.sh" --all --plan
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '%s\n' test lint-shell lint-markdown smoke lint-js lint-python)" ]
}

@test "check rejects an unknown option with usage" {
    run "$REPO_ROOT/tests/check-affected.sh" --bogus
    [ "$status" -eq 2 ]
    [[ "$output" == *"unknown option '--bogus'"* ]]
    [[ "$output" == *"Usage: just check"* ]]
}

@test "check with no changes runs nothing" {
    run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to run"* ]]
    [ ! -e "$STUB_LOG" ]
}

@test "check with only a deleted unnamed file does not claim no changes" {
    printf 'x\n' > "$FIXTURE/gone.txt"
    git -C "$FIXTURE" add gone.txt
    git -C "$FIXTURE" -c user.name=t -c user.email=t@t commit -qm gone
    git -C "$FIXTURE" rm -q gone.txt
    run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to run"* ]]
    [[ "$output" != *"no changes"* ]]
}

@test "check runs the whole test leg for a path that no leg observes" {
    printf 'new\n' > "$FIXTURE/stray.txt"
    run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -eq 0 ]
    [ "$(cat "$STUB_LOG")" = "test" ]
    [[ "$output" == *"stray.txt"* ]]
}

@test "check runs every leg and says why when no base ref resolves" {
    git -C "$FIXTURE" branch -m trunk
    run "$FIXTURE/tests/check-affected.sh"
    [ "$status" -eq 0 ]
    [ "$(sort "$STUB_LOG")" = "$(printf '%s\n' lint-js lint-markdown lint-python lint-shell smoke test)" ]
    [[ "$output" == *"no origin/main or main"* ]]
}

@test "check runs markdown lint only on a changed Markdown file" {
    printf '# Guide v2\n' > "$FIXTURE/docs/guide.md"
    printf '# New\n' > "$FIXTURE/docs/new.md"
    run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -eq 0 ]
    [ "$(cat "$STUB_LOG")" = "lint-markdown docs/guide.md docs/new.md" ]
    [[ "$output" == *"lint-markdown"*"ok"* ]]
}

@test "check fails when a selected leg fails and names the leg" {
    printf '# Guide v2\n' > "$FIXTURE/docs/guide.md"
    STUB_FAIL=lint-markdown run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -ne 0 ]
    [[ "$output" == *"lint-markdown"*"FAIL"* ]]
}

@test "a change to the gate itself runs every leg in parallel" {
    printf '\n' >> "$FIXTURE/tests/check-affected.sh"
    run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -eq 0 ]
    [ "$(sort "$STUB_LOG")" = "$(printf '%s\n' lint-js lint-markdown lint-python lint-shell smoke test)" ]
}

@test "check appends one leg-log row per leg and run" {
    printf '# Guide v2\n' > "$FIXTURE/docs/guide.md"
    run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -eq 0 ]
    run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$CHECK_LEG_LOG")" -eq 2 ]
    # Run start, then the joblog row: Seq Host Starttime JobRuntime Send
    # Receive Exitval Signal Command.
    run awk -F'\t' 'NF != 10 || $1 !~ /^[0-9]+$/ || $8 != 0 || $10 != "just lint-markdown docs/guide.md"' "$CHECK_LEG_LOG"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "an unwritable leg log does not change the check result" {
    printf '# Guide v2\n' > "$FIXTURE/docs/guide.md"
    CHECK_LEG_LOG="$FIXTURE/missing/legs.tsv" run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -eq 0 ]
    [[ "$output" != *missing* ]]
    STUB_FAIL=lint-markdown CHECK_LEG_LOG="$FIXTURE/missing/legs.tsv" run "$FIXTURE/tests/check-affected.sh" --base HEAD
    [ "$status" -ne 0 ]
    [[ "$output" == *"lint-markdown"*"FAIL"* ]]
    [ ! -e "$FIXTURE/missing" ]
}
