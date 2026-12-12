#!/usr/bin/env bats
# Unit tests for packages/bootstrap-linux.sh
#
# Sources the script (main is guarded behind BASH_SOURCE==$0) and exercises the
# registry derivation and bootstrap handoff. Network/sudo paths are mocked; the
# reused helpers live in packages/lib-linux-bootstrap.sh and are covered below.

load test_helper

BOOTSTRAP="$REAL_DOTFILES_DIR/packages/bootstrap-linux.sh"

setup() {
    setup_test_env
    export PACKAGES_FILE="$TEST_HOME/packages.yaml"
    export MOCK_BIN="$TEST_HOME/bin"
    mkdir -p "$MOCK_BIN"
    # shellcheck disable=SC1090
    source "$BOOTSTRAP"
}

teardown() {
    teardown_test_env
}

write_test_yaml() {
    cat > "$PACKAGES_FILE" << 'YAML'
packages:
  - some/tap-repo: { source: tap }
  - jq
  - taf2/tap/mdvi
  - fd: { apt: fd-find }
  - xclip: { platform: linux }
  - mas: { platform: mac }
  - docker: { source: cask, platform: mac }
  - cargo-llvm-cov: { source: cargo }
  - markdownlint-cli2: { source: npm }
  - ralphify: { source: uv }
  - gh-stack: { source: gh-extension, pkg: github/gh-stack }
  - pyenv: { dev: true }
YAML
}

@test "get_bootstrap_brew_pkgs returns brew formulae by their key" {
    write_test_yaml
    run get_bootstrap_brew_pkgs
    assert_success
    assert_output_contains "jq"
    assert_output_contains "fd"            # uses .key, NOT the apt 'fd-find' name
    assert_output_contains "taf2/tap/mdvi" # bare scalar with a tap-qualified name
    assert_output_contains "xclip"         # linux-only brew formula is included
}

@test "get_bootstrap_brew_pkgs excludes cask/tap/cargo/npm/uv/gh-extension/dev/mac" {
    write_test_yaml
    run get_bootstrap_brew_pkgs
    assert_success
    assert_output_not_contains "fd-find"          # apt name must not leak
    assert_output_not_contains "mas"              # mac-only
    assert_output_not_contains "docker"           # cask + mac-only
    assert_output_not_contains "some/tap-repo"    # tap
    assert_output_not_contains "cargo-llvm-cov"   # cargo
    assert_output_not_contains "markdownlint-cli2" # npm
    assert_output_not_contains "ralphify"         # uv
    assert_output_not_contains "gh-stack"         # gh-extension
    assert_output_not_contains "pyenv"            # dev-gated
}

@test "get_bootstrap_taps returns only tap sources" {
    write_test_yaml
    run get_bootstrap_taps
    assert_success
    assert_output_contains "some/tap-repo"
    assert_output_not_contains "jq"
    assert_output_not_contains "docker"
}

@test "bootstrap_brew is a no-op when brew is already on PATH" {
    printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN/brew"
    chmod +x "$MOCK_BIN/brew"
    PATH="$MOCK_BIN:$PATH" run bootstrap_brew
    assert_success
    assert_output_contains "already installed"
}


@test "real packages.yaml: bootstrap brew list excludes mac-only and non-brew sources" {
    export PACKAGES_FILE="$REAL_DOTFILES_DIR/packages/packages.yaml"
    run get_bootstrap_brew_pkgs
    assert_success
    # The brew remainder stays; mise-owned tools must not return.
    assert_output_contains "tree"
    assert_output_contains "htop"
    assert_output_not_contains "ripgrep"
    assert_output_not_contains "node"
}

# Stub bootstrap externals and yq so main reaches install_brew_packages and
# the manifest-convergence handoff.
stub_main_env() {
    export PLATFORM="Linux"
    cat > "$MOCK_BIN/yq" << 'EOF'
#!/bin/bash
case "$1" in
    --version) echo "yq (https://github.com/mikefarah/yq/) version v4.44.1" ;;
    *) echo jq ;;
esac
EOF
    chmod +x "$MOCK_BIN/yq"
    # Capture the sync.sh handoff and keep host-installed provider CLIs out of
    # command discovery. Individual table rows add only the provider CLI they
    # intend to expose.
    cat > "$MOCK_BIN/bash" << EOF
#!/bin/bash
printf 'handoff force=%s bitwarden_disabled=%s script=%s\n' \
    "\${FORCE_PACKAGES:-unset}" "\${BITWARDEN_DISABLED:-unset}" "\$1" > "$TEST_HOME/handoff.log"
EOF
    chmod +x "$MOCK_BIN/bash"
    # apt/sudo toolchain step is out of scope for these unit tests.
    bootstrap_brew_deps_linux() { :; }
    # Some hosts (cloud devbox images) ship /usr/bin/op, so mirror the system
    # bin dirs as symlinks without the provider CLIs instead of using them raw.
    # BATS_FILE_TMPDIR outlives teardown's TEST_HOME removal, so bats' own
    # cleanup still resolves rm through this PATH.
    # bats --jobs runs the tests in this file in parallel, and they share
    # BATS_FILE_TMPDIR. Fill a private staging dir, then publish it with one
    # atomic symlink. A test never sees a half-filled dir without rm or cat.
    local sys_bin="$BATS_FILE_TMPDIR/sysbin"
    if [[ ! -e "$sys_bin" ]]; then
        local staging
        staging=$(mktemp -d "$BATS_FILE_TMPDIR/sysbin.XXXXXX")
        ln -s /usr/bin/* /bin/* "$staging"/ 2>/dev/null || true
        rm -f "$staging/op" "$staging/bws"
        ln -sn "$staging" "$sys_bin" 2>/dev/null || rm -rf "$staging"
    fi
    export PATH="$MOCK_BIN:$sys_bin"
}

@test "main hands off to sync.sh with FORCE_PACKAGES=true" {
    write_test_yaml
    printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN/brew"
    chmod +x "$MOCK_BIN/brew"
    stub_main_env
    run main
    assert_success
    run cat "$TEST_HOME/handoff.log"
    assert_output_contains "force=true"
    assert_output_contains "sync.sh"
}

@test "main hands provider policy through to package sync" {
    write_test_yaml
    printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN/brew"
    chmod +x "$MOCK_BIN/brew"

    local row provider op_state expected_status expected_disabled
    local cases=(
        'onepassword|without-op|0|true'
        'bitwarden|without-op|0|false'
        'auto|with-op|0|true'
        'auto|without-op|0|false'
        'invalid|without-op|2|'
    )
    for row in "${cases[@]}"; do
        IFS='|' read -r provider op_state expected_status expected_disabled <<< "$row"
        rm -f "$MOCK_BIN/op" "$MOCK_BIN/bws" "$TEST_HOME/handoff.log"
        if [[ "$op_state" == with-op ]]; then
            printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN/op"
            chmod +x "$MOCK_BIN/op"
        fi
        unset BITWARDEN_DISABLED
        export DOTFILES_VAULT_PROVIDER="$provider"
        stub_main_env

        [[ -z "$(command -v bws)" ]]
        if [[ "$op_state" == with-op ]]; then
            [[ "$(command -v op)" == "$MOCK_BIN/op" ]]
        else
            [[ -z "$(command -v op)" ]]
        fi

        run main

        [[ "$status" -eq "$expected_status" ]]
        if [[ "$expected_status" -eq 0 ]]; then
            run cat "$TEST_HOME/handoff.log"
            assert_success
            [[ "$output" == "handoff force=true bitwarden_disabled=$expected_disabled script=$REAL_DOTFILES_DIR/packages/sync.sh" ]]
        else
            assert_output_contains "invalid vault provider policy"
            [[ ! -e "$TEST_HOME/handoff.log" ]]
        fi
    done
}

@test "main exits non-zero when a brew formula install fails" {
    write_test_yaml
    # brew is present (no-ops the install step) but `brew install` fails, so the
    # FAILED array gains an entry and main must propagate a non-zero exit.
    cat > "$MOCK_BIN/brew" << 'EOF'
#!/bin/bash
case "$1" in install) exit 1;; *) exit 0;; esac
EOF
    chmod +x "$MOCK_BIN/brew"
    stub_main_env
    run main
    assert_failure
    assert_output_contains "finished with failures"
    assert_output_contains "brew-install"
}

@test "yq_is_mikefarah detects Mike Farah's Go yq" {
    printf '#!/bin/bash\necho "yq (https://github.com/mikefarah/yq/) version v4.44.1"\n' > "$MOCK_BIN/yq"
    chmod +x "$MOCK_BIN/yq"
    PATH="$MOCK_BIN:$PATH" run yq_is_mikefarah
    assert_success
}

@test "yq_is_mikefarah rejects Ubuntu's kislyuk yq" {
    printf '#!/bin/bash\necho "yq 3.2.3"\n' > "$MOCK_BIN/yq"
    chmod +x "$MOCK_BIN/yq"
    PATH="$MOCK_BIN:$PATH" run yq_is_mikefarah
    assert_failure
}

@test "yq_is_mikefarah fails when yq --version errors" {
    printf '#!/bin/bash\nexit 1\n' > "$MOCK_BIN/yq"
    chmod +x "$MOCK_BIN/yq"
    PATH="$MOCK_BIN:$PATH" run yq_is_mikefarah
    assert_failure
}

@test "bootstrap_yq_linux falls back to go install when curl fails" {
    printf '#!/bin/bash\necho x86_64\n' > "$MOCK_BIN/uname"
    chmod +x "$MOCK_BIN/uname"
    printf '#!/bin/bash\nexit 1\n' > "$MOCK_BIN/curl"
    chmod +x "$MOCK_BIN/curl"
    cat > "$MOCK_BIN/go" << EOF
#!/bin/bash
echo "GOBIN=\$GOBIN \$*" > "$TEST_HOME/go-argv.log"
printf '#!/bin/bash\nexit 0\n' > "\$GOBIN/yq"
chmod +x "\$GOBIN/yq"
exit 0
EOF
    chmod +x "$MOCK_BIN/go"
    PATH="$MOCK_BIN:$PATH" run bootstrap_yq_linux
    assert_success
    run cat "$TEST_HOME/go-argv.log"
    assert_output_contains "GOBIN=$HOME/.local/bin/.yq-stage."
    [[ -x "$HOME/.local/bin/yq" ]]
    assert_output_contains "install github.com/mikefarah/yq/v4@$(yq_pinned_version)"
    assert_output_not_contains "@latest"
}

@test "yq_pinned_version resolves a concrete mise-pinned version, never latest" {
    run yq_pinned_version
    assert_success
    [[ "$output" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "main handles accepted, missing, wrong-vendor, and failed yq bootstrap" {
    local tools="$TEST_HOME/yq-tools" tool state
    mkdir -p "$tools"
    for tool in dirname grep mkdir chmod mv cp rm mktemp sha256sum shasum; do
        tool_path="$(command -v "$tool" 2>/dev/null || true)"
        [[ -z "$tool_path" ]] || ln -s "$tool_path" "$tools/$tool"
    done
    printf '#!/bin/bash\necho x86_64\n' > "$tools/uname"
    chmod +x "$tools/uname"
    cat > "$TEST_HOME/downloaded-yq" <<'EOF'
#!/bin/bash
printf '%s\n' 'yq (https://github.com/mikefarah/yq/) version downloaded'
EOF
    cat > "$MOCK_BIN/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/yq-download.log"
[[ "${YQ_DOWNLOAD_FAIL:-false}" == false ]] || exit 1
cp "$HOME/downloaded-yq" "$4"
EOF
    chmod +x "$MOCK_BIN/curl" "$TEST_HOME/downloaded-yq"
    local hash_tool
    if command -v sha256sum >/dev/null 2>&1; then hash_tool=sha256sum; else hash_tool=shasum; fi
    cat > "$MOCK_BIN/$hash_tool" <<'EOF'
#!/bin/bash
file="${@: -1}"
if [[ "$file" == */.yq-stage.*/yq ]]; then
    echo "$file" >> "$YQ_HASH_LOG"
    if [[ "${YQ_HASH_TAMPER:-false}" == true ]]; then
        printf '%064d  %s\n' 0 "$file"
    else
        source "$REAL_DOTFILES_DIR/packages/lib-linux-bootstrap.sh"
        digest="$(pinned_asset_sha256 "$(yq_pinned_version)" yq_linux_amd64)" || exit 1
        printf '%s  %s\n' "$digest" "$file"
    fi
else
    exit 1
fi
EOF
    chmod +x "$MOCK_BIN/$hash_tool"
    export YQ_CHMOD_LOG="$TEST_HOME/yq-chmod.log"
    export YQ_HASH_LOG="$TEST_HOME/yq-hash.log"
    local real_chmod
    real_chmod="$(command -v chmod)"
    cat > "$MOCK_BIN/chmod" << EOF
#!/bin/bash
[[ "\$*" != *yq-stage* ]] || echo "\$*" >> "$YQ_CHMOD_LOG"
exec "$real_chmod" "\$@"
EOF
    chmod +x "$MOCK_BIN/chmod"
    PLATFORM=Linux
    bootstrap_brew_deps_linux() { :; }
    bootstrap_brew() {
        printf 'gate-ready: %s\n' "$(yq --version)"
        return 1
    }

    for state in accepted missing wrong-vendor failed tampered; do
        rm -f "$MOCK_BIN/yq" "$HOME/.local/bin/yq" "$TEST_HOME/yq-download.log" "$YQ_CHMOD_LOG" "$YQ_HASH_LOG"
        export YQ_DOWNLOAD_FAIL=false YQ_HASH_TAMPER=false
        case "$state" in
            accepted) cp "$TEST_HOME/downloaded-yq" "$MOCK_BIN/yq" ;;
            wrong-vendor)
                printf '#!/bin/bash\nprintf "yq 3.2.3\\n"\n' > "$MOCK_BIN/yq"
                chmod +x "$MOCK_BIN/yq"
                ;;
            failed) export YQ_DOWNLOAD_FAIL=true ;;
            tampered)
                export YQ_HASH_TAMPER=true
                printf '#!/bin/bash\necho old-yq\n' > "$HOME/.local/bin/yq"
                chmod +x "$HOME/.local/bin/yq"
                ;;
        esac

        PATH="$MOCK_BIN:$tools" run main
        assert_failure
        assert_output_not_contains "command not found"
        if [[ "$state" == failed || "$state" == tampered ]]; then
            assert_output_not_contains "gate-ready:"
            if [[ "$state" == failed ]]; then
                assert_output_contains "Failed to install yq"
                [[ ! -e "$HOME/.local/bin/yq" ]]
            else
                assert_output_contains "yq SHA-256 verification failed"
                [[ "$("$HOME/.local/bin/yq")" == old-yq ]]
                [[ -s "$YQ_HASH_LOG" ]]
                [[ ! -s "$YQ_CHMOD_LOG" ]]
            fi
        else
            assert_output_contains "gate-ready: yq (https://github.com/mikefarah/yq/) version downloaded"
        fi
        if [[ "$state" == accepted ]]; then
            [[ ! -e "$TEST_HOME/yq-download.log" ]]
        else
            [[ "$(<"$TEST_HOME/yq-download.log")" == "-fsSL https://github.com/mikefarah/yq/releases/download/$(yq_pinned_version)/yq_linux_amd64 -o $HOME/.local/bin/.yq-stage."*"/yq" ]]
        fi
    done
}
