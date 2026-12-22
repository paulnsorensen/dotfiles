# shellcheck shell=bash
# Maintenance contract: resolve only the installed global uv pin, never a uv
# found on PATH. Callers run this before a test changes HOME. Running a shim
# from the caller's directory could select a project tool or install one.
# Returns 127 when no mise config and no mise exist, and 1 for any other
# failure. A test host without mise supplies its own PATH lookup.

# managed_mise_config_path — print the global mise config file path.
managed_mise_config_path() {
    printf '%s\n' "${MISE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/mise}/config.toml"
}

# managed_mise_config_present — succeed when the global mise config exists.
# A dangling symlink counts as present, so the resolver fails closed on it.
managed_mise_config_present() {
    local config
    config=$(managed_mise_config_path)
    [[ -e "$config" || -L "$config" ]]
}

# managed_uv_install_binary INSTALL NAME — print the one executable NAME that
# INSTALL holds. mise links tools into .mise-bins only for symlink_bins; the
# aqua archive otherwise keeps them in one top-level directory. A linked
# directory, a target outside INSTALL, or two candidates fail.
managed_uv_install_binary() {
    local install=$1 name=$2 dir binary
    local -a found=()
    for dir in "$install/.mise-bins" "$install"/*/; do
        dir=${dir%/}
        [[ -d "$dir" && "$(realpath "$dir" 2>/dev/null)" == "$dir" ]] || continue
        binary=$(realpath "$dir/$name" 2>/dev/null) || continue
        [[ "$binary" == "$install/"* && -f "$binary" && -x "$binary" ]] || continue
        found+=("$binary")
        [[ "$dir" != "$install/.mise-bins" ]] || break
    done
    ((${#found[@]} == 1)) || return 1
    printf '%s\n' "${found[0]}"
}

managed_uv_binary() {
    local name=$1 config data version install binary
    config=$(managed_mise_config_path)
    data="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}"
    if ! managed_mise_config_present; then
        if ! command -v mise >/dev/null; then return 127; fi
        printf 'Missing mise config: %s\n' "$config" >&2
        return 1
    fi
    # yq itself may be a shim. Do not discover a repository's mise config.
    if ! version=$(cd / && MISE_OFFLINE=1 MISE_AUTO_INSTALL=0 \
        yq -p=toml -oy -er '.tools."aqua:astral-sh/uv"' "$config") ||
        [[ ! "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'Expected an exact aqua:astral-sh/uv pin in %s\n' "$config" >&2
        return 1
    fi
    if data=$(realpath "$data" 2>/dev/null) &&
        install="$data/installs/aqua-astral-sh-uv/$version" &&
        binary=$(managed_uv_install_binary "$install" "$name"); then
        printf '%s\n' "$binary"
        return
    fi
    printf 'Missing or unsafe mise binary: %s (%s)\n' "$name" "$version" >&2
    return 1
}
