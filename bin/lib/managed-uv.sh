# shellcheck shell=bash
# Resolve the installed global pin before a test changes HOME. Running a shim
# from the caller's directory could select a project tool or install one.
managed_uv_binary() {
    local name=$1 config data version install binary
    config="${MISE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/mise}/config.toml"
    data="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}"
    if [[ ! -e "$config" && ! -L "$config" ]]; then
        # CI installs uv with setup-uv. Maintenance never takes this path.
        if [[ ${2:-} == --allow-unmanaged ]]; then
            binary=$(type -P "$name") || return 127
            [[ "$binary" == /* && "$binary" != */shims/* ]] || return 127
            printf '%s\n' "$binary"
            return
        fi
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
        [[ "$(realpath "$install/.mise-bins" 2>/dev/null)" == "$install/.mise-bins" ]] &&
        binary=$(realpath "$install/.mise-bins/$name" 2>/dev/null) &&
        [[ "$binary" == "$install/"* && -f "$binary" && -x "$binary" ]]; then
        printf '%s\n' "$binary"
        return
    fi
    printf 'Missing or unsafe mise binary: %s (%s)\n' "$name" "$version" >&2
    return 1
}
