#!/usr/bin/env bash
# PermissionRequest / PermissionDenied hook: append the event to
# events.jsonl for observability. The logic lives in the sibling Node module
# (lib/permission-log.js). Resolve it relative to the deployed script so
# both direct invocation and `bash <path>` find the same module.
#
# Fail-open: a missing logic file or absent node must never block a
# permission decision — the hook only observes, it must not become a
# denial-of-service. Stdout is always empty and the exit code always 0.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(dirname "$SCRIPT_DIR")"
LOGIC="$HARNESS_ROOT/lib/permission-log.js"

[[ -f "$LOGIC" ]] || exit 0
command -v node >/dev/null 2>&1 || exit 0

# exec so the event stdin flows straight through to Node.
exec node "$LOGIC"
