#!/bin/bash

select_outdated_brew_formulae() {
    local outdated="$1" formula
    [[ -n "$outdated" ]] || return 0
    outdated=$'\n'"$outdated"$'\n'
    while IFS= read -r formula; do
        [[ -n "$formula" ]] || continue
        if [[ "$outdated" == *$'\n'"$formula"$'\n'* ||
              "$outdated" == *$'\n'"${formula##*/}"$'\n'* ]]; then
            printf '%s\n' "$formula"
        fi
    done <<< "$2"$'\n'"$3"
}

mise_has_installed_backend() {
    local line backend
    while IFS= read -r line; do
        read -r backend _ <<< "$line"
        if [[ "$backend" == "$1" ]]; then
            return 0
        fi
    done <<< "$2"
    return 1
}
