#!/usr/bin/env bats

setup() {
    export TMPDIR="$BATS_TEST_TMPDIR"
    cd "$BATS_TEST_TMPDIR" || return 1
    climb=(python3 "$BATS_TEST_DIRNAME/../skills/climb/scripts/climb.py")
}

@test "climb requires every target and check to pass in the same round" {
    goal=(--rounds 2 --check ready 'test -f READY' --max cost 2 'expr 1 + 1' --check second 'test -f DONE')
    run "${climb[@]}" "${goal[@]}"
    [ "$status" -eq 1 ]
    token=$(jq -er '.next' <<< "$output")
    jq -e '.status == "needs-fix" and .round == 0 and .items.cost.passed and (.items.second.passed | not)' <<< "$output"
    touch READY
    run "${climb[@]}" "${goal[@]}" --next "$token"
    [ "$status" -eq 1 ]
    jq -e '.items.ready.passed and .status == "needs-fix"' <<< "$output"
    mv READY DONE
    run "${climb[@]}" "${goal[@]}" --next "$token"
    [ "$status" -eq 1 ]
    jq -e '.status == "limit" and .round == 2 and .items.second.passed and (.items.ready.passed | not)' <<< "$output"
    run "${climb[@]}" "${goal[@]}" --next "$token"
    [ "$status" -eq 2 ]
}

@test "climb accepts inclusive targets and stops on a green baseline" {
    run "${climb[@]}" --rounds 2 --min score 1.5 'printf 1.5' --max cost 0 'printf 0'
    [ "$status" -eq 0 ]
    jq -e '.status == "passed" and .round == 0 and .next == null' <<< "$output"
}

@test "climb rejects a weaker check and verifies a real fix with the original goal" {
    run "${climb[@]}" --rounds 1 --check ready 'test -f READY'
    [ "$status" -eq 1 ]
    token=$(jq -er '.next' <<< "$output")
    run "${climb[@]}" --rounds 1 --check ready true --next "$token"
    [ "$status" -eq 2 ]
    touch READY
    run "${climb[@]}" --rounds 1 --check ready 'test -f READY' --next "$token"
    [ "$status" -eq 0 ]
    jq -e '.status == "passed" and .round == 1' <<< "$output"
}

@test "climb blocks broken checks, timeouts and invalid measurements" {
    for command in 'printf NaN' 'printf 1x' false; do
        run "${climb[@]}" --rounds 1 --max score 5 "$command"
        [ "$status" -eq 2 ]
        jq -e '.status == "blocked" and .items.score.error' <<< "$output"
    done
    for command in missing-climb-tool 'sleep 3' 'test -f x y'; do
        run "${climb[@]}" --rounds 1 --timeout 1 --check check "$command"
        [ "$status" -eq 2 ]
        jq -e '.status == "blocked" and .items.check.error' <<< "$output"
    done
}

@test "climb validates the whole goal before executing anything" {
    run "${climb[@]}" --rounds 1 --check a 'touch marker' --min a 1 true
    [ "$status" -eq 2 ]
    [ ! -f marker ]
    run "${climb[@]}" --rounds 0 --check a true
    [ "$status" -eq 2 ]
    run "${climb[@]}" --rounds 1
    [ "$status" -eq 2 ]
}

@test "climb monitor stops on success or at the requested probe count" {
    run "${climb[@]}" --monitor 2 --interval 1 --check ready 'test -f READY'
    [ "$status" -eq 1 ]
    jq -e '.status == "limit" and .round == 2 and .next == null' <<< "$output"
    touch READY
    run "${climb[@]}" --monitor 3 --interval 1 --check ready 'test -f READY'
    [ "$status" -eq 0 ]
    jq -e '.status == "passed" and .round == 1' <<< "$output"
}

@test "climb remeasures progress and accepts a target on the final attempt" {
    goal=(--rounds 2 --max queries 12 'python3 -m json.tool count.json')
    printf '18\n' > count.json
    run "${climb[@]}" "${goal[@]}"
    [ "$status" -eq 1 ]
    token=$(jq -er '.next' <<< "$output")
    jq -e '.items.queries.value == "18"' <<< "$output"
    printf '13\n' > count.json
    run "${climb[@]}" "${goal[@]}" --next "$token"
    [ "$status" -eq 1 ]
    jq -e '.items.queries.value == "13" and .status == "needs-fix"' <<< "$output"
    printf '12\n' > count.json
    run "${climb[@]}" "${goal[@]}" --next "$token"
    [ "$status" -eq 0 ]
    jq -e '.items.queries.value == "12" and .status == "passed" and .round == 2' <<< "$output"
}
