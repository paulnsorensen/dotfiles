#!/usr/bin/env bats
# Synthetic Bash events only. The hook classifies the strings; it never runs them.

load test_helper
load tool-reroute

# Scratch would pass if the hook used S's original value. Check that it denies
# the later operation itself and names the unresolved target.
assert_stale() {
    local between="$1" out
    out=$(out_for_safe "S=$SCRATCH; $between; echo x > \$S/out") || return
    [[ "$(decision "$out")" == deny && "$(reason "$out")" == *"write-redirect to \$S/out "* ]] ||
        { echo "expected a raw write denial after: $between" >&2; return 1; }
    out=$(out_for_safe "S=$SCRATCH; $between; cat \$S/x") || return
    [[ "$(decision "$out")" == deny && "$(reason "$out")" == *"reads \$S/x "* ]] ||
        { echo "expected a raw read denial after: $between" >&2; return 1; }
}

@test "tool-reroute/stale: a split argument can change the bash test operation" {
    assert_stale "read T < f; [ \$T ]"
}

@test "tool-reroute/stale: bash compgen can write an indirect destination" {
    assert_stale "read Q < f; compgen -V \$Q -W zzz"
}

@test "tool-reroute/stale: a zsh special assignment can evaluate another variable" {
    assert_stale "read Q < f; SECONDS=Q"
    assert_stale "read Q < f; KEYTIMEOUT=Q"
}

@test "tool-reroute/stale: zsh print can write an indirect destination" {
    assert_stale "read Q < f; print -v \$Q zzz"
}

@test "tool-reroute/stale: zsh shift can evaluate another variable" {
    assert_stale "read Q < f; set -- a b; shift Q"
}

@test "tool-reroute/stale: unknown effects invalidate the path even without read" {
    assert_stale "change_paths"
    assert_stale "\$operation Q"
    assert_stale "shift Q"
    assert_stale "SECONDS=Q true"
    assert_stale ": \$S; command change_paths"
}

@test "tool-reroute/stale: a split option can move a builtin's target" {
    assert_stale "getopts \$options OTHER"
    assert_stale "mapfile -n\$count OTHER"
}

@test "tool-reroute/stale: an unknown command after the use cannot change the earlier target" {
    has_verdict allow "S=$SCRATCH; cat \$S/x; change_paths"
}

@test "tool-reroute/stale: known targets and a literal test preserve the scratch path" {
    has_verdict allow "S=$SCRATCH; D=$W; read Q < f; [ -n note ]; echo x > \$S/out; cat \$S/x"
}

@test "tool-reroute/stale: numeric descriptor duplication preserves the scratch path" {
    has_verdict allow "S=$SCRATCH; tail \$S/a 2>&1 || true"
}

@test "tool-reroute/stale: numeric descriptor duplication leaves true background and writes visible" {
    has_verdict deny "S=$SCRATCH && tail \$S/a 2>&1 & true"
    has_verdict deny "S=$SCRATCH; tail \$S/a 2>&1not-a-number || true"
    has_verdict deny "echo x 2>&1 >README.md"
    has_verdict deny "echo x >2>&1"
}

@test "tool-reroute/stale: literal external commands preserve path evidence" {
    has_verdict allow "S=$SCRATCH; wc \$S/a; grep p \$S/a"
    has_verdict allow "ls | sort; cat small.txt"
    has_verdict deny "ls | change_paths; cat small.txt"
}


@test "tool-reroute/stale: newline after an operator keeps the assignment conditional" {
    has_verdict deny "false &&"$'\n'"S=$SCRATCH; echo x > \$S/out"
    has_verdict deny "false && # comment"$'\n\n'"S=$SCRATCH; echo x > \$S/out"
    has_verdict deny "true || # comment"$'\n'"S=$SCRATCH; echo x > \$S/out"
    has_verdict allow "true && # comment"$'\n'"S=$SCRATCH && echo x > \$S/out"
}

@test "tool-reroute/stale: an asynchronous list does not set a path in the parent shell" {
    has_verdict deny "S=$SCRATCH && true & echo x > \$S/out"
    has_verdict deny "S=$SCRATCH && true & # comment"$'\n'"echo x > \$S/out"
    has_verdict allow "S=$SCRATCH && true && echo x > \$S/out"
}

@test "tool-reroute/stale: oversized option tails do not supply path evidence" {
    local tail
    printf -v tail '%1024s' ''
    tail=${tail// /A}
    assert_stale "echo -$tail"
    assert_stale "echo -abcS"
    has_verdict allow "S=$SCRATCH; echo -abc; echo x > \$S/out"
}
