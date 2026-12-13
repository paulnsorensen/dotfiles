#!/usr/bin/env bats
# Tests for bin/tmux-cheatsheet

DOTFILES_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
export PATH="$DOTFILES_DIR/bin:$PATH"

load cheatsheet-helper

@test "tmux-cheatsheet lists the prefix, sections, bindings and shell shortcuts" {
    unset TMUX
    run tmux-cheatsheet
    [[ $status -eq 0 ]]
    [[ ${#output} -gt 100 ]]

    assert_sections "$(strip_ansi "$output")" "Ctrl+Space" "Panes" "Windows" "Copy mode" \
        "Sessions (in tmux)" "Sessions (CLI)" "tmux ls" "tmux a" \
        "new window (keeps cwd)" "Alt+s (shell)" "zsh tmux & remote shortcuts" \
        "tls" "ta [name]" "tn <name>" "tk <name>" "tsw" \
        "mtmux <host>" "trl" "tss" "tsip" \
        "prefix Tab" "extrakto" "prefix Ctrl+s" "prefix Ctrl+r" "resurrect"
}

@test "shows live bindings section when inside tmux" {
    MOCK_BIN="$(mktemp -d)"
    cat > "$MOCK_BIN/tmux" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "list-keys" && "$2" == "-N" ]]; then
    printf 'C-Space |       split vertically (keeps cwd)\nC-Space M-1     jump to window N\n'
    exit 0
fi
exit 0
EOF
    chmod +x "$MOCK_BIN/tmux"
    PATH="$MOCK_BIN:$PATH" TMUX=fake run tmux-cheatsheet
    rm -rf "$MOCK_BIN"
    [[ "$status" -eq 0 ]]
    assert_sections "$(strip_ansi "$output")" \
        "Live bindings" "split vertically (keeps cwd)" "jump to window N"
}

@test "omits live bindings section when TMUX is unset" {
    MOCK_BIN="$(mktemp -d)"
    cat > "$MOCK_BIN/tmux" <<'EOF'
#!/usr/bin/env bash
printf 'C-Space |       split vertically (keeps cwd)\n'
exit 0
EOF
    chmod +x "$MOCK_BIN/tmux"
    unset TMUX
    PATH="$MOCK_BIN:$PATH" run tmux-cheatsheet
    rm -rf "$MOCK_BIN"
    [[ "$status" -eq 0 ]]
    clean=$(strip_ansi "$output")
    [[ "$clean" != *"Live bindings"* ]]
}

@test "still exits 0 when the tmux list-keys call fails inside tmux" {
    MOCK_BIN="$(mktemp -d)"
    cat > "$MOCK_BIN/tmux" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    chmod +x "$MOCK_BIN/tmux"
    PATH="$MOCK_BIN:$PATH" TMUX=fake run tmux-cheatsheet
    rm -rf "$MOCK_BIN"
    [[ "$status" -eq 0 ]]
}
