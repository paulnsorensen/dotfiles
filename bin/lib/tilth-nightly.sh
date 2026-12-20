# shellcheck shell=bash
# tilth-nightly.sh — binary-revision check for the tilth nightly installer
# (chezmoi/.chezmoiscripts/run_after_install-tilth.sh.tmpl).
#
# The npm version does not identify the binary. The package's postinstall
# (install.js) downloads whatever the rolling GitHub release `nightly` holds at
# install time. That release can move without a new npm publish: on 2026-12-18
# tilth's nightly refreshed the release for bb209676, publish-npm was skipped,
# and the installer reported "already latest" over an e569815 binary. So this
# check compares the binary's own commit with the release's target commit.
#
# Functions only — no top-level side effects, so sourcing is safe. Written for
# bash 3.2 (macOS /bin/bash).

TILTH_NIGHTLY_RELEASE_API="https://api.github.com/repos/paulnsorensen/tilth/releases/tags/nightly"
TILTH_NIGHTLY_DOWNLOAD_BASE="https://github.com/paulnsorensen/tilth/releases/download/nightly"

# tilth_nightly_platform_target — echo the release target triple for this
# host, matching PLATFORM_MAP in install.js. Returns 1 when unsupported.
tilth_nightly_platform_target() {
    case "$(uname -s) $(uname -m)" in
        "Linux x86_64") echo x86_64-unknown-linux-musl ;;
        "Linux aarch64" | "Linux arm64") echo aarch64-unknown-linux-musl ;;
        "Darwin x86_64") echo x86_64-apple-darwin ;;
        "Darwin arm64") echo aarch64-apple-darwin ;;
        *) return 1 ;;
    esac
}

# tilth_nightly_binary_revision <bin> — echo the short commit the binary was
# built from. `tilth --version` prints `tilth 0.0.0-experimental+bb20967`.
# Echoes nothing for a missing binary or a build without a commit suffix.
tilth_nightly_binary_revision() {
    local out
    out="$("$1" --version 2>/dev/null)" || return 0
    if [[ "$out" =~ \+([0-9a-f]{7,40}) ]]; then
        echo "${BASH_REMATCH[1]}"
    fi
}

# tilth_nightly_fetch_release — print the nightly release JSON from the public
# GitHub API. Returns non-zero when offline or the API is unreachable.
tilth_nightly_fetch_release() {
    curl -fsSL --max-time 20 -H "Accept: application/vnd.github+json" \
        "$TILTH_NIGHTLY_RELEASE_API" 2>/dev/null
}

# tilth_nightly_release_commit <json> — echo the release's full target commit.
# Returns 1 when target_commitish is not a full SHA (for example a branch).
tilth_nightly_release_commit() {
    if [[ "$1" =~ \"target_commitish\":[[:space:]]*\"([0-9a-f]{40})\" ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        return 1
    fi
}

# tilth_nightly_release_has_archive <json> <target> — succeed when the release
# holds the archive and checksum sidecar that install.js downloads.
tilth_nightly_release_has_archive() {
    local archive="$TILTH_NIGHTLY_DOWNLOAD_BASE/tilth-$2.tar.gz"
    [[ "$1" == *"\"$archive\""* && "$1" == *"\"$archive.sha256\""* ]]
}

# tilth_nightly_sync_binary <pkg_dir> — make the package's binary match the
# nightly release's target commit. Refreshes it by running the package's own
# install.js, which always downloads and replaces the binary; a reinstall of
# the same npm version may skip the postinstall. Warns and returns 0 when the
# release is unreachable, unreadable, or lacks this platform's archive, so a
# sync keeps the installed binary. Returns 1 only when a refresh fails or
# leaves a binary at another commit.
tilth_nightly_sync_binary() {
    local pkg_dir="$1"
    local bin="$pkg_dir/bin/tilth" have release commit short target

    have="$(tilth_nightly_binary_revision "$bin")"
    if ! release="$(tilth_nightly_fetch_release)"; then
        echo "⚠ Could not reach the tilth nightly release (offline?) — keeping binary ${have:-unknown}" >&2
        return 0
    fi
    if ! commit="$(tilth_nightly_release_commit "$release")"; then
        echo "⚠ tilth nightly release has no target commit — keeping binary ${have:-unknown}" >&2
        return 0
    fi
    short="${commit:0:7}"
    if [[ -n "$have" && "$commit" == "$have"* ]]; then
        echo "✓ tilth binary $have matches release $short"
        return 0
    fi
    if ! target="$(tilth_nightly_platform_target)"; then
        echo "⚠ tilth nightly has no build for $(uname -s) $(uname -m) — keeping binary ${have:-unknown}" >&2
        return 0
    fi
    if ! tilth_nightly_release_has_archive "$release" "$target"; then
        echo "⚠ tilth nightly release $short has no tilth-$target.tar.gz — keeping binary ${have:-unknown}" >&2
        return 0
    fi

    echo "Refreshing tilth binary ${have:-unknown} -> $short (npm version unchanged)..."
    local was="${have:-unknown}"
    if ! node "$pkg_dir/install.js"; then
        echo "✗ tilth binary refresh failed: install.js exited non-zero" >&2
        return 1
    fi
    have="$(tilth_nightly_binary_revision "$bin")"
    if [[ -z "$have" || "$commit" != "$have"* ]]; then
        echo "✗ tilth binary refresh failed: expected $short, got ${have:-none}" >&2
        return 1
    fi
    echo "✓ tilth binary refreshed: $was -> $have"
}
