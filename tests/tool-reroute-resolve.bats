#!/usr/bin/env bats
# Tests for same-command literal variables in the tool-reroute hook.
#   agents/lib/tool-reroute/assignments.js — resolveAssigned and its rules
#   agents/lib/tool-reroute/shell.js       — the lexer facts and detectResolved

load test_helper
load tool-reroute

# ── same-command literal variables ────────────────────────────────────────
#
# `S=/abs/dir; tail $S/run.log` names the same file as its literal spelling, so
# both spellings get one verdict (shell.js, resolveAssigned). A rule that fails
# leaves the token as written, and a target with an expansion denies. The rule
# tests point the variable at scratch, where a resolved path would pass.

# Empty stdout from a successful hook means allow. Nonempty stdout must contain
# exactly one PreToolUse response.
verdict() (
    set -o pipefail
    out_for_safe "$1" | node -e '
        const raw = require("node:fs").readFileSync(0, "utf8");
        let verdict = "allow";
        if (raw !== "") {
            let response;
            try {
                response = JSON.parse(raw)?.hookSpecificOutput;
            } catch {
                process.exit(1);
            }
            if (response?.hookEventName !== "PreToolUse") process.exit(1);
            const decision = response.permissionDecision;
            if (decision === "allow" || decision === "deny") {
                verdict = decision;
            } else if (Object.hasOwn(response, "permissionDecision") ||
                       typeof response.updatedInput?.command !== "string") {
                process.exit(1);
            }
        }
        console.log(verdict);
    '
)

has_verdict() {
    local actual
    actual=$(verdict "$2") && [[ "$actual" == "$1" ]]
}

# pair <verdict> <variable spelling> <literal spelling>
pair() {
    has_verdict "$1" "$3" || { echo "literal spelling is not $1: $3" >&2; return 1; }
    has_verdict "$1" "$2" || { echo "variable spelling is not $1: $2" >&2; return 1; }
}

# unresolved <command>... — every command denies.
unresolved() {
    local cmd
    for cmd in "$@"; do
        has_verdict deny "$cmd" || { echo "expected deny: $cmd" >&2; return 1; }
    done
}

# Check the final argument as the resolver sees it. Never execute the input.
assert_marker_after() {
    node - "$MOD_DIR/shell.js" "$@" <<'NODE'
const assert = require('node:assert/strict');
const [file, expected, ...examples] = process.argv.slice(2);
const { commandsWithCwd } = require(file);
for (const example of examples) {
  const input = `MARK=/marker; ${example}; : "$MARK"`;
  const segments = commandsWithCwd(input, '/marker', true) ?? commandsWithCwd(input, '/marker');
  assert.equal(segments.at(-1).argv[1], expected, example);
}
NODE
}

@test "tool-reroute/resolve: a scratch read through a same-command variable passes like its literal spelling" {
    printf 'x\n' > "$SCRATCH/a.txt"
    pair allow "S=$SCRATCH; cat \$S/a.txt" "cat $SCRATCH/a.txt"
    pair allow "S=$SCRATCH; tail -5 \$S/a.txt" "tail -5 $SCRATCH/a.txt"
    pair allow "S=$SCRATCH; sed -n 1,5p \$S/a.txt" "sed -n 1,5p $SCRATCH/a.txt"
    pair allow "S=$SCRATCH; grep x \$S/a.txt" "grep x $SCRATCH/a.txt"
    pair allow "S=$SCRATCH; rg x \$S/a.txt" "rg x $SCRATCH/a.txt"
    pair allow "S=$SCRATCH && cat \"\${S}/a.txt\" \"\$S\"/a.txt" "cat $SCRATCH/a.txt $SCRATCH/a.txt"
    # A newline separates like `;`, and a quoted group is not a subshell.
    pair allow "S=\"$SCRATCH\"
cat \$S/a.txt | grep -E \"(x|y)\"" "cat $SCRATCH/a.txt | grep -E \"(x|y)\""
}

@test "tool-reroute/resolve: a small file outside scratch passes in both spellings" {
    pair allow "F=$W/small.txt; cat \$F" "cat $W/small.txt"
    pair allow "F=$W/small.txt; cat < \$F" "cat < $W/small.txt"
    pair allow "D=$W; grep tiny \$D/small.txt \$D/dir/inner.txt" "grep tiny $W/small.txt $W/dir/inner.txt"
}

@test "tool-reroute/resolve: a file over 16 KiB denies in both spellings and the hint names the resolved path" {
    local why out redirect="F=$W/README.md; cat < \$F"
    pair deny "D=$W; cat \$D/README.md" "cat $W/README.md"
    pair deny "D=$W; grep x \$D/README.md" "grep x $W/README.md"
    pair deny "$redirect" "cat < $W/README.md"
    why=$(reason "$(out_for_safe "D=$W; cat \$D/README.md")")
    [[ "$why" == *"paths:[\"$W/README.md\"]"* ]] || { echo "no resolved path: $why" >&2; return 1; }
    [[ "$why" != *'<absolute path>'* ]] || return 1
    why=$(reason "$(out_for_safe "D=$W; grep x \$D/README.md")")
    [[ "$why" == *"($W/README.md)"* ]] || return 1
    out=$(out_for_safe "$redirect") || return
    why=$(reason "$out")
    [[ "$why" == *"paths:[\"$W/README.md\"]"* ]] || { echo "no resolved redirect path: $why" >&2; return 1; }
}

@test "tool-reroute/resolve: a write-redirect through a variable follows the resolved target" {
    pair allow "S=$SCRATCH; echo hi > \$S/out.txt" "echo hi > $SCRATCH/out.txt"
    pair allow "S=$SCRATCH; echo hi | tee \$S/out.txt" "echo hi | tee $SCRATCH/out.txt"
    pair allow "S=$SCRATCH; cat > \$S/intent.json <<EOF
{}
EOF" "cat > $SCRATCH/intent.json <<EOF
{}
EOF"
    pair deny "D=$W; echo hi > \$D/out.txt" "echo hi > $W/out.txt"
    [[ "$(reason "$(out_for_safe "D=$W; echo hi > \$D/out.txt")")" == *"path:\"$W/out.txt\""* ]]
}

@test "tool-reroute/resolve: cd to a resolved directory keeps the cwd for a relative read" {
    pair allow "D=$W/dir; cd \$D && cat inner.txt" "cd $W/dir && cat inner.txt"
    pair deny "D=$W/dir; cd \$D && cat missing.txt" "cd $W/dir && cat missing.txt"
}

@test "tool-reroute/resolve rule 1: an assignment that is not its own segment does not resolve" {
    unresolved "S=$SCRATCH cat \$S/a.txt" "export S=$SCRATCH; cat \$S/a.txt" \
        "S=$SCRATCH > /dev/null; cat \$S/a.txt" "S=$SCRATCH < /dev/null; cat \$S/a.txt" \
        "'S=$SCRATCH'; cat \$S/a.txt" "\"S\"=$SCRATCH; cat \$S/a.txt"
}

@test "tool-reroute/resolve rule 2: an assignment in a pipeline, in the background, or beside || or a leading && does not resolve" {
    # shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
    unresolved "S=$SCRATCH | cat \$S/a.txt" "true && S=$SCRATCH; cat \$S/a.txt" \
        "S=$SCRATCH & cat \$S/a.txt" "S=$SCRATCH || true; cat \$S/a.txt" \
        "false || S=$SCRATCH; cat \$S/a.txt" "true | S=$SCRATCH; cat \$S/a.txt" \
        'S=/x | cat $S/a' 'true && S=/x; cat $S/a'
}

@test "tool-reroute/resolve rule 3: a value that is not a plain literal absolute path does not resolve" {
    mkdir -p "$SCRATCH/sub" "$SCRATCH/a b"
    unresolved "cd $SCRATCH; S=sub; cat \$S/a.txt" "S=~/x; cat \$S/a.txt" \
        "S=$W/dir/..; cat \$S/small.txt" "S=$SCRATCH/*; cat \$S/a.txt" \
        "S=$SCRATCH/{a,b}; cat \$S/a.txt" "S=\$TMPDIR/claude-$(id -u); cat \$S/a.txt" \
        "S=\`echo $SCRATCH\`; cat \$S/a.txt" "S=; cat \$S/a.txt" \
        "S=\"$SCRATCH/a b\"; cat \$S/a.txt"
}

@test "tool-reroute/resolve rule 4: a name that appears anywhere else as a word does not resolve" {
    local uid; uid=$(id -u)
    # shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
    unresolved "S=$SCRATCH; S=/etc; cat \$S/passwd" "S=/tmp/claude-$uid/x; S=/etc; cat \$S/passwd" \
        "S=$SCRATCH; S+=/x; cat \$S/a.txt" "S=$SCRATCH; S=/etc true; cat \$S/a.txt" \
        "S=$SCRATCH; export S; cat \$S/a.txt" "S=$SCRATCH; read S; cat \$S/a.txt" \
        "S=$SCRATCH; unset S; cat \$S/a.txt" "S=$SCRATCH; printf -v S /etc; cat \$S/a.txt" \
        "S=$SCRATCH; let S=1; cat \$S/a.txt" "S=$SCRATCH; : \${S:=/etc}; cat \$S/a.txt" \
        "S=$SCRATCH; declare -n R=S; R=/etc; cat \$S/a.txt" \
        'read S; cat $S/a' ': ${S:=/etc}; cat $S/a'
}

@test "tool-reroute/resolve rule 4: a builtin with an unknown target keeps the marker unresolved" {
    # shellcheck disable=SC2016  # The arguments are parser input.
    assert_marker_after /marker 'builtin printf -v OTHER %s "$LABEL"' 'printf -vOTHER %s note' \
        'export OTHER="$LABEL"' 'declare -n REF=OTHER' 'read -r OTHER' 'mapfile -n 2 OTHER' \
        'getopts x OTHER' 'let OTHER=2' 'printf "%s" "$LABEL"'
    # shellcheck disable=SC2016
    assert_marker_after '$MARK' 'builtin printf -v "$LABEL" %s note' 'read "$LABEL"' 'unset "$LABEL"' \
        'declare -n REF="$LABEL"' 'readarray "$LABEL"' 'getopts x "$LABEL"' 'let "$LABEL"' \
        'printf -vMARK %s note'
}

@test "tool-reroute/resolve rule 4: a name fused to an option letter does not resolve" {
    unresolved "S=$SCRATCH; wait -pS; cat \$S/a.txt" "S=$SCRATCH; print -vS /etc/x; cat \$S/a.txt" \
        "S=$SCRATCH; compgen -VS -W x; cat \$S/a.txt"
    assert_marker_after /marker 'wait -pOTHER' 'grep -rn note'
    # shellcheck disable=SC2016  # The arguments are parser input.
    assert_marker_after '$MARK' 'wait -pMARK' 'read -raMARK'
}

@test "tool-reroute/resolve rule 4: printf needs a known text format to resolve the marker" {
    # shellcheck disable=SC2016  # Only the format can direct a write, not text printed by %s.
    assert_marker_after /marker 'printf "plain text"' 'printf "label: %s%%\n" "$LABEL"' \
        'printf -- "%s" "%n"' 'printf -v OTHER -- %s "$LABEL"'
    # shellcheck disable=SC2016
    assert_marker_after '$MARK' 'printf %n "$LABEL"' 'printf "$FORMAT" note' \
        'printf -v OTHER "$FORMAT" note' 'printf ? note'
}

@test "tool-reroute/resolve rule 4: command forwards the formatter's own options" {
    assert_marker_after /marker 'command -V printf' 'command printf -v OTHER %s note'
    # shellcheck disable=SC2016  # The arguments are parser input.
    assert_marker_after '$MARK' 'command printf -v "$LABEL" %s note' 'command -p -- printf -v OTHER "$FORMAT" note'
}

@test "tool-reroute/resolve rule 4: a name that the shell owns does not resolve" {
    unresolved "UID=$SCRATCH; cat \$UID/a.txt" "RANDOM=$SCRATCH; cat \$RANDOM/a.txt" \
        "PWD=$SCRATCH; cd /etc; cat \$PWD/a.txt" "status=$SCRATCH; cat \$status/a.txt" \
        "REPLY=$SCRATCH; read; cat \$REPLY/a.txt" "IFS=/; S=$SCRATCH; cat \$S/a.txt"
}

@test "tool-reroute/resolve rule 5: a group, a compound command, a function, or eval disables resolution" {
    # shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
    unresolved "(S=$SCRATCH); cat \$S/a.txt" "{ S=$SCRATCH; }; cat \$S/a.txt" \
        "S=$SCRATCH; f() { :; }; cat \$S/a.txt" "S=$SCRATCH; function f { :; }; cat \$S/a.txt" \
        "S=$SCRATCH; if true; then :; fi; cat \$S/a.txt" "S=$SCRATCH; x=\$(date); cat \$S/a.txt" \
        "S=$SCRATCH; x=\`date\`; cat \$S/a.txt" "S=$SCRATCH; ((S=1)); cat \$S/a.txt" \
        "S=$SCRATCH; eval \"\$X\"; cat \$S/a.txt" "S=$SCRATCH; source env.sh; cat \$S/a.txt" \
        "S=$SCRATCH; . ./env.sh; cat \$S/a.txt" "S=$SCRATCH; command eval x; cat \$S/a.txt" \
        "S=$SCRATCH; for S in a b; do :; done; cat \$S/a.txt" '(S=/etc); cat $S/a'
    # The hook does not look past `do`, so this loop passes as it did before.
    # shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
    has_verdict allow 'for S in a b; do cat $S; done'
}

@test "tool-reroute/resolve rule 5: only live arithmetic inside double quotes blocks the marker" {
    # shellcheck disable=SC2016  # The arguments are parser input.
    assert_marker_after /marker ': "$LABEL"' ': "((note))"' ': "$$((note))"' \
        ': "\$((1 + 1))"' ": '\$((1 + 1))'" ': "$$[note]"' ': "\$[1 + 1]"' ": '\$[1 + 1]'"
    # shellcheck disable=SC2016
    assert_marker_after '$MARK' ': "$((1 + 1))"' ': "$[1 + 1]"'
}

@test "tool-reroute/resolve rule 5: arithmetic outside ((…)) and a decoded string block the marker" {
    # shellcheck disable=SC2016  # The arguments are parser input.
    assert_marker_after '$MARK' 'declare -i OTHER=1' 'typeset -i OTHER' 'typeset -F OTHER' 'integer OTHER' \
        'float OTHER' ': $[1 + 1]' ': $$$[1 + 1]' '[[ 1 -eq 1 ]]' '[[ -v OTHER ]]' '[[ -z x || -v OTHER ]]' \
        'OTHER[0]=x' ': ${OTHER[0]}' ': $OTHER[1]' ': ${OTHER:1}' 'let OTHER' 'let OTHER++' \
        ': "${(P)OTHER:=x}"' 'wait -p $"OTHER"' "OTHER=\$'\\123'"
    # shellcheck disable=SC2016
    assert_marker_after /marker 'declare OTHER=1' ': $$[note]' '[[ -f /note ]]' '[ -n note ]' \
        'grep -v note' 'grep -v test' ': ${OTHER:-note}' ': "${OTHER:-http://x}"' ': ${OTHER%%:*}' \
        "grep -c \$'\\t' /note"
    # Bash sets S in each command, so the scratch path is not the real target.
    unresolved "S=$SCRATCH; N=\$'\\123'; declare -i X=\${N}=1; echo x > \$S/out.txt" \
        "S=$SCRATCH; N=\$'\\123'; : \$[\${N}=1]; echo x > \$S/out.txt" \
        "S=$SCRATCH; P=XS; [[ \${P:1:1}=1 -eq 1 ]]; echo x > \$S/out.txt" \
        "S=$SCRATCH; : <<EOF
\$((S=5))
EOF
cat \$S/a.txt"
    # A quoted delimiter keeps the body literal, so the variable still resolves.
    pair allow "S=$SCRATCH; cat > \$S/intent.json <<'EOF'
\$((S=5))
EOF" "cat > $SCRATCH/intent.json <<'EOF'
\$((S=5))
EOF"
}

@test "tool-reroute/resolve rule 6: only a later plain \$NAME or \${NAME} resolves" {
    unresolved "cat \$S/a.txt; S=$SCRATCH" "S=$SCRATCH; cat \${S:-/etc}/a.txt" \
        "S=$SCRATCH; cat \${S%/}/a.txt" "S=$SCRATCH; cat \$SX/a.txt" \
        "S=$SCRATCH; cat \$S:h/a.txt" "S=$SCRATCH; cat \$S[1]/a.txt" \
        "S=$SCRATCH; cat \$\$S/a.txt" "S=$SCRATCH; cat \${S}:h/a.txt"
    # `\$\$` is the shell PID, so the token stays as written in the reason.
    # shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
    [[ "$(reason "$(out_for_safe "S=$SCRATCH; cat \$\$S/a.txt")")" == *'reads $$S/a.txt '* ]]
}

@test "tool-reroute/resolve rule 7: a \$ that is not an expansion keeps its segment as written" {
    # shellcheck disable=SC2016  # literal commands for the hook; nothing expands here.
    unresolved "S=$SCRATCH; cat '\$S/a.txt'" "S=$SCRATCH; cat \\\$S/a.txt" \
        "S=$SCRATCH; cat \"\\\$S/a.txt\"" "S=$SCRATCH; cat \"\$\"S/a.txt" \
        "S=$SCRATCH; cat \$'S'/a.txt" "S=$SCRATCH; SX=/etc; cat \"\$S\"X/a.txt" \
        "S=$SCRATCH; cat \$\"\"S/a.txt" "S=$SCRATCH; cat \$S/a.txt '\$1'" \
        "cat '\$S/a'" 'cat \$S/a'
}

@test "tool-reroute/resolve rule 8: a derived segment gets no resolution of its own" {
    unresolved "bash -c 'S=$SCRATCH; cat \$S/a.txt'" "S=$SCRATCH; bash -c 'cat \$S/a.txt'" \
        "S=$SCRATCH; bash <<'EOF'
cat \$S/a.txt
EOF" "bash <<EOF
S=$SCRATCH
EOF
cat \$S/a.txt"
    # A substituted outer token flows into the derived command.
    pair allow "S=$SCRATCH; bash -c \"cat \$S/a.txt\"" "bash -c \"cat $SCRATCH/a.txt\""
}

@test "tool-reroute/resolve: a .. after a resolved scratch variable cannot use the scratch exemption" {
    local uid variable literal
    uid=$(id -u)
    mkdir -p "$SCRATCH/a"
    pair deny "S=$SCRATCH/a; cat \$S/../../../../cwd/README.md" "cat $SCRATCH/a/../../../../cwd/README.md"
    pair deny "S=$SCRATCH/a; echo x > \$S/../../../../cwd/new.txt" "echo x > $SCRATCH/a/../../../../cwd/new.txt"
    variable=$(verdict "S=/tmp/claude-$uid/a; cat \$S/../../../etc/passwd") || return
    literal=$(verdict "cat /tmp/claude-$uid/a/../../../etc/passwd") || return
    [[ "$variable" == "$literal" ]]
}

@test "tool-reroute/resolve: resolution never turns an allowed command into a denied one" {
    # The hook does not see through a variable command word. That gap is not new.
    has_verdict allow "C=/bin/cat; \$C $W/README.md" || return
    has_verdict allow "C=/bin/cat; bash -c \"\$C $W/README.md\""
}

replace_fixture_hook() {
    rm "$DEPLOY/hooks/tool-reroute.sh" || return
    printf '%s\n' '#!/usr/bin/env bash' "$1" > "$DEPLOY/hooks/tool-reroute.sh"
    chmod +x "$DEPLOY/hooks/tool-reroute.sh"
}

assert_pair_rejects_allow() {
    run pair allow 'true' 'true'
    [ "$status" -ne 0 ] || return 1
    [[ "$output" == *'literal spelling is not allow'* ]]
}

@test "tool-reroute/resolve: a silent failing hook is not an allow" {
    replace_fixture_hook 'exit 7'
    assert_pair_rejects_allow
    run out_for_safe 'true'
    [ "$status" -eq 7 ]
    [ -n "$output" ]
}

@test "tool-reroute/resolve: a successful empty hook response is an allow" {
    run out_for_safe 'true'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    pair allow 'true' 'true'
}

@test "tool-reroute/resolve: a decision-free command rewrite is an allow verdict" {
    local cmd="cd $W && frobnicate --x"
    run out_for_safe "$cmd"
    [ "$status" -eq 0 ]
    jq -e '.hookSpecificOutput | .updatedInput.command == "frobnicate --x" and (has("permissionDecision") | not)' \
        <<<"$output" >/dev/null
    pair allow "$cmd" 'frobnicate --x'
}

@test "tool-reroute/resolve: a newline-only hook response is not an allow" {
    replace_fixture_hook 'printf "\n"'
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: a NUL-only hook response is not an allow" {
    replace_fixture_hook 'printf "\\000"'
    assert_pair_rejects_allow
}

ALLOW_RESPONSE='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'

@test "tool-reroute/resolve: an allow followed by a NUL byte is not an allow" {
    replace_fixture_hook "printf '%s\\000' '$ALLOW_RESPONSE'"
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow response can end in a newline" {
    replace_fixture_hook "printf '%s\\n' '$ALLOW_RESPONSE'"
    pair allow 'true' 'true'
}

@test "tool-reroute/resolve: malformed hook output is not an allow" {
    replace_fixture_hook 'echo "not-json{"'
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: unrelated JSON is not an allow" {
    replace_fixture_hook 'echo "{}"'
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow followed by malformed text is not an allow" {
    replace_fixture_hook "printf '%s\\n' '$ALLOW_RESPONSE' 'not-json{'"
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow followed by another JSON result is not an allow" {
    replace_fixture_hook "printf '%s\\n' '$ALLOW_RESPONSE' 'null'"
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow with a leading-zero timeout is not an allow" {
    local response='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"timeout":01}}}'
    replace_fixture_hook "printf '%s\\n' '$response'"
    assert_pair_rejects_allow
}

@test "tool-reroute/resolve: an allow with a NaN timeout is not an allow" {
    local response='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"timeout":NaN}}}'
    replace_fixture_hook "printf '%s\\n' '$response'"
    assert_pair_rejects_allow
}
