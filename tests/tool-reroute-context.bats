#!/usr/bin/env bats
# Test the deployed hook, not the commands in the events.

load test_helper
load tool-reroute

# A private $TMPDIR (mode 0700, owned by this uid) is a scratch root itself.
private_tmpdir() {
    export TMPDIR="$BATS_TEST_TMPDIR/priv"
    mkdir -m 700 "$TMPDIR"
}

@test "tool-reroute/vars: a variable assigned to a scratch path passes reads and searches" {
    local cmd
    for cmd in "S=$SCRATCH; awk '{print \$1}' \$S/out.txt" "S=$SCRATCH; grep -c FAIL \$S/log" \
        "S=$SCRATCH && head -5 \$S/a.txt" \
        "S=\"$SCRATCH\"; rg foo \"\$S/a.txt\"" "S=$SCRATCH; D=\$S/sub; cat \$D/a.txt" \
        "S=$SCRATCH"$'\n'"sed -n 1,5p \$S/a.txt" "S=$SCRATCH; echo hi > \$S/a.txt"; do
        has_verdict allow "$cmd" || { echo "expected pass: $cmd" >&2; return 1; }
    done
}

# shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
@test "tool-reroute/vars: a variable assigned to a repo path is judged like the literal path" {
    local cmd
    for cmd in 'F=dir; cat $F/inner.txt' 'F=dir; grep tiny ${F}/inner.txt' 'F=small.txt; head -n 1 $F'; do
        has_verdict allow "$cmd" || { echo "expected pass: $cmd" >&2; return 1; }
    done
    # README.md is over 16 KiB, so the variable form denies like the literal one.
    for cmd in 'F=.; cat $F/README.md' 'F=README.md; cat $F' 'F=README.md; grep x $F' 'F=dir; cat $F/missing.txt'; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

@test "tool-reroute/vars: sed checks filenames with equals signs, unlike awk assignments" {
    local cmd out failed=0
    printf 'a\n' > "$W/report=old"
    # shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
    for cmd in 'sed -i s/a/b/ report=old' 'F=report=old; sed -i s/a/b/ "$F"' \
        "sed -i '' s/a/b/ report=old"; do
        out=$(out_for_safe "$cmd")
        if [[ "$(decision "$out")" != deny || "$(reason "$out")" != *report=old* ]]; then
            echo "expected deny naming report=old: $cmd" >&2
            failed=1
        fi
    done
    has_verdict allow "awk '{print}' var=value small.txt" || failed=1
    [[ "$failed" == 0 ]]
}

@test "tool-reroute/vars: a variable that is reassigned, rebound, grouped, piped, looped, or used early denies" {
    local cmd
    for cmd in "export S=$SCRATCH; cat \${S}/a.txt" "S=$SCRATCH; cat \$S/a.txt; S=/etc; cat \$S/hosts" \
        "S=$SCRATCH/../x; cat \$S/a.txt" "S=$SCRATCH/*; cat \$S" "S=\$HOME/x; cat \$S/a.txt" \
        "( S=$SCRATCH; cat \$S/a.txt )" "echo x | S=$SCRATCH; cat \$S/a.txt" \
        "S=$SCRATCH | cat; cat \$S/a.txt" "S=$SCRATCH & cat \$S/a.txt" "false || S=$SCRATCH; cat \$S/a.txt" \
        "for S in $SCRATCH; do :; done; cat \$S/a.txt" "for i in 1; do S=$SCRATCH; done; cat \$S/a.txt" \
        "if true; then S=$SCRATCH; fi; cat \$S/a.txt" "f() { S=$SCRATCH; }; f; cat \$S/a.txt" \
        "cat \$S/a.txt; S=$SCRATCH; cat \$S/a.txt" "S=$SCRATCH; read S; cat \$S/a.txt" \
        "S=$SCRATCH; unset S; cat \$S/a.txt" "S=$SCRATCH; eval 'S=/etc'; cat \$S/a.txt" \
        "S=$SCRATCH; cat \$S/a.txt \$X/b" "bash -c 'S=$SCRATCH'; cat \$S/a.txt" \
        "S=\"$SCRATCH x\"; cat \$S/a.txt"; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

@test "tool-reroute/vars: an appended, loop-read, or possibly skipped assignment or cd denies" {
    local cmd
    for cmd in "S=$SCRATCH; S+=/../../../..$W; cat \$S/README.md" \
        "S=$SCRATCH; while read S; do :; done < /dev/null; cat \$S/README.md" \
        "S=$SCRATCH; if read S; then :; fi; cat \$S/README.md" \
        "false && S=$SCRATCH; cat \$S/README.md" "false && S=$SCRATCH || cat \$S/README.md" \
        "false && cd $SCRATCH; cat README.md" "false && cd $SCRATCH || cat README.md"; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
    # The same steps joined by `&&` only run together, so they still pass.
    for cmd in "true && S=$SCRATCH && cat \$S/a.txt" "true && cd $SCRATCH && cat a.txt"; do
        has_verdict allow "$cmd" || { echo "expected pass: $cmd" >&2; return 1; }
    done
}

# shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
@test "tool-reroute/vars: a variable cannot make a missing or oversized repo file pass" {
    local cmd
    for cmd in 'F=README.md; cat $F small.txt' 'F=dir; cat $F' 'F=nope; cat $F'; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

# shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
@test "tool-reroute/vars: a private TMPDIR and its variables pass" {
    private_tmpdir
    local cmd
    for cmd in 'cat $TMPDIR/a.txt' 'cat ${TMPDIR}/a.txt' 'grep x "$TMPDIR/a.txt"' 'T=$TMPDIR/work; awk 1 $T/a.txt' \
        'T=$(mktemp) && cat $T' 'D=$(mktemp -d) && echo hi > $D/a.txt' \
        'T=${TMPDIR}/work; cat "$T/file"' 'cat "${TMPDIR}/a.txt"' \
        'D=$(mktemp -d) && cat $D/a.txt' 'echo hi > $TMPDIR/a.txt'; do
        has_verdict allow "$cmd" || { echo "expected pass: $cmd" >&2; return 1; }
    done
}

# shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
@test "tool-reroute/vars: a changed or uncertain TMPDIR never falls back to the inherited path" {
    private_tmpdir
    local cmd
    cmd="TMPDIR=$TMPDIR/sub; D=\$(mktemp -d); cat \$D/a.txt"
    has_verdict deny "$cmd"
    for cmd in 'TMPDIR=$OTHER; cat $TMPDIR/a.txt' 'unset TMPDIR; cat $TMPDIR/a.txt' \
        'read TMPDIR; cat $TMPDIR/a.txt' 'change_paths; cat $TMPDIR/a.txt' \
        'cat \$TMPDIR/a.txt' "cat '\$TMPDIR/a.txt'" 'TMPDIR=/tmp; D=$(mktemp -d) && cat $D/a.txt' \
        'TMPDIR=/tmp; D=$(mktemp -d); cat $D/a.txt' 'TMPDIR=/tmp; cat $TMPDIR/a.txt'; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

# shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
@test "tool-reroute/vars: unchecked, nonportable and ambiguous mktemp commands keep the denial" {
    private_tmpdir
    local cmd
    for cmd in 'D=$(mktemp -d); cat $D/a.txt' 'D=$(mktemp -d); echo hi > $D/a.txt' 'T=$(mktemp); cat $T' \
        'T=$(mktemp -t foo); grep x $T' 'D="$(mktemp -d -q)"; head -3 "$D/a.txt"' \
        'D=$(mktemp -d) && cat $D/../a' 'D=$(mktemp -d) && cat \$D/a' 'T=$(mktemp) && cat $T.bak' \
        'D=$(mktemp -d) && cat $D/a README.md' 'D=$(mktemp -d) && change_paths; cat $D/a' \
        'D=$(mktemp -p /etc) && cat $D/a.txt' 'D=$(mktemp -t foo) && cat $D/a' \
        'D=$(mktemp -d)/sub && cat $D/a.txt' 'D=$(mktemp -u) && cat $D' \
        "D='\$(mktemp -d)' && cat \$D/a" 'T=$(mktemp) && cat $T/child' \
        'D=$(mktemp -p /etc); cat $D/a.txt' 'D=$(mktemp /etc/x.XXXX); cat $D' 'D=$(mktemp -d)/sub; cat $D/a.txt' \
        'D=$(mktemp -d | cat); cat $D/a.txt' 'D=$(mktemp -u); cat $D/../a' 'D=$(rm -rf x); cat $D/a'; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

# shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
@test "tool-reroute/vars: TMPDIR of /tmp, a group-writable dir, or a foreign mode is not scratch" {
    local cmd mode dir
    for cmd in 'cat $TMPDIR/a.txt' 'D=$(mktemp -d); cat $D/a.txt' 'D=$(mktemp -d) && cat $D/a.txt' 'cat /tmp/a.txt'; do
        TMPDIR=/tmp has_verdict deny "$cmd" || { echo "expected deny: TMPDIR=/tmp $cmd" >&2; return 1; }
    done
    TMPDIR=/private/tmp has_verdict deny 'cat $TMPDIR/a.txt'
    for mode in 770 750 705 755; do
        dir="$BATS_TEST_TMPDIR/shared$mode"
        mkdir "$dir"; chmod "$mode" "$dir"
        for cmd in 'cat $TMPDIR/a.txt' 'D=$(mktemp -d); cat $D/a.txt' 'D=$(mktemp -d) && cat $D/a.txt' "cat $dir/a.txt"; do
            TMPDIR="$dir" has_verdict deny "$cmd" || { echo "expected deny: mode $mode $cmd" >&2; return 1; }
        done
    done
}

# shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
@test "tool-reroute/vars: a relative TMPDIR and a symlink to /tmp are not scratch" {
    TMPDIR=relative/dir has_verdict deny 'cat $TMPDIR/a.txt'
    ln -s /tmp "$BATS_TEST_TMPDIR/tmplink"
    TMPDIR="$BATS_TEST_TMPDIR/tmplink" has_verdict deny 'cat $TMPDIR/a.txt'
}

# shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
@test "tool-reroute/vars: a private TMPDIR does not exempt a path that escapes it" {
    private_tmpdir
    ln -s "$W" "$TMPDIR/out"
    local cmd
    for cmd in 'cat $TMPDIR/../x' 'cat $TMPDIR/out/README.md' 'D=$(mktemp -d); cat $D/../x'; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

# A semicolon lets the reader run in the old directory if cd fails.
cd_fixture() {
    printf 'tiny\n' > "$W/dir/small.txt"
    head -c 20480 /dev/zero | tr '\0' 'x' > "$W/dir/big.txt"
    printf 'tiny\n' > "$W/big.txt"
}

@test "tool-reroute/cwd: only a successful cd in the same && chain sets the directory" {
    cd_fixture
    mkdir -p "$SCRATCH/sub"
    local cmd
    for cmd in "cd $SCRATCH && cat out.txt" "cd $SCRATCH && cat a.txt && cat b.txt" \
        "cd ./dir && cat inner.txt" "cd ./dir && cat small.txt" \
        "cd ./dir && cat small.txt | head -1; cat /dev/null"; do
        has_verdict allow "$cmd" || { echo "expected pass: $cmd" >&2; return 1; }
    done
    for cmd in "cd $SCRATCH; cat out.txt" "cd $SCRATCH; echo hi > a.txt" \
        "cd ./dir; cat small.txt" "cd ./dir; cat inner.txt" \
        "cd ./dir && cat small.txt; cat small.txt" "cd ./dir && cat small.txt; cat inner.txt" \
        "cd ./dir; cat big.txt" "cd ./dir && cat big.txt" "cd ./dir && cat small.txt; cat big.txt" \
        "cd ./dir || exit; cat small.txt" "cd ./dir || true; cat small.txt" "cd $SCRATCH || true; cat out.txt" \
        "cd /nonexistent; cat out.txt" "cd ./missing; cat small.txt" "cd ./dir && cd ./missing; cat small.txt" \
        "cd \$UNKNOWN; cat small.txt" "cd \$UNKNOWN && cat small.txt" "cd ../x && cat small.txt"; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

@test "tool-reroute/cwd: cd resolves through tracked variables with the literal cd checks" {
    mkdir -p "$SCRATCH/sub"
    local cmd
    for cmd in "S=$SCRATCH; cd \$S && cat out.txt" "S=$SCRATCH; cd \"\$S/sub\" && grep x a.txt" \
        "S=$SCRATCH && cd \$S && head -3 a.txt" "S=$SCRATCH; cd \${S} && cat out.txt"; do
        has_verdict allow "$cmd" || { echo "expected pass: $cmd" >&2; return 1; }
    done
    for cmd in "S=$SCRATCH; cd \$S/../.. && cat out.txt" "S=$SCRATCH; S=/etc; cd \$S && cat out.txt" \
        "S=$SCRATCH/missing; cd \$S && cat out.txt" "S=$SCRATCH/*; cd \$S && cat out.txt" \
        "S=$SCRATCH; for i in 1; do :; done; cd \$S && cat out.txt" "cd \$S && cat out.txt" \
        "S=sub; cd \$S && cat out.txt" "(S=$SCRATCH; cd \$S && cat out.txt)" \
        "{ S=$SCRATCH; cd \$S && cat out.txt; }"; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}


@test "tool-reroute/cwd: an unknown command cannot carry a changed cwd" {
    has_verdict deny "S=$SCRATCH; cd \$S && printf -v D cd && \"\$D\" / && echo x > out"
    has_verdict deny "S=$SCRATCH; cd \$S && change_directory / && echo x > out"
    has_verdict allow "S=$SCRATCH; cd \$S && true && echo x > out"
}
