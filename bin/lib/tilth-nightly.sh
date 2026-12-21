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
# A refresh never leaves the machine without a working tilth: it backs up a
# working binary first and restores it when the refresh fails or does not
# verify. The check fails only when no working binary remains, so an
# unverified refresh does not block the rest of `dots sync`.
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
# built from. The whole output must be one line such as
# `tilth 0.0.0-experimental+bb20967`. Echoes nothing for a missing binary or
# any other output.
tilth_nightly_binary_revision() {
    local out re='^tilth [0-9A-Za-z.-]+\+([0-9a-f]{7,40})$'
    out="$("$1" --version 2>/dev/null)" || return 0
    if [[ "$out" =~ $re ]]; then
        echo "${BASH_REMATCH[1]}"
    fi
}

# tilth_nightly_binary_works <bin> — succeed when <bin> is executable and
# `--version` exits 0.
tilth_nightly_binary_works() {
    [[ -x "$1" ]] && "$1" --version >/dev/null 2>&1
}

# tilth_nightly_release_commit — echo the commit of the `nightly` tag. tilth's
# nightly.yml puts every asset on a draft release, then publishes that draft
# under the `nightly` tag. So the tag names the commit the assets came from.
# The peeled ref gives the commit when the tag is annotated.
# Returns 1 when git cannot reach the remote. Returns 2 when the tag is absent:
# the workflow deletes the old release before it publishes the new one.
tilth_nightly_release_commit() {
    local out sha ref direct="" peeled=""
    out="$(GIT_TERMINAL_PROMPT=0 git ls-remote "$TILTH_NIGHTLY_REPO_URL" \
        refs/tags/nightly 'refs/tags/nightly^{}' 2>/dev/null)" || return 1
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

# tilth_nightly_release_ready <have> <was> — decide whether to refresh.
# Returns 0 and sets tilth_nightly_commit when the binary is behind the release
# and this host's archive exists. Otherwise prints why and returns 1: the
# binary matches, or no network, no tag, or no build for this host.
tilth_nightly_release_ready() {
    local have="$1" was="$2" commit short target rc=0
    tilth_nightly_commit=""
    commit="$(tilth_nightly_release_commit)" || rc=$?
    case "$rc" in
        0) ;;
        2) echo "⚠ tilth nightly tag not found (release being republished?) — keeping binary $was" >&2; return 1 ;;
        *) echo "⚠ Could not read the tilth nightly tag (offline?) — keeping binary $was" >&2; return 1 ;;
    esac
    short="${commit:0:7}"
    if tilth_nightly_matches "$have" "$commit"; then
        echo "✓ tilth binary $have matches release $short"
        return 1
    fi
    if ! target="$(tilth_nightly_platform_target)"; then
        echo "⚠ tilth nightly has no build for $(uname -s) $(uname -m) — keeping binary $was" >&2
        return 1
    fi
    rc=0
    tilth_nightly_release_has_archive "$target" || rc=$?
    case "$rc" in
        0) ;;
        1) echo "⚠ tilth nightly release $short has no tilth-$target.tar.gz — keeping binary $was" >&2; return 1 ;;
        *) echo "⚠ Could not reach the tilth nightly release assets (offline?) — keeping binary $was" >&2; return 1 ;;
    esac
    tilth_nightly_commit="$commit"
}

# tilth_nightly_restore <bin> <backup> <was> — put the backed-up binary back
# after a failed refresh. Without a backup, keep the new binary if it works.
# Returns 1 only when no working binary remains.
tilth_nightly_restore() {
    local bin="$1" backup="$2" was="$3" have
    if [[ -f "$backup" ]] && mv -f "$backup" "$bin"; then
        echo "⚠ kept the previous tilth binary $was" >&2
        return 0
    fi
    if tilth_nightly_binary_works "$bin"; then
        have="$(tilth_nightly_binary_revision "$bin")"
        echo "⚠ keeping the new tilth binary ${have:-unknown}: no working binary existed before" >&2
        return 0
    fi
    echo "✗ no working tilth binary remains in ${bin%/*}" >&2
    return 1
}

# tilth_nightly_refresh <pkg_dir> <commit> <was> — download the binary again
# with the package's own install.js, which always replaces it; a reinstall of
# the same npm version may skip the postinstall. Backs up a working binary
# first and restores it when the download fails or the new binary does not
# report the release commit. Returns 1 only when no working binary remains.
tilth_nightly_refresh() {
    local pkg_dir="$1" commit="$2" was="$3" have short
    local bin="$pkg_dir/bin/tilth" backup="$pkg_dir/bin/tilth.prev"
    rm -f "$backup"
    if tilth_nightly_binary_works "$bin" && ! cp -p "$bin" "$backup"; then
        echo "⚠ Could not back up tilth binary $was — skipping the refresh" >&2
        return 0
    fi
    echo "Refreshing tilth binary $was -> ${commit:0:7}..."
    if node "$pkg_dir/install.js"; then
        have="$(tilth_nightly_binary_revision "$bin")"
        # The release can move during the download. Then the new binary matches
        # the tag as it is now, not the tag read before the download.
        tilth_nightly_matches "$have" "$commit" || commit="$(tilth_nightly_release_commit)" || commit=""
        if tilth_nightly_matches "$have" "$commit"; then
            rm -f "$backup"
            echo "✓ tilth binary refreshed: $was -> $have"
            return 0
        fi
        short="${commit:0:7}"
        echo "⚠ tilth binary refresh failed: expected ${short:-unknown}, got ${have:-none}" >&2
    else
        echo "⚠ tilth binary download failed (install.js exited non-zero)" >&2
    fi
    tilth_nightly_restore "$bin" "$backup" "$was"
}

# tilth_nightly_sync_binary <pkg_dir> — make the package's binary match the
# nightly release commit when it can. Returns 1 only when no working binary
# remains.
tilth_nightly_sync_binary() {
    local pkg_dir="$1" have was
    have="$(tilth_nightly_binary_revision "$pkg_dir/bin/tilth")"
    was="${have:-unknown}"
    tilth_nightly_release_ready "$have" "$was" || return 0
    tilth_nightly_refresh "$pkg_dir" "$tilth_nightly_commit" "$was"
}

# tilth_nightly_check_installed <pkg> — run the binary check on <pkg> in the
# active npm global root. Warns and returns 0 when the package is absent.
# Returns 1 only when no working binary remains.
tilth_nightly_check_installed() {
    local pkg="$1" npm_root
    npm_root="$(npm root -g 2>/dev/null)" || npm_root=""
    if [[ -z "$npm_root" || ! -d "$npm_root/$pkg" ]]; then
        echo "⚠ $pkg not found under the npm global root — skipping the binary revision check." >&2
        return 0
    fi
    tilth_nightly_sync_binary "$npm_root/$pkg"
}
