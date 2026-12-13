#!/usr/bin/env bash
# PreToolUse hook: on crabbot, require heavy-run around each build or test.
# The classifier is the sibling Node module (lib/heavy-run.js).
#
# Fail-open: a missing logic file or absent node must never block a tool call.

set -u

[[ $(uname -n 2>/dev/null) == crabbot ]] || exit 0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(dirname "$SCRIPT_DIR")"  # ~/.claude or ~/.codex
LOGIC="$HARNESS_ROOT/lib/heavy-run.js"

[[ -f "$LOGIC" ]] || exit 0
command -v node >/dev/null 2>&1 || exit 0

# exec so the PreToolUse stdin/stdout flow straight through to Node.
exec node "$LOGIC"
