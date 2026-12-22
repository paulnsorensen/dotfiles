#!/usr/bin/env bash
# Keeps the runtime of each `just check` leg, so later runs can be compared.
# tests/check-affected.sh sources this file after GNU parallel finishes.

# append_leg_log JOBLOG STARTED
# Appends each GNU parallel joblog row after STARTED, the run's start time in
# epoch seconds, to CHECK_LEG_LOG (default ~/.cache/codex-tmp/check-legs.tsv).
# An empty CHECK_LEG_LOG turns this off. A failure prints one warning and
# returns 0, so the log never changes the gate's result.
append_leg_log() {
    local joblog="$1" started="$2"
    local default="$HOME/.cache/codex-tmp/check-legs.tsv"
    local log="${CHECK_LEG_LOG-$default}"
    [[ -n "$log" ]] || return 0
    if [[ "$log" == "$default" ]]; then
        # qrun also makes this directory, but `just check` runs without qrun.
        (umask 077 && mkdir -p "${log%/*}") 2>/dev/null || true
    fi
    # Opening a FIFO or a device to append can block, so write only to a
    # regular file or a new one.
    if [[ -e "$log" && ! -f "$log" ]]; then
        echo "check: leg log is not a regular file, skipped: $log" >&2
        return 0
    fi
    # The last column names changed paths, so keep a new file private.
    if ! (umask 077 && awk -v run="$started" 'NR > 1 { print run "\t" $0 }' "$joblog" >>"$log") 2>/dev/null; then
        echo "check: could not write leg log: $log" >&2
    fi
    return 0
}
