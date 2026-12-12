#!/usr/bin/env bash
strip_ansi() { printf '%s' "$1" | sed $'s/\x1b\\[[0-9;]*m//g'; }

assert_sections() {
    local clean="$1" section
    shift
    for section in "$@"; do
        [[ "$clean" == *"$section"* ]] || { echo "Missing section: $section"; return 1; }
    done
}
