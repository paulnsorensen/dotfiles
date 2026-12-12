#!/usr/bin/env bash
set -eu

[[ $(uname -n) == crabbot ]] || exit 0
exec node "$(dirname "${BASH_SOURCE[0]}")/../lib/heavy-run.js"
