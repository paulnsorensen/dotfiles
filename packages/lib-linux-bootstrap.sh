#!/bin/bash
############################
# packages/lib-linux-bootstrap.sh
# Linux Homebrew/yq bootstrap helpers shared by packages/sync.sh (steady-state
# sync) and packages/bootstrap-linux.sh (one-shot fresh-box provision).
#
# Contract: the sourcing script must already define log_info/log_warning/
# log_error, the $PLATFORM string (uname), and the FAILED array. Both callers
# do. These functions are behaviour-identical to their previous inline homes
# in sync.sh — extracted here so bootstrap-linux can reuse them rather than
# duplicate them.
############################

# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib-pinned-assets.sh"

# Homebrew on Linux builds/bottles formulae with a system C toolchain plus a
# few utilities; its installer assumes they're present and fails midway
# without them. Install them up front so the sudo password prompt lands at the
# very start of the sync instead of buried inside the brew bootstrap. No-op on
# macOS and when the toolchain is already present (so no sudo prompt then).
# shellcheck disable=SC2086  # $sudo_cmd is intentionally unquoted (empty = run as root)
bootstrap_brew_deps_linux() {
    [[ "$PLATFORM" == "Linux" ]] || return 0
    if command -v gcc &>/dev/null && command -v make &>/dev/null \
        && command -v git &>/dev/null && command -v curl &>/dev/null \
        && command -v file &>/dev/null; then
        return 0
    fi

    local sudo_cmd=""
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        if command -v sudo &>/dev/null; then
            sudo_cmd="sudo"
        else
            log_warning "Homebrew build deps are missing, but not root and sudo is unavailable."
            log_warning "Install them manually: https://docs.brew.sh/Homebrew-on-Linux#requirements"
            return 0
        fi
    fi

    log_info "Installing Homebrew build dependencies (you may be prompted for your password)..."
    local ok=true
    if command -v apt-get &>/dev/null; then
        $sudo_cmd apt-get update && $sudo_cmd apt-get install -y build-essential procps curl file git || ok=false
    elif command -v dnf &>/dev/null; then
        $sudo_cmd dnf install -y @development-tools procps-ng curl file git || ok=false
    elif command -v yum &>/dev/null; then
        $sudo_cmd yum groupinstall -y 'Development Tools' && $sudo_cmd yum install -y procps-ng curl file git || ok=false
    elif command -v pacman &>/dev/null; then
        $sudo_cmd pacman -Sy --needed --noconfirm base-devel procps-ng curl file git || ok=false
    elif command -v zypper &>/dev/null; then
        $sudo_cmd zypper install -y -t pattern devel_basis && $sudo_cmd zypper install -y procps curl file git || ok=false
    else
        log_warning "No supported package manager (apt/dnf/yum/pacman/zypper) found."
        log_warning "Install Homebrew's prerequisites manually: https://docs.brew.sh/Homebrew-on-Linux#requirements"
        return 0
    fi

    if ! $ok; then
        log_error "Failed to install Homebrew build dependencies"
        FAILED+=("brew-deps")
    fi
}

# Source an already-installed linuxbrew into PATH. Linux installs to
# /home/linuxbrew/.linuxbrew (or ~/.linuxbrew) and isn't on PATH until
# `brew shellenv` runs; macOS lands in /opt/homebrew, already on PATH via
# zsh/core.zsh. Best-effort: a missing brew is not a failure here (the
# installer path handles that), so this always returns 0.
linuxbrew_shellenv() {
    [[ "$PLATFORM" == "Linux" ]] || return 0
    local brew_bin
    for brew_bin in /home/linuxbrew/.linuxbrew/bin/brew "$HOME/.linuxbrew/bin/brew"; do
        if [[ -x "$brew_bin" ]]; then
            eval "$("$brew_bin" shellenv)"
            return 0
        fi
    done
    return 0
}

# True iff the yq on PATH is Mike Farah's Go yq (prints "yq (https://github.com/mikefarah/yq/) version ..."),
# not Ubuntu's apt kislyuk/yq (a jq wrapper printing a different banner).
yq_is_mikefarah() {
    command -v yq &>/dev/null || return 1
    yq --version 2>/dev/null | grep -q mikefarah
}

# Ensure that registry queries use Mike Farah's yq.
ensure_yq_linux() {
    if ! { command -v yq &>/dev/null && yq_is_mikefarah; }; then
        bootstrap_yq_linux || return 1
    fi
}

# The pinned Mike Farah yq version, read from the mise config that owns yq in
# steady state (chezmoi/dot_config/mise/config.toml). Bootstrap must install
# this exact version: ~/.local/bin precedes the mise shims on PATH, so a
# version-drifted bootstrap binary silently shadows the pinned one (a v4.53.2
# TOML-emitter regression once corrupted the codex config.toml merge). Parsed
# with grep, not yq — this runs precisely because yq is not yet installed.
yq_pinned_version() {
    local mise_config
    mise_config="$(dirname "${BASH_SOURCE[0]}")/../chezmoi/dot_config/mise/config.toml"
    grep -oE '"aqua:mikefarah/yq"[[:space:]]*=[[:space:]]*"v[0-9.]+"' "$mise_config" 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+'
}

promote_yq_binary() {
    local staged="$1" dest="$2"
    if [[ -d "$dest" ]]; then
        log_error "Refusing to replace yq directory destination: $dest"
        return 1
    fi
    case "$OSTYPE" in
        # BSD mv has no -T. Use rename(2) to keep the target exact.
        darwin*) perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' "$staged" "$dest" ;;
        *) mv -fT -- "$staged" "$dest" ;;
    esac
}

# Bootstrap Mike Farah's Go yq into ~/.local/bin on Linux.
#
# Linux note: Ubuntu's apt yq is kislyuk/yq (a jq wrapper using jq syntax),
# NOT Mike Farah's Go yq that this codebase is written against. Skip apt
# and download the Go binary release into ~/.local/bin instead.
bootstrap_yq_linux() {
    local dest="$HOME/.local/bin/yq" arch version asset expected url stage_dir staged
    case "$(uname -m)" in
        x86_64)  arch=amd64 ;;
        aarch64) arch=arm64 ;;
        *)
            log_error "Unsupported architecture for yq bootstrap: $(uname -m)"
            return 1
            ;;
    esac
    version=$(yq_pinned_version)
    if [[ -z "$version" ]]; then
        log_error "Could not resolve the pinned yq version from mise config; refusing to install an unpinned yq"
        return 1
    fi
    asset="yq_linux_${arch}"
    if ! expected="$(pinned_asset_sha256 "$version" "$asset")" || [[ ! "$expected" =~ ^[a-f0-9]{64}$ ]]; then
        log_error "No valid SHA-256 pin for yq ${version}/${asset}"
        return 1
    fi
    mkdir -p "$HOME/.local/bin"
    if ! stage_dir="$(mktemp -d "$HOME/.local/bin/.yq-stage.XXXXXX")"; then
        log_error "Could not stage yq download"
        return 1
    fi
    staged="$stage_dir/yq"
    url="https://github.com/mikefarah/yq/releases/download/${version}/${asset}"
    log_info "Downloading Mike Farah yq ${version} → $dest"
    if ! curl -fsSL "$url" -o "$staged"; then
        log_warning "Failed to download yq from $url; trying go install"
        rm -f "$staged"
        if command -v go &>/dev/null; then
            if GOBIN="$stage_dir" go install "github.com/mikefarah/yq/v4@${version}" && [[ -f "$staged" ]] && promote_yq_binary "$staged" "$dest"; then
                rm -rf "$stage_dir"
                log_info "Installed yq via go install"
                hash -r 2>/dev/null || true
                return 0
            fi
            log_error "go install github.com/mikefarah/yq/v4@${version} failed"
        fi
        rm -rf "$stage_dir"
        log_error "Failed to install yq (curl download and go install both failed)"
        return 1
    fi
    if ! verify_sha256_file "$staged" "$expected"; then
        rm -rf "$stage_dir"
        log_error "yq SHA-256 verification failed for ${version}/${asset}"
        return 1
    fi
    if ! chmod +x "$staged" || ! promote_yq_binary "$staged" "$dest"; then
        rm -rf "$stage_dir"
        log_error "Failed to promote verified yq"
        return 1
    fi
    rm -rf "$stage_dir"
    log_info "Installed yq via curl download"
    hash -r 2>/dev/null || true
}
