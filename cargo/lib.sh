#!/bin/bash

cargo_sync() (
    local cargo_dir=$1 source_config=$2 host_os=$3
    local target="$cargo_dir/config.toml" staging first_line=''
    local marker='# Rendered by dotfiles cargo/.sync'
    local note='# Edit cargo/config.toml in the dotfiles clone, then run dots sync. Sync replaces local edits.'

    mkdir -p "$cargo_dir"
    if [[ -L "$target" ]]; then
        if [[ "$host_os" != Linux && "$(readlink "$target")" == "$source_config" ]]; then
            return
        fi
    elif [[ -e "$target" ]]; then
        if [[ ! -f "$target" ]]; then
            printf 'Cannot replace non-file Cargo config: %s\n' "$target" >&2
            return 1
        fi
        IFS= read -r first_line < "$target" || :
        if [[ "$first_line" != "$marker" && ( -e "$target.bak" || -L "$target.bak" ) ]]; then
            printf 'Cannot back up Cargo config: %s.bak already exists\n' "$target" >&2
            return 1
        fi
    fi

    staging=$(mktemp -d "$cargo_dir/.dotfiles-config.XXXXXX")
    trap 'rm -f "$staging/config.toml"; rmdir "$staging"' EXIT
    if [[ "$host_os" == Linux ]]; then
        if [[ ! -r "$source_config" ]]; then
            printf 'Cannot read Cargo config source: %s\n' "$source_config" >&2
            return 1
        fi
        # Bound peak memory on Linux. Leave Cargo's job default on other hosts.
        if ! {
            printf '%s\n' "$marker" "$note"
            awk '1; /^\[build\]$/ { print "jobs = 6"; added = 1 } END { exit !added }' "$source_config"
        } > "$staging/config.toml"; then
            printf 'Cannot add jobs = 6: %s has no exact [build] line\n' "$source_config" >&2
            return 1
        fi
    else
        ln -s "$source_config" "$staging/config.toml"
    fi

    if [[ -L "$target" ]]; then
        rm "$target"
    elif [[ -e "$target" && "$first_line" != "$marker" ]]; then
        echo '  Backing up existing config.toml'
        mv "$target" "$target.bak"
    fi
    mv -f "$staging/config.toml" "$target"
    echo 'Cargo config synced'
)
