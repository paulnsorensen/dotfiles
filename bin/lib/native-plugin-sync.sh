#!/usr/bin/env bash
# Refresh registry-owned marketplaces and user installs. Do not remove registrations.

native_plugin_refresh_clone() {
    local root="$1" url="$2" branch="$3" origin current_branch changes
    if [[ ! -e "$root" && ! -L "$root" ]]; then
        mkdir -p "${root%/*}" &&
            GIT_TERMINAL_PROMPT=0 git clone --branch "$branch" -- "$url" "$root"
        return
    fi

    if [[ -L "$root" || ! -d "$root/.git" ]] ||
        ! origin=$(git -C "$root" config --get remote.origin.url) ||
        ! current_branch=$(git -C "$root" symbolic-ref --quiet --short HEAD) ||
        [[ "${origin%.git}" != "${url%.git}" || "$current_branch" != "$branch" ]]; then
        printf '  ERROR: Marketplace at %s is not on the configured origin and branch. Left it unchanged.\n' "$root" >&2
        return 1
    fi
    changes=$(git -C "$root" status --porcelain) || return 1
    if [[ -n "$changes" ]]; then
        printf '  ERROR: Marketplace at %s has local changes. Left it unchanged.\n' "$root" >&2
        return 1
    fi
    GIT_TERMINAL_PROMPT=0 git -C "$root" fetch -- origin "refs/heads/$branch" || return 1
    if ! git -C "$root" merge-base --is-ancestor HEAD FETCH_HEAD; then
        printf '  ERROR: Marketplace at %s has local commits. Left it unchanged.\n' "$root" >&2
        return 1
    fi
    git -C "$root" merge --ff-only FETCH_HEAD
}

native_plugin_marketplace_name() {
    local key="$1" manifest="$2"
    jq -er --arg key "$key" '
        select(any(.plugins[]?; .name == $key))
        | .name | select(type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$"))
    ' "$manifest" || {
        printf '  ERROR: Cannot resolve plugin %s in %s.\n' "$key" "$manifest" >&2
        return 1
    }
}

native_plugin_update_claude() {
    local key="$1" root="$2" name source id
    local plugin_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins"
    local known="$plugin_dir/known_marketplaces.json" installed="$plugin_dir/installed_plugins.json"
    name=$(native_plugin_marketplace_name "$key" "$root/.claude-plugin/marketplace.json") || return 1
    id="$key@$name"
    if [[ ! -f "$known" ]] || jq -e --arg name "$name" 'has($name) | not' "$known" >/dev/null; then
        claude plugin marketplace add "$root" || return 1
    fi
    source=$(jq -er --arg name "$name" '.[$name].source | select(.source == "directory") | .path' "$known") || return 1
    if [[ "$source" != "$root" ]]; then
        printf '  ERROR: Claude marketplace %s does not use %s. Left it unchanged.\n' "$name" "$root" >&2
        return 1
    fi
    if [[ -f "$installed" ]] && jq -e --arg id "$id" 'any(.plugins[$id][]?; .scope == "user")' "$installed" >/dev/null; then
        claude plugin update "$id" --scope user --json
    else
        claude plugin install "$id" --scope user --json
    fi
}

native_plugin_update_codex() {
    local key="$1" root="$2" url="$3" branch="$4" name marketplaces registration source_type source_path snapshot snapshot_branch ref
    local config="${CODEX_HOME:-$HOME/.codex}/config.toml"
    name=$(native_plugin_marketplace_name "$key" "$root/.agents/plugins/marketplace.json") || return 1
    marketplaces=$(codex plugin marketplace list --json) || return 1
    registration=$(jq -c --arg name "$name" '.marketplaces[] | select(.name == $name)' <<<"$marketplaces") || return 1
    if [[ -z "$registration" ]]; then
        if [[ -n "$url" ]]; then
            codex plugin marketplace add "$url" --ref "$branch" --json || return 1
        else
            codex plugin marketplace add "$root" --json || return 1
        fi
    else
        source_type=$(jq -r '.marketplaceSource.sourceType // ""' <<<"$registration") || return 1
        source_path=$(jq -r '.marketplaceSource.source // ""' <<<"$registration") || return 1
        if [[ "$source_type" == git && -n "$url" && "${source_path%.git}" == "${url%.git}" ]]; then
            if [[ -f "$config" ]]; then
                ref=$(MARKETPLACE_NAME="$name" yq -p toml -o yaml -r '.marketplaces[strenv(MARKETPLACE_NAME)].ref // ""' "$config") || return 1
                if [[ -n "$ref" && "$ref" != "$branch" && "$ref" != "refs/heads/$branch" ]]; then
                    printf '  ERROR: Codex marketplace %s uses ref %s, not branch %s. Left it unchanged.\n' "$name" "$ref" "$branch" >&2
                    return 1
                fi
            fi
            snapshot=$(jq -er '.root' <<<"$registration") || return 1
            if ! snapshot_branch=$(git -C "$snapshot" symbolic-ref --quiet --short HEAD) ||
                [[ "$snapshot_branch" != "$branch" ]]; then
                printf '  ERROR: Codex marketplace %s is not on branch %s. Left it unchanged.\n' "$name" "$branch" >&2
                return 1
            fi
            codex plugin marketplace upgrade "$name" --json || return 1
            if ! snapshot_branch=$(git -C "$snapshot" symbolic-ref --quiet --short HEAD) ||
                [[ "$snapshot_branch" != "$branch" ]]; then
                printf '  ERROR: Codex marketplace %s no longer follows %s. Not updating the plugin.\n' "$name" "$branch" >&2
                return 1
            fi
        elif [[ "$source_type" != local || "$source_path" != "$root" ]]; then
            printf '  ERROR: Codex marketplace %s uses a different source. Left it unchanged.\n' "$name" >&2
            return 1
        fi
    fi
    codex plugin add "$key@$name" --json
}

native_plugins_prepare() {
    local registry="$1" data entries entry key url branch root claude codex
    local has_claude=false has_codex=false
    native_plugin_ready=()
    command -v claude >/dev/null 2>&1 && has_claude=true
    command -v codex >/dev/null 2>&1 && has_codex=true
    if ! $has_claude && ! $has_codex; then return 0; fi

    data=$(yq -o=json '.plugins' "$registry") || return 1
    entries=$(jq -c --argjson claude "$has_claude" --argjson codex "$has_codex" '
        to_entries[]
        | .value as $v
        | (if $v.native == true then ($v.harnesses // [])
           elif ($v.native | type) == "array" then $v.native
           else [] end) as $native
        | . + {
            claude: ($claude and (($native | index("claude")) != null or $v.claude_native == true)),
            codex: ($codex and (($native | index("codex")) != null))
          }
        | select(.claude or .codex)
    ' <<<"$data") || return 1

    local rc=0
    while IFS= read -r entry; do
        [[ -n "$entry" ]] || continue
        key=$(jq -r '.key' <<<"$entry") || return 1
        url=$(jq -r '.value.git // empty' <<<"$entry") || return 1
        branch=$(jq -r '.value.branch // empty' <<<"$entry") || return 1
        root=$(jq -r '.value.path // empty' <<<"$entry") || return 1
        if [[ ! "$key" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
            printf '  ERROR: Invalid native plugin registry key: %s\n' "$key" >&2
            rc=1
            continue
        fi
        if [[ -n "$url" ]]; then
            root="$HOME/.cache/ap/plugins/$key"
            if [[ -z "$branch" ]]; then
                printf '  ERROR: Git marketplace %s needs a branch.\n' "$key" >&2
                rc=1
                continue
            fi
            if ! native_plugin_refresh_clone "$root" "$url" "$branch"; then
                rc=1
                continue
            fi
        else
            case "$root" in
                ("") printf '  ERROR: Plugin %s needs a marketplace path or Git source.\n' "$key" >&2; rc=1; continue ;;
                (\~/*) root="$HOME/${root#\~/}" ;;
                (/*) ;;
                (*) root="${registry%/agents/plugins/*}/$root" ;;
            esac
        fi
        claude=$(jq -r '.claude' <<<"$entry") || return 1
        codex=$(jq -r '.codex' <<<"$entry") || return 1
        native_plugin_ready+=("$key" "$root" "$url" "$branch" "$claude" "$codex")
    done <<<"$entries"
    return "$rc"
}

native_plugins_update() {
    local rc=0 i
    [[ -n "${native_plugin_ready[0]:-}" ]] || return 0
    for (( i=0; i<${#native_plugin_ready[@]}; i+=6 )); do
        if "${native_plugin_ready[i+4]}"; then
            native_plugin_update_claude "${native_plugin_ready[i]}" "${native_plugin_ready[i+1]}" || rc=1
        fi
        if "${native_plugin_ready[i+5]}"; then
            native_plugin_update_codex "${native_plugin_ready[i]}" "${native_plugin_ready[i+1]}" \
                "${native_plugin_ready[i+2]}" "${native_plugin_ready[i+3]}" || rc=1
        fi
    done
    return "$rc"
}
