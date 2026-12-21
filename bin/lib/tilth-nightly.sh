# shellcheck shell=bash
# tilth-nightly.sh — binary-revision check for the tilth nightly installer
# (chezmoi/.chezmoiscripts/run_after_install-tilth.sh.tmpl).
#
# The npm version does not identify the binary. The package's postinstall
# (install.js) downloads whatever the rolling GitHub release `nightly` holds at
# install time. That release can move without a new npm publish: on 2026-12-18
# tilth's nightly refreshed the release for bb209676, publish-npm was skipped,
# and the installer reported "already latest" over an e569815 binary. So this
# check compares the binary's own commit with the commit of the release.
#
# The check makes no GitHub REST API call. The unauthenticated API allows 60
# calls per hour per IP, and an exhausted quota looked like "offline" and kept
# the stale binary. `git ls-remote` reads the `nightly` tag, and a HEAD request
# on each download URL checks an asset. Neither one uses that quota.
#
# Functions only — no top-level side effects, so sourcing is safe. Written for
# bash 3.2 (macOS /bin/bash).

TILTH_NIGHTLY_REPO_URL="https://github.com/paulnsorensen/tilth"
# Keep in step with the download URL in tilth's npm-nightly/install.js.
TILTH_NIGHTLY_DOWNLOAD_BASE="$TILTH_NIGHTLY_REPO_URL/releases/download/nightly"

# tilth_nightly_platform_target — echo the release target triple for this
# host. Keep in step with PLATFORM_MAP in tilth's npm-nightly/install.js.
# Returns 1 when the host is unsupported.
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

# tilth_nightly_release_commit — echo the commit of the `nightly` tag. tilth's
# nightly.yml puts every asset on a draft release, then publishes that draft
# under the `nightly` tag. So the tag names the commit the assets came from.
# Returns 1 when git cannot reach the remote. Returns 2 when the tag is absent:
# the workflow deletes the old release before it publishes the new one.
tilth_nightly_release_commit() {
    local out sha ref direct="" peeled=""
    out="$(GIT_TERMINAL_PROMPT=0 git ls-remote "$TILTH_NIGHTLY_REPO_URL" refs/tags/nightly 2>/dev/null)" || return 1
    while read -r sha ref; do
        case "$ref" in
            "refs/tags/nightly^{}") peeled="$sha" ;;
            refs/tags/nightly) direct="$sha" ;;
        esac
    done <<< "$out"
    sha="${peeled:-$direct}"
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 2
    echo "$sha"
}

# tilth_nightly_asset_status <url> — return 0 when the release asset exists
# (GitHub answers 302 to its storage host), 1 when it is absent (404), and 2
# when there is no usable answer (offline, timeout, or another status).
tilth_nightly_asset_status() {
    local code
    code="$(curl -sI -o /dev/null -w '%{http_code}' --max-time 20 "$1" 2>/dev/null)" || true
    case "$code" in
        2?? | 3??) return 0 ;;
        404) return 1 ;;
        *) return 2 ;;
    esac
}

# tilth_nightly_release_has_archive <target> — return 0 when the release holds
# the archive and the checksum sidecar that install.js downloads. Returns 1 when
# one of them is absent, and 2 when a check got no usable answer.
tilth_nightly_release_has_archive() {
    local archive="$TILTH_NIGHTLY_DOWNLOAD_BASE/tilth-$1.tar.gz" url rc
    for url in "$archive" "$archive.sha256"; do
        rc=0
        tilth_nightly_asset_status "$url" || rc=$?
        [[ "$rc" -eq 0 ]] || return "$rc"
    done
}

# tilth_nightly_matches <short> <commit> — succeed when the short SHA from the
# binary is a prefix of the full release commit.
tilth_nightly_matches() {
    [[ -n "$1" && -n "$2" && "$2" == "$1"* ]]
}

# tilth_nightly_sync_binary <pkg_dir> — make the package's binary match the
# nightly release commit. Refreshes it with the package's own install.js, which
# always downloads and replaces the binary; a reinstall of the same npm version
# may skip the postinstall.
#
# Warns and returns 0 when the binary cannot be checked or refreshed for an
# outside reason: no network, no tag, no archive for this host, or a failed
# download that left the binary unchanged. A sync then keeps the installed
# binary. Returns 1 when a refresh ran but the binary does not report the
# release commit, unless install.js failed and left the binary unchanged.
tilth_nightly_sync_binary() {
    local pkg_dir="$1"
    local bin="$pkg_dir/bin/tilth" have was commit short target rc

    have="$(tilth_nightly_binary_revision "$bin")"
    was="${have:-unknown}"
    rc=0
    commit="$(tilth_nightly_release_commit)" || rc=$?
    case "$rc" in
        0) ;;
        2)
            echo "⚠ tilth nightly tag not found (release being republished?) — keeping binary $was" >&2
            return 0
            ;;
        *)
            echo "⚠ Could not read the tilth nightly tag (offline?) — keeping binary $was" >&2
            return 0
            ;;
    esac
    short="${commit:0:7}"
    if tilth_nightly_matches "$have" "$commit"; then
        echo "✓ tilth binary $have matches release $short"
        return 0
    fi
    if ! target="$(tilth_nightly_platform_target)"; then
        echo "⚠ tilth nightly has no build for $(uname -s) $(uname -m) — keeping binary $was" >&2
        return 0
    fi
    rc=0
    tilth_nightly_release_has_archive "$target" || rc=$?
    case "$rc" in
        0) ;;
        1)
            echo "⚠ tilth nightly release $short has no tilth-$target.tar.gz — keeping binary $was" >&2
            return 0
            ;;
        *)
            echo "⚠ Could not reach the tilth nightly release assets (offline?) — keeping binary $was" >&2
            return 0
            ;;
    esac

    echo "Refreshing tilth binary $was -> $short..."
    if ! node "$pkg_dir/install.js"; then
        have="$(tilth_nightly_binary_revision "$bin")"
        if [[ "${have:-unknown}" == "$was" ]]; then
            echo "⚠ tilth binary download failed — keeping binary $was" >&2
            return 0
        fi
        echo "✗ tilth binary refresh failed: install.js exited non-zero and left ${have:-no working binary}" >&2
        return 1
    fi
    have="$(tilth_nightly_binary_revision "$bin")"
    # The release can move during the download. Then the new binary matches
    # the tag as it is now, not the tag read before the download.
    if ! tilth_nightly_matches "$have" "$commit"; then
        commit="$(tilth_nightly_release_commit)" || commit=""
    fi
    if ! tilth_nightly_matches "$have" "$commit"; then
        echo "✗ tilth binary refresh failed: expected $short, got ${have:-none}" >&2
        return 1
    fi
    echo "✓ tilth binary refreshed: $was -> $have"
}
