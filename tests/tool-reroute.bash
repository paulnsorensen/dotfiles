# Shared fixture for the tool-reroute Bats suites.
# Load it after test_helper: load test_helper; load tool-reroute
# shellcheck disable=SC2034  # the loading suites use these values

HOOK_SH="$REAL_DOTFILES_DIR/agents/hooks/tool-reroute.sh"
HOOK_JS="$REAL_DOTFILES_DIR/agents/lib/tool-reroute.js"
MOD_DIR="$REAL_DOTFILES_DIR/agents/lib/tool-reroute"

setup_file() {
    export GUARD_MASTER="$BATS_FILE_TMPDIR/guard-mocks"
    mkdir -p "$GUARD_MASTER/hooks" "$GUARD_MASTER/lib/tool-reroute"
    cp "$HOOK_SH" "$GUARD_MASTER/hooks/tool-reroute.sh"
    cp "$HOOK_JS" "$GUARD_MASTER/lib/tool-reroute.js"
    cp "$MOD_DIR"/*.js "$GUARD_MASTER/lib/tool-reroute/"
    cp "$REAL_DOTFILES_DIR/agents/lib/jsonl-log.js" "$GUARD_MASTER/lib/jsonl-log.js"
    chmod +x "$GUARD_MASTER/hooks/tool-reroute.sh"
}

# Symlink the setup_file-built master into a deploy root. Measurements showed
# a first-exec delay for fresh script inodes. Symlinking reuses the target inode
# and improved timings; the mechanism is unspecified.
deploy_reroute() {
    local root="$1"
    mkdir -p "$root/hooks" "$root/lib/tool-reroute"
    ln -s "$GUARD_MASTER/hooks/tool-reroute.sh" "$root/hooks/tool-reroute.sh"
    ln -s "$GUARD_MASTER/lib/tool-reroute.js" "$root/lib/tool-reroute.js"
    ln -s "$GUARD_MASTER/lib/jsonl-log.js" "$root/lib/jsonl-log.js"
    local f
    for f in "$GUARD_MASTER/lib/tool-reroute/"*; do
        ln -s "$f" "$root/lib/tool-reroute/$(basename "$f")"
    done
}

setup() {
    setup_test_env
    # Mirror the deployed layout: <root>/hooks/<bridge> + <root>/lib/<logic>
    # + <root>/lib/tool-reroute/<modules>. The bridge defaults to Claude.
    DEPLOY="$TEST_HOME/.claude"
    deploy_reroute "$DEPLOY"
    # A real dir stands in as the event cwd. README.md is over the 16 KiB
    # small-file limit, so shell reads of it still deny; small.txt is under it.
    W="$BATS_TEST_TMPDIR/cwd"
    mkdir -p "$W/dir"
    head -c 20480 /dev/zero | tr '\0' 'x' > "$W/README.md"
    printf 'tiny\n' > "$W/small.txt"
    printf 'tiny\n' > "$W/dir/inner.txt"
    export TMPDIR="$BATS_TEST_TMPDIR/tmp"
    SCRATCH="$TMPDIR/claude-$(id -u)/session"
    mkdir -p "$SCRATCH"
    chmod 0755 "$TMPDIR"
    export CLAUDE_TOOL_REROUTE_LOG_DIR="$BATS_TEST_TMPDIR/reroute-log"
}

teardown() { teardown_test_env; }

# Raw hook stdout for a Bash command event (empty when allowed with no rewrite).
out_for_safe() {
    local cmd="$1" json hook_status
    json=$(jq -nc --arg c "$cmd" --arg w "$W" \
        '{tool_name:"Bash", tool_input:{command:$c}, cwd:$w}') || return
    "$DEPLOY/hooks/tool-reroute.sh" <<<"$json" || {
        hook_status=$?
        # Keep stdout nonempty so callers that only check for empty output fail.
        printf 'hook exited with status %s\n' "$hook_status"
        return "$hook_status"
    }
}

decision() { jq -r '.hookSpecificOutput.permissionDecision' <<<"$1"; }
reason()   { jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$1"; }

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
