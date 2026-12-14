#!/usr/bin/env bash
# Refresh the native Hallouminate plugins without changing project installs.

hallouminate_plugin_source() {
    yq -e -r ".plugins.hallouminate.$2 | select(. != null and . != \"\")" "$1"
}

hallouminate_refresh_clone() {
    local url="$1" branch="$2" root="$HOME/.cache/ap/plugins/hallouminate"
    local origin current_branch changes
    if [[ ! -e "$root" && ! -L "$root" ]]; then
        mkdir -p "${root%/*}" &&
            GIT_TERMINAL_PROMPT=0 git clone --branch "$branch" -- "$url" "$root"
        return
    fi

    if [[ -L "$root" || ! -d "$root/.git" ]] ||
        ! origin=$(git -C "$root" config --get remote.origin.url) ||
        ! current_branch=$(git -C "$root" symbolic-ref --quiet --short HEAD) ||
        [[ "${origin%.git}" != "${url%.git}" || "$current_branch" != "$branch" ]]; then
        printf '  ERROR: Hallouminate marketplace at %s is not on the configured origin and branch. Left it unchanged.\n' "$root" >&2
        return 1
    fi
    changes=$(git -C "$root" status --porcelain) || return 1
    if [[ -n "$changes" ]]; then
        printf '  ERROR: Hallouminate marketplace at %s has local changes. Left it unchanged.\n' "$root" >&2
        return 1
    fi
    GIT_TERMINAL_PROMPT=0 git -C "$root" pull --ff-only --no-rebase origin "$branch"
}

hallouminate_update_claude() {
    claude plugin update hallouminate@hallouminate --scope user --json
}

hallouminate_update_codex() {
    local url="$1" branch="$2" marketplaces source_type source_path
    marketplaces=$(codex plugin marketplace list --json) || return 1
    source_type=$(jq -r '.marketplaces[] | select(.name == "hallouminate") | .marketplaceSource.sourceType // "unknown"' <<<"$marketplaces") || return 1
    source_path=$(jq -r '.marketplaces[] | select(.name == "hallouminate") | .marketplaceSource.source // ""' <<<"$marketplaces") || return 1
    if [[ -z "$source_type" ]]; then
        codex plugin marketplace add "$url" --ref "$branch" --json || return 1
    elif [[ "$source_type" == git && "${source_path%.git}" == "${url%.git}" ]]; then
        codex plugin marketplace upgrade hallouminate --json || return 1
    elif [[ "$source_type" == local && "$source_path" == "$HOME/.cache/ap/plugins/hallouminate" ]]; then
        if [[ "${3:-}" != refreshed ]]; then
            hallouminate_refresh_clone "$url" "$branch" || return 1
        fi
    else
        echo '  ERROR: Codex Hallouminate uses a different marketplace. Left it unchanged.' >&2
        return 1
    fi
    codex plugin add hallouminate@hallouminate --json
}

hallouminate_prepare_plugins() {
    command -v claude >/dev/null 2>&1 || return 0
    local url branch
    url=$(hallouminate_plugin_source "$1" git) || return 1
    branch=$(hallouminate_plugin_source "$1" branch) || return 1
    hallouminate_refresh_clone "$url" "$branch"
}

hallouminate_update_plugins() {
    local url branch rc="$2" refreshed=
    if command -v claude >/dev/null 2>&1 && [[ "$rc" == 0 ]]; then
        refreshed=refreshed
        hallouminate_update_claude || rc=1
    fi
    if command -v codex >/dev/null 2>&1; then
        url=$(hallouminate_plugin_source "$1" git) || return 1
        branch=$(hallouminate_plugin_source "$1" branch) || return 1
        hallouminate_update_codex "$url" "$branch" "$refreshed" || rc=1
    fi
    return "$rc"
}
