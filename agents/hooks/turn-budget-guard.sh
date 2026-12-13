#!/usr/bin/env bash
# PreToolUse / PostToolUse / SubagentStop hook: enforce a per-sub-agent
# context-token ceiling. The logic lives in the sibling Node module
# (lib/turn-budget-guard.js); this bridge exists so the entry deploys as a
# `.sh` that runs correctly whether invoked directly via shebang or as
# `bash <path>` — a `.js` script entry would break under the latter.
#
# Self-locating (same rationale as sensitive-file-guard.sh): anchor to the
# deployed path so the same file works under ~/.claude and ~/.codex. Sync
# deploys lib/turn-budget-guard.js beside this script: all of agents/lib for
# ~/.claude, and the registry's `shared_assets` for ~/.codex.
#
# Fail-open: a missing logic file or absent node must never block a tool
# call — the guard caps runaways, it must not become a denial-of-service.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(dirname "$SCRIPT_DIR")"  # e.g. ~/.claude or the plugin root
LOGIC="$HARNESS_ROOT/lib/turn-budget-guard.js"

[[ -f "$LOGIC" ]] || exit 0
command -v node >/dev/null 2>&1 || exit 0

# exec so the hook stdin/stdout flow straight through to Node.
exec node "$LOGIC"
