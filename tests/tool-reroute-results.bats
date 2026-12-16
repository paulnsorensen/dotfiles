#!/usr/bin/env bats

load test_helper
load tool-reroute

@test "tool-reroute/results: read and search saved result files with or without a session" {
    local project="$HOME/.claude/projects/p" dir f cmd
    for dir in "$project/tool-results" "$project/s/tool-results"; do
        mkdir -p "$dir"
        f="$dir/t.txt"
        head -c 20480 /dev/zero | tr '\0' x > "$f"
        for cmd in "cat $f" "f=$f; tail -n +2 \"\$f\"" "F=$f; grep -c x \$F" \
            "head -5 $f" "rg x $f" "cd $dir && cat t.txt" "awk '{print \$1}' $f"; do
            has_verdict allow "$cmd" || { echo "expected allow: $cmd" >&2; return 1; }
        done
    done
}

@test "tool-reroute/results: only regular single-link result files qualify for read access" {
    local direct="$HOME/.claude/projects/p/tool-results"
    local dir="$HOME/.claude/projects/p/s/tool-results" cmd
    mkdir -p "$dir/nested" "$direct/tool-results" "$HOME/.claude/skills/x"
    head -c 20480 /dev/zero | tr '\0' x > "$dir/t.txt"
    cp "$dir/t.txt" "$direct/tool-results/t.txt"
    cp "$dir/t.txt" "$dir/../transcript.jsonl"
    cp "$dir/t.txt" "$HOME/.claude/skills/x/ref.md"
    ln -s "$W/README.md" "$dir/link.txt"
    ln "$W/README.md" "$dir/hard.txt"
    mkfifo "$dir/pipe"
    for cmd in "cat $dir" "cat $dir/nested" "cat $dir/nested/t.txt" "cat $dir/missing.txt" \
        "cat $dir/link.txt" "cat $dir/hard.txt" "cat $dir/pipe" "cat $dir/t.txt/" \
        "cat $dir/../transcript.jsonl" "cat $HOME/.claude/skills/x/ref.md" \
        "grep -r x $dir" "cat $dir/*" "cat $direct/tool-results/t.txt" \
        "cat $dir/t.txt README.md" "X=$dir/t.txt; X=/etc/hosts; cat \$X"; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

@test "tool-reroute/results: saved result files do not grant writes" {
    local dir="$HOME/.claude/projects/p/s/tool-results" cmd
    mkdir -p "$dir"
    head -c 20480 /dev/zero | tr '\0' x > "$dir/t.txt"
    for cmd in "sed -i s/a/b/ $dir/t.txt" "cat $dir/t.txt > $W/copy.txt" \
        "cat $dir/t.txt > $dir/copy.txt" "cat $dir/t.txt >> $dir/t.txt"; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

@test "tool-reroute/results: xargs inputs deny even with a proven file" {
    local dir="$HOME/.claude/projects/p/s/tool-results" cmd failed=0
    mkdir -p "$dir"
    head -c 20480 /dev/zero | tr '\0' x > "$dir/t.txt"
    for cmd in "printf '%s\\n' README.md | xargs cat $dir/t.txt" \
        "printf '%s\\n' README.md | xargs grep x $dir/t.txt" \
        "printf '%s\\n' README.md | xargs cat $W/small.txt" \
        "printf '%s\\n' README.md | xargs grep x $W/small.txt" \
        "printf '%s\\n' README.md | xargs sed -i s/a/b/ $SCRATCH/report.txt"; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; failed=1; }
    done
    [[ "$failed" == 0 ]]
}

@test "tool-reroute/results: grep and rg check every pattern file" {
    local dir="$HOME/.claude/projects/p/s/tool-results" bin flags cmd failed=0
    mkdir -p "$dir"
    head -c 20480 /dev/zero | tr '\0' x > "$dir/t.txt"
    cp "$dir/t.txt" "$W/patterns.txt"
    for bin in grep rg; do
        for flags in '-f patterns.txt' '-fpatterns.txt' '-ifpatterns.txt' '--file patterns.txt' \
            '--file=patterns.txt' '-f patterns.txt -f small.txt' '--file=patterns.txt --file=small.txt' \
            '-f small.txt --file=patterns.txt'; do
            for cmd in "$bin $flags $dir/t.txt" "git log | $bin $flags"; do
                has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; failed=1; }
            done
        done
        for cmd in "$bin -f patterns.txt" "$bin -f patterns.txt -" "$bin -f- -fpatterns.txt $dir/t.txt"; do
            has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; failed=1; }
        done
        cmd="$bin -f $dir/t.txt $dir/t.txt"
        has_verdict allow "$cmd" || { echo "expected allow: $cmd" >&2; failed=1; }
    done
    [[ "$failed" == 0 ]]
}

@test "tool-reroute/results: a pattern option does not change data inputs" {
    local cmd failed=0
    for cmd in 'grep -f small.txt' 'grep --file=-' 'git log | grep -e patterns.txt' \
        'git log | grep -f -' 'git log | rg -f small.txt' 'grep -f - small.txt' \
        'rg -f small.txt -' 'rg --files' 'ack -f'; do
        has_verdict allow "$cmd" || { echo "expected allow: $cmd" >&2; failed=1; }
    done
    for cmd in 'grep -r -f small.txt' 'rg -f small.txt' 'rg -f -' \
        'grep -e x -- --file=small.txt'; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; failed=1; }
    done
    [[ "$failed" == 0 ]]
}

@test "tool-reroute/results: grep uses the last directory option" {
    local flags cmd failed=0
    for flags in '-rl -d read' '-l -d recurse --directories=read' '-l -R -d skip' \
        '-l --recursive -rdread' '-l --dereference-recursive --directories skip'; do
        cmd="git log | grep $flags -f small.txt"
        has_verdict allow "$cmd" || { echo "expected allow: $cmd" >&2; failed=1; }
    done
    for flags in '-l -d read -r' '-l -r -d read -r' '-l --directories=read -R' \
        '-l --directories=skip --recursive' '-l -d read --dereference-recursive' \
        '-l -r -d read --directories=recurse'; do
        cmd="git log | grep $flags -f small.txt"
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; failed=1; }
    done
    has_verdict deny 'git log | grep -l --directories=read -Rf small.txt' || failed=1
    [[ "$failed" == 0 ]]
}

@test "tool-reroute/results: stdin does not hide recursive default directories" {
    local cmd failed=0
    for cmd in 'git log | grep -rl -f small.txt' 'git log | grep -d recurse -f small.txt' \
        'git log | grep --directories=recurse -f small.txt' 'git log | grep -rf -' \
        'grep -r -f small.txt < small.txt' 'git log | rg -l -f -' \
        'rg --file=- < small.txt'; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; failed=1; }
    done
    for cmd in 'git log | grep -r -f small.txt -' 'grep -r -f small.txt - < small.txt' \
        'git log | grep -f small.txt' 'git log | rg -f small.txt' 'rg -f small.txt < small.txt'; do
        has_verdict allow "$cmd" || { echo "expected allow: $cmd" >&2; failed=1; }
    done
    [[ "$failed" == 0 ]]
}
