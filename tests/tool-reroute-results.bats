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
