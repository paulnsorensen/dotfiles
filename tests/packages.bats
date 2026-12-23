#!/usr/bin/env bats
# Integration tests for packages/sync.sh
#
# Runs the real sync script with mocked package managers that record calls
# instead of installing. Verifies YAML parsing, platform filtering,
# exact-pin behavior, cache behavior, and failure propagation.

load test_helper

SYNC_SCRIPT="$REAL_DOTFILES_DIR/packages/sync.sh"

setup_file() {
    export MOCK_BIN="$BATS_FILE_TMPDIR/package-mocks"
    mkdir -p "$MOCK_BIN"
    write_mock_brew
    write_mock_cargo
    write_mock_gh
    write_mock_npm
    write_mock_sudo
    write_mock_harness claude
    write_mock_harness codex
    write_mock_harness omp
    write_mock_mise
    write_mock_curl
}
setup() {
    setup_test_env
    export PACKAGES_FILE="$TEST_HOME/packages.yaml"
    export CACHE_DIR="$TEST_HOME/cache"
    export CACHE_FILE="$CACHE_DIR/packages.hash"
    mkdir -p "$CACHE_DIR"

    export MOCK_BIN="$TEST_HOME/bin"
    mkdir -p "$MOCK_BIN"
    # Symlink (not copy) the mocks generated once in setup_file(): macOS
    # syspolicyd assesses every NEW executable inode on first exec, so
    # sharing inodes across tests pays that tax once per suite run instead
    # of once per test. write_mock_* override helpers rm -f the symlink
    # before writing so they never truncate the shared master.
    local f
    for f in "$BATS_FILE_TMPDIR/package-mocks/"*; do
        ln -s "$f" "$MOCK_BIN/$(basename "$f")"
    done

    export BREW_LOG="$TEST_HOME/brew.log"
    export CARGO_LOG="$TEST_HOME/cargo.log"
    export GH_LOG="$TEST_HOME/gh.log"
    export NPM_LOG="$TEST_HOME/npm.log"
    export BUN_LOG="$TEST_HOME/bun.log"
    export SUDO_LOG="$TEST_HOME/sudo.log"
    export CLAUDE_LOG="$TEST_HOME/claude.log"
    export CODEX_LOG="$TEST_HOME/codex.log"
    export OMP_LOG="$TEST_HOME/omp.log"
    export EVENT_LOG="$TEST_HOME/events.log"
    export MISE_LOG="$TEST_HOME/mise.log"
    export CURL_LOG="$TEST_HOME/curl.log"
    export UV_LOG="$TEST_HOME/uv.log"
    export MISE_CONFIG_FILE="$TEST_HOME/mise-config.toml"
    export MISE_BOOTSTRAP_CONFIG_FILE="$TEST_HOME/missing-bootstrap-config.toml"
    printf '[tools]\n' > "$MISE_CONFIG_FILE"

    # The invoking shell may export DOTFILES_DEV; sanitize it so dev-gated
    # behavior (e.g. cask heal's `brew list --cask`) only runs when a test
    # opts in explicitly.
    unset DOTFILES_DEV

    write_mock_codesign
    write_mock_sysctl 1
    write_mock_hash
    export PATH="$MOCK_BIN:$PATH"
}

write_mock_sudo() {
    rm -f "$MOCK_BIN/sudo"
    cat > "$MOCK_BIN/sudo" << 'MOCKSUDO'
#!/bin/bash
echo "sudo $*" >> "$SUDO_LOG"
exit 0
MOCKSUDO
    chmod +x "$MOCK_BIN/sudo"
}

# Mock an AI-harness CLI (claude/codex/omp): record args to its log, exit 0.
write_mock_harness() {
    local name="$1" log_var
    case "$name" in
        claude) log_var="CLAUDE_LOG" ;;
        codex)  log_var="CODEX_LOG" ;;
        omp)    log_var="OMP_LOG" ;;
    esac
    rm -f "$MOCK_BIN/$name"
    cat > "$MOCK_BIN/$name" << MOCKHARNESS
#!/bin/bash
echo "$name \$*" >> "\$$log_var"
exit 0
MOCKHARNESS
    chmod +x "$MOCK_BIN/$name"
}

# Mock curl: record every call, emit nothing on a piped fetch (so a downstream
# `| bash` runs an empty script), and satisfy a `-o` release download by
# writing a fake omp that reports the tag in the URL. $1 sets the exit status,
# $2 overrides the reported version so a smoke-test failure can be modelled.
write_mock_curl() {
    local exit_status="${1:-0}" version="${2:-}"
    rm -f "$MOCK_BIN/curl"
    cat > "$MOCK_BIN/curl" << MOCKCURL
#!/bin/bash
echo "curl \$*" >> "\$CURL_LOG"
out="" url=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o)    out="\$2"; shift ;;
        http*) url="\$1" ;;
    esac
    shift
done
[ -z "\$out" ] || echo "curl -o \$out \$url" >> "\$EVENT_LOG"
if [ -n "\$out" ] && [ "$exit_status" -eq 0 ]; then
    version="$version"
    if [ -z "\$version" ]; then
        version="\${url#*/releases/download/}"
        version="\${version%%/*}"
        version="\${version#v}"
    fi
    printf '#!/bin/bash\nprintf "omp/%s\\\\n"\n' "\$version" > "\$out" || exit 1
    printf '%s\n' "\${url##*/}" > "\$out.asset"
fi
exit $exit_status
MOCKCURL
    chmod +x "$MOCK_BIN/curl"
}

write_mock_hash() {
    local hash_tool real_hash
    if command -v sha256sum >/dev/null 2>&1; then
        hash_tool=sha256sum
    else
        hash_tool=shasum
    fi
    real_hash="$(command -v "$hash_tool")"
    cat > "$MOCK_BIN/$hash_tool" << MOCKHASH
#!/bin/bash
file="\${@: -1}"
if [[ "\$file" == */.omp-stage.*/omp ]]; then
    source "$REAL_DOTFILES_DIR/packages/lib-pinned-assets.sh"
    asset="\$(<"\$file.asset")"
    pin="\$(sed -n 's/^OMP_PIN="\([^"]*\)"/\1/p' "$REAL_DOTFILES_DIR/packages/sync.sh")"
    digest="\$(pinned_asset_sha256 "\$pin" "\$asset")" || exit 1
    if [[ "\${MOCK_HASH_TAMPER:-false}" == true ]]; then digest=0000000000000000000000000000000000000000000000000000000000000000; fi
    echo "sha256 \$file" >> "\$EVENT_LOG"
    printf '%s  %s\n' "\$digest" "\$file"
else
    exec "$real_hash" "\$@"
fi
MOCKHASH
    chmod +x "$MOCK_BIN/$hash_tool"
}

write_mock_codesign() {
    local exit_status="${1:-0}"
    export CODESIGN_LOG="$TEST_HOME/codesign.log"
    cat > "$MOCK_BIN/codesign" << MOCKCODESIGN
#!/bin/bash
echo "codesign \$*" >> "$CODESIGN_LOG"
echo "codesign \$*" >> "$EVENT_LOG"
exit $exit_status
MOCKCODESIGN
    chmod +x "$MOCK_BIN/codesign"
}

@test "pinned release digests cover the exact OMP and yq versions and assets" {
    source "$REAL_DOTFILES_DIR/packages/lib-linux-bootstrap.sh"
    local asset digest count=0 omp_pin yq_pin
    omp_pin="$(omp_pin_version)"
    yq_pin="$(yq_pinned_version)"
    for asset in omp-darwin-arm64 omp-darwin-x64 omp-linux-arm64 omp-linux-musl-arm64 omp-linux-musl-x64 omp-linux-x64; do
        digest="$(pinned_asset_sha256 "$omp_pin" "$asset")"
        [[ "$digest" =~ ^[a-f0-9]{64}$ ]]
        ((count+=1))
    done
    for asset in yq_linux_amd64 yq_linux_arm64; do
        digest="$(pinned_asset_sha256 "$yq_pin" "$asset")"
        [[ "$digest" =~ ^[a-f0-9]{64}$ ]]
        ((count+=1))
    done
    [[ "$count" -eq 8 ]]
    run pinned_asset_sha256 v0.0.0 omp-linux-x64
    [[ "$status" -eq 1 ]]
    run pinned_asset_sha256 "$omp_pin" omp-no-such-asset
    [[ "$status" -eq 1 ]]
}

@test "real SHA-256 verification accepts an intact file and rejects tampering" {
    source "$REAL_DOTFILES_DIR/packages/lib-pinned-assets.sh"
    local fixture="$TEST_HOME/asset" digest
    printf 'trusted fixture\n' > "$fixture"
    digest="$(shasum -a 256 "$fixture")"
    digest="${digest%% *}"
    run verify_sha256_file "$fixture" "$digest"
    assert_success
    printf 'tampered\n' > "$fixture"
    run verify_sha256_file "$fixture" "$digest"
    assert_failure
    run verify_sha256_file "$fixture" invalid
    assert_failure
}

write_mock_uname() {
    local platform="$1" machine="${2:-$(/usr/bin/uname -m)}"
    cat > "$MOCK_BIN/uname" << MOCKUNAME
#!/bin/bash
if [ "\$1" = "-m" ]; then
    printf '%s\n' "$machine"
else
    printf '%s\n' "$platform"
fi
MOCKUNAME
    chmod +x "$MOCK_BIN/uname"
}

# Mock `sysctl -in hw.optional.arm64`, the Darwin arch probe, so the expected
# asset name does not depend on the host the suite runs on.
write_mock_sysctl() {
    local arm64_flag="$1"
    rm -f "$MOCK_BIN/sysctl"
    cat > "$MOCK_BIN/sysctl" << MOCKSYSCTL
#!/bin/bash
printf '%s\n' "$arm64_flag"
MOCKSYSCTL
    chmod +x "$MOCK_BIN/sysctl"
}

# Mock `ldd --version`, the Linux libc probe, so the musl/glibc choice is
# pinned by the test rather than by the host the suite runs on.
write_mock_ldd() {
    local libc_line="$1"
    rm -f "$MOCK_BIN/ldd"
    cat > "$MOCK_BIN/ldd" << MOCKLDD
#!/bin/bash
printf '%s\n' "$libc_line"
MOCKLDD
    chmod +x "$MOCK_BIN/ldd"
}

write_mock_uv() {
    rm -f "$MOCK_BIN/uv"
    cat > "$MOCK_BIN/uv" << 'MOCKUV'
#!/bin/bash
echo "uv $*" >> "$UV_LOG"
[[ "$1 $2" == "tool list" ]] && echo ""
exit 0
MOCKUV
    chmod +x "$MOCK_BIN/uv"
}

write_mock_mise() {
    local exit_status="${1:-0}"
    rm -f "$MOCK_BIN/mise"
    cat > "$MOCK_BIN/mise" << MOCKMISE
#!/bin/bash
echo "mise \$* config=\${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "\$MISE_LOG"
exit $exit_status
MOCKMISE
    chmod +x "$MOCK_BIN/mise"
}

# mise mock that records the GitHub credential command it was handed, so a
# test can prove sync authenticates mise's release lookups instead of letting
# them fall back to the anonymous 60/hr per-IP budget.
write_mock_mise_recording_github_auth() {
    rm -f "$MOCK_BIN/mise"
    cat > "$MOCK_BIN/mise" << MOCKMISE
#!/bin/bash
echo "mise \$* config=\${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "\$MISE_LOG"
printf '%s\n' "\${MISE_GITHUB_CREDENTIAL_COMMAND-unset}" > "$TEST_HOME/mise-github-auth"
exit 0
MOCKMISE
    chmod +x "$MOCK_BIN/mise"
}

# mise mock that appends a new pin to the manifest the first time it runs,
# standing in for a concurrent `git pull` landing renovate bumps while the sync
# is already past its install decision.
write_mock_mise_landing_new_pin() {
    rm -f "$MOCK_BIN/mise"
    cat > "$MOCK_BIN/mise" << 'MOCKMISE'
#!/bin/bash
echo "mise $* config=${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "$MISE_LOG"
if [[ ! -e "$MISE_CONFIG_FILE.landed" ]]; then
    printf 'node = "24.0.0"\n' >> "$MISE_CONFIG_FILE"
    touch "$MISE_CONFIG_FILE.landed"
fi
exit 0
MOCKMISE
    chmod +x "$MOCK_BIN/mise"
}

teardown() {
    teardown_test_env
}

# --- Mock helpers ---

# Usage: write_mock_brew [installed_formulae] [installed_casks] [fail_pkg] [outdated_greedy_casks] [info_json]
write_mock_brew() {
    local formulae="${1:-}" casks="${2:-}" fail_pkg="${3:-}" outdated_casks="${4:-}" info_json="${5:-}" outdated_formulae="${6:-}"
    [[ -z "$info_json" ]] && info_json='{"casks":[]}'
    rm -f "$MOCK_BIN/brew"
    cat > "$MOCK_BIN/brew" << MOCKBREW
#!/bin/bash
echo "brew \$*" >> "\$BREW_LOG"
case "\$1" in
    list)
        if [[ "\$2" == "--formulae" ]]; then
            echo "$formulae"
        else
            echo "$casks"
        fi
        ;;
    outdated)
        if [[ "\$2" == "--formula" ]]; then
            echo "$outdated_formulae"
        else
            echo "$outdated_casks"
        fi
        ;;
    tap)
        if [[ \$# -eq 1 ]]; then echo ""; fi
        ;;
    info)
        echo '$info_json'
        ;;
    install|reinstall)
        if [[ -n "$fail_pkg" && ("\$2" == "$fail_pkg" || "\$3" == "$fail_pkg") ]]; then
            exit 1
        fi
        ;;
esac
exit 0
MOCKBREW
    chmod +x "$MOCK_BIN/brew"
}

write_mock_cargo() {
    rm -f "$MOCK_BIN/cargo"
    cat > "$MOCK_BIN/cargo" << 'MOCKCARGO'
#!/bin/bash
echo "cargo $*" >> "$CARGO_LOG"
case "$1" in
    install)
        if [[ "$2" == "--list" ]]; then echo ""; fi
        ;;
esac
exit 0
MOCKCARGO
    chmod +x "$MOCK_BIN/cargo"
}

write_mock_npm() {
    rm -f "$MOCK_BIN/npm"
    cat > "$MOCK_BIN/npm" << 'MOCKNPM'
#!/bin/bash
echo "npm $*" >> "$NPM_LOG"
case "$1" in
    ls) echo '{}' ;;
    outdated) echo '{}' ;;
esac
exit 0
MOCKNPM
    chmod +x "$MOCK_BIN/npm"
}
write_mock_bun() {
    cat > "$MOCK_BIN/bun" << 'MOCKBUN'
#!/bin/bash
echo "bun $*" >> "$BUN_LOG"
exit 0
MOCKBUN
    chmod +x "$MOCK_BIN/bun"
}


# Usage: write_mock_gh [installed_repos] [fail_repo]
#   installed_repos: newline-separated entries already installed:
#                    "owner/repo"          unpinned, v0.0.0
#                    "owner/repo@version"  pinned at version (gh's own
#                                          `gh extension list` marks a
#                                          pinned install with ", pinned")
#                    "owner/repo~version"  unpinned, but floating at version
#   fail_repo:       exit non-zero when `gh extension install` is asked for this repo
write_mock_gh() {
    local installed="${1:-}" fail_repo="${2:-}"
    rm -f "$MOCK_BIN/gh"
    cat > "$MOCK_BIN/gh" << MOCKGH
#!/bin/bash
echo "gh \$*" >> "\$GH_LOG"
case "\$1" in
    extension)
        case "\$2" in
            list)
                while IFS= read -r entry; do
                    [[ -z "\$entry" ]] && continue
                    repo="\$entry" version="v0.0.0" pinned=0
                    if [[ "\$entry" == *@* ]]; then
                        repo="\${entry%@*}" version="\${entry##*@}" pinned=1
                    elif [[ "\$entry" == *~* ]]; then
                        repo="\${entry%~*}" version="\${entry##*~}"
                    fi
                    [[ "\$pinned" == 1 ]] && version="\$version, pinned"
                    printf 'gh %s\t%s\t%s\n' "\${repo##*/gh-}" "\$repo" "\$version"
                done <<< "$installed"
                ;;
            install)
                if [[ -n "$fail_repo" && "\$3" == "$fail_repo" ]]; then
                    exit 1
                fi
                ;;
        esac
        ;;
esac
exit 0
MOCKGH
    chmod +x "$MOCK_BIN/gh"
}

write_test_yaml() {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - test/tap-repo: { source: tap }
  - curl
  - tree
  - watch: { source: brew }
  - trash: { platform: mac }
  - xclip: { platform: linux }
  - docker-desktop: { source: cask, dev: true, platform: mac, greedy: false }
  - dev-tool: { dev: true }
  - cargo-audit: { source: cargo }
  - gh-stack: { source: gh-extension, pkg: github/gh-stack }
  - markdownlint-cli2: { source: npm }
  - linux-tool: { source: npm, pkg: "@test/linux-cli", platform: linux }
YAML
}

run_sync() {
    FORCE_PACKAGES=true run bash "$SYNC_SCRIPT"
}

# --- Schema validation (against real packages.yaml) ---

@test "real bws package is gated by BITWARDEN_DISABLED" {
    run yq -r '.packages[] | select(kind == "map") | to_entries[0] | select(.key == "bws") | .value.gate_unless' \
        "$REAL_DOTFILES_DIR/packages/packages.yaml"
    assert_success
    [[ "$output" == "BITWARDEN_DISABLED" ]]
}

@test "all platform values are mac or linux" {
    run yq -r '.packages[] | select(kind == "map") | to_entries[0] | select(.value.platform != null) | .value.platform' \
        "$REAL_DOTFILES_DIR/packages/packages.yaml"
    assert_success
    while IFS= read -r platform; do
        [[ -z "$platform" ]] && continue
        [[ "$platform" == "mac" || "$platform" == "linux" ]]
    done <<< "$output"
}

@test "all source values are brew, cask, tap, cargo, npm, uv, or gh-extension" {
    run yq -r '.packages[] | select(kind == "map") | to_entries[0] | select(.value.source != null) | .value.source' \
        "$REAL_DOTFILES_DIR/packages/packages.yaml"
    assert_success
    while IFS= read -r source; do
        [[ -z "$source" ]] && continue
        case "$source" in
            brew|cask|tap|cargo|npm|uv|gh-extension) ;;
            *)
                echo "Invalid source value: $source" >&2
                return 1
                ;;
        esac
    done <<< "$output"
}

@test "no duplicate package names" {
    local names
    names=$(
        yq -r '.packages[] | select(kind == "scalar")' "$REAL_DOTFILES_DIR/packages/packages.yaml"
        yq -r '.packages[] | select(kind == "map") | to_entries[0] | .key' "$REAL_DOTFILES_DIR/packages/packages.yaml"
    )
    local dupes
    dupes=$(echo "$names" | sort | uniq -d)
    if [[ -n "$dupes" ]]; then
        echo "Duplicate packages found: $dupes" >&2
        return 1
    fi
}

@test "mise-migrated tools and redundant taps are absent from packages.yaml" {
    local names
    names=$(
        yq -r '.packages[] | select(kind == "scalar")' "$REAL_DOTFILES_DIR/packages/packages.yaml"
        yq -r '.packages[] | select(kind == "map") | to_entries[0] | .key' "$REAL_DOTFILES_DIR/packages/packages.yaml"
    )
    local migrated=(
        jq yq fzf gh shellcheck bats-core ripgrep fd eza bat glow ast-grep
        git-delta git-lfs tmux prek zoxide atuin bottom dust procs yazi
        difftastic mergiraf lazygit sesh just chezmoi duckdb node bun
        sd vhs sccache cargo-nextest protobuf uv rustup
        rust-analyzer cargo-llvm-cov bash-language-server yaml-language-server
        basedpyright gopls oven-sh/bun joshmedeski/sesh
    )
    local name
    for name in "${migrated[@]}"; do
        if grep -qxF "$name" <<< "$names"; then
            echo "mise-migrated package remains in packages.yaml: $name" >&2
            return 1
        fi
    done
}

@test "default manifests keep gh-stack without Graphite, Git Town or pyenv" {
    local packages tools
    packages=$(yq -r '.packages[] | (select(kind == "map") | keys | .[]), select(kind == "scalar")' "$REAL_DOTFILES_DIR/packages/packages.yaml")
    tools=$(yq -p=toml -oy -r '.tools | keys | .[]' "$REAL_DOTFILES_DIR/chezmoi/dot_config/mise/config.toml")
    grep -qxF gh-stack <<<"$packages"
    run grep -E '(^|[:/])(graphite|git-town|pyenv)$' <<<"$packages"$'\n'"$tools"
    [ "$status" -eq 1 ]
}

# --- Integration: sync installs the right packages ---

@test "sync installs bare-string formulae via brew" {
    write_test_yaml
    run_sync
    assert_success

    grep -q "brew install curl" "$BREW_LOG"
    grep -q "brew install tree" "$BREW_LOG"
}

@test "sync installs map formulae via brew" {
    write_test_yaml
    run_sync
    assert_success

    grep -q "brew install watch" "$BREW_LOG"
}

@test "UPGRADE_MODE upgrades only declared brew formulae" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - curl
  - tree
YAML
    # A lingering mise-migrated formula must not be pulled into the upgrade set.
    write_mock_brew "ripgrep" "" "" "" "" $'tree\nripgrep'

    DOTFILES_DEV=false UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    grep -qxF 'brew upgrade --formula tree' "$BREW_LOG"
    ! grep -q -E '^brew upgrade --formula$' "$BREW_LOG"
    ! grep -q -- "brew upgrade --formula.*ripgrep" "$BREW_LOG"
}

@test "sync installs mac-only packages on Darwin" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only"

    write_test_yaml
    run_sync
    assert_success

    grep -q "brew install trash" "$BREW_LOG"
}

@test "sync excludes linux-only packages on Darwin" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only"

    write_test_yaml
    run_sync
    assert_success

    ! grep -q "brew install xclip" "$BREW_LOG"
}

@test "sync installs linux-only packages via brew on Linux" {
    [[ "$(uname)" == "Linux" ]] || skip "Linux only"

    write_test_yaml
    run_sync
    assert_success

    grep -q "brew install xclip" "$BREW_LOG"
}

@test "sync excludes mac-only packages on Linux" {
    [[ "$(uname)" == "Linux" ]] || skip "Linux only"

    write_test_yaml
    run_sync
    assert_success

    # Positive control: the brew path ran and installed a both-platforms formula.
    grep -q "brew install tree" "$BREW_LOG"
    ! grep -q "brew install trash" "$BREW_LOG"
}

@test "sync skips casks entirely on Linux (cask is macOS-only)" {
    [[ "$(uname)" == "Linux" ]] || skip "Linux only"

    # docker-desktop is a dev cask; even with DOTFILES_DEV=true, no
    # `brew install --cask` should run on Linux.
    write_test_yaml
    DOTFILES_DEV=true run_sync
    assert_success

    ! grep -q "brew install --cask" "$BREW_LOG"
}

@test "heal reinstalls managed cask whose app bundle is missing" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only"

    export CASK_APPDIR="$TEST_HOME/Applications"
    mkdir -p "$CASK_APPDIR"
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - fakecask: { source: cask, platform: mac }
YAML
    write_mock_brew "" "fakecask" "" "" '{"casks":[{"token":"fakecask","artifacts":[{"app":["Fakecask.app"]}]}]}'

    run_sync
    assert_success

    grep -q "brew reinstall --cask fakecask" "$BREW_LOG"
}

@test "heal skips cask whose app bundle is present" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only"

    export CASK_APPDIR="$TEST_HOME/Applications"
    mkdir -p "$CASK_APPDIR/Fakecask.app"
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - fakecask: { source: cask, platform: mac }
YAML
    write_mock_brew "" "fakecask" "" "" '{"casks":[{"token":"fakecask","artifacts":[{"app":["Fakecask.app"]}]}]}'

    run_sync
    assert_success

    ! grep -q "reinstall" "$BREW_LOG"
}

@test "heal runs on the cached fast-path" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only"

    export CASK_APPDIR="$TEST_HOME/Applications"
    mkdir -p "$CASK_APPDIR/Fakecask.app"
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - fakecask: { source: cask, platform: mac }
YAML
    write_mock_brew "" "fakecask" "" "" '{"casks":[{"token":"fakecask","artifacts":[{"app":["Fakecask.app"]}]}]}'
    run_sync
    assert_success
    rm -f "$BREW_LOG"

    rm -rf "$CASK_APPDIR/Fakecask.app"
    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "unchanged (cached)"
    grep -q "brew reinstall --cask fakecask" "$BREW_LOG"
}

@test "failed heal reinstall fails the cached sync" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only"

    export CASK_APPDIR="$TEST_HOME/Applications"
    mkdir -p "$CASK_APPDIR/Fakecask.app"
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - fakecask: { source: cask, platform: mac }
YAML
    write_mock_brew "" "fakecask" "" "" '{"casks":[{"token":"fakecask","artifacts":[{"app":["Fakecask.app"]}]}]}'
    run_sync
    assert_success
    rm -f "$BREW_LOG"

    rm -rf "$CASK_APPDIR/Fakecask.app"
    write_mock_brew "" "fakecask" "fakecask" "" '{"casks":[{"token":"fakecask","artifacts":[{"app":["Fakecask.app"]}]}]}'
    run bash "$SYNC_SCRIPT"
    assert_failure
}

# A PATH with the C build toolchain (gcc/make/file) absent but every tool
# sync.sh actually needs kept via a stub of symlinks — exercises the brew-deps
# bootstrap's "toolchain missing" branch without touching the test machine.
path_without_buildtools() {
    local stub="$TEST_HOME/nobuild-stub"
    mkdir -p "$stub"
    local -a needed=(bash sh env uname id yq jq shasum sha256sum curl git \
        awk sed grep cut sort tr head tail cat chmod mkdir rm mv ln mktemp \
        dirname basename tee wc printf find xargs sleep)
    local tool src
    for tool in "${needed[@]}"; do
        src=$(command -v "$tool" 2>/dev/null || true)
        [[ -n "$src" && ! -e "$stub/$tool" ]] && ln -sf "$src" "$stub/$tool"
    done
    echo "$stub"
}

@test "installs Homebrew build deps via apt up front on Linux when toolchain missing" {
    [[ "$(uname)" == "Linux" ]] || skip "Linux only"

    # apt-get + uv are mocked so the apt branch is deterministic and later
    # package phases never touch the test machine.
    printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN/apt-get"; chmod +x "$MOCK_BIN/apt-get"
    write_mock_uv
    write_test_yaml

    PATH="$MOCK_BIN:$(path_without_buildtools)" run_sync
    assert_success

    assert_output_contains "Installing Homebrew build dependencies"
    grep -q "sudo apt-get install -y build-essential procps curl file git" "$SUDO_LOG"
}

@test "skips Homebrew build-dep install when toolchain already present" {
    [[ "$(uname)" == "Linux" ]] || skip "Linux only"

    # Stub the full toolchain so the check passes regardless of host state.
    local t
    for t in gcc make file git curl; do
        rm -f "$MOCK_BIN/$t"
        printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN/$t"; chmod +x "$MOCK_BIN/$t"
    done
    # The toolchain check only needs `command -v curl` to resolve, so restore
    # the recording mock: a bare `exit 0` curl downloads no omp release asset
    # and fails the native harness leg.
    write_mock_curl
    write_test_yaml

    run_sync
    assert_success

    ! grep -q "Installing Homebrew build dependencies" <<< "$output"
    [[ ! -f "$SUDO_LOG" ]]
}

@test "sync processes taps before formulae" {
    write_test_yaml
    run_sync
    assert_success

    local tap_line install_line
    tap_line=$(grep -n "brew tap test/tap-repo" "$BREW_LOG" | head -1 | cut -d: -f1)
    install_line=$(grep -n "brew install " "$BREW_LOG" | head -1 | cut -d: -f1)
    [[ "$tap_line" -lt "$install_line" ]]
}

@test "sync trusts declared taps to satisfy Homebrew tap-trust gate" {
    write_test_yaml
    run_sync
    assert_success

    # Each declared tap must be trusted so fresh formula installs aren't refused.
    grep -q "brew trust test/tap-repo" "$BREW_LOG"
}

@test "sync skips dev packages when DOTFILES_DEV is not set" {
    write_test_yaml
    unset DOTFILES_DEV
    run_sync
    assert_success

    ! grep -q "brew install dev-tool" "$BREW_LOG"
    ! grep -q "brew install.*docker" "$BREW_LOG"
}

@test "sync installs dev packages when DOTFILES_DEV=true" {
    write_test_yaml
    DOTFILES_DEV=true run_sync
    assert_success

    grep -q "brew install dev-tool" "$BREW_LOG"
}

@test "sync installs dev casks when DOTFILES_DEV=true" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only"

    write_test_yaml
    DOTFILES_DEV=true run_sync
    assert_success

    grep -q "brew install --cask docker" "$BREW_LOG"
}

@test "sync skips already-installed packages" {
    write_test_yaml
    write_mock_brew "curl"

    run_sync
    assert_success

    ! grep -q "brew install curl" "$BREW_LOG"
    grep -q "brew install tree" "$BREW_LOG"
}

@test "sync skips already-installed tap-qualified packages by short name" {
    [[ "$(uname)" == "Darwin" ]] || skip "fixture package is platform: mac (excluded on Linux)"

    # brew list --formulae prints short names; the installed-check must
    # compare a tap-qualified key (rjyo/moshi/moshi-hook) by its tail or
    # it reinstalls on every sync.
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - rjyo/moshi/moshi-hook: { platform: mac }
YAML
    write_mock_brew "moshi-hook"

    run_sync
    assert_success

    # Positive control: the entry was considered and skipped as installed,
    # not silently dropped by platform/source filtering.
    assert_output_contains "+ rjyo/moshi/moshi-hook"
    ! grep -q "brew install rjyo/moshi/moshi-hook" "$BREW_LOG"
}

@test "sync installs cargo packages" {
    write_test_yaml
    run_sync
    assert_success

    grep -q "cargo install cargo-audit" "$CARGO_LOG"
}

@test "sync installs gh extensions" {
    write_test_yaml
    run_sync
    assert_success

    grep -q "gh extension install github/gh-stack" "$GH_LOG"
}

@test "sync skips gh extension that is already installed" {
    write_test_yaml
    write_mock_gh "github/gh-stack"

    run_sync
    assert_success

    ! grep -q "gh extension install" "$GH_LOG"
}

@test "sync records failure when gh extension install fails" {
    write_test_yaml
    write_mock_gh "" "github/gh-stack"

    run_sync

    assert_output_contains "Failed to install github/gh-stack"
    assert_output_contains "cache NOT saved"
    [[ ! -f "$CACHE_FILE" ]] || [[ ! -s "$CACHE_FILE" ]]
}

@test "sync skips pinned gh extension already at its pin" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - gh-stack: { source: gh-extension, pkg: github/gh-stack, version: "v0.1.0" }
YAML
    write_mock_gh "github/gh-stack@v0.1.0"

    run_sync
    assert_success

    assert_output_contains "+ gh-stack (v0.1.0)"
    ! grep -q "gh extension install" "$GH_LOG"
}

@test "sync repins a gh extension sitting at the wrong version" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - gh-stack: { source: gh-extension, pkg: github/gh-stack, version: "v0.1.0" }
YAML
    write_mock_gh "github/gh-stack@v0.0.8"

    run_sync
    assert_success

    grep -q "gh extension install github/gh-stack --pin v0.1.0 --force" "$GH_LOG"
}

@test "sync never skips a full-SHA pin gh can only show truncated" {
    # Regression: a full commit-SHA pin can never string-equal gh's own
    # truncated `gh extension list` display of that SHA, so the convergence
    # check must not treat this as comparable and must always reinstall.
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - gh-stack: { source: gh-extension, pkg: github/gh-stack, version: "1234567890123456789012345678901234567890" }
YAML
    write_mock_gh "github/gh-stack@1234567"

    run_sync
    assert_success

    grep -q "gh extension install github/gh-stack --pin 1234567890123456789012345678901234567890 --force" "$GH_LOG"
}

@test "sync pins a gh extension that floats at the target version but isn't pinned" {
    # Regression: version equality alone is not proof of pinning — an
    # unpinned (floating) install can coincidentally sit at the pin's
    # version and must still be pinned, not skipped.
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - gh-stack: { source: gh-extension, pkg: github/gh-stack, version: "v0.1.0" }
YAML
    write_mock_gh "github/gh-stack~v0.1.0"

    run_sync
    assert_success

    grep -q "gh extension install github/gh-stack --pin v0.1.0 --force" "$GH_LOG"
}

@test "a converged pin survives a failing gh extension install" {
    # Regression: the pinned branch shelled out to a forced install on every
    # run, so one GitHub API blip failed the whole sync — and took the legs
    # after it (native harnesses, cache save) down with it — even though the
    # extension was already exactly at its pin and had nothing to fetch.
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - gh-stack: { source: gh-extension, pkg: github/gh-stack, version: "v0.1.0" }
YAML
    write_mock_gh "github/gh-stack@v0.1.0" "github/gh-stack"

    run_sync
    assert_success

    [[ -s "$CACHE_FILE" ]]
}

@test "sync installs npm packages" {
    write_test_yaml
    run_sync
    assert_success

    grep -q "npm install -g markdownlint-cli2" "$NPM_LOG"
}

@test "sync passes configured npm install flags" {
    cat > "$PACKAGES_FILE" <<'YAML'
packages:
  - pi: { source: npm, pkg: "@earendil-works/pi-coding-agent", version: "0.86.0", flags: ["--ignore-scripts"] }
YAML

    run_sync
    assert_success

    grep -q "npm install -g --ignore-scripts @earendil-works/pi-coding-agent@0.86.0" "$NPM_LOG"
}

@test "sync excludes linux-only npm packages on Darwin" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only"

    write_test_yaml
    run_sync
    assert_success

    # Positive control: the npm path ran and installed a both-platforms package,
    # so the absence below is real exclusion, not an empty npm phase.
    grep -q "npm install -g markdownlint-cli2" "$NPM_LOG"
    ! grep -q "linux-cli" "$NPM_LOG"
}

# --- Integration: cache behavior ---

@test "sync saves a composite package-state cache on success" {
    write_test_yaml
    run_sync
    assert_success

    [[ -s "$CACHE_FILE" ]]
}

@test "sync skips non-mise installers when package inputs and pins match the cache" {
    write_test_yaml
    run_sync
    assert_success
    rm -f "$BREW_LOG" "$MISE_LOG" "$CURL_LOG"

    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "unchanged (cached), syncing mise"

    ! grep -Eq '^brew (install|reinstall|uninstall|upgrade)( |$)' "$BREW_LOG"
    [[ ! -f "$CURL_LOG" ]]
}

@test "sync cache restores a missing configured npm package" {
    cat > "$PACKAGES_FILE" <<'YAML'
packages:
  - pi: { source: npm, pkg: "@earendil-works/pi-coding-agent", version: "0.86.0", flags: ["--ignore-scripts"] }
YAML
    run_sync
    assert_success
    rm -f "$NPM_LOG"

    run bash "$SYNC_SCRIPT"
    assert_success
    grep -qx "npm install -g --ignore-scripts @earendil-works/pi-coding-agent@0.86.0" "$NPM_LOG"
}

@test "sync cache leaves installed unpinned and matching pinned npm packages untouched" {
    cat > "$PACKAGES_FILE" <<'YAML'
packages:
  - markdownlint-cli2: { source: npm }
  - pi: { source: npm, pkg: "@earendil-works/pi-coding-agent", version: "0.86.0", flags: ["--ignore-scripts"] }
YAML
    run_sync
    assert_success
    rm -f "$NPM_LOG" "$MOCK_BIN/npm"
    cat > "$MOCK_BIN/npm" <<'MOCKNPM'
#!/bin/bash
echo "npm $*" >> "$NPM_LOG"
[[ "$1" == "ls" ]] && echo '{"dependencies":{"markdownlint-cli2":{"version":"0.1.0"},"@earendil-works/pi-coding-agent":{"version":"0.86.0"}}}'
exit 0
MOCKNPM
    chmod +x "$MOCK_BIN/npm"

    run bash "$SYNC_SCRIPT"
    assert_success
    grep -q '^npm ls ' "$NPM_LOG"
    ! grep -q '^npm install ' "$NPM_LOG"
}

@test "sync cache repairs a mismatched pinned npm package" {
    cat > "$PACKAGES_FILE" <<'YAML'
packages:
  - pi: { source: npm, pkg: "@earendil-works/pi-coding-agent", version: "0.86.0", flags: ["--ignore-scripts"] }
YAML
    run_sync
    assert_success
    rm -f "$NPM_LOG" "$MOCK_BIN/npm"
    cat > "$MOCK_BIN/npm" <<'MOCKNPM'
#!/bin/bash
echo "npm $*" >> "$NPM_LOG"
[[ "$1" == "ls" ]] && echo '{"dependencies":{"@earendil-works/pi-coding-agent":{"version":"0.85.1"}}}'
exit 0
MOCKNPM
    chmod +x "$MOCK_BIN/npm"

    run bash "$SYNC_SCRIPT"
    assert_success
    grep -qx "npm install -g --ignore-scripts @earendil-works/pi-coding-agent@0.86.0" "$NPM_LOG"
}

@test "sync cache restores every configured mise package" {
    write_test_yaml
    run_sync
    assert_success
    rm -f "$BREW_LOG" "$MISE_LOG" "$CURL_LOG"

    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "syncing mise"
    [[ "$(<"$MISE_LOG")" == "mise install config=$MISE_CONFIG_FILE" ]]
    ! grep -Eq '^brew (install|reinstall|uninstall|upgrade)( |$)' "$BREW_LOG"
}

@test "sync hands mise a gh-backed GitHub credential command" {
    # Regression: gh keeps its token in the macOS keychain, so hosts.yml has no
    # oauth_token and mise's default gh_cli_tokens reader found nothing. Every
    # aqua release lookup then went out anonymous against the 60/hr per-IP cap,
    # and a rate-limited 403 caches nothing — so the non-semver pins re-fetched
    # on every run and starved the rest of the sync of requests.
    write_test_yaml
    write_mock_mise_recording_github_auth

    run_sync
    assert_success
    [[ "$(<"$TEST_HOME/mise-github-auth")" == "$MOCK_BIN/gh auth token" ]]
}

@test "sync clears an inherited credential command when no real gh resolves" {
    write_test_yaml
    write_mock_mise_recording_github_auth
    # Keep the real gh fixture out of PATH so only the mise shim remains.
    rm -f "$MOCK_BIN/gh"

    local shim_dir="$TEST_HOME/mise-shim"
    local toolbox="$BATS_TEST_TMPDIR/toolbox"
    mkdir -p "$shim_dir" "$toolbox"
    ln -s "$MOCK_BIN/mise" "$shim_dir/gh"

    local utility utility_path
    for utility in bash yq jq shasum sha256sum awk sed grep cut sort tr head tail cat chmod mkdir rm mv ln mktemp dirname tee wc find xargs sleep readlink uname sysctl id env git; do
        utility_path="$(command -v "$utility" 2>/dev/null || true)"
        [[ -n "$utility_path" ]] && ln -s "$utility_path" "$toolbox/$utility"
    done

    export MISE_GITHUB_CREDENTIAL_COMMAND="stale auth token"
    export PATH="$shim_dir:$MOCK_BIN:$toolbox"

    run_sync
    assert_success
    [[ "$(<"$TEST_HOME/mise-github-auth")" == "unset" ]]
}

@test "cached sync fails when mise cannot restore configured tools" {
    write_test_yaml
    run_sync
    assert_success
    write_mock_mise 1

    run bash "$SYNC_SCRIPT"
    assert_failure
    assert_output_contains "failed to heal 1 package(s): mise-install"
}

@test "a mise config-only change invalidates the package cache and reconverges" {
    write_test_yaml
    run_sync
    assert_success
    local before
    before="$(<"$CACHE_FILE")"
    rm -f "$MISE_LOG"
    printf 'node = "24.0.0"\n' >> "$MISE_CONFIG_FILE"

    run bash "$SYNC_SCRIPT"
    assert_success
    grep -q "mise install" "$MISE_LOG"
    [[ "$(<"$CACHE_FILE")" != "$before" ]]
}

@test "FORCE_PACKAGES bypasses a valid composite cache" {
    write_test_yaml
    run_sync
    assert_success
    rm -f "$BREW_LOG"

    run_sync
    assert_success
    assert_output_contains "Package cache bypassed"
    [[ -f "$BREW_LOG" ]]
}

@test "sync does NOT save cache when brew install fails" {
    write_test_yaml
    write_mock_brew "" "" "tree"

    run_sync

    [[ ! -f "$CACHE_FILE" ]] || [[ ! -s "$CACHE_FILE" ]]
    assert_output_contains "failed to install"
    assert_output_contains "cache NOT saved"
}

@test "sync retries after previous failure because no cache was written" {
    write_test_yaml
    write_mock_brew "" "" "tree"

    run bash "$SYNC_SCRIPT"
    [[ ! -f "$CACHE_FILE" ]] || [[ ! -s "$CACHE_FILE" ]]

    rm -f "$BREW_LOG"
    write_mock_brew
    run bash "$SYNC_SCRIPT"
    assert_success

    [[ -s "$CACHE_FILE" ]]
    grep -q "brew install tree" "$BREW_LOG"
}

@test "mise install failure exits nonzero and never creates a false cache hit" {
    write_test_yaml
    write_mock_mise 1

    run_sync
    assert_failure
    assert_output_contains "mise install failed"
    assert_output_contains "cache NOT saved"
    [[ ! -f "$CACHE_FILE" ]] || [[ ! -s "$CACHE_FILE" ]]
}

@test "a pin landing mid-run is never cached as converged" {
    write_test_yaml
    write_mock_mise_landing_new_pin

    run bash "$SYNC_SCRIPT"
    assert_success
    [[ -s "$CACHE_FILE" ]]

    # The pin arrived after mise converged, so it was never installed: the next
    # sync has to miss the cache and reconverge instead of skipping it.
    write_mock_mise
    rm -f "$MISE_LOG"
    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_not_contains "unchanged (cached)"
    grep -q "mise install" "$MISE_LOG"
}

@test "mise install failure preserves stale native harness binaries" {
    write_test_yaml
    mkdir -p "$TEST_HOME/.local/bin"
    touch "$TEST_HOME/.local/bin/claude" "$TEST_HOME/.local/bin/codex"
    write_mock_mise 1

    run_sync
    assert_failure
    [[ -e "$TEST_HOME/.local/bin/claude" ]]
    [[ -e "$TEST_HOME/.local/bin/codex" ]]
}

# --- Integration: missing toolchain ---

# Build a curated PATH for "missing toolchain" tests. Keeps real yq/jq/shasum
# (sync.sh needs them) but excludes directories containing cargo or rustup.
scrub_toolchain_path() {
    local entry filtered=""
    local -a needed=(yq jq shasum sha256sum git awk sed grep cut sort tr head tail)
    local stub="$TEST_HOME/toolchain-stub"
    mkdir -p "$stub"
    for tool in "${needed[@]}"; do
        local src
        src=$(command -v "$tool" 2>/dev/null || true)
        [[ -n "$src" && ! -e "$stub/$tool" ]] && ln -sf "$src" "$stub/$tool"
    done
    while IFS= read -r entry; do
        [[ -z "$entry" ]] && continue
        [[ -x "$entry/cargo" ]] && continue
        [[ -x "$entry/rustup" ]] && continue
        filtered+="$entry:"
    done <<< "$(echo "$PATH" | tr ':' '\n')"
    echo "$stub:${filtered%:}"
}

@test "sync errors + fails when cargo is missing after mise convergence" {
    write_test_yaml
    rm -f "$MOCK_BIN/cargo" "$MOCK_BIN/rustup"

    PATH="$MOCK_BIN:$(scrub_toolchain_path)" run_sync

    assert_failure
    assert_output_contains "cargo not found after mise convergence"
    assert_output_contains "cannot install cargo-source packages"
    [[ ! -f "$CACHE_FILE" ]]
}

@test "sync never floats rustup when cargo is missing" {
    write_test_yaml
    rm -f "$MOCK_BIN/cargo"
    export PATH="$MOCK_BIN:$(scrub_toolchain_path)"
    cat > "$MOCK_BIN/rustup" << MOCKRUSTUP
#!/bin/bash
echo "rustup \$*" >> "$CARGO_LOG"
exit 0
MOCKRUSTUP
    chmod +x "$MOCK_BIN/rustup"

    run_sync

    assert_failure
    assert_output_contains "cargo not found after mise convergence"
    if [[ -f "$CARGO_LOG" ]]; then
        ! grep -q "rustup default stable" "$CARGO_LOG"
    fi
    [[ ! -f "$CACHE_FILE" ]]
}

# --- Integration: UPGRADE_MODE ---

@test "UPGRADE_MODE bypasses a valid composite cache" {
    write_test_yaml
    run_sync
    assert_success

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "UPGRADE_MODE set, bypassing cache"
}

@test "UPGRADE_MODE runs brew upgrade after install loop" {
    write_test_yaml
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    grep -q "brew update" "$BREW_LOG"
    grep -q "brew outdated --formula --quiet" "$BREW_LOG"
}

@test "UPGRADE_MODE plain upgrade is formula-scoped (never touches casks/docker)" {
    # A bare \`brew upgrade\` also upgrades outdated casks, reinstalling a
    # greedy:false cask like docker-desktop and prompting for sudo. The plain
    # pass must be --formula only; all cask upgrades route through the
    # exclusion-aware greedy pass.
    write_test_yaml
    write_mock_brew "" "" "" "" "" "tree"
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    grep -q "brew upgrade --formula tree" "$BREW_LOG"
    ! grep -qE "^brew upgrade\$" "$BREW_LOG"
}

@test "UPGRADE_MODE excludes greedy:false casks (docker-desktop) from greedy upgrade" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only (sync_brew not invoked on Linux)"

    # Both docker-desktop (greedy:false) and rectangle (greedy default) report as
    # greedy-outdated. rectangle must be upgraded; docker-desktop must not.
    write_mock_brew "" "docker-desktop" "" $'docker-desktop\nrectangle'
    write_test_yaml
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    # No blanket greedy upgrade — the exclusion path enumerates instead.
    ! grep -q "brew upgrade --cask --greedy-auto-updates" "$BREW_LOG"
    # rectangle gets upgraded explicitly; docker-desktop is never passed to upgrade.
    grep -q "brew upgrade --cask rectangle" "$BREW_LOG"
    ! grep -qE "brew upgrade --cask .*docker-desktop" "$BREW_LOG"
}

@test "UPGRADE_MODE warns + skips greedy cask upgrade when brew outdated fails" {
    [[ "$(uname)" == "Darwin" ]] || skip "macOS only (sync_brew not invoked on Linux)"

    # brew outdated failing must NOT be silently swallowed as "nothing to
    # upgrade" — emit a warning and skip the pass, like the other brew ops.
    rm -f "$MOCK_BIN/brew"
    cat > "$MOCK_BIN/brew" << 'MOCKBREW'
#!/bin/bash
echo "brew $*" >> "$BREW_LOG"
case "$1" in
    list)   [[ "$2" == "--formulae" ]] && echo "" || echo "docker-desktop" ;;
    outdated) exit 1 ;;
    tap)    [[ $# -eq 1 ]] && echo "" ;;
esac
exit 0
MOCKBREW
    chmod +x "$MOCK_BIN/brew"

    write_test_yaml
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "brew outdated --cask failed; skipping greedy cask upgrade"
    # No filtered cask upgrade is attempted when the probe failed.
    ! grep -qE "brew upgrade --cask [a-z]" "$BREW_LOG"
}

@test "UPGRADE_MODE never invokes floating cargo, npm, or gh upgrade paths" {
    write_test_yaml
    write_mock_gh "github/gh-stack"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    ! grep -q "cargo install-update" "$CARGO_LOG"
    ! grep -q "npm outdated" "$NPM_LOG"
    ! grep -q "gh extension upgrade" "$GH_LOG"
}

@test "non-upgrade mode does NOT pass --force to cargo install" {
    write_test_yaml
    run_sync
    assert_success
    ! grep -q -- "--force" "$CARGO_LOG"
}

@test "UPGRADE_MODE skips cargo --force when package not yet installed" {
    write_test_yaml
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    # cargo-audit is not in the empty installed list, so install runs without --force.
    grep -q "cargo install cargo-audit" "$CARGO_LOG"
    ! grep -q "cargo install --force cargo-audit" "$CARGO_LOG"
}

# --- Integration: native harness convergence ---

# Print one harness pin via the .sync-lib.sh reader the version gate uses.
harness_pin() {
    bash -c 'source "$1/.sync-lib.sh"; "harness_pin_$2" "$1"' _ "$REAL_DOTFILES_DIR" "$1"
}

@test "managed OMP, Codex, and Pi pins are exact versions" {
    [[ "$(harness_pin omp)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    [[ "$(harness_pin codex)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    [[ "$(harness_pin pi)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}
# The companion assertion — that doc-drift's `reconciled` markers match the
# pins above — used to live here. doc-drift moved to paulnsorensen/routines
# (routines/doc-drift/sources.yaml), so this suite can no longer see the
# manifest. The two now drift independently: bumping a pin here does NOT
# update the marker there. doc-drift's own weekly run is what reconciles them,
# and its `small` path opens a paired PR against this repo when it does.

@test "sync OMP verification reads the installer pin" {
    local managed
    managed=$(sed -n 's/^OMP_PIN="v\([^"]*\)"$/\1/p' "$SYNC_SCRIPT")
    [[ -n "$managed" ]]
    [[ "$(harness_pin omp)" == "$managed" ]]
}

@test "sync Codex verification reads the mise pin" {
    local managed
    managed=$(sed -n 's/^"aqua:openai\/codex" = "v\{0,1\}\([^"]*\)"$/\1/p' \
        "$REAL_DOTFILES_DIR/chezmoi/dot_config/mise/config.toml")
    [[ -n "$managed" ]]
    [[ "$(harness_pin codex)" == "$managed" ]]
}

@test "sync Pi verification reads the package pin" {
    local managed
    managed=$(yq -r '.packages[] | select(has("pi")) | .pi.version' "$REAL_DOTFILES_DIR/packages/packages.yaml")
    [[ -n "$managed" ]]
    [[ "$(harness_pin pi)" == "$managed" ]]
}

@test ".sync carries no second copy of a harness pin" {
    run grep -nE 'omp/[0-9]|codex-cli [0-9]|!= "[0-9]+\.[0-9]' "$REAL_DOTFILES_DIR/.sync"
    assert_failure
}

@test "package sync removes a stale Bun OMP before native convergence" {
    write_mock_bun
    mkdir -p "$TEST_HOME/.bun/bin"
    ln -s ../install/global/node_modules/@oh-my-pi/pi-coding-agent/dist/cli.js \
        "$TEST_HOME/.bun/bin/omp"
    write_test_yaml

    run_sync
    assert_success
    grep -qx "bun remove -g @oh-my-pi/pi-coding-agent" "$BUN_LOG"
    [[ ! -L "$TEST_HOME/.bun/bin/omp" ]]
}

@test "package sync converges OMP_PIN and never invokes omp update" {
    write_test_yaml

    run_sync
    assert_success
    local expected_omp_pin
    expected_omp_pin=$(sed -n 's/^OMP_PIN="\([^"]*\)"/\1/p' "$SYNC_SCRIPT")
    grep -q "releases/download/$expected_omp_pin/omp-" "$CURL_LOG"
    # The upstream omp.sh installer resolved the tag through unauthenticated
    # api.github.com, whose 60/hr per-IP budget failed the sync as a bogus
    # "Release tag not found". The pinned asset URL needs no API call.
    ! grep -q "api.github.com" "$CURL_LOG"
    ! grep -q "omp.sh/install" "$CURL_LOG"
    [[ ! -f "$OMP_LOG" ]] || ! grep -q "omp update" "$OMP_LOG"
}

@test "clean cache hit does not reinstall pinned omp" {
    write_test_yaml
    run_sync
    assert_success
    local before
    before=$(grep -c "releases/download" "$CURL_LOG")

    run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains "unchanged (cached), syncing mise"
    [[ "$(grep -c "releases/download" "$CURL_LOG")" -eq "$before" ]]
}

# Install a fake live omp reporting an exact version, as the real native
# binary under ~/.local/bin does.
write_live_omp() {
    mkdir -p "$TEST_HOME/.local/bin"
    printf '#!/bin/bash\nprintf "omp/%s\\n"\n' "$1" > "$TEST_HOME/.local/bin/omp"
    chmod +x "$TEST_HOME/.local/bin/omp"
}

@test "package sync skips the omp installer when the live binary is at the pin" {
    local pin
    pin=$(sed -n 's/^OMP_PIN="\([^"]*\)"/\1/p' "$SYNC_SCRIPT")
    write_live_omp "${pin#v}"
    write_test_yaml

    run_sync
    assert_success
    assert_output_contains "+ omp ($pin)"
    [[ ! -f "$CURL_LOG" ]] || ! grep -q "releases/download" "$CURL_LOG"
}

@test "package sync reinstalls omp when the live binary drifts off the pin" {
    write_live_omp "0.0.1"
    write_test_yaml

    run_sync
    assert_success
    local pin
    pin=$(sed -n 's/^OMP_PIN="\([^"]*\)"/\1/p' "$SYNC_SCRIPT")
    grep -q "releases/download/$pin/omp-" "$CURL_LOG"
    [[ "$("$TEST_HOME/.local/bin/omp")" == "omp/${pin#v}" ]]
}

# A curl that always fails proves the download is unreachable: if the skip
# probe ever regressed, this sync would go red.
@test "a live binary at the pin makes the download unreachable" {
    local pin
    pin=$(sed -n 's/^OMP_PIN="\([^"]*\)"/\1/p' "$SYNC_SCRIPT")
    write_live_omp "${pin#v}"
    write_mock_curl 1
    write_test_yaml

    run_sync
    assert_success
    [[ ! -f "$CURL_LOG" ]] || ! grep -q "releases/download" "$CURL_LOG"
    assert_output_contains "Package sync complete"
    [[ -s "$CACHE_FILE" ]]
}

@test "vault package policy change invalidates the package cache" {
    write_test_yaml
    cat >> "$PACKAGES_FILE" <<'YAML'
  - bws: { source: cargo, gate_unless: BITWARDEN_DISABLED }
YAML

    BITWARDEN_DISABLED=true run_sync
    assert_success
    if grep -q "cargo install bws" "$CARGO_LOG"; then
        echo "bws was installed while BITWARDEN_DISABLED=true" >&2
        return 1
    fi

    BITWARDEN_DISABLED=false run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_not_contains "unchanged (cached)"
    grep -q "cargo install bws" "$CARGO_LOG"
}

@test "UPGRADE_MODE reconverges pinned omp without using its floating updater" {
    write_test_yaml

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    local expected_omp_pin
    expected_omp_pin="$(omp_pin_version)"
    grep -q "releases/download/$expected_omp_pin/omp-" "$CURL_LOG"
    [[ ! -f "$OMP_LOG" ]] || ! grep -q "omp update" "$OMP_LOG"
}

# curl truncates its target in place, so downloading straight onto a live omp
# makes the kernel refuse the write with ETXTBSY — hence the stage-and-rename.
# A real ELF is required to reproduce it: an interpreted script is only held
# open for reading.
@test "package sync converges omp while a running omp holds the live binary" {
    local omp_path="$TEST_HOME/.local/bin/omp" ready="$BATS_TEST_TMPDIR/holder-ready"
    mkdir -p "$TEST_HOME/.local/bin"
    cp "$(command -v bash)" "$omp_path"
    # macOS kills a copied arm64e platform binary (/bin/bash) at exec, so give
    # the copy its own ad-hoc signature first.
    # PATH carries a mock codesign here, so call the system one by path.
    if [[ -x /usr/bin/codesign ]]; then
        /usr/bin/codesign -f -s - "$omp_path" >/dev/null 2>&1
    fi
    write_test_yaml

    # The redirect creates an empty file before exec. Wait for the running
    # copy to write to it so the probe cannot make that exec fail with ETXTBSY.
    # The trailing builtin keeps bash from replacing itself with sleep.
    "$omp_path" -c 'echo ready; sleep 300; :' </dev/null >"$ready" 2>/dev/null &
    local holder=$! waited=0 sync_status=1
    while [[ ! -s "$ready" ]] && kill -0 "$holder" 2>/dev/null && ((waited++ < 100)); do
        sleep 0.05
    done

    if [[ ! -s "$ready" ]]; then
        echo "omp holder did not start" >&2
    elif (exec 3<>"$omp_path") 2>/dev/null; then
        echo "running omp binary is writable" >&2
    else
        run_sync
        sync_status="$status"
    fi
    pkill -P "$holder" 2>/dev/null || true
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true

    [[ "$sync_status" -eq 0 ]]
    local omp_pin
    omp_pin="$(omp_pin_version)"
    assert_output_contains "Converged omp to $omp_pin"
    [[ "$("$omp_path")" == "omp/${omp_pin#v}" ]]
}

@test "omp download failure fails loudly and does not save cache" {
    write_test_yaml
    write_mock_curl 1

    run_sync
    assert_failure
    assert_output_contains "omp download failed"
    assert_output_not_contains "Native harness sync complete"
    assert_output_contains "cache NOT saved"
    [[ ! -f "$CACHE_FILE" ]] || [[ ! -s "$CACHE_FILE" ]]
}

# A truncated download, or a musl build that cannot start, still lands a file.
# Only the version probe separates it from a good install, so a staged binary
# off the pin must never reach ~/.local/bin.
@test "a staged omp off the pin fails convergence and keeps the live binary" {
    write_live_omp "0.0.1"
    write_mock_curl 0 "0.0.2"
    write_test_yaml

    run_sync
    assert_failure
    # The observed output carries the loader error on a wrong-libc build, so
    # the message must quote it rather than report a bare failure.
    assert_output_contains "expected omp/$(omp_pin_version | sed 's/^v//'), got: omp/0.0.2"
    assert_output_contains "cache NOT saved"
    [[ "$("$TEST_HOME/.local/bin/omp")" == "omp/0.0.1" ]]
}

@test "tampered omp download fails before chmod or signing and keeps the live binary" {
    write_live_omp "0.0.1"
    write_test_yaml
    export MOCK_HASH_TAMPER=true
    local real_chmod
    real_chmod="$(command -v chmod)"
    cat > "$MOCK_BIN/chmod" << MOCKCHMOD
#!/bin/bash
echo "chmod \$*" >> "$EVENT_LOG"
exec "$real_chmod" "\$@"
MOCKCHMOD
    chmod +x "$MOCK_BIN/chmod"

    run_sync
    assert_failure
    assert_output_contains "omp SHA-256 verification failed"
    assert_output_contains "cache NOT saved"
    [[ "$("$TEST_HOME/.local/bin/omp")" == "omp/0.0.1" ]]
    [[ ! -s "$CODESIGN_LOG" ]]
    ! grep -q "chmod.*omp-stage" "$EVENT_LOG"
}

# An upstream that starts appending its platform to `--version` must not turn
# a correct binary into a permanent hard failure.
@test "a version line with a suffix past the pin still converges" {
    local pin
    pin="$(omp_pin_version)"
    write_mock_curl 0 "${pin#v} (darwin-arm64)"
    write_test_yaml

    run_sync
    assert_success
    assert_output_contains "Converged omp to $pin"
}

@test "Darwin signs a freshly downloaded native omp before it is validated" {
    write_mock_uname Darwin
    write_mock_sysctl 1
    write_test_yaml

    run_sync
    assert_success

    local omp_pin staged expected_events
    omp_pin="$(omp_pin_version)"
    staged="$(awk 'NR == 1 { print $3 }' "$EVENT_LOG")"
    [[ "$staged" == "$TEST_HOME/.local/bin/.omp-stage."*"/omp" ]]
    expected_events=$(printf 'curl -o %s https://github.com/can1357/oh-my-pi/releases/download/%s/omp-darwin-arm64\nsha256 %s\ncodesign --force --sign - %s' \
        "$staged" "$omp_pin" "$staged" "$staged")
    run cat "$EVENT_LOG"
    [[ "$output" == "$expected_events" ]]
}

@test "the release asset follows the host platform and architecture" {
    write_mock_uname Linux x86_64
    write_mock_ldd "ldd (GNU libc) 2.39"
    write_test_yaml

    run_sync
    assert_success
    grep -q "releases/download/$(omp_pin_version)/omp-linux-x64" "$CURL_LOG"
}

@test "a Linux arm64 host gets the arm64 asset" {
    write_mock_uname Linux aarch64
    write_mock_ldd "ldd (GNU libc) 2.39"
    write_test_yaml

    run_sync
    assert_success
    grep -q "releases/download/$(omp_pin_version)/omp-linux-arm64" "$CURL_LOG"
}

# The glibc and musl builds are mutually unrunnable, so an inverted probe
# would ship a binary that cannot start on either host class.
@test "a musl host gets the musl asset" {
    write_mock_uname Linux x86_64
    write_mock_ldd "musl libc (x86_64) Version 1.2.5"
    write_test_yaml

    run_sync
    assert_success
    grep -q "releases/download/$(omp_pin_version)/omp-linux-musl-x64" "$CURL_LOG"
}

# Under Rosetta `uname -m` reports x86_64 on Apple Silicon. Trusting it would
# install the translated build on every sync from an x86 shell.
@test "a Rosetta shell still gets the arm64 asset on Apple Silicon" {
    write_mock_uname Darwin x86_64
    write_mock_sysctl 1
    write_test_yaml

    run_sync
    assert_success
    grep -q "releases/download/$(omp_pin_version)/omp-darwin-arm64" "$CURL_LOG"
}

@test "an Intel Mac gets the x64 asset" {
    write_mock_uname Darwin x86_64
    write_mock_sysctl ""
    write_test_yaml

    run_sync
    assert_success
    grep -q "releases/download/$(omp_pin_version)/omp-darwin-x64" "$CURL_LOG"
}

@test "Darwin signing failure fails convergence and does not save cache" {
    write_mock_uname Darwin x86_64
    write_mock_sysctl ""
    write_mock_codesign 1
    write_test_yaml

    run_sync
    assert_failure
    assert_output_contains "omp ad-hoc signing failed"
    [[ -s "$CODESIGN_LOG" ]]
    assert_output_not_contains "Native harness sync complete"
    assert_output_contains "cache NOT saved"
    [[ ! -f "$CACHE_FILE" ]] || [[ ! -s "$CACHE_FILE" ]]
}

@test "Linux native omp convergence never invokes codesign" {
    write_mock_uname Linux
    write_mock_codesign 1
    write_test_yaml

    run_sync
    assert_success
    [[ ! -f "$CODESIGN_LOG" ]] || [[ ! -s "$CODESIGN_LOG" ]]
}

curl_log_has_codex_download() {
    grep -Eq 'https?://[^[:space:]]*codex' "$CURL_LOG"
}

@test "Codex download check ignores local paths but detects Codex URLs" {
    printf 'curl -o %s/codex-tmp/omp https://example.com/omp\n' "$TEST_HOME" > "$CURL_LOG"
    run curl_log_has_codex_download
    [ "$status" -eq 1 ]

    printf 'curl -fsSL https://example.com/codex/install.sh\n' >> "$CURL_LOG"
    run curl_log_has_codex_download
    [ "$status" -eq 0 ]
}

@test "native harness sync never installs or self-updates mise-managed claude and codex" {
    write_test_yaml
    rm -f "$MOCK_BIN/claude" "$MOCK_BIN/codex"

    run_sync
    assert_success
    ! grep -q "claude.ai/install.sh" "$CURL_LOG"
    run curl_log_has_codex_download
    [ "$status" -eq 1 ]
    [[ ! -f "$CLAUDE_LOG" ]] || ! grep -q "update" "$CLAUDE_LOG"
    [[ ! -f "$CODEX_LOG" ]] || ! grep -q "update" "$CODEX_LOG"
}

@test "native harness sync never touches codex (mise-managed, no installer or update path here)" {
    write_test_yaml
    rm -f "$MOCK_BIN/codex"
    write_mock_curl

    local clean_path
    clean_path=$(scrub_toolchain_path | tr ':' '\n' | while IFS= read -r d; do [[ -x "$d/codex" ]] || printf '%s:' "$d"; done)
    PATH="$MOCK_BIN:${clean_path%:}" run bash "$SYNC_SCRIPT"
    assert_success

    printf 'curl -L -o %s https://example.invalid/omp\n' "$TEST_HOME/codex-download" >> "$CURL_LOG"
    run curl_log_has_codex_download
    [ "$status" -eq 1 ]
}

@test "migration: lingering brew claude-code cask and omp formula are uninstalled" {
    write_test_yaml
    # Long lists with the target at the FRONT: grep -qx matches immediately and
    # closes the pipe while the mock is still producing, so a `brew list | grep
    # -qx` pipeline SIGPIPEs the producer and — under set -o pipefail — reports
    # failure on a real match, silently skipping the uninstall. Regression guard
    # for that bug; the migration must fire regardless of list length/position.
    local formulae cask i
    formulae="omp"
    for i in $(seq 1 200); do formulae+=$'\n'"filler-formula-$i"; done
    cask="claude-code"
    for i in $(seq 1 200); do cask+=$'\n'"filler-cask-$i"; done
    write_mock_brew "$formulae" "$cask"

    run_sync
    assert_success

    grep -q "uninstall --cask claude-code" "$BREW_LOG"
    grep -q "uninstall omp" "$BREW_LOG"
}

@test "migration: no brew uninstall when neither brew copy is present" {
    write_test_yaml
    # Default mock brew reports no formulae/casks installed.

    run_sync
    assert_success

    ! grep -q "uninstall" "$BREW_LOG"
}

# --- mise + version/rev-aware installs ---

@test "sync_mise bootstraps mise via brew and converges in the same run" {
    write_test_yaml
    rm -f "$MOCK_BIN/mise"
    # Remove host mise binaries too; this test must exercise the bootstrap
    # branch even on a developer machine where mise is installed.
    local path_without_mise
    path_without_mise=$(tr ':' '\n' <<<"$PATH" | while IFS= read -r dir; do
        [[ -x "$dir/mise" ]] || printf '%s:' "$dir"
    done)
    # Homebrew co-locates yq/jq with mise, so stripping the mise dir also drops
    # them; keep them reachable via MOCK_BIN (always on PATH, never stripped).
    ln -sf "$(command -v yq)" "$MOCK_BIN/yq"
    ln -sf "$(command -v jq)" "$MOCK_BIN/jq"
    # The mocked brew places a working mise on `brew install mise`, so this test
    # exercises both the bootstrap call and the subsequent convergence call.
    rm -f "$MOCK_BIN/brew"
    cat > "$MOCK_BIN/brew" << MOCKBREW
#!/bin/bash
echo "brew \$*" >> "$BREW_LOG"
if [[ "\$1 \$2" == "install mise" ]]; then
    cat > "$MOCK_BIN/mise" << 'MOCKMISE'
#!/bin/bash
echo "mise \$* config=\${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "$MISE_LOG"
exit 0
MOCKMISE
    chmod +x "$MOCK_BIN/mise"
fi
exit 0
MOCKBREW
    chmod +x "$MOCK_BIN/brew"

    PATH="$MOCK_BIN:${path_without_mise%:}" run_sync
    assert_success
    grep -q "install mise" "$BREW_LOG"
    grep -q "mise install config=$MISE_CONFIG_FILE" "$MISE_LOG"
}

@test "sync_mise skips the brew bootstrap when mise is already on PATH" {
    write_test_yaml

    run_sync
    assert_success

    ! grep -q "install mise" "$BREW_LOG"
    grep -q "mise install config=$MISE_CONFIG_FILE" "$MISE_LOG"
}

# mise mock that appends a pin to the live config on `upgrade --bump`, the file
# mise really rewrites (proximity precedence), so a test can prove sync mirrors
# the bump back into the tracked manifest.
write_mock_mise_bumping_live() {
    local live="$1"
    rm -f "$MOCK_BIN/mise"
    cat > "$MOCK_BIN/mise" << MOCKMISE
#!/bin/bash
echo "mise \$* config=\${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "\$MISE_LOG"
if [[ "\$*" == *"upgrade --bump"* ]]; then
    printf '"aqua:example/tool" = "2.0.0"\n' >> "$live"
fi
exit 0
MOCKMISE
    chmod +x "$MOCK_BIN/mise"
}

@test "UPGRADE_MODE bumps the live mise config and mirrors it into the tracked manifest" {
    write_test_yaml
    local live="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    mkdir -p "$(dirname "$live")"
    cp "$MISE_CONFIG_FILE" "$live"
    write_mock_mise_bumping_live "$live"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    grep -q "mise install config=$MISE_CONFIG_FILE" "$MISE_LOG"
    # The bump runs against the live file alone: no MISE_GLOBAL_CONFIG_FILE.
    grep -q "mise -C $HOME upgrade --bump --yes --exclude aqua:codeberg.org/mergiraf/mergiraf --exclude aqua:mikefarah/yq config=unset" "$MISE_LOG"
    grep -q 'aqua:example/tool' "$MISE_CONFIG_FILE"
    cmp -s "$live" "$MISE_CONFIG_FILE"
    [[ "$output" == *"mise pins bumped in $MISE_CONFIG_FILE"* ]]
    grep -qxF "$(git hash-object -- "$MISE_CONFIG_FILE")" "$DOTFILES_STATE_DIR/mise-pin-own-bumps"
}

@test "UPGRADE_MODE skips the mise bump when the live config differs from the manifest" {
    write_test_yaml
    local live="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    mkdir -p "$(dirname "$live")"
    printf '[tools]\nnode = "stale"\n' > "$live"
    write_mock_mise_bumping_live "$live"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    ! grep -q "upgrade --bump" "$MISE_LOG"
    [[ "$output" == *"skipping mise upgrade --bump"* ]]
    [[ "$(cat "$MISE_CONFIG_FILE")" == "[tools]" ]]
}

# A real git remote and a tracked manifest. Only gh is mocked, to capture pr create.
# The origin URL looks like GitHub so the repo parses; insteadOf maps it to the bare repo.
PIN_BUMP_URL="https://github.com/example/dotfiles.git"

point_origin_at() {
    local work="$TEST_HOME/work" base
    while IFS= read -r base; do
        git -C "$work" config --unset-all "$base"
    done < <(git -C "$work" config --name-only --get-regexp '^url\..*\.insteadof$')
    git -C "$work" config "url.$1.insteadOf" "$PIN_BUMP_URL"
}

setup_pin_bump_repo() {
    local origin="$TEST_HOME/origin.git" work="$TEST_HOME/work"
    git init -q --bare -b main "$origin"
    git init -q -b main "$work"
    git -C "$work" config user.name "Test"
    git -C "$work" config user.email "test@example.com"
    printf '[tools]\n' > "$work/mise-config.toml"
    git -C "$work" add mise-config.toml
    git -C "$work" commit -qm "init"
    git -C "$work" remote add origin "$PIN_BUMP_URL"
    point_origin_at "$origin"
    git -C "$work" push -q -u origin main
    export MISE_CONFIG_FILE="$work/mise-config.toml"
}

# gh mock with state: `pr list` answers with a tab-separated PR row once
# `pr create` ran. The row carries the pin branch head on origin, so it is a
# same-repo PR at our commit. GH_FORK_PR=1 adds a fork PR row and
# GH_LIST_SHA overrides the same-repo head.
# GH_CREATE_FAIL=1 makes `pr create` fail; GH_MERGE_FAIL=1 makes `pr merge` fail.
write_mock_gh_pr() {
    rm -f "$MOCK_BIN/gh"
    cat > "$MOCK_BIN/gh" << MOCKGH
#!/bin/bash
state="\$TEST_HOME/gh-pr-exists"
if [[ "\$1 \$2" == "pr list" ]]; then
    echo "gh \$*" >> "\$GH_LOG"
    [[ "\${GH_FORK_PR:-}" == "1" ]] && printf '%s\t%s\t%s\n' "https://github.com/example/dotfiles/pull/9" true "deadbeef"
    if [[ -f "\$state" ]]; then
        head="\${GH_LIST_SHA:-\$(git -C "\$TEST_HOME/origin.git" rev-parse refs/heads/chore/mise-pins)}"
        printf '%s\t%s\t%s\n' "https://github.com/example/dotfiles/pull/1" false "\$head"
    fi
    exit 0
fi
if [[ "\$1 \$2" == "pr create" ]]; then
    echo "gh \$*" >> "\$GH_LOG"
    [[ "\${GH_CREATE_FAIL:-}" == "1" ]] && exit 1
    touch "\$state"
    echo "https://github.com/example/dotfiles/pull/1"
fi
if [[ "\$1 \$2" == "pr merge" ]]; then
    echo "gh \$*" >> "\$GH_LOG"
    [[ "\${GH_MERGE_FAIL:-}" == "1" ]] && exit 1
fi
exit 0
MOCKGH
    chmod +x "$MOCK_BIN/gh"
}

# Tracked manifest, live copy, bumping mise, and stateful gh in one step.
prepare_pin_bump() {
    write_test_yaml
    setup_pin_bump_repo
    PIN_LIVE="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    mkdir -p "$(dirname "$PIN_LIVE")"
    cp "$MISE_CONFIG_FILE" "$PIN_LIVE"
    write_mock_mise_bumping_live "$PIN_LIVE"
    write_mock_gh_pr
}

pin_branches() {
    git -C "$TEST_HOME/origin.git" for-each-ref --format='%(refname:short)' 'refs/heads/chore/*'
}

@test "UPGRADE_MODE pushes the mise pin bump to the fixed PR branch off origin/main" {
    prepare_pin_bump
    local origin="$TEST_HOME/origin.git" work="$TEST_HOME/work" branch="chore/mise-pins"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    [[ "$(pin_branches)" == "$branch" ]]
    [[ "$(git -C "$origin" show "$branch:mise-config.toml")" == *'aqua:example/tool'* ]]
    [[ "$(git -C "$origin" diff --name-only main "$branch")" == "mise-config.toml" ]]
    [[ "$(git -C "$origin" rev-parse "$branch^")" == "$(git -C "$origin" rev-parse main)" ]]
    grep -q -- "--repo example/dotfiles --base main --head $branch" "$GH_LOG"
    [[ "$output" == *"mise pin bump PR: https://github.com/example/dotfiles/pull/1"* ]]
    [[ "$output" == *"stays modified until the PR merges"* ]]
    grep -qx "gh pr merge https://github.com/example/dotfiles/pull/1 --auto --squash --match-head-commit $(git -C "$origin" rev-parse "$branch")" "$GH_LOG"
    [[ "$output" == *"auto-merge enabled"* ]]
    # The checkout stays on main and keeps the bumped manifest.
    [[ "$(git -C "$work" branch --show-current)" == "main" ]]
    grep -q 'aqua:example/tool' "$MISE_CONFIG_FILE"
    # The state file records the pushed blob, so a later settle knows it.
    grep -qxF "$(git -C "$origin" rev-parse "$branch:mise-config.toml")" "$DOTFILES_STATE_DIR/mise-pin-own-bumps"
}

@test "a second pin bump reuses the fixed branch and the open PR" {
    prepare_pin_bump
    local origin="$TEST_HOME/origin.git" up="$TEST_HOME/up" work="$TEST_HOME/work"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    # Reset to the unbumped state, as if main moved on and pins went stale again.
    git clone -q "$origin" "$up"
    printf 'later\n' > "$up/later.txt"
    git -C "$up" add later.txt
    git -C "$up" -c user.name=T -c user.email=t@example.com commit -qm later
    git -C "$up" push -q origin main
    git -C "$work" checkout -q -- mise-config.toml
    cp "$MISE_CONFIG_FILE" "$PIN_LIVE"
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    [[ "$(pin_branches)" == "chore/mise-pins" ]]
    [[ "$(grep -c 'pr create' "$GH_LOG")" == "1" ]]
    [[ "$output" == *"mise pin bump PR updated: https://github.com/example/dotfiles/pull/1"* ]]
    [[ "$(grep -c 'pr merge .* --auto --squash' "$GH_LOG")" == "2" ]]
}

@test "a second identical pin bump on an unchanged main pushes nothing" {
    prepare_pin_bump
    local origin="$TEST_HOME/origin.git" work="$TEST_HOME/work" branch="chore/mise-pins"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    local published
    published="$(git -C "$origin" rev-parse "$branch")"

    # Another machine bumps the same main to the same versions.
    git -C "$work" checkout -q -- mise-config.toml
    cp "$MISE_CONFIG_FILE" "$PIN_LIVE"
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    [[ "$output" == *"already holds this bump — nothing to push"* ]]
    [[ "$(git -C "$origin" rev-parse "$branch")" == "$published" ]]
    [[ "$(grep -c 'pr merge .* --auto --squash' "$GH_LOG")" == "1" ]]
}

@test "a pin bump on top of the open PR's bump still publishes" {
    prepare_pin_bump
    local origin="$TEST_HOME/origin.git" work="$TEST_HOME/work" branch="chore/mise-pins"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    # The PR is still open: the manifest stays dirty with the first bump, and
    # the live file matches it. The mock appends one more pin on each bump.
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" != *"not published"* ]]
    [[ "$(git -C "$origin" show "$branch:mise-config.toml" | grep -c 'aqua:example/tool')" == "2" ]]
    [[ "$(git -C "$origin" diff --name-only main "$branch")" == "mise-config.toml" ]]
    [[ "$(git -C "$origin" rev-parse "$branch^")" == "$(git -C "$origin" rev-parse main)" ]]
    [[ "$(grep -c 'pr create' "$GH_LOG")" == "1" ]]
    cmp -s <(git -C "$origin" show "$branch:mise-config.toml") "$work/mise-config.toml"
}

@test "a local edit on top of the open PR's bump is not published" {
    prepare_pin_bump
    local origin="$TEST_HOME/origin.git" branch="chore/mise-pins"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    local published
    published="$(git -C "$origin" rev-parse "$branch")"

    printf '# local only\n' >> "$MISE_CONFIG_FILE"
    cp "$MISE_CONFIG_FILE" "$PIN_LIVE"
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"differs from origin/main and a current $branch"* ]]
    [[ "$(git -C "$origin" rev-parse "$branch")" == "$published" ]]
}

@test "a pin branch that origin/main moved past is not rebuilt over the upstream manifest" {
    prepare_pin_bump
    local origin="$TEST_HOME/origin.git" up="$TEST_HOME/up" branch="chore/mise-pins"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    local published
    published="$(git -C "$origin" rev-parse "$branch")"

    # Renovate lands a manifest edit on main while the pin PR is still open.
    git clone -q "$origin" "$up"
    printf '[tools]\n"aqua:example/upstream" = "9.0.0"\n' > "$up/mise-config.toml"
    git -C "$up" -c user.name=T -c user.email=t@example.com commit -qam upstream
    git -C "$up" push -q origin main

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"pin bump kept locally, not published"* ]]
    [[ "$(git -C "$origin" rev-parse "$branch")" == "$published" ]]
}

@test "UPGRADE_MODE keeps the PR and warns when gh cannot enable auto-merge" {
    prepare_pin_bump

    GH_MERGE_FAIL=1 UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"gh pr merge --auto failed"* ]]
    [[ "$output" == *"mise pin bump PR: https://github.com/example/dotfiles/pull/1"* ]]
    [[ "$(pin_branches)" == "chore/mise-pins" ]]
}

@test "a cross-repo PR from a same-named branch neither blocks PR creation nor gets merged" {
    prepare_pin_bump

    GH_FORK_PR=1 UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$(grep -c 'pr create' "$GH_LOG")" == "1" ]]
    [[ "$output" == *"mise pin bump PR: https://github.com/example/dotfiles/pull/1"* ]]
    grep -q 'pr merge https://github.com/example/dotfiles/pull/1 ' "$GH_LOG"
    ! grep -q 'pull/9' "$GH_LOG"
}

@test "a same-repo PR whose head is not the pushed commit is not auto-merged" {
    prepare_pin_bump
    touch "$TEST_HOME/gh-pr-exists"

    GH_LIST_SHA=0000000000000000000000000000000000000000 UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"PR from this repo is not at"* ]]
    ! grep -q 'pr merge' "$GH_LOG"
}

@test "UPGRADE_MODE does not publish a manifest that differs from origin/main" {
    prepare_pin_bump
    local work="$TEST_HOME/work"
    printf '# local only\n' >> "$MISE_CONFIG_FILE"
    cp "$MISE_CONFIG_FILE" "$PIN_LIVE"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"differs from origin/main"* ]]
    [[ -z "$(pin_branches)" ]]
    ! grep -qs 'pr create' "$GH_LOG"
    # The local bump stays.
    grep -q 'aqua:example/tool' "$work/mise-config.toml"
}

@test "UPGRADE_MODE warns and publishes nothing when the manifest is untracked" {
    prepare_pin_bump
    git -C "$TEST_HOME/work" rm --cached -q mise-config.toml

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"not a tracked file in a git repo"* ]]
    [[ -z "$(pin_branches)" ]]
    ! grep -qs 'pr create' "$GH_LOG"
}

@test "UPGRADE_MODE warns and publishes nothing when the fetch fails" {
    prepare_pin_bump
    point_origin_at "$TEST_HOME/no-such-remote.git"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"fetch of origin/main failed"* ]]
    [[ -z "$(pin_branches)" ]]
    ! grep -qs 'pr create' "$GH_LOG"
}

@test "UPGRADE_MODE warns and creates no PR when the push fails" {
    prepare_pin_bump
    git -C "$TEST_HOME/work" config remote.origin.pushurl "$TEST_HOME/no-such-remote.git"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"pin bump commit or push failed"* ]]
    [[ -z "$(pin_branches)" ]]
    ! grep -qs 'pr create' "$GH_LOG"
}

@test "UPGRADE_MODE pushes the branch and warns when gh is missing" {
    prepare_pin_bump
    rm -f "$MOCK_BIN/gh"
    # Rebuild PATH without gh: dirs that hold gh become symlink farms minus gh.
    local d f n=0 clean=""
    while IFS= read -r d; do
        if [[ -x "$d/gh" ]]; then
            n=$((n + 1))
            mkdir -p "$TEST_HOME/nogh$n"
            for f in "$d"/*; do
                [[ "${f##*/}" == "gh" ]] || ln -sf "$f" "$TEST_HOME/nogh$n/${f##*/}"
            done
            d="$TEST_HOME/nogh$n"
        fi
        clean="$clean$d:"
    done < <(printf '%s\n' "$PATH" | tr ':' '\n')

    PATH="${clean%:}" UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"gh not found"* ]]
    [[ "$(pin_branches)" == "chore/mise-pins" ]]
}

@test "UPGRADE_MODE keeps the pushed branch and warns when gh pr create fails" {
    prepare_pin_bump

    GH_CREATE_FAIL=1 UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ "$output" == *"gh pr create failed"* ]]
    [[ "$(pin_branches)" == "chore/mise-pins" ]]
    grep -q 'pr create' "$GH_LOG"
}

@test "UPGRADE_MODE pushes no branch when mise leaves the pins unchanged" {
    write_test_yaml
    setup_pin_bump_repo
    local live="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    mkdir -p "$(dirname "$live")"
    cp "$MISE_CONFIG_FILE" "$live"
    write_mock_gh_pr

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    [[ -z "$(git -C "$TEST_HOME/origin.git" for-each-ref 'refs/heads/chore/*')" ]]
    ! grep -qs 'pr create' "$GH_LOG"
}

@test "non-upgrade sync never bumps mise pins" {
    write_test_yaml
    local live="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    mkdir -p "$(dirname "$live")"
    cp "$MISE_CONFIG_FILE" "$live"
    write_mock_mise_bumping_live "$live"

    run_sync
    assert_success
    ! grep -q "upgrade --bump" "$MISE_LOG"
    [[ "$(cat "$MISE_CONFIG_FILE")" == "[tools]" ]]
}

@test "a direct run mirrors the mise bump into the repo manifest, not the live file onto itself" {
    write_test_yaml
    # No MISE_CONFIG_FILE: sync.sh defaults it to the live file, which
    # mise_config_path then selects. The tracked copy is the bootstrap path.
    local live="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    mkdir -p "$(dirname "$live")"
    printf '[tools]\n' > "$live"
    export MISE_BOOTSTRAP_CONFIG_FILE="$TEST_HOME/tracked-config.toml"
    printf '[tools]\n' > "$MISE_BOOTSTRAP_CONFIG_FILE"
    write_mock_mise_bumping_live "$live"

    UPGRADE_MODE=true run env -u MISE_CONFIG_FILE bash "$SYNC_SCRIPT"
    assert_success
    grep -q "mise install config=$live" "$MISE_LOG"
    grep -q "mise -C $HOME upgrade --bump --yes --exclude aqua:codeberg.org/mergiraf/mergiraf --exclude aqua:mikefarah/yq config=unset" "$MISE_LOG"
    grep -q 'aqua:example/tool' "$MISE_BOOTSTRAP_CONFIG_FILE"
    cmp -s "$live" "$MISE_BOOTSTRAP_CONFIG_FILE"
    [[ "$output" == *"mise pins bumped in $MISE_BOOTSTRAP_CONFIG_FILE"* ]]
}

@test "a pinned cargo package installs at its exact version, unconditionally" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - cargo-update: { source: cargo, version: "1.2.3" }
YAML
    run_sync
    assert_success

    grep -q -- "--version 1.2.3 cargo-update" "$CARGO_LOG"
}

@test "a pinned npm package installs at its exact version, unconditionally" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - markdownlint-cli2: { source: npm, version: "1.2.3" }
YAML
    run_sync
    assert_success

    grep -q "install -g markdownlint-cli2@1.2.3" "$NPM_LOG"
}

@test "a pinned uv package installs at its exact version, unconditionally" {
    write_mock_uv
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - ruff: { source: uv, version: "1.2.3" }
YAML
    run_sync
    assert_success

    grep -q "tool install ruff==1.2.3" "$UV_LOG"
}

@test "UPGRADE_MODE upgrades only the intentionally unpinned uv channel" {
    write_mock_uv
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - ruff: { source: uv, version: "1.2.3" }
  - milknado: { source: uv, pkg: "git+https://github.com/paulnsorensen/milknado@main" }
YAML

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    grep -q "tool upgrade milknado" "$UV_LOG"
    ! grep -q "tool upgrade.*ruff" "$UV_LOG"
    ! grep -q "tool upgrade --all" "$UV_LOG"
}

@test "non-upgrade sync never runs the uv floating upgrade path" {
    write_mock_uv
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - ruff: { source: uv, version: "1.2.3" }
  - milknado: { source: uv, pkg: "git+https://github.com/paulnsorensen/milknado@main" }
YAML

    run_sync
    assert_success
    ! grep -q "tool upgrade" "$UV_LOG"
}

@test "a float: true uv tool upgrades on every plain sync" {
    rm -f "$MOCK_BIN/uv"
    cat > "$MOCK_BIN/uv" << 'MOCKUV'
#!/usr/bin/env bash
echo "uv $*" >> "$UV_LOG"
if [[ "$1" == "tool" && "$2" == "list" ]]; then
    echo "milknado v0.2.1"
fi
MOCKUV
    chmod +x "$MOCK_BIN/uv"
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - milknado: { source: uv, pkg: "git+https://github.com/paulnsorensen/milknado@main", float: true }
YAML

    run_sync
    assert_success
    grep -q "tool upgrade milknado" "$UV_LOG"
    ! grep -q "tool install" "$UV_LOG"
}

@test "float: true on a pinned uv entry fails loud" {
    write_mock_uv
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - ruff: { source: uv, version: "1.2.3", float: true }
YAML

    run bash "$SYNC_SCRIPT"
    [[ $status -ne 0 ]]
    ! grep -q "tool install" "$UV_LOG"
}

@test "a pinned gh-extension installs at its exact tag via --pin, unconditionally" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - gh-stack: { source: gh-extension, pkg: "github/gh-stack", version: "1.2.3" }
YAML
    run_sync
    assert_success

    grep -q -- "extension install github/gh-stack --pin 1.2.3 --force" "$GH_LOG"
}

@test "UPGRADE_MODE reconverges a pinned cargo package without floating an unpinned sibling" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - cargo-update: { source: cargo, version: "1.2.3" }
  - cargo-audit: { source: cargo }
YAML
    rm -f "$MOCK_BIN/cargo"
    cat > "$MOCK_BIN/cargo" << 'MOCKCARGO'
#!/bin/bash
echo "cargo $*" >> "$CARGO_LOG"
if [[ "$1 $2" == "install --list" ]]; then
    echo "cargo-audit v0.1.0:"
fi
exit 0
MOCKCARGO
    chmod +x "$MOCK_BIN/cargo"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success

    grep -q -- "--version 1.2.3 cargo-update" "$CARGO_LOG"
    ! grep -q "cargo install cargo-audit" "$CARGO_LOG"
    ! grep -q "cargo install-update" "$CARGO_LOG"
}

@test "migrate_harness_off_native removes a stale mise-migrated harness binary from ~/.local/bin" {
    write_test_yaml
    mkdir -p "$TEST_HOME/.local/bin"
    touch "$TEST_HOME/.local/bin/claude"

    run_sync
    assert_success

    [[ ! -e "$TEST_HOME/.local/bin/claude" ]]
}

@test "migrate_harness_off_native keeps a marked host launcher symlink" {
    write_test_yaml
    mkdir -p "$TEST_HOME/.local/bin" "$TEST_HOME/launchers"
    printf '#!/bin/sh\n# dotfiles: keep-harness-launcher\nexec true\n' > "$TEST_HOME/launchers/codex-contain.sh"
    chmod +x "$TEST_HOME/launchers/codex-contain.sh"
    ln -s "$TEST_HOME/launchers/codex-contain.sh" "$TEST_HOME/.local/bin/codex"
    touch "$TEST_HOME/.local/bin/claude"

    run_sync
    assert_success
    assert_output_contains "Keeping codex launcher"
    assert_output_contains "Removing native claude binary"

    [[ -L "$TEST_HOME/.local/bin/codex" ]]
    [[ ! -e "$TEST_HOME/.local/bin/claude" ]]
}

@test "migrate_harness_off_native ignores a marker cut off at the 4 KiB header limit" {
    write_test_yaml
    mkdir -p "$TEST_HOME/.local/bin"
    local marker='# dotfiles: keep-harness-launcher'
    # The marker ends exactly at byte 4096, but its line continues past it.
    {
        printf '%*s\n' $((4096 - ${#marker} - 1)) '' | tr ' ' a
        printf '%sx\n' "$marker"
    } > "$TEST_HOME/.local/bin/codex"

    run_sync
    assert_success
    assert_output_contains "Removing native codex binary"

    [[ ! -e "$TEST_HOME/.local/bin/codex" ]]
}

@test "retired harness cleanup removes brew, mise, and native installs" {
    write_test_yaml
    write_mock_brew $'crush'
    rm -f "$MOCK_BIN/mise"
    cat > "$MOCK_BIN/mise" << 'MOCKMISE'
#!/bin/bash
echo "mise $* config=${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "$MISE_LOG"
if [[ "$1" == ls && "$2" == --installed ]]; then
    printf 'aqua:charmbracelet/crush 0.1.0\naqua:anomalyco/opencode 1.0.0\nnpm:@opencode/cli 2.0.0\n'
fi
MOCKMISE
    chmod +x "$MOCK_BIN/mise"
    mkdir -p "$TEST_HOME/.local/bin"
    touch "$TEST_HOME/.local/bin/crush"

    run_sync
    assert_success

    grep -qx "brew uninstall crush" "$BREW_LOG"
    grep -q "^mise uninstall --yes --all aqua:charmbracelet/crush config=" "$MISE_LOG"
    # OpenCode v2 moved from the aqua backend to npm:@opencode/cli; the old aqua install is retired.
    grep -q "^mise uninstall --yes --all aqua:anomalyco/opencode config=" "$MISE_LOG"
    [[ ! -e "$TEST_HOME/.local/bin/crush" ]]
}

@test "opencode migrates off brew and native installs onto the mise pin" {
    write_test_yaml
    write_mock_brew $'opencode'
    mkdir -p "$TEST_HOME/.local/bin"
    touch "$TEST_HOME/.local/bin/opencode"

    run_sync
    assert_success
    assert_output_contains "Removing Homebrew opencode (now native-managed)"

    grep -qx "brew uninstall opencode" "$BREW_LOG"
    run grep -q "uninstall.*npm:@opencode/cli" "$MISE_LOG"
    assert_failure
    [[ ! -e "$TEST_HOME/.local/bin/opencode" ]]
}

@test "UPGRADE_MODE reuses declarations and upgrades only outdated formulae in install order" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - curl
  - owner/tap/short-tool: { source: brew }
  - owner/tap/full-tool: { source: brew }
  - owner/tap/similar: { source: brew }
  - pyenv: { source: brew, dev: true }
  - docker-desktop: { source: cask, platform: mac }
YAML
    write_mock_brew "" "" "" "" "" $'pyenv\nowner/tap/full-tool\nreplacement\nshort-tool\nsimilar-extra\ncurl\ndocker-desktop'
    mv "$MOCK_BIN/brew" "$MOCK_BIN/brew-fixture"
    cat > "$MOCK_BIN/brew" << 'MOCKBREW'
#!/bin/bash
if [[ "$1" == update ]]; then
    printf 'packages:\n  - replacement\n' > "$PACKAGES_FILE"
fi
exec "$0-fixture" "$@"
MOCKBREW
    chmod +x "$MOCK_BIN/brew"

    DOTFILES_DEV=true UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    grep -qxF 'brew install owner/tap/short-tool' "$BREW_LOG"
    grep -qxF 'brew install pyenv' "$BREW_LOG"
    run grep '^brew upgrade --formula' "$BREW_LOG"
    assert_success
    [[ "$output" == 'brew upgrade --formula curl owner/tap/short-tool owner/tap/full-tool pyenv' ]]
}

@test "UPGRADE_MODE excludes dev formulae without DOTFILES_DEV and skips an empty outdated list" {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - curl
  - pyenv: { source: brew, dev: true }
YAML
    write_mock_brew "" "" "" "" "" $'pyenv\ncurl'
    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    run grep '^brew upgrade --formula' "$BREW_LOG"
    assert_success
    [[ "$output" == 'brew upgrade --formula curl' ]]

    : > "$BREW_LOG"
    write_mock_brew
    FORCE_PACKAGES=true UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    grep -qxF 'brew outdated --formula --quiet' "$BREW_LOG"
    run grep '^brew upgrade --formula' "$BREW_LOG"
    [[ "$status" -eq 1 ]]
}

@test "UPGRADE_MODE warns when brew formula outdated query fails" {
    write_test_yaml
    rm -f "$MOCK_BIN/brew"
    cat > "$MOCK_BIN/brew" << 'MOCKBREW'
#!/bin/bash
echo "brew $*" >> "$BREW_LOG"
case "$1" in
    outdated) [[ "$2" == "--formula" ]] && exit 1 ;;
    list|tap) : ;;
esac
exit 0
MOCKBREW
    chmod +x "$MOCK_BIN/brew"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    assert_output_contains 'brew outdated --formula failed; skipping formula upgrade'
    run grep -q '^brew upgrade --formula' "$BREW_LOG"
    [[ "$status" -eq 1 ]]
}

@test "retired harness cleanup skips similarly named backends without touching npm OpenCode" {
    write_test_yaml
    rm -f "$MOCK_BIN/mise"
    cat > "$MOCK_BIN/mise" << 'MOCKMISE'
#!/bin/bash
echo "mise $* config=${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "$MISE_LOG"
if [[ "$1" == ls && "$2" == --installed ]]; then
    printf '%s\n' 'npm:@opencode/cli 2.0.0' \
        'aqua:charmbracelet/crush-extra 0.1.0' 'aqua:anomalyco/opencode-helper 1.0.0'
fi
MOCKMISE
    chmod +x "$MOCK_BIN/mise"

    run_sync
    assert_success
    grep -q '^mise ls --installed ' "$MISE_LOG"
    run grep -q '^mise uninstall ' "$MISE_LOG"
    [[ "$status" -eq 1 ]]
}

@test "mise bump excludes only manually managed and bootstrap-coupled Aqua pins" {
    write_test_yaml
    local live="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    mkdir -p "$(dirname "$live")"
    cp "$MISE_CONFIG_FILE" "$live"
    write_mock_mise_bumping_live "$live"

    UPGRADE_MODE=true run bash "$SYNC_SCRIPT"
    assert_success
    grep -q -- 'upgrade --bump --yes --exclude aqua:codeberg.org/mergiraf/mergiraf --exclude aqua:mikefarah/yq' "$MISE_LOG"
    grep -q 'aqua:example/tool' "$MISE_CONFIG_FILE"
}

@test "manifest has no retired desktop app cask" {
    local names name
    names=$(yq -r '.packages[] | select(kind == "map") | to_entries[0] | .key' "$REAL_DOTFILES_DIR/packages/packages.yaml")
    [[ -n "$names" ]]
    for name in cursor cursor-cli grok-build-app emdash; do
        if grep -qxF "$name" <<< "$names"; then
            echo "retired cask remains in packages.yaml: $name" >&2
            return 1
        fi
    done
}

@test "retired harness cleanup reports mise inspection failures" {
    write_test_yaml
    rm -f "$MOCK_BIN/mise"
    cat > "$MOCK_BIN/mise" << 'MOCKMISE'
#!/bin/bash
echo "mise $* config=${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "$MISE_LOG"
if [[ "$1" == ls && "$2" == --installed ]]; then exit 1; fi
exit 0
MOCKMISE
    chmod +x "$MOCK_BIN/mise"

    run_sync
    assert_failure
    assert_output_contains 'failed to inspect the retired mise package aqua:charmbracelet/crush'
    assert_output_contains 'failed to inspect the retired mise package aqua:anomalyco/opencode'
    run grep -q '^mise uninstall ' "$MISE_LOG"
    [[ "$status" -eq 1 ]]
}

@test "retired harness cleanup reports real uninstall failures" {
    write_test_yaml
    rm -f "$MOCK_BIN/mise"
    cat > "$MOCK_BIN/mise" << 'MOCKMISE'
#!/bin/bash
echo "mise $* config=${MISE_GLOBAL_CONFIG_FILE:-unset}" >> "$MISE_LOG"
if [[ "$1" == ls && "$2" == --installed ]]; then
    printf 'aqua:charmbracelet/crush 0.1.0\n'
fi
if [[ "$1" == uninstall ]]; then exit 1; fi
exit 0
MOCKMISE
    chmod +x "$MOCK_BIN/mise"

    run_sync
    assert_failure
    assert_output_contains 'failed to uninstall the retired mise package aqua:charmbracelet/crush'
    grep -q '^mise uninstall --yes --all aqua:charmbracelet/crush ' "$MISE_LOG"
    run grep -q '^mise uninstall --yes --all aqua:anomalyco/opencode ' "$MISE_LOG"
    [[ "$status" -eq 1 ]]
}
