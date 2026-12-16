#!/usr/bin/env bats
# Tests for the native module and dispatcher hardening of the tool-reroute hook.
#   agents/lib/tool-reroute/native.js — Claude plan/memory, Codex temp-root drift
#   agents/lib/tool-reroute.js        — kill switch, strip output, null stdin
#   agents/lib/jsonl-log.js           — bounded secret scrubbing
#   tests/tool-reroute-fixture.bash   — shared deployed hook and scratch repo

load test_helper
load tool-reroute-fixture

# ── Claude: plan files and auto-memory pass ───────────────────────────────

@test "native: Write to the Claude plan file passes" {
    hook claude Write "$(jq -nc --arg p "$HOME/.claude/plans/x.md" '{file_path:$p, content:"x"}')"
    [ -z "$output" ]
}

@test "native: Edit and MultiEdit on auto-memory pass" {
    local p="$HOME/.claude/projects/-Users-me-repo/memory/note.md" tool
    for tool in Edit MultiEdit Write; do
        hook claude "$tool" "$(jq -nc --arg p "$p" '{file_path:$p}')"
        [ -z "$output" ] || { echo "not passed: $tool" >&2; return 1; }
    done
}

@test "native: Read of a plan file passes" {
    hook claude Read "$(jq -nc --arg p "$HOME/.claude/plans/x.md" '{file_path:$p}')"
    [ -z "$output" ]
}

@test "native: Write to a repo file still denies" {
    hook claude Write "$(jq -nc --arg p "$REPO/a.txt" '{file_path:$p, content:"x"}')"
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == *tilth_write* ]]
}

@test "native: dot-dot escape from the plans dir denies" {
    hook claude Write "$(jq -nc --arg p "$HOME/.claude/plans/../settings.json" '{file_path:$p}')"
    [ "$(decision)" = "deny" ]
}

@test "native: a path that only resembles memory denies" {
    hook claude Write "$(jq -nc --arg p "$HOME/.claude/projects/p/notmemory/x.md" '{file_path:$p}')"
    [ "$(decision)" = "deny" ]
    hook claude Write "$(jq -nc --arg p "$HOME/.claude/plans-evil/x.md" '{file_path:$p}')"
    [ "$(decision)" = "deny" ]
}

@test "native: apply_patch always denies, even with a plan-like path" {
    hook codex apply_patch '{"command":"*** Begin Patch"}'
    [ "$(decision)" = "deny" ]
}

@test "native: the Grep and Glob tools deny from native with the tilth_search message" {
    hook claude Grep '{"pattern":"foo"}'
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == *tilth_search* ]]
    hook claude Glob '{"pattern":"**/*.js"}'
    [ "$(decision)" = "deny" ]
}

# Drift check. The hook root and the codex.yaml value are equal only when a
# path under the yaml root allows and a path in its parent directory denies.
@test "codex tilth_write: the hook temp root equals the codex.yaml TMPDIR" {
    unset TMPDIR
    local yaml="$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/codex.yaml" want root
    want=$(yq -r '.codex.config.shell_environment_policy.set.TMPDIR' "$yaml")
    [[ "$want" == \~/?* ]]
    yq -e ".codex.config.sandbox_workspace_write.writable_roots[] | select(. == \"$want\")" "$yaml" >/dev/null
    root="$FAKE_HOME/${want#\~/}"
    HOME="$FAKE_HOME" hook codex mcp__tilth__tilth_write "$(tilth_write_input "$root/probe/x")"
    [ -z "$output" ]
    HOME="$FAKE_HOME" hook codex mcp__tilth__tilth_write "$(tilth_write_input "${root%/*}/probe-x")"
    [ "$(decision)" = "deny" ]
}


# ── dispatcher: strip, null stdin, kill switch, timing ────────────────────

@test "strip-only cd hit emits updatedInput on claude and nothing on codex" {
    hook claude Bash "$(jq -nc --arg c "cd $REPO && ls" '{command:$c}')"
    [ "$(jq -r '.hookSpecificOutput.updatedInput.command' <<<"$output")" = "ls" ]
    hook codex Bash "$(jq -nc --arg c "cd $REPO && ls" '{command:$c}')"
    [ -z "$output" ]
}

@test "cd-git rewrite reason names the original and the wt-git command" {
    hook claude Bash '{"command":"cd /r && git status"}'
    [ "$(decision)" = "allow" ]
    [ "$(reason)" = "tool-reroute: cd /r && git status → wt-git /r status" ]
}

@test "null and non-object stdin exit 0 with no output" {
    local s
    for s in null 42 '"str"' '[]'; do
        run bash -c "printf '%s' '$s' | '$DEPLOY/hooks/tool-reroute.sh'"
        [ "$status" -eq 0 ]
        [ -z "$output" ] || { echo "output for $s" >&2; return 1; }
    done
}

@test "kill switch disables the hook" {
    local v json
    json=$(jq -nc '{tool_name:"Grep", tool_input:{pattern:"x"}, cwd:"/tmp"}')
    for v in 0 false off no OFF; do
        # shellcheck disable=SC2016  # $1/$2 expand inside the inner bash, by design
        run env DOTFILES_TOOL_REROUTE="$v" bash -c 'printf "%s" "$1" | "$2"' bash "$json" "$DEPLOY/hooks/tool-reroute.sh"
        [ "$status" -eq 0 ]
        [ -z "$output" ] || { echo "not disabled: $v" >&2; return 1; }
    done
    # shellcheck disable=SC2016  # $1/$2 expand inside the inner bash, by design
    run env DOTFILES_TOOL_REROUTE=1 bash -c 'printf "%s" "$1" | "$2"' bash "$json" "$DEPLOY/hooks/tool-reroute.sh"
    [ "$(decision)" = "deny" ]
}

@test "deny reasons retain Tilth guidance without kill-switch advice" {
    local harness guidance
    for harness in claude codex; do
        hook "$harness" Grep '{"pattern":"foo"}'
        [ "$(decision)" = "deny" ]
        guidance=$(reason)
        [[ "$guidance" == *"mcp__tilth__tilth_search"* ]]
        [[ "$guidance" == *"ask the user"* ]]
        [[ "$guidance" != *"DOTFILES_TOOL_REROUTE=0"* ]]
    done
}

# The bound is the 5 s hook timeout, not a speed target: the quadratic scrub
# took ~17 s here. $SECONDS has whole-second steps and the full suite runs in
# parallel, so the check allows up to 3 s.
@test "a 50K-char command finishes inside the hook timeout and still denies" {
    local cmd start elapsed
    cmd="cat $(head -c 50000 /dev/zero | tr '\0' 'a')"
    start=$SECONDS
    hook claude Bash "$(jq -nc --arg c "$cmd" '{command:$c}')"
    elapsed=$((SECONDS - start))
    [ "$elapsed" -lt 4 ] || { echo "took ${elapsed}s" >&2; return 1; }
    [ "$(decision)" = "deny" ]
}

@test "long deny reasons keep the Run instead call under the raised cap" {
    local p="$REPO/$(head -c 600 /dev/zero | tr '\0' 'd')/f.txt"
    hook claude Read "$(jq -nc --arg p "$p" '{file_path:$p}')"
    [[ "$(reason)" == *tilth_read* ]]
    [[ "$(reason)" == *'Append #start-end'* ]]
}

@test "near-cap Read deny keeps the complete Tilth call" {
    local p="/$(head -c 920 /dev/zero | tr '\0' 'd')/f.txt" guidance expected cwd
    expected="mcp__tilth__tilth_read(paths:[$(jq -nc --arg p "$p" '$p')], cwd:\"<checkout>\")"
    for cwd in "/tmp/$(printf '%027d' 0)" "/var/folders/$(printf '%059d' 0)"; do
        hook claude Read "$(jq -nc --arg p "$p" '{file_path:$p}')" "$cwd"
        [ "$(decision)" = "deny" ]
        guidance=$(reason)
        [[ "$guidance" == *"$expected"* ]]
        [ "${#guidance}" -le 2000 ]
    done
}

# ── Codex: shell write-redirect guidance respects root approval ──────

@test "io: a Codex write-redirect deny keeps Tilth guidance without root-bypass advice" {
    hook codex Bash '{"command":"echo hi > /tmp/zzz.txt"}'
    [ "$(decision)" = "deny" ]
    [[ "$(reason)" == *"mcp__tilth__tilth_write(edits:"* ]]
    [[ "$(reason)" == *"ask the user"* ]]
    [[ "$(reason)" != *"DOTFILES_WRITE_GUARD_ALLOW"* ]]
}

@test "native: Claude scratch Read, Write, Edit, and MultiEdit pass; lookalikes deny" {
    export TMPDIR="$BATS_TEST_TMPDIR/tmp"
    local tool uid scratch; uid=$(id -u); scratch="$TMPDIR/claude-$uid/session/a.txt"
    mkdir -p "${scratch%/*}"
    for tool in Read Write Edit MultiEdit; do
        hook claude "$tool" "$(jq -nc --arg f "$scratch" '{file_path:$f}')"
        [[ -z "$output" ]] || { echo "expected pass: $tool" >&2; return 1; }
    done
    local bad
    # shellcheck disable=SC2016 # a literal $UID is the unexpanded-path case under test
    for bad in "/tmp/claude-$uid/../a.txt" "/tmp/claude-$((uid + 1))/a.txt" "/tmp/claude-$uid" '/tmp/claude-$UID/a.txt'; do
        hook claude Write "$(jq -nc --arg f "$bad" '{file_path:$f}')"
        [[ "$(decision)" == "deny" ]] || { echo "expected deny: $bad" >&2; return 1; }
    done
    hook claude Write '{"file_path":"../../tmp/claude-1/x"}' "$REPO"
    [[ "$(decision)" == "deny" ]]
}

@test "native: scratch symlinks to outside files and new files deny" {
    export TMPDIR="$BATS_TEST_TMPDIR/tmp"
    local scratch="$TMPDIR/claude-$(id -u)" tool target
    mkdir -p "$scratch"
    ln -s "$REPO" "$scratch/outside"
    printf 'x\n' > "$REPO/existing.txt"
    ln -s "$REPO/new.txt" "$scratch/dangling.txt"
    for tool in Read Write Edit MultiEdit; do
        for target in "$scratch/outside/existing.txt" "$scratch/outside/new.txt" "$scratch/dangling.txt"; do
            hook claude "$tool" "$(jq -nc --arg f "$target" '{file_path:$f}')"
            [[ "$(decision)" == "deny" ]] || { echo "expected deny: $tool $target" >&2; return 1; }
        done
    done
}

@test "native: a scratch path under a new directory passes; hard links and dangling parents deny" {
    export TMPDIR="$BATS_TEST_TMPDIR/tmp"
    local scratch="$TMPDIR/claude-$(id -u)" tool target
    mkdir -p "$scratch"
    for tool in Write Edit; do
        hook claude "$tool" "$(jq -nc --arg f "$scratch/newdir/deeper/new.txt" '{file_path:$f}')"
        [[ -z "$output" ]] || { echo "expected pass: $tool new dir" >&2; return 1; }
    done
    printf 'x\n' > "$REPO/linked-src.txt"
    ln "$REPO/linked-src.txt" "$scratch/hard.txt"
    ln -s "$REPO/missing-dir" "$scratch/dangling-dir"
    for tool in Read Write Edit MultiEdit; do
        for target in "$scratch/hard.txt" "$scratch/dangling-dir/new.txt"; do
            hook claude "$tool" "$(jq -nc --arg f "$target" '{file_path:$f}')"
            [[ "$(decision)" == "deny" ]] || { echo "expected deny: $tool $target" >&2; return 1; }
        done
    done
}

@test "native: a scratch symlink followed by .. cannot reach outside the scratch root" {
    export TMPDIR="$BATS_TEST_TMPDIR/tmp"
    local scratch="$TMPDIR/claude-$(id -u)" tool
    mkdir -p "$scratch"
    ln -s "$REPO" "$scratch/link"
    for tool in Read Write Edit MultiEdit; do
        hook claude "$tool" "$(jq -nc --arg f "$scratch/link/../new.txt" '{file_path:$f}')"
        [[ "$(decision)" == "deny" ]] || { echo "expected deny: $tool" >&2; return 1; }
    done
}

# ── Read of Claude's persisted tool output and of skill/plugin files ──────

@test "native: Read passes for persisted tool results and skill or plugin reference files" {
    local p
    for p in "$HOME/.claude/projects/-Users-me-repo/sess-1/tool-results/toolu_1.txt" \
        "$HOME/.claude/projects/-Users-me-repo/tool-results/toolu_1.txt" \
        "$HOME/.claude/skills/cook/SKILL.md" "$HOME/.claude/skills/cook/references/a.md" \
        "$HOME/.claude/plugins/cache/x/y/README.md"; do
        mkdir -p "${p%/*}"; printf 'x\n' > "$p"
        hook claude Read "$(jq -nc --arg f "$p" '{file_path:$f}')"
        [[ -z "$output" ]] || { echo "expected pass: $p" >&2; return 1; }
    done
}

# shellcheck disable=SC2016,SC2088  # literal unexpanded paths are the case under test
@test "native: Read still denies settings, repo files, and lookalikes of the new paths" {
    mkdir -p "$HOME/.claude/projects/p/s" "$HOME/.claude/skills" "$HOME/.claude/plugins" "$HOME/.claude/skills-evil"
    printf '{}\n' > "$HOME/.claude/settings.json"
    printf 'x\n' > "$REPO/src.ts"
    printf 'x\n' > "$HOME/.claude/projects/p/s/transcript.jsonl"
    printf 'x\n' > "$HOME/.claude/skills-evil/a.md"
    local p
    for p in "$HOME/.claude/settings.json" "$REPO/src.ts" "$HOME/.claude/projects/p/s/transcript.jsonl" \
        "$HOME/.claude/projects/p/tool-results" "$HOME/.claude/skills-evil/a.md" \
        "$HOME/.claude/skills/../settings.json" "$HOME/.claude/plugins/../settings.json" \
        "$HOME/.claude/projects/p/s/tool-results/../transcript.jsonl" \
        '$HOME/.claude/skills/a.md' '~/.claude/skills/a.md' '.claude/skills/a.md'; do
        hook claude Read "$(jq -nc --arg f "$p" '{file_path:$f}')"
        [[ "$(decision)" == "deny" ]] || { echo "expected deny: $p" >&2; return 1; }
    done
}

@test "native: Read allows only regular single-link files at the saved result depth" {
    local dir="$HOME/.claude/projects/p/s/tool-results" p
    mkdir -p "$dir/nested"
    printf 'x\n' > "$REPO/secret.txt"
    ln -s "$REPO/secret.txt" "$dir/link.txt"
    ln "$REPO/secret.txt" "$dir/hard.txt"
    printf 'x\n' > "$dir/nested/t.txt"
    printf 'x\n' > "$dir/t.txt"
    mkfifo "$dir/pipe"
    hook claude Read "$(jq -nc --arg f 's/tool-results/t.txt' '{file_path:$f}')" "$dir/../.."
    [[ -z "$output" ]]
    for p in "$dir" "$dir/nested" "$dir/nested/t.txt" "$dir/link.txt" "$dir/hard.txt" \
        "$dir/pipe" "$dir/t.txt/" "$dir/missing.txt"; do
        hook claude Read "$(jq -nc --arg f "$p" '{file_path:$f}')" || return 1
        [[ "$(decision)" == "deny" ]] || { echo "expected deny: $p" >&2; return 1; }
    done
}

@test "native: Read denies non-Markdown and escaped skill or plugin references" {
    local claude="$HOME/.claude" p
    mkdir -p "$claude/skills/cook" "$claude/plugins" "$REPO/ref"
    printf 'x\n' > "$REPO/ref/outside.md"
    printf 'x\n' > "$claude/skills/cook/config.json"
    ln -s "$REPO/ref/outside.md" "$claude/skills/cook/link.md"
    ln -s "$REPO/ref" "$claude/plugins/link"
    ln "$REPO/ref/outside.md" "$claude/skills/cook/hard.md"
    for p in "$claude/skills/cook" "$claude/skills/cook/missing.md" \
        "$claude/skills/cook/config.json" "$claude/skills/cook/link.md" \
        "$claude/skills/cook/hard.md" "$claude/plugins/link/outside.md"; do
        hook claude Read "$(jq -nc --arg f "$p" '{file_path:$f}')" || return 1
        [[ "$(decision)" == "deny" ]] || { echo "expected deny: $p" >&2; return 1; }
    done
}

@test "native: a linked .claude root does not grant reads outside HOME" {
    export HOME="$BATS_TEST_TMPDIR/other-home"
    mkdir -p "$HOME" "$REPO/app/skills/cook" "$REPO/app/projects/p/tool-results"
    ln -s "$REPO/app" "$HOME/.claude"
    printf 'x\n' > "$REPO/app/skills/cook/SKILL.md"
    printf 'x\n' > "$REPO/app/projects/p/tool-results/t.txt"
    local p
    for p in "$HOME/.claude/skills/cook/SKILL.md" "$HOME/.claude/projects/p/tool-results/t.txt"; do
        hook claude Read "$(jq -nc --arg f "$p" '{file_path:$f}')" || return 1
        [[ "$(decision)" == "deny" ]] || { echo "expected deny: $p" >&2; return 1; }
    done
}

@test "native: Write, Edit, and MultiEdit stay denied under skills, plugins, and tool-results" {
    local tool p
    for p in "$HOME/.claude/skills/cook/SKILL.md" "$HOME/.claude/plugins/x/README.md" \
        "$HOME/.claude/projects/p/s/tool-results/t.txt"; do
        mkdir -p "${p%/*}"
        printf 'x\n' > "$p"
        for tool in Write Edit MultiEdit; do
            hook claude "$tool" "$(jq -nc --arg f "$p" '{file_path:$f}')" || return 1
            [[ "$(decision)" == "deny" ]] || { echo "expected deny: $tool $p" >&2; return 1; }
        done
    done
}
