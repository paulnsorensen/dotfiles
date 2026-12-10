#!/usr/bin/env bats
# Tests for prek pre-commit hooks
# shellcheck disable=SC2164

load test_helper

# Build the prek hook environments once per file instead of once per test.
# setup() below still runs `prek install -f` / `prek install-hooks` per test
# for isolation, but PREK_HOME points every test at this warm cache, so the
# expensive environment build (uv venvs, tool downloads) happens only here.
# BATS_FILE_TMPDIR persists across the file's tests; BATS_TEST_TMPDIR does not.
setup_file() {
    command -v prek &>/dev/null || return 0

    export PREK_HOME="$BATS_FILE_TMPDIR/prek-home"
    mkdir -p "$PREK_HOME"

    local warm_repo="$BATS_FILE_TMPDIR/prek-warm-repo"
    mkdir -p "$warm_repo"
    (
        cd "$warm_repo" || exit 1
        git init --quiet
        git config user.email "test@example.com"
        git config user.name "Test User"
        grep -v 'check-claude-sync' "$REAL_DOTFILES_DIR/prek.toml" \
            | grep -v 'check-claude-settings-schema' > prek.toml
        prek install -f >/dev/null 2>&1
        prek install-hooks >/dev/null 2>&1 || true
    )
}

setup() {
    setup_test_env

    # Create a test git repository
    export TEST_REPO="$TEST_HOME/test-repo"
    mkdir -p "$TEST_REPO"
    cd "$TEST_REPO" || return
    git init --quiet
    git config user.email "test@example.com"
    git config user.name "Test User"

    # Check if prek is available
    if ! command -v prek &>/dev/null; then
        export PREK_AVAILABLE=false
        return 0
    fi
    export PREK_AVAILABLE=true

    # Copy prek.toml from dotfiles (without claude-sync check since test repo != dotfiles)
    grep -v 'check-claude-sync' "$REAL_DOTFILES_DIR/prek.toml" > "$TEST_REPO/prek.toml"

    # Install prek hooks (prek auto-detects prek.toml in repo root). PREK_HOME
    # is warm from setup_file, so this is a cheap per-test hook-shim write,
    # not a full environment rebuild.
    prek install -f >/dev/null 2>&1
    # Pre-install hook environments
    prek install-hooks >/dev/null 2>&1 || true

    # Also filter out schema validation hook (needs network)
    grep -v 'check-claude-settings-schema' "$TEST_REPO/prek.toml" > "$TEST_REPO/prek.toml.tmp"
    mv "$TEST_REPO/prek.toml.tmp" "$TEST_REPO/prek.toml"

    # Initial commit so hooks have something to diff against
    echo "init" > .gitkeep
    git add .gitkeep prek.toml
    git commit --no-verify -m "init" --quiet
}

teardown() {
    cd "$ORIGINAL_HOME" || true
    teardown_test_env
}

@test "prek.toml exists in dotfiles" {
    [[ -f "$REAL_DOTFILES_DIR/prek.toml" ]]
}

@test "prek is installed" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    command -v prek
}

@test "pre-commit hook is installed" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    # prek >= 0.6.1 on Git >= 2.54 registers the hook in Git config, not as
    # a .git/hooks script. Accept either registration.
    [[ -f "$TEST_REPO/.git/hooks/pre-commit" ]] ||
        [[ "$(git -C "$TEST_REPO" config --local hook.prek-managed-pre-commit.event)" == pre-commit ]]
}

@test "pre-commit detects private keys" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    # Write key via printf to avoid embedding literal key in this file
    printf '%s\n%s\n%s\n' \
        '-----BEGIN RSA PRIVATE KEY-----' \
        'MIIEpAIBAAKCAQEA0Z3VS5JJcds3xfn/ygWyF8PbnGPY' \
        '-----END RSA PRIVATE KEY-----' > id_rsa
    git add id_rsa

    run git commit -m "test commit"
    assert_failure
}

@test "pre-commit allows normal files" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    echo "Just a normal file" > README.md
    git add README.md

    run git commit -m "test commit"
    assert_success
}

@test "pre-commit allows valid shell scripts" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    cat > good.sh << 'EOF'
#!/bin/bash
greeting="test"
echo "$greeting"
if [[ -n "$greeting" ]]; then
    echo "good"
fi
EOF
    git add good.sh

    run git commit -m "test commit"
    assert_success
}

@test "pre-commit checks can be bypassed with --no-verify" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    printf '%s\n%s\n%s\n' \
        '-----BEGIN RSA PRIVATE KEY-----' \
        'MIIEpAIBAAKCAQEA0Z3VS5JJcds3xfn/ygWyF8PbnGPY' \
        '-----END RSA PRIVATE KEY-----' > id_rsa
    git add id_rsa

    run git commit --no-verify -m "bypass checks"
    assert_success
}

@test "pre-commit blocks large files" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    # Create a file larger than 1MB
    dd if=/dev/zero of=large.bin bs=1025k count=1 2>/dev/null
    git add large.bin

    run git commit -m "test commit"
    assert_failure
}

@test "pre-commit checks yaml syntax" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    echo "valid: yaml" > good.yaml
    git add good.yaml

    run git commit -m "test commit"
    assert_success
}

# ── Hook installation health ─────────────────────────────────────────────────

@test "prek install-hooks succeeds without errors" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    # This catches uv panics, missing tool environments, and broken hook repos.
    # Previously swallowed with || true — now we assert success.
    run prek install-hooks
    assert_success
}

@test "prek run --all-files succeeds on clean repo" {
    [[ "$PREK_AVAILABLE" == true ]] || skip "prek not installed"
    echo "clean file" > clean.txt
    git add clean.txt prek.toml

    run prek run --all-files
    assert_success
}

# ── Hook tool dependencies ────────────────────────────────────────────────────

@test "all prek local hook entry commands are available" {
    # Parses prek.toml for local hooks with language=system and verifies
    # each entry command binary exists on PATH. Catches missing tools
    # before they fail at commit time.
    local prek_toml="$REAL_DOTFILES_DIR/prek.toml"
    [[ -f "$prek_toml" ]] || skip "prek.toml not found"

    local failed=0
    # Extract entry commands from system-language hooks (first word of entry)
    while IFS= read -r cmd; do
        [[ -z "$cmd" ]] && continue
        if ! command -v "$cmd" &>/dev/null; then
            echo "Missing command: $cmd (required by prek local hook)" >&2
            failed=1
        fi
    done < <(yq -p toml -o json "$prek_toml" \
        | jq -r '.repos[].hooks[]
            | select(.language == "system")
            | .entry
            | split(" ")[0]
            | gsub("^bash$"; "bash")' \
        | sort -u)

    [[ $failed -eq 0 ]]
}
