#!/usr/bin/env bats

ROOT="$BATS_TEST_DIRNAME/.."

@test "Claude selects the technical HTML skill and its portable bundle is complete" {
    yq -e '.claude.skills[] | select(. == "technical-html-artifact")' "$ROOT/chezmoi/.chezmoidata/claude.yaml"
    node --check "$ROOT/skills/technical-html-artifact/scripts/check-switch.cjs"
    node --test "$BATS_TEST_DIRNAME/technical-html-artifact.test.mjs"
}

@test "The offline comparison, walkthroughs and guide work in Chromium" {
    run node "$BATS_TEST_DIRNAME/technical-html-artifact.browser.mjs"
    if [[ "$status" == 77 ]]; then
        skip "$output"
    fi
    printf '%s\n' "$output"
    [ "$status" -eq 0 ]
}
