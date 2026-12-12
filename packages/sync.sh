#!/bin/bash
############################
# packages/sync.sh
# Unified package sync from packages.yaml + the mise/OMP pins
# Uses a composite SHA-256 cache to skip unchanged successful state
############################

set -euo pipefail

SCRIPT_DIR="$(cd "${BASH_SOURCE%/*}" && pwd)"
PACKAGES_FILE="${PACKAGES_FILE:-$SCRIPT_DIR/packages.yaml}"
CACHE_DIR="${CACHE_DIR:-${HOME}/.local/state/dotfiles}"
CACHE_FILE="${CACHE_FILE:-$CACHE_DIR/packages.hash}"
PLATFORM="$(uname)"
MISE_CONFIG_FILE="${MISE_CONFIG_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml}"
MISE_BOOTSTRAP_CONFIG_FILE="${MISE_BOOTSTRAP_CONFIG_FILE:-$SCRIPT_DIR/../chezmoi/dot_config/mise/config.toml}"
# renovate: datasource=github-releases depName=can1357/oh-my-pi
OMP_PIN="v19.5.1"

GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

FAILED=()

log_info()    { echo -e "${BLUE}[packages]${NC} $1"; }
log_success() { echo -e "${GREEN}[packages]${NC} $1"; }
log_warning() { echo -e "${YELLOW}[packages]${NC} $1" >&2; }
log_error()   { echo -e "${RED}[packages]${NC} $1" >&2; }

# Linux Homebrew/yq bootstrap helpers (also reused by bootstrap-linux.sh).
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-linux-bootstrap.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-gh-resolve.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-mise-pins.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-t3-service.sh"

if [[ ! -f "$PACKAGES_FILE" ]]; then
    log_warning "packages.yaml not found"
    exit 0
fi

########## Cache

mise_config_path() {
    if [[ -f "$MISE_CONFIG_FILE" ]]; then
        printf '%s\n' "$MISE_CONFIG_FILE"
    elif [[ -f "$MISE_BOOTSTRAP_CONFIG_FILE" ]]; then
        printf '%s\n' "$MISE_BOOTSTRAP_CONFIG_FILE"
    fi
}

cache_hash() {
    local mise_config
    mise_config="$(mise_config_path)"
    {
        shasum -a 256 "$PACKAGES_FILE" | cut -d' ' -f1
        if [[ -n "$mise_config" ]]; then
            shasum -a 256 "$mise_config" | cut -d' ' -f1
        else
            printf 'mise-config-missing\n'
        fi
        printf 'BITWARDEN_DISABLED=%s\n' "${BITWARDEN_DISABLED:-false}"
        printf '%s\n' "$OMP_PIN"
    } | shasum -a 256 | cut -d' ' -f1
}

# Composite hash of every package input, snapshotted before the first
# installer runs. Both the cache check and the cache write read this snapshot
# instead of re-hashing: the manifests can change mid-run (a concurrent
# `git pull` landing renovate pins), and re-hashing at save time would record
# inputs that were never installed, turning every later run into a false cache
# hit that skips the new pins.
CACHE_HASH_AT_CONVERGENCE=""
check_cache() {
    if [[ "${FORCE_PACKAGES:-false}" == "true" || "${PACKAGES_BOOTSTRAP_ONLY:-false}" == "true" ]]; then
        log_info "Package cache bypassed"
        return 1
    fi
    if [[ "${UPGRADE_MODE:-false}" == "true" ]]; then
        log_info "UPGRADE_MODE set, bypassing cache"
        return 1
    fi
    [[ -f "$CACHE_FILE" ]] || return 1
    [[ "$CACHE_HASH_AT_CONVERGENCE" == "$(<"$CACHE_FILE")" ]]
}

save_cache() {
    mkdir -p "$CACHE_DIR"
    printf '%s\n' "$CACHE_HASH_AT_CONVERGENCE" > "$CACHE_FILE"
}

########## Query helpers
# Entry format: bare string OR single-key map (key = name, value = overrides)
# Map queries use: to_entries[0] | .key = name, .value.* = properties

# Brew formula names for this platform, skipping the other platform's entries.
# Usage: get_platform_pkgs [--dev]
get_platform_pkgs() {
    local want_dev="${1:-}"
    local skip_platform
    if [[ "$PLATFORM" == "Darwin" ]]; then
        skip_platform="linux"
    else
        skip_platform="mac"
    fi

    if [[ -z "$want_dev" ]]; then
        {
            yq -r ".packages[] | select(kind == \"scalar\")" "$PACKAGES_FILE" 2>/dev/null
            yq -r ".packages[] | select(kind == \"map\") | to_entries[0] | select((.value.source // \"brew\") == \"brew\" and (.value.dev // false) == false and (.value.platform == \"$skip_platform\" | not)) | .key" "$PACKAGES_FILE" 2>/dev/null
        }
    else
        yq -r ".packages[] | select(kind == \"map\") | to_entries[0] | select((.value.source // \"brew\") == \"brew\" and .value.dev == true and (.value.platform == \"$skip_platform\" | not)) | .key" "$PACKAGES_FILE" 2>/dev/null
    fi
}

# Explicit source names (tap, cask)
# Usage: get_source_pkgs <source> [--dev]
get_source_pkgs() {
    local source="$1" want_dev="${2:-}"
    if [[ -z "$want_dev" ]]; then
        yq -r ".packages[] | select(kind == \"map\") | to_entries[0] | select(.value.source == \"$source\" and (.value.dev // false) == false) | .key" "$PACKAGES_FILE" 2>/dev/null
    else
        yq -r ".packages[] | select(kind == \"map\") | to_entries[0] | select(.value.source == \"$source\" and .value.dev == true) | .key" "$PACKAGES_FILE" 2>/dev/null
    fi
}

########## Brew

# Cask names flagged `greedy: false` — excluded from the greedy upgrade pass
# because they self-update in-app and their cask reinstall triggers repeated
# sudo/admin prompts (e.g. docker-desktop).
get_no_greedy_casks() {
    yq -r ".packages[] | select(kind == \"map\") | to_entries[0] | select(.value.source == \"cask\" and .value.greedy == false) | .key" "$PACKAGES_FILE" 2>/dev/null
}

# Install brew packages from a list, skipping already-installed ones
# Usage: brew_install_pkgs <label> <pkg_list> <installed_list> [--cask]
brew_install_pkgs() {
    local label="$1" pkg_list="$2" installed="$3" cask_flag="${4:-}"
    [[ -z "$pkg_list" ]] && return 0

    echo -e "\n${GREEN}${label}:${NC}"
    while IFS= read -r pkg; do
        [[ -z "$pkg" ]] && continue
        # Tap-qualified keys (user/tap/formula) install under their short
        # name — `brew list` prints `moshi-hook`, not `rjyo/moshi/moshi-hook` —
        # so compare by the path tail.
        if grep -qxF -- "${pkg##*/}" <<< "$installed"; then
            echo "  + $pkg"
        else
            echo "  Installing $pkg..."
            # shellcheck disable=SC2086  # cask_flag intentionally unquoted
            if ! brew install $cask_flag "$pkg" </dev/null; then
                log_error "Failed to install $pkg"
                FAILED+=("$pkg")
            fi
        fi
    done <<< "$pkg_list"
}

# Greedy-upgrade auto_updates casks, skipping any flagged `greedy: false`.
# With no exclusions, defer to the cheap one-shot `brew upgrade --cask
# --greedy-auto-updates`. Otherwise enumerate the greedy-outdated set and
# upgrade only the casks not on the exclude list.
upgrade_casks_greedy() {
    local excluded
    excluded=$(get_no_greedy_casks)

    if [[ -z "$excluded" ]]; then
        brew upgrade --cask --greedy-auto-updates </dev/null || log_warning "brew cask upgrade failed"
        return 0
    fi

    local outdated to_upgrade=()
    if ! outdated=$(brew outdated --cask --greedy-auto-updates --quiet 2>/dev/null); then
        log_warning "brew outdated --cask failed; skipping greedy cask upgrade"
        return 0
    fi
    while IFS= read -r cask; do
        [[ -z "$cask" ]] && continue
        if grep -qxF "$cask" <<< "$excluded"; then
            echo "  + $cask (self-updates; excluded from greedy upgrade)"
            continue
        fi
        to_upgrade+=("$cask")
    done <<< "$outdated"

    if ((${#to_upgrade[@]})); then
        brew upgrade --cask "${to_upgrade[@]}" </dev/null || log_warning "brew cask upgrade failed"
    fi
}

# Repairs a class of drift `brew_install_pkgs` and `upgrade_casks_greedy`
# can't see: brew's own state says a managed cask is installed, but its app
# bundle was deleted out-of-band (e.g. dragged to the Trash). `brew list
# --cask` still lists it, so the install pass skips it as already-present,
# and there's no upgrade path that would ever reinstall it — real incident:
# Cursor.app vanished from /Applications while `brew list --cask` still
# showed `cursor`, requiring a manual `brew reinstall --cask cursor`.
# Two brew calls are cheap enough to run even when the manifest-hash cache
# short-circuits the rest of sync_brew.
heal_missing_cask_apps() {
    [[ "$PLATFORM" == "Darwin" ]] || return 0
    command -v brew &>/dev/null || return 0
    local managed installed
    managed=$(get_source_pkgs "cask")
    if [[ "${DOTFILES_DEV:-false}" == "true" ]]; then
        managed+=$'\n'"$(get_source_pkgs "cask" "--dev")"
    fi
    [[ -n "$managed" ]] || return 0
    installed=$(brew list --cask 2>/dev/null || true)
    local -a present=()
    local cask
    while IFS= read -r cask; do
        [[ -z "$cask" ]] && continue
        grep -qx "${cask##*/}" <<< "$installed" && present+=("${cask##*/}")
    done <<< "$managed"
    ((${#present[@]})) || return 0
    local json
    if ! json=$(brew info --cask --json=v2 "${present[@]}" 2>/dev/null); then
        log_warning "brew info --cask failed; skipping cask app heal"
        return 0
    fi
    local appdir="${CASK_APPDIR:-/Applications}" token app
    # shellcheck disable=SC2016  # $t in the yq expression is a yq variable, not shell
    while IFS=$'\t' read -r token app; do
        [[ -z "$token" || -z "$app" ]] && continue
        [[ -e "$appdir/$app" || -e "$HOME/Applications/$app" ]] && continue
        echo "  ! $token: $app missing from $appdir — reinstalling"
        if ! brew reinstall --cask "$token" </dev/null; then
            log_error "Failed to reinstall $token"
            FAILED+=("$token")
        fi
    done < <(yq -r '.casks[] | .token as $t | .artifacts[] | select(tag == "!!map") | .app | select(. != null) | .[] | select(tag == "!!str") | $t + "\t" + .' <<< "$json" 2>/dev/null)
}

sync_brew() {
    # Install the OS build toolchain first so any sudo prompt is up front.
    bootstrap_brew_deps_linux

    # Pick up an already-installed-but-unsourced linuxbrew *before* deciding to
    # bootstrap, so a present brew doesn't trigger a redundant installer run.
    if ! command -v brew &>/dev/null; then
        linuxbrew_shellenv
    fi

    if ! command -v brew &>/dev/null; then
        log_info "Installing Homebrew..."
        /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
        # Freshly installed linuxbrew still isn't on PATH — source it now.
        linuxbrew_shellenv
    fi

    if ! command -v brew &>/dev/null; then
        log_error "Homebrew install failed — brew not on PATH"
        FAILED+=("homebrew")
        return 0
    fi

    log_info "Syncing brew packages"

    # Taps first (other packages may depend on them)
    local taps
    taps=$(get_source_pkgs "tap")
    if [[ -n "$taps" ]]; then
        echo -e "\n${GREEN}Taps:${NC}"
        local tapped
        tapped=$(brew tap)
        while IFS= read -r tap; do
            [[ -z "$tap" ]] && continue
            if grep -qxF -- "$tap" <<< "$tapped"; then
                echo "  + $tap"
            else
                echo "  Installing tap $tap..."
                if ! brew tap "$tap" </dev/null; then
                    log_error "Failed to tap $tap"
                    FAILED+=("tap:$tap")
                    continue
                fi
            fi
            # Homebrew's recent tap-trust gate refuses to load formulae from
            # untrusted third-party taps, so a fresh install from one fails. Trust
            # each present tap idempotently. `trust` is a newer subcommand; `|| true`
            # keeps older Homebrew (no `trust` command) from breaking sync.
            brew trust "$tap" </dev/null >/dev/null 2>&1 || true
        done <<< "$taps"
    fi

    local installed_formulae installed_casks
    installed_formulae=$(brew list --formulae 2>/dev/null || true)
    installed_casks=$(brew list --cask 2>/dev/null || true)

    # Casks are macOS-only — `brew install --cask` errors on Linux.
    brew_install_pkgs "Formulae" "$(get_platform_pkgs)" "$installed_formulae"
    if [[ "$PLATFORM" == "Darwin" ]]; then
        brew_install_pkgs "Casks" "$(get_source_pkgs "cask")" "$installed_casks" --cask
    fi

    if [[ "${DOTFILES_DEV:-false}" == "true" ]]; then
        brew_install_pkgs "Dev formulae" "$(get_platform_pkgs "--dev")" "$installed_formulae"
        if [[ "$PLATFORM" == "Darwin" ]]; then
            brew_install_pkgs "Dev casks" "$(get_source_pkgs "cask" "--dev")" "$installed_casks" --cask
        fi
    fi

    [[ "$PLATFORM" == "Darwin" ]] && heal_missing_cask_apps

    if [[ "${UPGRADE_MODE:-false}" == "true" ]]; then
        log_info "Upgrading brew packages..."
        brew update </dev/null || log_warning "brew update failed"
        # Formulae only. A bare `brew upgrade` also upgrades any genuinely
        # outdated cask (no exclude flag), so a `greedy: false` cask like
        # docker-desktop would be reinstalled here — prompting for sudo/admin —
        # whenever its installed version lags the cask. Route *all* cask
        # upgrades through upgrade_casks_greedy instead, which honors the
        # exclusion list. `brew outdated --cask --greedy-auto-updates` is a
        # superset of the plain outdated set, so nothing is missed.
        local outdated_formulae formula
        if ! outdated_formulae=$(brew outdated --formula --quiet 2>/dev/null); then
            log_warning "brew outdated --formula failed; skipping formula upgrade"
        else
            local -a upgrade_formulae=()
            while IFS= read -r formula; do
                [[ -z "$formula" ]] && continue
                if grep -qxF -- "${formula##*/}" <<< "$outdated_formulae" || grep -qxF -- "$formula" <<< "$outdated_formulae"; then
                    upgrade_formulae+=( "$formula" )
                fi
            done < <(get_platform_pkgs)
            if [[ "${DOTFILES_DEV:-false}" == "true" ]]; then
                while IFS= read -r formula; do
                    [[ -z "$formula" ]] && continue
                    if grep -qxF -- "${formula##*/}" <<< "$outdated_formulae" || grep -qxF -- "$formula" <<< "$outdated_formulae"; then
                        upgrade_formulae+=( "$formula" )
                    fi
                done < <(get_platform_pkgs "--dev")
            fi
            if ((${#upgrade_formulae[@]})); then
                brew upgrade --formula "${upgrade_formulae[@]}" </dev/null || log_warning "brew upgrade failed"
            fi
        fi
        # Casks flagged `auto_updates true` (e.g. Cursor) are skipped by a plain
        # `brew upgrade`; --greedy-auto-updates version-checks them and reinstalls
        # only on a diff. Excludes `version :latest` casks (no version to compare,
        # would reinstall every run).
        #
        # Casks flagged `greedy: false` (e.g. docker-desktop) are excluded from
        # the greedy pass: they self-update in-app and their cask reinstall
        # prompts for sudo/admin multiple times. There's no `brew upgrade`
        # exclude flag, so enumerate the greedy-outdated set and drop them.
        [[ "$PLATFORM" == "Darwin" ]] && upgrade_casks_greedy
    fi

    log_success "Brew sync complete"
}

########## mise (version-managed tool installs)
# mise itself is the one deliberately-unpinned bootstrap tool. The live
# chezmoi-deployed manifest wins; before first apply, the repo source manifest
# bootstraps chezmoi and the other exact pins.

# Move the tracked manifest's pins in upgrade mode.
#
# `mise upgrade --bump` rewrites the config that defines each tool. mise's
# proximity rule makes that the LIVE ~/.config/mise/config.toml, never the
# MISE_GLOBAL_CONFIG_FILE manifest (wiki: operations/mise-manifest-precedence).
# The manifest is a plain (non-template) chezmoi file, so live and source are
# byte-identical once the prepare-phase apply has landed. Bump the live file
# where mise wants to write, then mirror it into the source: the repo stays
# the source of truth and the final chezmoi apply is a no-op. A live/source
# mismatch means the prepare apply did not land; skip rather than bump a
# stale file. `mise -C $HOME` keeps a project-local mise.toml out of the bump.
#
# `.sync` passes the tracked manifest as MISE_CONFIG_FILE. A direct run leaves
# the default, which is the live file itself, so fall back to the repo copy
# (MISE_BOOTSTRAP_CONFIG_FILE) instead of mirroring the live file onto itself.
#   bump_mise_manifest <install_config>
bump_mise_manifest() {
    local source="$1"
    local live="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    [[ "${UPGRADE_MODE:-false}" == "true" ]] || return 0
    [[ -f "$live" ]] || return 0
    if [[ "$source" -ef "$live" ]]; then
        source="$MISE_BOOTSTRAP_CONFIG_FILE"
    fi
    if [[ ! -f "$source" ]]; then
        log_warning "no tracked mise manifest to mirror into ($source) — skipping mise upgrade --bump"
        return 0
    fi
    if ! cmp -s "$live" "$source"; then
        log_warning "live mise config differs from $source — skipping mise upgrade --bump"
        return 0
    fi

    # Blob id of the manifest as it stands before the bump, for the publish guard.
    local pre_blob
    pre_blob="$(git hash-object -- "$source" 2>/dev/null)" || pre_blob=""
    log_info "Bumping mise pins (mise upgrade --bump)..."
    if ! env -u MISE_GLOBAL_CONFIG_FILE mise -C "$HOME" upgrade --bump --yes --exclude aqua:codeberg.org/mergiraf/mergiraf --exclude aqua:mikefarah/yq </dev/null; then
        log_warning "mise upgrade --bump failed — pins unchanged"
        return 0
    fi
    if cmp -s "$live" "$source"; then
        echo "  + mise pins already current"
        return 0
    fi

    # Stage beside the manifest and rename over it, so an interrupted or
    # out-of-space copy can never leave a truncated tracked manifest.
    # GNU stat first: on Linux `stat -f` is a *filesystem* query and answers
    # with mount data instead of failing. Default to 644 when neither form
    # yields an octal mode.
    local staged mode
    mode="$(stat -c '%a' "$source" 2>/dev/null || stat -f '%Lp' "$source" 2>/dev/null)"
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] || mode=644
    if ! staged=$(mktemp "$source.XXXXXX") \
        || ! cp "$live" "$staged" \
        || ! cmp -s "$live" "$staged" \
        || ! chmod "$mode" "$staged" \
        || ! mv -f "$staged" "$source"; then
        [[ -n "${staged:-}" ]] && rm -f "$staged"
        log_error "mise pins bumped in $live but the mirror into $source failed — the final chezmoi apply reverts the live file; re-run dots sync"
        return 0
    fi
    log_success "mise pins bumped in $source"
    # Record the bump before publish: a failed or replaced publish leaves it
    # dirty, and the next settle must know this machine made it.
    mise_pin_record_own "$(git -C "$(dirname "$source")" hash-object --path="$(basename "$source")" -- "$source" 2>/dev/null)"
    publish_mise_pin_bump "$source" "$pre_blob"
}

sync_mise() {
    if ! command -v mise &>/dev/null; then
        if ! command -v brew &>/dev/null; then
            log_error "brew not found — cannot bootstrap mise"
            FAILED+=("mise")
            return 0
        fi
        log_info "Bootstrapping mise..."
        if ! brew install mise; then
            log_error "Failed to install mise"
            FAILED+=("mise")
            return 0
        fi
        hash -r 2>/dev/null || true
    fi

    if ! command -v mise &>/dev/null; then
        log_error "mise unavailable after bootstrap"
        FAILED+=("mise")
        return 0
    fi

    local mise_config
    mise_config="$(mise_config_path)"
    if [[ -z "$mise_config" ]]; then
        log_error "mise config not found: $MISE_CONFIG_FILE or $MISE_BOOTSTRAP_CONFIG_FILE"
        FAILED+=("mise-config")
        return 0
    fi

    # Authenticate mise's GitHub reads with a real `gh` path.
    # gh stores its token in the macOS keychain, not hosts.yml.
    # mise's default reader finds nothing, so aqua requests hit the rate cap.
    # Use the env var because MISE_GLOBAL_CONFIG_FILE makes config non-global.
    # Repeat this setup for bootstrap and non-interactive runs.
    #
    # A bare `gh` re-enters mise through its shim.
    # resolve_real_gh returns an absolute, non-shim path.
    local real_gh
    if real_gh="$(resolve_real_gh)"; then
        MISE_GITHUB_CREDENTIAL_COMMAND="$(printf '%q' "$real_gh") auth token"
        export MISE_GITHUB_CREDENTIAL_COMMAND
    else
        unset MISE_GITHUB_CREDENTIAL_COMMAND
    fi

    log_info "Converging mise-managed tool versions from $mise_config..."
    if ! MISE_GLOBAL_CONFIG_FILE="$mise_config" mise install </dev/null; then
        log_error "mise install failed"
        FAILED+=("mise-install")
        return 0
    fi

    bump_mise_manifest "$mise_config"
    sync_t3_service "$mise_config"
    sync_t3_protect

    export PATH="${XDG_DATA_HOME:-$HOME/.local/share}/mise/shims:$PATH"
    hash -r 2>/dev/null || true
}

########## Cargo

sync_cargo() {
    local cargo_pkgs
    cargo_pkgs=$(yq -r '.packages[] | select(kind == "map") | to_entries[0] | select(.value.source == "cargo") | [.key, (.value.git // ""), (.value.branch // ""), (.value.version // ""), (.value.rev // ""), (.value.gate_unless // "")] | join("|")' "$PACKAGES_FILE" 2>/dev/null)
    [[ -z "$cargo_pkgs" ]] && return 0

    if ! command -v cargo &>/dev/null; then
        log_error "cargo not found after mise convergence — cannot install cargo-source packages"
        FAILED+=("cargo-toolchain")
        return 0
    fi

    log_info "Syncing cargo packages"
    local installed
    installed=$(cargo install --list 2>/dev/null | grep -E '^\S' | cut -d' ' -f1 || true)

    # Pinned packages (version or rev) are installed unconditionally so drift
    # is corrected. Unpinned entries install once and never float in UPGRADE_MODE.
    while IFS='|' read -r name git_url branch version rev gate; do
        [[ -z "$name" ]] && continue

        if [[ -n "$gate" && "${!gate:-false}" == "true" ]]; then
            echo "  Skipping $name (gate_unless $gate=true)"
            continue
        fi

        if [[ -n "$version" || -n "$rev" ]]; then
            if [[ -n "$rev" && -z "$git_url" ]]; then
                log_error "Invalid cargo package config for $name: rev requires git_url"
                FAILED+=("$name")
                continue
            fi
            local pin_args=()
            if [[ -n "$rev" ]]; then
                pin_args+=(--git "$git_url" --rev "$rev")
                echo "  Installing $name from $git_url@$rev (pinned)..."
            else
                pin_args+=(--version "$version")
                echo "  Installing $name@$version (pinned)..."
            fi
            if ! cargo install "${pin_args[@]}" "$name" </dev/null; then
                log_error "Failed to install $name"
                FAILED+=("$name")
            fi
            continue
        fi

        if grep -qxF -- "$name" <<< "$installed"; then
            echo "  + $name"
            continue
        fi

        if [[ -n "$branch" && -z "$git_url" ]]; then
            log_error "Invalid cargo package config for $name: branch requires git_url"
            FAILED+=("$name")
            continue
        fi

        local install_args=()
        [[ -n "$git_url" ]] && install_args+=(--git "$git_url")
        [[ -n "$branch" ]] && install_args+=(--branch "$branch")
        install_args+=("$name")

        if [[ -n "$git_url" ]]; then
            local source_desc="$git_url"
            [[ -n "$branch" ]] && source_desc="$source_desc#$branch"
            echo "  Installing $name from $source_desc..."
        else
            echo "  Installing $name..."
        fi
        if ! cargo install "${install_args[@]}" </dev/null; then
            log_error "Failed to install $name"
            FAILED+=("$name")
        fi
    done <<< "$cargo_pkgs"


    log_success "Cargo sync complete"
}


########## NPM

sync_npm() {
    local missing_only="${1:-false}"
    local npm_pkgs skip_platform
    if [[ "$PLATFORM" == "Darwin" ]]; then skip_platform="linux"; else skip_platform="mac"; fi
    npm_pkgs=$(
        yq -o=json '.packages' "$PACKAGES_FILE" |
            jq -r --arg skip "$skip_platform" '
                .[] | select(type == "object") | to_entries[0]
                | select(.value.source == "npm" and .value.platform != $skip)
                | [.key, (.value.pkg // .key), (.value.version // "-"), ((.value.flags // []) | @json)]
                | @tsv
            '
    )
    [[ -z "$npm_pkgs" ]] && return 0

    if ! command -v npm &>/dev/null; then
        log_warning "npm not found — skipping npm packages (install node to enable)"
        return 0
    fi

    log_info "Syncing npm packages"
    local installed
    installed=$(npm ls -g --json 2>/dev/null | jq -r '
        .dependencies // {} | to_entries[]
        | [.key, (.value.version // "-")] | @tsv
    ' || true)

    while IFS=$'\t' read -r name pkg version flags_json; do
        [[ -z "$name" ]] && continue
        local flag installed_version
        local -a install_args=(-g)
        while IFS= read -r flag; do
            install_args+=("$flag")
        done < <(jq -r '.[]' <<<"$flags_json")

        installed_version=$(awk -F '\t' -v package="$pkg" '$1 == package { print $2; exit }' <<<"$installed")
        if [[ "$missing_only" == "true" && -n "$installed_version" ]] &&
            [[ "$version" == "-" || "$installed_version" == "$version" ]]; then
            echo "  + $name"
            continue
        fi

        if [[ "$version" != "-" ]]; then
            echo "  Installing $pkg@$version (pinned)..."
            if ! npm install "${install_args[@]}" "$pkg@$version" </dev/null; then
                log_error "Failed to install $pkg@$version"
                FAILED+=("$pkg")
            fi
        elif [[ -n "$installed_version" ]]; then
            echo "  + $name"
        else
            echo "  Installing $pkg..."
            if ! npm install "${install_args[@]}" "$pkg" </dev/null; then
                log_error "Failed to install $pkg"
                FAILED+=("$pkg")
            fi
        fi
    done <<< "$npm_pkgs"

    log_success "NPM sync complete"
}

########## UV (Python tools via `uv tool install`)

sync_uv() {
    local uv_pkgs
    # `flags` is emitted as a space-joined string in the third TSV column.
    # Empty / missing flags collapse to an empty field.
    # Joined with "|", not @tsv/real tabs — see sync_cargo's comment: bash's
    # `read` collapses tab runs even under a custom IFS, silently swallowing
    # an empty field (e.g. no flags) sitting next to a pinned version.
    uv_pkgs=$(yq -r '.packages[] | select(kind == "map") | to_entries[0] | select(.value.source == "uv") | [.key, (.value.pkg // .key), ((.value.flags // []) | join(" ")), (.value.version // ""), (.value.rev // ""), ((.value.float // false) | tostring)] | join("|")' "$PACKAGES_FILE" 2>/dev/null)
    [[ -z "$uv_pkgs" ]] && return 0

    if ! command -v uv &>/dev/null; then
        log_warning "uv not found — skipping uv tools (install uv to enable)"
        return 0
    fi

    log_info "Syncing uv tool packages"
    local installed
    installed=$(uv tool list 2>/dev/null | awk '/^[a-zA-Z]/ {print $1}' || true)

    local all_names=() pinned_names=() float_names=()
    while IFS='|' read -r name pkg flags_str version rev float; do
        [[ -z "$name" ]] && continue
        all_names+=("$name")
        # float: true refreshes an unpinned channel on every sync. A pin
        # contradicts that; fail loud instead of guessing.
        if [[ "$float" == "true" && ( -n "$version" || -n "$rev" ) ]]; then
            log_error "$name: float: true conflicts with a version/rev pin"
            FAILED+=("$name")
            continue
        fi
        [[ "$float" == "true" ]] && float_names+=("$name")
        # shellcheck disable=SC2206  # word-splitting on flags_str is intentional
        local flags_array=($flags_str)

        if [[ -n "$version" || -n "$rev" ]]; then
            pinned_names+=("$name")
            local target
            if [[ -n "$rev" ]]; then
                # git+URL@ref pins carry the ref inline (e.g. @main); swap it
                # for the real commit so the URL stays a single well-formed
                # git+ spec instead of appending a second @ref.
                target="${pkg/@main/@$rev}"
            elif [[ -n "$version" ]]; then
                target="$pkg==$version"
            else
                target="$pkg"
            fi
            echo "  Installing $target (pinned)..."
            if ! uv tool install ${flags_array[@]+"${flags_array[@]}"} "$target" </dev/null; then
                log_error "Failed to install $target"
                FAILED+=("$pkg")
            fi
            continue
        fi

        if grep -qxF -- "$name" <<< "$installed"; then
            if [[ "$float" == "true" ]]; then
                echo "  Upgrading $name (float)..."
                uv tool upgrade "$name" </dev/null || log_warning "uv tool upgrade $name failed"
            else
                echo "  + $name"
            fi
        else
            echo "  Installing $pkg${flags_str:+ ($flags_str)}..."
            if ! uv tool install ${flags_array[@]+"${flags_array[@]}"} "$pkg" </dev/null; then
                log_error "Failed to install $pkg"
                FAILED+=("$pkg")
            fi
        fi
    done <<< "$uv_pkgs"

    if [[ "${UPGRADE_MODE:-false}" == "true" ]]; then
        local unpinned_names=() n
        for n in "${all_names[@]}"; do
            if grep -qxF "$n" < <(printf '%s\n' "${pinned_names[@]}"); then
                continue
            fi
            # float entries were already upgraded in the main loop.
            if grep -qxF "$n" < <(printf '%s\n' ${float_names[@]+"${float_names[@]}"}); then
                continue
            fi
            unpinned_names+=("$n")
        done
        if ((${#unpinned_names[@]})); then
            log_info "Upgrading intentionally unpinned uv tools..."
            uv tool upgrade "${unpinned_names[@]}" </dev/null || log_warning "uv tool upgrade failed"
        fi
    fi

    log_success "UV sync complete"
}

########## gh extensions

sync_gh_extensions() {
    local ext_pkgs
    ext_pkgs=$(yq -r '.packages[] | select(kind == "map") | to_entries[0] | select(.value.source == "gh-extension") | [.key, (.value.pkg // .key), (.value.version // "")] | @tsv' "$PACKAGES_FILE" 2>/dev/null)
    [[ -z "$ext_pkgs" ]] && return 0

    if ! command -v gh &>/dev/null; then
        log_warning "gh not found — skipping gh extensions (install gh to enable)"
        return 0
    fi

    log_info "Syncing gh extensions"
    local ext_list installed installed_version
    # gh extension list emits tab-separated rows: "gh <name>\t<owner>/<repo>\t<version>"
    ext_list=$(gh extension list 2>/dev/null || true)
    installed=$(awk -F'\t' '{print $2}' <<< "$ext_list")

    while IFS=$'\t' read -r name pkg version; do
        [[ -z "$name" ]] && continue

        if [[ -n "$version" ]]; then
            # `gh extension list` marks a pinned install by appending ", pinned"
            # to its version column. Bare version equality does not prove the
            # extension is pinned — an unpinned (floating) install can sit at
            # the same version by coincidence — and a full commit-SHA pin can
            # never equal gh's truncated display of that SHA. Only skip the
            # `--force` install (which reaches the GitHub API on every run)
            # when gh itself reports this exact pin as converged.
            installed_version=$(awk -F'\t' -v repo="$pkg" '$2 == repo {print $3; exit}' <<< "$ext_list")
            if [[ "$installed_version" == "$version, pinned" ]]; then
                echo "  + $name ($version)"
                continue
            fi
            echo "  Installing $pkg --pin $version..."
            if ! gh extension install "$pkg" --pin "$version" --force </dev/null; then
                log_error "Failed to install $pkg"
                FAILED+=("$pkg")
            fi
            continue
        fi

        if grep -qxF -- "$pkg" <<< "$installed"; then
            echo "  + $name"
        else
            echo "  Installing $pkg..."
            if ! gh extension install "$pkg" </dev/null; then
                log_error "Failed to install $pkg"
                FAILED+=("$pkg")
            fi
        fi
    done <<< "$ext_pkgs"


    log_success "gh extensions sync complete"
}

########## Native AI-harness CLIs
# claude and codex are mise-managed. Remove stale native/brew copies so mise's
# shim is the only one on PATH. OMP is installed from its pinned GitHub release
# asset, and that download runs whenever package sync is not cached.


# Brew package to migrate off, per harness ("" = none; "cask:NAME" = cask).
native_harness_brew_pkg() {
    case "$1" in
        claude)   echo "cask:claude-code" ;;
        omp)      echo "omp" ;;
        opencode) echo "opencode" ;;
        *)      echo "" ;;
    esac
}

# Uninstall a lingering Homebrew copy so it stops shadowing the native binary.
migrate_harness_off_brew() {
    local harness="$1" spec cask_flag=""
    spec="$(native_harness_brew_pkg "$harness")"
    [[ -z "$spec" ]] && return 0
    command -v brew &>/dev/null || return 0

    # Capture the list first, then match the here-string. A `brew list | grep
    # -qx` pipeline is unsafe under `set -o pipefail`: grep -q closes the pipe
    # on first match and the still-producing brew gets SIGPIPE (141), so the
    # pipeline reports failure even on a match — silently skipping migration.
    local installed
    if [[ "$spec" == cask:* ]]; then
        cask_flag="--cask"
        spec="${spec#cask:}"
        installed=$(brew list --cask 2>/dev/null || true)
    else
        installed=$(brew list --formulae 2>/dev/null || true)
    fi
    grep -qxF "$spec" <<<"$installed" || return 0

    log_info "  Removing Homebrew $spec (now native-managed)..."
    # shellcheck disable=SC2086  # cask_flag intentionally unquoted (may be empty)
    if ! brew uninstall $cask_flag "$spec" </dev/null; then
        log_warning "brew uninstall $spec failed — continuing"
    fi
}

# Remove a stale native-installed binary for a mise-migrated harness so
# mise's shim is the only thing left on PATH. A host launcher that wraps the
# mise binary (crabbot's codex-contain.sh) keeps itself with a marker line in
# its first 4 KiB. Only the header is read, so a large binary stays cheap.
# The header's last line may be cut at the byte limit, so it never counts.
HARNESS_KEEP_MARKER='# dotfiles: keep-harness-launcher'
migrate_harness_off_native() {
    local harness="$1"
    local path="$HOME/.local/bin/$harness"
    [[ -e "$path" ]] || return 0
    if [[ -f "$path" ]] && grep -qsFx -- "$HARNESS_KEEP_MARKER" < <(head -c 4096 -- "$path" | sed '$d'); then
        log_info "  Keeping $harness launcher (marked keep-harness-launcher)"
        return 0
    fi
    log_info "  Removing native $harness binary (now mise-managed)..."
    rm -f "$path"
}

# Remove the legacy global Bun package whose ~/.bun/bin/omp symlink otherwise
# shadows the native binary installed under ~/.local/bin.
migrate_omp_off_bun() {
    local path="$HOME/.bun/bin/omp" target
    [[ -L "$path" ]] || return 0
    target="$(readlink "$path")"
    [[ "$target" == *"/@oh-my-pi/pi-coding-agent/"* ]] || return 0

    log_info "  Removing Bun-managed omp (now native-managed)..."
    if command -v bun &>/dev/null && ! bun remove -g @oh-my-pi/pi-coding-agent </dev/null; then
        log_warning "bun remove @oh-my-pi/pi-coding-agent failed — removing its stale omp symlink"
    fi
    rm -f "$path"
}

# Name the release asset for this host. The asset names follow
# omp-<os>[-musl]-<arch>, mirroring the platform detection in the upstream
# installer.
omp_release_asset() {
    local os arch libc="" machine ldd_out
    case "$PLATFORM" in
        Darwin) os="darwin" ;;
        Linux)  os="linux" ;;
        *)
            log_error "omp: unsupported platform $PLATFORM"
            return 1
            ;;
    esac

    if [[ "$os" == "darwin" ]]; then
        # Read the hardware, not the process: under Rosetta `uname -m` reports
        # x86_64 on an arm64 Mac, which would pin the machine to the slower
        # translated build forever. Upstream's installer probes the same flag.
        # `-i` makes sysctl exit 0 for a key this machine does not have, so
        # empty output means Intel. A non-zero status means the probe itself
        # failed: never guess an architecture from that.
        local arm64_flag probe_status=0
        arm64_flag="$(sysctl -in hw.optional.arm64 2>/dev/null)" || probe_status=$?
        if ((probe_status != 0)); then
            log_error "omp: cannot probe Darwin architecture (sysctl failed)"
            return 1
        fi
        if [[ "$arm64_flag" == "1" ]]; then
            arch="arm64"
        else
            arch="x64"
        fi
    else
        machine="$(uname -m)"
        case "$machine" in
            arm64 | aarch64) arch="arm64" ;;
            x86_64 | amd64)  arch="x64" ;;
            *)
                log_error "omp: unsupported architecture $machine"
                return 1
                ;;
        esac
    fi

    if [[ "$os" == "linux" ]]; then
        # Capture before matching: a `ldd | grep -q` pipeline dies on SIGPIPE
        # under pipefail once grep closes the pipe on its first match.
        ldd_out="$(ldd --version 2>&1 || true)"
        if [[ -f /etc/alpine-release || "$ldd_out" == *musl* ]]; then
            libc="-musl"
        fi
    fi

    printf 'omp-%s%s-%s\n' "$os" "$libc" "$arch"
}

# Install the pinned omp release into $1 and rename it over the live binary.
#
# The release asset is fetched straight from the tag's download URL rather than
# through the upstream https://omp.sh/install script. That script resolves the
# tag through unauthenticated api.github.com (60 requests per hour per IP) and
# reads no GH_TOKEN, so a spent budget returned 403 and the script misreported
# it as a missing tag, failing the whole sync. Release downloads carry no such
# budget, so the pinned URL is deterministic and needs no API call at all.
#
# Staging into a sibling directory and renaming into place swaps the directory
# entry instead of the file, so writing over ~/.local/bin/omp cannot fail with
# ETXTBSY while an omp session is running, and live processes keep the old
# inode.
converge_omp_native() {
    local stage_dir="$1" staged="$1/omp" asset url expected
    asset="$(omp_release_asset)" || return 1
    if ! expected="$(pinned_asset_sha256 "$OMP_PIN" "$asset")" || [[ ! "$expected" =~ ^[a-f0-9]{64}$ ]]; then
        log_error "omp: no valid SHA-256 pin for $OMP_PIN/$asset"
        return 1
    fi
    url="https://github.com/can1357/oh-my-pi/releases/download/$OMP_PIN/$asset"
    mkdir -p "$stage_dir"
    echo "  Downloading $asset ($OMP_PIN)..."
    # --max-time bounds the whole transfer: the stall floor alone lets a
    # throttled link dribble a ~200 MB asset for hours with no output, which
    # is indistinguishable from a hang. --retry rides out a single CDN blip,
    # which would otherwise redden the sync on a first install or a pin bump.
    if ! curl -fsSL --connect-timeout 10 --speed-limit 10240 --speed-time 30 \
        --max-time 1800 --retry 3 --retry-delay 2 --retry-connrefused \
        "$url" -o "$staged"; then
        log_error "omp download failed: $url"
        return 1
    fi
    # curl can exit 0 without leaving a file (a stubbed or redirected curl,
    # a full disk). Name that here rather than letting the version probe
    # below report the generic failure.
    if [[ ! -f "$staged" ]]; then
        log_error "omp download produced no file: $url"
        return 1
    fi
    if ! verify_sha256_file "$staged" "$expected"; then
        log_error "omp SHA-256 verification failed for $OMP_PIN/$asset"
        return 1
    fi
    if ! chmod +x "$staged"; then
        log_error "omp: cannot make the staged binary executable"
        return 1
    fi

    if [[ "$PLATFORM" == "Darwin" ]]; then
        # The unsigned download is killed by macOS on first exec, so sign
        # before the smoke test below runs it.
        if ! codesign --force --sign - "$staged" </dev/null; then
            log_error "omp ad-hoc signing failed"
            return 1
        fi
    fi

    # Never move a binary that cannot report the pinned version: a truncated
    # download, a wrong libc variant, or a missing shared library fails right
    # here. Match a prefix, not the whole line: an upstream that starts
    # appending its platform to `--version` must not turn every later sync
    # into a hard failure on a binary that is in fact correct. Keep the
    # observed output — it carries the loader error that names the cause.
    local probe
    probe="$("$staged" --version 2>&1 || true)"
    if [[ "$probe" != "omp/${OMP_PIN#v}"* ]]; then
        log_error "omp native install failed: expected omp/${OMP_PIN#v}, got: ${probe:-<no output>}"
        return 1
    fi

    if ! mv -f "$staged" "$HOME/.local/bin/omp"; then
        log_error "omp install failed: cannot move the staged binary to $HOME/.local/bin/omp"
        return 1
    fi
}

# Remove every package-manager and native binary left by retired harnesses.
retire_harnesses() {
    if command -v brew &>/dev/null && grep -qxF crush <<<"$(brew list --formulae 2>/dev/null || true)"; then
        log_info "  Removing retired Homebrew crush..."
        brew uninstall crush </dev/null || FAILED+=("retired-crush-brew")
    fi

    # OpenCode v2 installs from npm:@opencode/cli, so the old aqua backend is retired too.
    local package installed entry listed present
    if command -v mise &>/dev/null; then
        for package in aqua:charmbracelet/crush aqua:anomalyco/opencode; do
            if ! installed=$(MISE_GLOBAL_CONFIG_FILE="$MISE_BOOTSTRAP_CONFIG_FILE" mise ls --installed "$package"); then
                log_error "failed to inspect the retired mise package $package"
                FAILED+=("retired-harnesses")
                continue
            fi
            present=false
            while IFS= read -r entry; do
                read -r listed _ <<< "$entry"
                if [[ "$listed" == "$package" ]]; then
                    present=true
                    break
                fi
            done <<< "$installed"
            [[ "$present" == "true" ]] || continue
            if ! MISE_GLOBAL_CONFIG_FILE="$MISE_BOOTSTRAP_CONFIG_FILE" mise uninstall --yes --all "$package" </dev/null; then
                log_error "failed to uninstall the retired mise package $package"
                FAILED+=("retired-harnesses")
            fi
        done
    fi

    rm -f "$HOME/.local/bin/crush"
}

sync_native_harnesses() {
    log_info "Syncing native AI-harness CLIs..."

    local harness
    for harness in claude codex opencode; do
        migrate_harness_off_brew "$harness"
        migrate_harness_off_native "$harness"
    done

    migrate_harness_off_brew "omp"
    migrate_omp_off_bun

    # The release asset is a ~120 MB download on every call, so an uncached
    # sync paid a full download even at the pin — and a
    # transient network failure then failed the whole sync with nothing
    # actually wrong. Probe the live binary by absolute path: PATH may still
    # resolve a shadow that the migrations above just deleted from disk.
    local omp_bin="$HOME/.local/bin/omp"
    if [[ -x "$omp_bin" ]] &&
        [[ "$("$omp_bin" --version 2>/dev/null || true)" == "omp/${OMP_PIN#v}" ]]; then
        echo "  + omp ($OMP_PIN)"
        return 0
    fi

    echo "  Converging omp to $OMP_PIN (native)..."
    mkdir -p "$HOME/.local/bin"
    local stage_dir
    if ! stage_dir="$(mktemp -d "$HOME/.local/bin/.omp-stage.XXXXXX")"; then
        log_error "omp: cannot create a private staging directory"
        FAILED+=("omp")
        return 1
    fi
    if converge_omp_native "$stage_dir"; then
        hash -r 2>/dev/null || true
        log_success "  Converged omp to $OMP_PIN"
    else
        FAILED+=("omp")
    fi
    rm -rf "$stage_dir"
}

# Snapshot the inputs before the first installer runs.
CACHE_HASH_AT_CONVERGENCE="$(cache_hash)"
# Even with an unchanged manifest, reconcile every mise tool so a deleted or
# previously failed install cannot leave the active config unresolved.
if check_cache; then
    log_success "Package manifests unchanged (cached), syncing mise"
    heal_missing_cask_apps
    sync_mise
    sync_npm true
    if ((${#FAILED[@]})); then
        log_error "failed to heal ${#FAILED[@]} package(s): ${FAILED[*]}"
        exit 1
    fi
    exit 0
fi
########## Main

if [[ "$PLATFORM" == "Darwin" ]]; then
    if ! command -v yq &>/dev/null; then
        if command -v brew &>/dev/null; then
            log_info "Bootstrapping yq..."
            brew install yq
        else
            log_warning "yq not found and brew not available"
            exit 1
        fi
    fi
elif [[ "$PLATFORM" == "Linux" ]]; then
    command -v yq &>/dev/null && yq_is_mikefarah || bootstrap_yq_linux || exit 1
fi


if [[ "$PLATFORM" == "Darwin" || "$PLATFORM" == "Linux" ]]; then
    sync_brew
fi

failures_before_mise=${#FAILED[@]}
sync_mise
if ((${#FAILED[@]} > failures_before_mise)); then
    if [[ "${PACKAGES_BOOTSTRAP_ONLY:-false}" == "true" ]]; then
        log_error "package bootstrap failed: ${FAILED[*]}"
    else
        echo ""
        log_error "failed to install ${#FAILED[@]} package(s): ${FAILED[*]}"
        log_warning "cache NOT saved due to install failures"
    fi
    exit 1
fi
retire_harnesses

if [[ "${PACKAGES_BOOTSTRAP_ONLY:-false}" == "true" ]]; then
    if ((${#FAILED[@]})); then
        log_error "package bootstrap failed: ${FAILED[*]}"
        exit 1
    fi
    log_success "Package bootstrap complete"
    exit 0
fi
sync_cargo
sync_npm
sync_uv
sync_gh_extensions
sync_native_harnesses

if ((${#FAILED[@]})); then
    echo ""
    log_error "failed to install ${#FAILED[@]} package(s): ${FAILED[*]}"
    log_warning "cache NOT saved due to install failures"
    exit 1
fi

save_cache
log_success "Package sync complete"
