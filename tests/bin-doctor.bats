#!/usr/bin/env bats
# Tests for bin/bin-doctor and bin/lib/bin-doctor.sh.
#
# WHY these matter: bin-doctor is the enforcement point for the one-install-
# path contract. A false negative lets a second copy of a tool shadow its
# pin (brew `rust` hid the mise rust pin for months on the Linux box). A false
# positive trains the reader to ignore the report. And `clean` runs unattended
# from a timer, so --dry-run must never execute a cleanup.

DOTFILES_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
REAL_DOTFILES_DIR="$DOTFILES_DIR"
REAL_PATH="$PATH"
REAL_HOME="$HOME"
REAL_XDG_DATA_HOME="${XDG_DATA_HOME-}"
CHEZMOI="$(command -v chezmoi || true)"

setup() {
    T=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/bindoctor.XXXXXX")" && pwd -P)
    export HOME="$T/home"
    unset UV_CACHE_DIR XDG_CACHE_HOME XDG_CONFIG_HOME MISE_CONFIG_DIR MISE_DATA_DIR
    export CARGO_HOME="$HOME/.cargo"
    export XDG_DATA_HOME="$HOME/.local/share"
    export GOBIN="$T/nogo"
    export DOTFILES_DIR="$T/dotfiles"
    mkdir -p "$HOME" "$DOTFILES_DIR/bin" "$T/tools"
    LOG="$T/calls.log"
    : > "$LOG"
    # Real yq for bd_declared, exposed under a neutral dir.
    if command -v yq >/dev/null 2>&1; then
        ln -s "$(command -v yq)" "$T/tools/yq"
    fi
    # Core utilities only: /usr/bin itself may hold npm, go, or pipx, which
    # would leak real managers into the checks and the clean plan.
    mkdir -p "$T/sys"
    local tool
    for tool in bash sh env awk sed grep sort cut tr dirname basename readlink \
        mkdir chmod cat rm ln printf id head tail wc uniq mktemp realpath; do
        [[ -x "/usr/bin/$tool" ]] && ln -s "/usr/bin/$tool" "$T/sys/$tool" && continue
        [[ -x "/bin/$tool" ]] && ln -s "/bin/$tool" "$T/sys/$tool"
    done
    BASE_PATH="$T/tools:$T/sys"
    export PATH="$BASE_PATH"
    # Keep bin-doctor from prepending the host's real manager dirs.
    export BIN_DOCTOR_KEEP_PATH=1
    PKGS="$T/packages.yaml"
    cat > "$PKGS" <<'EOF'
packages:
  - tree
  - mold: { platform: linux }
  - pi: { source: npm, pkg: "@earendil-works/pi-coding-agent", version: "1.0.0" }
  - ruff: { source: uv, version: "1.0.0" }
  - cargo-cache: { source: cargo, version: "0.8.3" }
EOF
    ALLOW="$T/allow"
    : > "$ALLOW"
    # shellcheck source=bin/lib/bin-doctor.sh
    source "$REAL_DOTFILES_DIR/bin/lib/bin-doctor.sh"
}

teardown() {
    export PATH="$REAL_PATH"
    # Fake agents from start_fake_agent: stop the agent first, so its
    # parent loop ends too.
    [[ -n "${AGENT_PID:-}" ]] && kill "$AGENT_PID" 2>/dev/null
    [[ -n "${PARENT_PID:-}" ]] && kill "$PARENT_PID" 2>/dev/null
    [[ -n "${T:-}" ]] && rm -rf "$T"
}

# start_fake_agent <parent name> [agent args...] — run a fake `claude` agent
# under a parent script with the given name, as rc-loop or a shell would.
# Sets AGENT_PID and PARENT_PID. The agent and parent use the real PATH.
start_fake_agent() {
    local parent="$T/$1" tries=50
    shift
    mkdir -p "$T/agent"
    # shellcheck disable=SC2016  # expanded by the fake agent
    printf '%s\n' '#!/bin/bash' 'echo $$ > "$AGENT_PID_FILE"' 'sleep 60 & child=$!' \
        'trap '\''kill $child; exit 143'\'' TERM' 'wait' > "$T/agent/claude"
    printf '#!/bin/bash\n"%s" "$@"\n' "$T/agent/claude" > "$parent"
    chmod +x "$T/agent/claude" "$parent"
    export AGENT_PID_FILE="$T/agent.pid"
    PATH="$REAL_PATH" "$parent" "$@" >/dev/null 2>&1 &
    PARENT_PID=$!
    while [[ ! -s "$AGENT_PID_FILE" ]] && ((tries-- > 0)); do
        PATH="$REAL_PATH" sleep 0.1
    done
    AGENT_PID=$(<"$AGENT_PID_FILE")
}

# stub_kept_mise — a mise whose prune dry run reports that AGENT_PID keeps an
# old claude version, with the colour codes mise prints on a terminal.
stub_kept_mise() {
    # shellcheck disable=SC2016  # $1, $2, $3 and $* belong to the stub script
    stub mise 'echo "mise $*" >> '"'$LOG'"'
[[ "$1 $2" == "prune --dry-run" ]] && printf "\033[36mmise\033[0m aqua:anthropics/claude-code@v2.1.341 is kept: still running as pid %s (claude)\n" '"$AGENT_PID"' >&2
[[ "$3" == ls ]] && echo "[]"
exit 0'
}

# link_real <tool...> — expose real host tools in $T/tools.
link_real() {
    local tool path
    for tool in "$@"; do
        path="$(PATH="$REAL_PATH" command -v "$tool")" || return 1
        ln -sf "$path" "$T/tools/$tool"
    done
}

# exe <path> — an executable stub that logs its argv to $LOG.
exe() {
    mkdir -p "$(dirname "$1")"
    printf '#!/bin/bash\necho "%s $*" >> "%s"\n' "${1##*/}" "$LOG" > "$1"
    chmod +x "$1"
}

# stub <name> <script body> — a fake command in $T/tools.
stub() {
    printf '#!/bin/bash\n%s\n' "$2" > "$T/tools/$1"
    chmod +x "$T/tools/$1"
}

write_uv_pin() {
    mkdir -p "$HOME/.config/mise"
    printf '[tools]\n"aqua:astral-sh/uv" = "1.2.3"\n' > "$HOME/.config/mise/config.toml"
}

stub_managed_uv() {
    write_uv_pin
    local dir="$XDG_DATA_HOME/mise/installs/aqua-astral-sh-uv/1.2.3/.mise-bins"
    mkdir -p "$dir"
    printf '#!/bin/bash\n%s\n' "$1" > "$dir/uv"
    chmod +x "$dir/uv"
}

make_uv_cache() {
    mkdir -p "$1/wheels-v8"
    : > "$1/.lock"
    printf 'Signature: 8a477f597d28d172789f06886806bc55' > "$1/CACHEDIR.TAG"
}

# ── bd_manager_of ────────────────────────────────────────────────────

@test "manager_of classifies each install layout by path" {
    exe "$XDG_DATA_HOME/mise/installs/aqua-jq/1.8/jq"
    exe "$T/.linuxbrew/Cellar/jq/1.7/bin/jq"
    ln -s "../Cellar/jq/1.7/bin/jq" "$(mkdir -p "$T/.linuxbrew/bin" && echo "$T/.linuxbrew/bin/jq")"
    exe "$CARGO_HOME/bin/mdbook"
    exe "$XDG_DATA_HOME/uv/tools/ruff/bin/ruff"
    mkdir -p "$HOME/.local/bin"
    ln -s "$XDG_DATA_HOME/uv/tools/ruff/bin/ruff" "$HOME/.local/bin/ruff"
    exe "$T/npm/lib/node_modules/eslint/bin/eslint"
    mkdir -p "$T/npm/bin"
    ln -s ../lib/node_modules/eslint/bin/eslint "$T/npm/bin/eslint"
    exe "$T/opt/rustup/rustup"
    ln -s "$T/opt/rustup/rustup" "$CARGO_HOME/bin/cargo"
    exe "$DOTFILES_DIR/bin/claude"
    exe "$XDG_DATA_HOME/mise/shims/jq"

    [[ "$(bd_manager_of "$XDG_DATA_HOME/mise/installs/aqua-jq/1.8/jq")" == mise ]]
    [[ "$(bd_manager_of "$XDG_DATA_HOME/mise/shims/jq")" == mise ]]
    [[ "$(bd_manager_of "$T/.linuxbrew/bin/jq")" == brew ]]
    [[ "$(bd_manager_of "$CARGO_HOME/bin/mdbook")" == cargo ]]
    [[ "$(bd_manager_of "$CARGO_HOME/bin/cargo")" == rustup ]]
    [[ "$(bd_manager_of "$HOME/.local/bin/ruff")" == uv ]]
    [[ "$(bd_manager_of "$T/npm/bin/eslint")" == npm ]]
    [[ "$(bd_manager_of "$DOTFILES_DIR/bin/claude")" == wrapper ]]
    [[ "$(bd_manager_of /usr/bin/env)" == system ]]
}

# ── bd_check_shadows ─────────────────────────────────────────────────

@test "shadows: brew and mise copies of one command are one finding, winner first" {
    exe "$T/.linuxbrew/bin/jq"
    exe "$XDG_DATA_HOME/mise/installs/aqua-jq/1.8/jq"
    export PATH="$T/.linuxbrew/bin:$XDG_DATA_HOME/mise/installs/aqua-jq/1.8:$BASE_PATH"

    run bd_check_shadows "$ALLOW"
    [[ $status -eq 0 ]]
    [[ "${#lines[@]}" -eq 1 ]]
    [[ "${lines[0]}" == "shadow"$'\t'"jq"$'\t'"brew=$T/.linuxbrew/bin/jq, mise=$XDG_DATA_HOME/mise/installs/aqua-jq/1.8/jq" ]]
}

@test "shadows: system copies and dotfiles wrappers never count" {
    exe "$T/.linuxbrew/bin/env"
    exe "$T/.linuxbrew/bin/claude"
    exe "$DOTFILES_DIR/bin/claude"
    export PATH="$DOTFILES_DIR/bin:$T/.linuxbrew/bin:/usr/bin:$BASE_PATH"

    run bd_check_shadows "$ALLOW"
    [[ $status -eq 0 ]]
    [[ -z "$output" ]]
}

@test "shadows: a mise shim that only forwards to a cargo install is not a duplicate" {
    # mise's rust entry symlinks to ~/.cargo/bin, so mise makes shims for
    # every cargo-installed binary. Those shims are not a second install.
    exe "$CARGO_HOME/bin/bws"
    exe "$XDG_DATA_HOME/mise/shims/bws"
    exe "$XDG_DATA_HOME/mise/shims/jq"
    exe "$XDG_DATA_HOME/mise/installs/aqua-jq/1.8/jq"
    exe "$T/.linuxbrew/bin/jq"
    stub mise "echo '$XDG_DATA_HOME/mise/installs/aqua-jq/1.8'; echo '$CARGO_HOME/bin'"
    export PATH="$XDG_DATA_HOME/mise/shims:$CARGO_HOME/bin:$T/.linuxbrew/bin:$BASE_PATH"

    run bd_check_shadows "$ALLOW"
    [[ $status -eq 0 ]]
    [[ "${#lines[@]}" -eq 1 ]]
    [[ "${lines[0]}" == "shadow"$'\t'"jq"$'\t'* ]]
}

@test "shadows: a mise shim to an npm global in mise's node is the same copy" {
    # npm globals live in mise's node bin dir, which is also on PATH. The
    # shim forwards to that exact file, so it is not a second install.
    exe "$XDG_DATA_HOME/mise/installs/node/26/lib/node_modules/tilth/bin/tilth"
    mkdir -p "$XDG_DATA_HOME/mise/installs/node/26/bin"
    ln -s ../lib/node_modules/tilth/bin/tilth "$XDG_DATA_HOME/mise/installs/node/26/bin/tilth"
    exe "$XDG_DATA_HOME/mise/shims/tilth"
    stub mise "echo '$XDG_DATA_HOME/mise/installs/node/26/bin'"
    export PATH="$XDG_DATA_HOME/mise/installs/node/26/bin:$XDG_DATA_HOME/mise/shims:$BASE_PATH"

    run bd_check_shadows "$ALLOW"
    [[ $status -eq 0 ]]
    [[ -z "$output" ]]
}

@test "shadows: a mise shim to an npm global still flags a brew copy" {
    exe "$XDG_DATA_HOME/mise/installs/node/26/lib/node_modules/tilth/bin/tilth"
    mkdir -p "$XDG_DATA_HOME/mise/installs/node/26/bin"
    ln -s ../lib/node_modules/tilth/bin/tilth "$XDG_DATA_HOME/mise/installs/node/26/bin/tilth"
    exe "$XDG_DATA_HOME/mise/shims/tilth"
    exe "$T/.linuxbrew/Cellar/tilth/1/bin/tilth"
    mkdir -p "$T/.linuxbrew/bin"
    ln -s ../Cellar/tilth/1/bin/tilth "$T/.linuxbrew/bin/tilth"
    stub mise "echo '$XDG_DATA_HOME/mise/installs/node/26/bin'"
    export PATH="$XDG_DATA_HOME/mise/shims:$T/.linuxbrew/bin:$BASE_PATH"

    run bd_check_shadows "$ALLOW"
    [[ $status -eq 0 ]]
    [[ "${lines[0]}" == "shadow"$'\t'"tilth"$'\t'"npm=$XDG_DATA_HOME/mise/installs/node/26/bin/tilth, brew=$T/.linuxbrew/bin/tilth" ]]
}

@test "shadows: the allowlist suppresses an accepted duplicate" {
    exe "$T/.linuxbrew/bin/jq"
    exe "$XDG_DATA_HOME/mise/installs/aqua-jq/1.8/jq"
    export PATH="$T/.linuxbrew/bin:$XDG_DATA_HOME/mise/installs/aqua-jq/1.8:$BASE_PATH"
    echo "shadow:jq   # accepted for this test" > "$ALLOW"

    run bd_check_shadows "$ALLOW"
    [[ $status -eq 0 ]]
    [[ -z "$output" ]]
}

# ── packages.yaml declarations ───────────────────────────────────────

@test "declared: npm entries yield both the key and the pkg name" {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    run bd_declared "$PKGS" npm
    [[ $status -eq 0 ]]
    [[ "$output" == *"pi"* ]]
    [[ "$output" == *"@earendil-works/pi-coding-agent"* ]]
}

@test "declared: brew covers bare strings and map entries without a source" {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    run bd_declared "$PKGS" brew
    [[ "$output" == *"tree"* ]]
    [[ "$output" == *"mold"* ]]
    [[ "$output" != *"ruff"* ]]
}

# ── cargo ────────────────────────────────────────────────────────────

@test "cargo: flags stray crates, stale metadata, and untracked files, not proxies" {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    stub cargo "printf 'cargo-cache v0.8.3:\n    cargo-cache\nmdbook v0.5.4:\n    mdbook\ntilth v0.8.4:\n    tilth\n'"
    exe "$CARGO_HOME/bin/cargo-cache"
    exe "$CARGO_HOME/bin/mdbook"
    exe "$CARGO_HOME/bin/yazi"
    exe "$T/opt/rustup/rustup"
    ln -s "$T/opt/rustup/rustup" "$CARGO_HOME/bin/rustc"

    run bd_check_cargo "$PKGS" "$ALLOW"
    [[ $status -eq 0 ]]
    [[ "$output" == *"cargo-stray"$'\t'"mdbook"* ]]
    [[ "$output" == *"cargo-stray"$'\t'"tilth"* ]]
    [[ "$output" == *"cargo-stale"$'\t'"tilth"* ]]
    [[ "$output" == *"cargo-untracked"$'\t'"yazi"* ]]
    [[ "$output" != *"cargo-stray"$'\t'"cargo-cache"* ]]
    [[ "$output" != *"rustc"* ]]
    # exact finding set: mdbook and cargo-cache have real binaries, so
    # neither is stale or untracked even though mdbook is a stray.
    [[ "$output" != *"cargo-stale"$'\t'"cargo-cache"* ]]
    [[ "$output" != *"cargo-stale"$'\t'"mdbook"* ]]
    [[ "$output" != *"cargo-untracked"$'\t'"cargo-cache"* ]]
    [[ "$output" != *"cargo-untracked"$'\t'"mdbook"* ]]
    [[ "${#lines[@]}" -eq 4 ]]
}

# ── brew ─────────────────────────────────────────────────────────────

@test "brew: undeclared leaves are strays; rust beside rustup is a conflict" {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    # shellcheck disable=SC2016  # $1 belongs to the stub script, not this shell
    stub brew 'case "$1" in
  leaves) printf "tree\nrust\nrustup\njq\ntinted-theming/tinted/tree\n" ;;
  list) exit 0 ;;
esac'
    echo "brew:rustup  # trust root" > "$ALLOW"

    run bd_check_brew "$PKGS" "$ALLOW"
    [[ $status -eq 0 ]]
    [[ "$output" == *"brew-stray"$'\t'"jq"* ]]
    [[ "$output" == *"brew-stray"$'\t'"rust"$'\t'* ]]
    [[ "$output" == *"conflict"$'\t'"rust"* ]]
    [[ "$output" != *$'\t'"rustup"$'\t'* ]]
    [[ "$output" != *$'\t'"tree"$'\t'* ]]
    [[ "$output" != *"tinted-theming/tinted/tree"* ]]
}

# grep -q exits at the first hit. A producer pipe then dies of SIGPIPE, and
# pipefail turns a found name into a stray. A here-string has no producer.
@test "strays: a declared name found early in a large list is not a stray under pipefail" {
    local declared installed
    declared="$(printf 'pkg%s\n' {1..20000})"
    installed="$(printf 'pkg1\nweird.name\n')"
    : > "$ALLOW"

    set -o pipefail
    run bd__strays brew-stray brew "$ALLOW" "$declared" "$installed"
    set +o pipefail
    [[ $status -eq 0 ]]
    [[ "$output" != *$'\t'"pkg1"$'\t'* ]]
    [[ "$output" == *"brew-stray"$'\t'"weird.name"$'\t'* ]]
}

# ── npm / uv ─────────────────────────────────────────────────────────

@test "npm: a package declared by pkg: is not a stray; npm itself is ignored" {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    stub npm "printf '/p/lib\n/p/lib/node_modules/npm\n/p/lib/node_modules/@earendil-works/pi-coding-agent\n/p/lib/node_modules/ccusage\n'"

    run bd_check_npm "$PKGS" "$ALLOW"
    [[ $status -eq 0 ]]
    [[ "$output" == "npm-stray"$'\t'"ccusage"$'\t'* ]]
    [[ "${#lines[@]}" -eq 1 ]]
}

@test "uv: tools not in packages.yaml are strays" {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    stub uv "printf 'ruff v1.0.0\n- ruff\nprek v0.5.3\n- prek\n'"

    run bd_check_uv "$PKGS" "$ALLOW"
    [[ "$output" == "uv-stray"$'\t'"prek"$'\t'* ]]
    [[ "${#lines[@]}" -eq 1 ]]
}

# ── clean / outdated ─────────────────────────────────────────────────

@test "clean steps: only installed managers" {
    stub uv 'exit 0'
    run bd_clean_steps
    [[ "$output" == "uv"$'\t'"uv cache prune" ]]
}

@test "clean steps never delete cargo's extracted sources" {
    # A running build compiles each registry crate from inside its
    # ~/.cargo/registry/src directory. `cargo cache --autoclean` deletes that
    # tree, so a timer or `dots sync` clean failed concurrent builds with
    # "No such file or directory" (2026-11-21).
    stub cargo 'exit 0'
    run bd_clean_steps
    [[ "$output" != *cargo* ]]
    run bd_sync_steps
    [[ "$output" != *cargo* ]]
}

@test "clean steps never uninstall software unattended" {
    stub brew 'exit 0'
    stub mise 'exit 0'
    run bd_clean_steps
    [[ "$output" != *"brew autoremove"* ]]
    [[ "$output" != *"mise prune"* ]]
}

@test "bin-doctor clean --dry-run prints the plan and runs nothing" {
    mkdir -p "$HOME/.cache/uv"
    stub_managed_uv "echo \"uv \$*\" >> '$LOG'"
    stub mise "echo \"mise \$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --dry-run
    [[ $status -eq 0 ]]
    [[ "$output" == *"would run [mise] mise cache prune"* ]]
    [[ "$output" == *"would run [uv]"*"cache prune --no-config --cache-dir $HOME/.cache/uv"* ]]
    [[ "$output" != *"brew autoremove"* ]]
    [[ "$output" != *"mise prune"* ]]
    [[ ! -s "$LOG" ]]
}

@test "sync steps add mise prune and the safe docker prunes to the clean steps" {
    stub uv 'exit 0'
    stub mise 'exit 0'
    stub docker 'exit 0'
    run bd_sync_steps
    [[ "$output" == *"uv"$'\t'"uv cache prune"* ]]
    [[ "$output" == *"mise"$'\t'"mise cache prune"* ]]
    [[ "$output" == *"mise"$'\t'"mise prune -y"* ]]
    [[ "$output" == *"docker"$'\t'"docker image prune -f"* ]]
    [[ "$output" == *"docker"$'\t'"docker builder prune -f --filter unused-for=168h"* ]]
    # -a would delete tagged images such as the devbox image.
    [[ "$output" != *"prune -a"* ]]
}

@test "unlink mise rust: removes unselected symlinks and keeps rustup's files" {
    # mise prune uninstalls an unused rust version with `rustup toolchain
    # uninstall`. Removing the symlink first keeps the rustup toolchain.
    local jq_bin
    jq_bin="$(PATH="$REAL_PATH" command -v jq)" || skip "jq not installed"
    ln -s "$jq_bin" "$T/tools/jq"
    local installs="$XDG_DATA_HOME/mise/installs/rust"
    mkdir -p "$installs" "$CARGO_HOME/bin" "$T/notalink"
    exe "$CARGO_HOME/bin/rustc"
    ln -s "$CARGO_HOME/bin" "$installs/1.99.1"
    ln -s "$CARGO_HOME/bin" "$installs/1.100.0"
    cat > "$T/rust.json" <<EOF
[
  {"version": "1.99.1", "install_path": "$installs/1.99.1", "installed": true},
  {"version": "1.100.0", "install_path": "$installs/1.100.0", "installed": true,
   "source": {"type": "mise.toml", "path": "$HOME/.config/mise/config.toml"}},
  {"version": "1.0.0", "install_path": "$T/notalink", "installed": true}
]
EOF
    stub mise "cat '$T/rust.json'"

    run bd_unlink_mise_rust
    [[ $status -eq 0 ]]
    [[ ! -e "$installs/1.99.1" && ! -L "$installs/1.99.1" ]]
    [[ -L "$installs/1.100.0" ]]
    [[ -d "$T/notalink" ]]
    [[ -x "$CARGO_HOME/bin/rustc" ]]
}

@test "mise prune step: unlinks mise rust installs and refreshes stale agents before it prunes" {
    local jq_bin
    jq_bin="$(PATH="$REAL_PATH" command -v jq)" || skip "jq not installed"
    ln -s "$jq_bin" "$T/tools/jq"
    # shellcheck disable=SC2016  # $1 and $* belong to the stub script
    stub mise 'echo "mise $*" >> '"'$LOG'"'; [[ "$3" == ls ]] && echo "[]"; exit 0'

    run bd_run_step mise prune -y
    [[ $status -eq 0 ]]
    [[ "$(cat "$LOG")" == "mise -C $HOME ls --json rust"$'\n'"mise prune --dry-run --tools"$'\n'"mise prune -y" ]]
}

@test "mise prune step: trusts the tracked manifest for the prune and its dry run only" {
    # mise 2026.12.20 keeps every version that an untrusted tracked config
    # needed before. Without this trust, each pin bump leaves the old version.
    link_real jq || skip "jq not installed"
    # shellcheck disable=SC2016  # the variables belong to the stub script
    stub mise 'echo "$1 $2|${MISE_TRUSTED_CONFIG_PATHS-unset}" >> '"'$LOG'"'; [[ "$3" == ls ]] && echo "[]"; exit 0'
    local manifest="$DOTFILES_DIR/chezmoi/dot_config/mise/config.toml"
    unset MISE_TRUSTED_CONFIG_PATHS

    bd_run_step mise prune -y
    grep -qxF "prune --dry-run|$manifest" "$LOG"
    grep -qxF "prune -y|$manifest" "$LOG"
    [[ -z "${MISE_TRUSTED_CONFIG_PATHS+set}" ]]

    : > "$LOG"
    export MISE_TRUSTED_CONFIG_PATHS="/other/mise.toml"
    bd_run_step mise prune -y
    grep -qxF "prune -y|/other/mise.toml:$manifest" "$LOG"
    [[ "$MISE_TRUSTED_CONFIG_PATHS" == "/other/mise.toml" ]]
}

@test "stale agents: restarts the rc-loop Remote Control server before the prune" {
    # mise keeps a version while a process runs it. rc-loop relaunches the
    # server through the shims, so stopping it moves it to the pinned version.
    link_real ps sleep jq || skip "ps, sleep or jq not installed"
    start_fake_agent rc-loop remote-control --spawn worktree
    stub_kept_mise

    run bd_run_step mise prune -y
    [[ $status -eq 0 ]]
    [[ "$output" == *"restarted the Remote Control server (pid $AGENT_PID, aqua:anthropics/claude-code@v2.1.341)"* ]]
    run kill -0 "$AGENT_PID"
    [[ $status -ne 0 ]]
    [[ "$(tail -n 1 "$LOG")" == "mise prune -y" ]]
}

@test "stale agents: never stops an interactive session and prints its resume command" {
    link_real ps sleep jq || skip "ps, sleep or jq not installed"
    start_fake_agent zsh
    mkdir -p "$HOME/.claude/sessions"
    printf '{"sessionId":"abc-123","tmux":"main:@1.%%1"}\n' > "$HOME/.claude/sessions/$AGENT_PID.json"
    stub_kept_mise

    run bd_refresh_stale_agents
    [[ $status -eq 0 ]]
    kill -0 "$AGENT_PID"
    [[ "$output" == *"pid $AGENT_PID still runs aqua:anthropics/claude-code@v2.1.341 in tmux main:@1.%1"* ]]
    [[ "$output" == *"claude --resume abc-123"* ]]
}

@test "stale agents: a Remote Control server outside rc-loop is not stopped" {
    # Only rc-loop restarts the server. Without it, stopping ends Remote Control.
    link_real ps sleep jq || skip "ps, sleep or jq not installed"
    start_fake_agent zsh remote-control --spawn worktree
    stub_kept_mise

    run bd_refresh_stale_agents
    [[ $status -eq 0 ]]
    kill -0 "$AGENT_PID"
    [[ "$output" == *"pid $AGENT_PID still runs"* ]]
    [[ "$output" != *restarted* ]]
}

@test "mise prune step: a failed unlink skips the prune" {
    # Without the unlink, prune would run `rustup toolchain uninstall`.
    local jq_bin
    jq_bin="$(PATH="$REAL_PATH" command -v jq)" || skip "jq not installed"
    ln -s "$jq_bin" "$T/tools/jq"
    # shellcheck disable=SC2016  # $3 belongs to the stub script
    stub mise 'echo "mise $*" >> '"'$LOG'"'; [[ "$3" == ls ]] && exit 1; exit 0'

    run bd_run_step mise prune -y
    [[ $status -ne 0 ]]
    [[ "$output" == *"mise prune skipped"* ]]
    grep -q "ls --json rust" "$LOG"
    ! grep -q "mise prune" "$LOG"
}

@test "sync steps skip docker when the daemon does not answer" {
    stub docker 'exit 1'
    run bd_sync_steps
    [[ "$output" != *docker* ]]
}

@test "bin-doctor clean --sync --dry-run prints the sync plan and runs nothing" {
    stub mise "echo \"mise \$*\" >> '$LOG'"
    # shellcheck disable=SC2016  # $1 and $* belong to the stub script
    stub docker '[[ "$1" == info ]] && exit 0; echo "docker $*" >> '"'$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --sync --dry-run
    [[ $status -eq 0 ]]
    [[ "$output" == *"would run [mise] mise prune -y"* ]]
    [[ "$output" == *"would run [docker] docker image prune -f"* ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean prunes existing standard and agent caches, with bounded locking" {
    local standard="$HOME/.cache/uv" agent="$HOME/.cache/codex-tmp/uv-cache"
    mkdir -p "$standard" "$agent"
    stub_managed_uv "echo \"\$UV_LOCK_TIMEOUT|\$*\" >> '$LOG'"
    export UV_LOCK_TIMEOUT=300

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$(cat "$LOG")" == "10|cache prune --no-config --cache-dir $standard"$'\n'"10|cache prune --no-config --cache-dir $agent" ]]

    : > "$LOG"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --sync
    [[ $status -eq 0 ]]
    grep -qx "10|cache prune --no-config --cache-dir $standard" "$LOG"
}

@test "bin-doctor clean --sync --dry-run reports each existing cache without invoking uv" {
    local standard="$HOME/.cache/uv" agent="$HOME/.cache/codex-tmp/uv-cache"
    mkdir -p "$standard" "$agent"
    stub_managed_uv "echo \"uv \$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --sync --dry-run
    [[ $status -eq 0 ]]
    [[ "$output" == *"would run [uv]"*"--cache-dir $standard"* ]]
    [[ "$output" == *"would run [uv]"*"--cache-dir $agent"* ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean honors explicit cache and XDG roots without adding other caches" {
    local standard="$HOME/.cache/uv" agent="$HOME/.cache/codex-tmp/uv-cache"
    export XDG_CACHE_HOME="$HOME/cache home"
    mkdir -p "$standard" "$agent"
    make_uv_cache "$XDG_CACHE_HOME/uv"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$(cat "$LOG")" == "cache prune --no-config --cache-dir $XDG_CACHE_HOME/uv" ]]

    : > "$LOG"
    export UV_CACHE_DIR="$HOME/.cache/codex-tmp//./uv-cache/"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$(cat "$LOG")" == "cache prune --no-config --cache-dir $agent" ]]
}

@test "bin-doctor clean treats an empty or relative XDG_CACHE_HOME as unset, like uv" {
    local standard="$HOME/.cache/uv" agent="$HOME/.cache/codex-tmp/uv-cache" xdg
    mkdir -p "$standard" "$agent"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"
    for xdg in "" "relative/cache"; do
        : > "$LOG"
        run env XDG_CACHE_HOME="$xdg" "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
        [[ $status -eq 0 ]]
        [[ "$(cat "$LOG")" == "cache prune --no-config --cache-dir $standard"$'\n'"cache prune --no-config --cache-dir $agent" ]]
    done
}

@test "the pruned agent cache path matches the claude and codex UV_CACHE_DIR settings" {
    command -v yq >/dev/null 2>&1 || skip "yq not installed"
    local standard="$HOME/.cache/uv" agent="$HOME/.cache/codex-tmp/uv-cache" claude codex
    mkdir -p "$standard" "$agent"
    claude="$(yq '.claude.env.UV_CACHE_DIR' "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/claude.yaml")"
    codex="$(yq '[.. | select(tag == "!!map" and has("UV_CACHE_DIR")) | .UV_CACHE_DIR][0]' "$REAL_DOTFILES_DIR/chezmoi/.chezmoidata/codex.yaml")"
    # shellcheck disable=SC2016  # claude.yaml holds a literal ${HOME}
    claude="${claude/'${HOME}'/$HOME}"
    codex="${codex/#\~\//$HOME/}"
    [[ "$claude" == "$agent" ]]
    [[ "$codex" == "$agent" ]]
    stub_managed_uv "echo \"\$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --dry-run
    [[ $status -eq 0 ]]
    [[ "$output" == *"--cache-dir $claude"* ]]
    [[ "$output" == *"--cache-dir $codex"* ]]
}

@test "bin-doctor clean skips any top-level cache symlink without walking package data" {
    local entry cache="$HOME/.cache/uv"
    make_uv_cache "$cache"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"
    for entry in other .hidden ..hidden; do
        ln -s "$HOME/missing" "$cache/$entry"
        run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
        [ "$status" -eq 0 ]
        [[ "$output" == *"skipped [uv] invalid cache root"* ]]
        [ ! -s "$LOG" ]
        rm "$cache/$entry"
    done
    ln -s "$HOME/missing" "$cache/wheels-v8/package"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [ "$status" -eq 0 ]
    [ "$(< "$LOG")" = "cache prune --no-config --cache-dir $cache" ]
}

@test "bin-doctor clean never prunes a directory based on .lock or a generic cache tag alone" {
    local custom="$HOME/project"
    mkdir -p "$custom" "$HOME/.cache/uv"
    : > "$custom/.lock"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"
    export UV_CACHE_DIR="$custom"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped [uv] invalid cache root"* ]]
    [ ! -s "$LOG" ]

    printf 'Signature: 8a477f597d28d172789f06886806bc55' > "$custom/CACHEDIR.TAG"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped [uv] invalid cache root"* ]]
    [ ! -s "$LOG" ]

    # A versioned directory passes the custom-root allowlist but is not a uv bucket.
    mkdir "$custom/photos-v2"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped [uv] invalid cache root"* ]]
    [ ! -s "$LOG" ]

    rm -r "$custom/photos-v2"
    : > "$custom/wheels-v1"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped [uv] invalid cache root"* ]]
    [ ! -s "$LOG" ]
}

@test "bin-doctor clean rejects project markers even at an otherwise valid cache path" {
    local root marker override
    stub_managed_uv "echo \"\$*\" >> '$LOG'"
    for root in "$HOME/.cache/uv" "$HOME/.cache/codex-tmp/uv-cache" "$HOME/custom" "$HOME/.config/uv"; do
        make_uv_cache "$root"
        if [[ "$root" == "$HOME/.config/uv" ]]; then
            override="XDG_CACHE_HOME=$HOME/.config"
        else
            override="UV_CACHE_DIR=$root"
        fi
        for marker in .git Cargo.toml pyproject.toml package.json uv.lock setup.py uv.toml pyvenv.cfg; do
            : > "$root/$marker"
            run env "$override" "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
            [ "$status" -eq 0 ]
            [[ "$output" == *"skipped [uv] invalid cache root"* ]]
            [ ! -s "$LOG" ]
            rm "$root/$marker"
        done
    done
}

@test "bin-doctor clean accepts only a valid tag on explicit custom caches" {
    export UV_CACHE_DIR="$HOME/custom"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"
    make_uv_cache "$UV_CACHE_DIR"
    printf 'not a cache' > "$UV_CACHE_DIR/CACHEDIR.TAG"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [ "$status" -eq 0 ]
    [ ! -s "$LOG" ]

    make_uv_cache "$UV_CACHE_DIR"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [ "$status" -eq 0 ]
    [ "$(< "$LOG")" = "cache prune --no-config --cache-dir $UV_CACHE_DIR" ]
}

@test "bin-doctor clean rejects a complete custom cache outside HOME" {
    local outside="$T/outside"
    mkdir -p "$HOME/.cache/uv"
    make_uv_cache "$outside"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"

    run env UV_CACHE_DIR="$outside" "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$output" == *"skipped [uv] invalid cache root"*"$outside"* ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean rejects a complete custom cache that lost its lock marker" {
    local custom="$HOME/custom"
    make_uv_cache "$custom"
    rm "$custom/.lock"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"

    run env UV_CACHE_DIR="$custom" "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$output" == *"skipped [uv] invalid cache root"*"$custom"* ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean rejects an empty UV_CACHE_DIR" {
    stub_managed_uv "echo \"\$*\" >> '$LOG'"
    run env UV_CACHE_DIR="" "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$output" == *"skipped [uv] invalid cache root"* ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean never prunes a custom cache that holds an entry uv did not create" {
    local custom="$HOME/.cache"
    make_uv_cache "$custom"
    mkdir -p "$custom/mise"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"

    run env UV_CACHE_DIR="$custom" "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$output" == *"skipped [uv] invalid cache root"*"$custom"* ]]
    [[ ! -s "$LOG" ]]
    [[ -d "$custom/mise" ]]
}

@test "bd_run_step fails closed on an unrouted uv step" {
    stub uv "echo \"uv \$*\" >> '$LOG'"
    run bd_run_step uv cache prune --x
    [[ $status -eq 1 ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor outdated runs the uv tool report" {
    stub uv "echo \"uv \$*\" >> '$LOG'"
    run "$REAL_DOTFILES_DIR/bin/bin-doctor" outdated
    [[ $status -eq 0 ]]
    [[ "$output" != *"not routed"* && "$output" != *failed* ]]
    [ "$(< "$LOG")" = "uv tool list --outdated" ]
}

@test "bin-doctor clean rejects a symlink ancestor and continues with the safe cache" {
    local standard="$HOME/.cache/uv" agent="$HOME/.cache/codex-tmp/uv-cache"
    mkdir -p "$standard" "$T/elsewhere/uv-cache"
    ln -s "$T/elsewhere" "$HOME/.cache/codex-tmp"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$output" == *"skipped [uv] invalid cache root"*"$agent"* ]]
    [[ "$(cat "$LOG")" == "cache prune --no-config --cache-dir $standard" ]]
}

@test "bin-doctor clean does not initialize a missing cache or follow a lock symlink" {
    local standard="$HOME/.cache/uv" agent="$HOME/.cache/codex-tmp/uv-cache"
    mkdir -p "$agent"
    ln -s "$T/elsewhere" "$agent/.lock"
    stub_managed_uv "echo \"\$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$output" == *"skipped [uv] invalid cache root"*"$agent"* ]]
    [[ ! -e "$standard" && ! -e "$T/elsewhere" && ! -s "$LOG" ]]
}

@test "bin-doctor clean reports lock errors that are not timeouts and continues with other caches" {
    local standard="$HOME/.cache/uv" agent="$HOME/.cache/codex-tmp/uv-cache"
    mkdir -p "$standard" "$agent"
    stub_managed_uv "echo \"\$*\" >> '$LOG'
if [[ \$5 == '$standard' ]]; then
    echo 'error: Permission denied when waiting for lock' >&2
    exit 2
fi"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 1 ]]
    [[ "$output" == *"Permission denied when waiting for lock"* ]]
    [[ "$output" != *"skipped [uv]"* ]]
    [[ "$(cat "$LOG")" == "cache prune --no-config --cache-dir $standard"$'\n'"cache prune --no-config --cache-dir $agent" ]]
}

@test "bin-doctor clean rejects an unknown flag and runs nothing" {
    stub uv "echo \"uv \$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --dryrun
    [[ $status -eq 2 ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean rejects an extra argument after --dry-run and runs nothing" {
    stub uv "echo \"uv \$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --dry-run unexpected
    [[ $status -eq 2 ]]
    [[ "$output" != *"would run"* ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean runs every step and fails when one step fails" {
    mkdir -p "$HOME/.cache/uv"
    stub_managed_uv "echo \"uv \$*\" >> '$LOG'; exit 1"
    stub npm "echo \"npm \$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 1 ]]
    grep -qx "uv cache prune --no-config --cache-dir $HOME/.cache/uv" "$LOG"
    grep -qx "npm cache verify" "$LOG"
}

@test "bin-doctor clean runs bun's cache clear from a directory with a package.json" {
    # bun 1.3 refuses `bun pm cache rm` outside a project, even for the global cache.
    # shellcheck disable=SC2016  # $* belongs to the stub script
    stub bun '[[ -f package.json ]] || { echo "error: No package.json was found" >&2; exit 1; }; echo "bun $*" >> '"'$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    grep -qx "bun pm cache rm" "$LOG"
}

@test "bin-doctor clean --dry-run still names bun's real cache command" {
    stub bun "echo \"bun \$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --dry-run
    [[ "$output" == *"would run [bun] bun pm cache rm"* ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean reports a busy uv cache lock as a skip, not a failure" {
    # A running uvx MCP server or uv run daemon holds a shared lock for its whole life.
    mkdir -p "$HOME/.cache/uv" "$HOME/.cache/codex-tmp/uv-cache"
    stub_managed_uv "echo \"\$5\" >> '$LOG'
if [[ \$5 == '$HOME/.cache/uv' ]]; then
    echo 'error: Timeout (10s) when waiting for lock on \`$HOME/.cache/uv\` at \`$HOME/.cache/uv/.lock\`, is another uv process running?' >&2
    exit 2
fi"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --sync
    [[ $status -eq 0 ]]
    [[ "$output" == *"skipped [uv]"*"cache lock"* ]]
    [[ "$output" != *"✗ [uv]"* ]]
    [[ "$(cat "$LOG")" == "$HOME/.cache/uv"$'\n'"$HOME/.cache/codex-tmp/uv-cache" ]]
}

@test "bin-doctor clean still fails a uv prune error that is not a busy lock" {
    mkdir -p "$HOME/.cache/uv"
    stub_managed_uv 'echo "error: permission denied" >&2; exit 2'

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 1 ]]
    [[ "$output" == *"permission denied"* ]]
    [[ "$output" == *"✗ [uv] uv cache prune failed"* ]]
}

@test "bin-doctor clean never uses PATH uv if the configured pin is not installed" {
    mkdir -p "$HOME/.cache/uv"
    write_uv_pin
    stub uv "echo \"stale uv \$*\" >> '$LOG'"

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean --dry-run
    [[ $status -eq 1 ]]
    [[ "$output" == *"uv"*"1.2.3"* ]]
    [[ "$output" != *"would run [uv]"* ]]
    [[ ! -s "$LOG" ]]
}

@test "bin-doctor clean rejects a relative override instead of pruning default caches" {
    mkdir -p "$HOME/.cache/uv" "$HOME/.cache/codex-tmp/uv-cache"
    stub_managed_uv "echo \"uv \$*\" >> '$LOG'"
    export UV_CACHE_DIR=relative

    run "$REAL_DOTFILES_DIR/bin/bin-doctor" clean
    [[ $status -eq 0 ]]
    [[ "$output" == *"skipped [uv] invalid cache root"*": relative"* ]]
    [[ ! -s "$LOG" ]]
}

# ── bd_bootstrap_path ───────────────────────────────────────────────

@test "bd_bootstrap_path puts mise shims first and linuxbrew HOME rustup ahead of linuxbrew HOME bin" {
    unset BIN_DOCTOR_KEEP_PATH
    mkdir -p "$HOME/.linuxbrew/bin" "$HOME/.linuxbrew/opt/rustup/bin" "$XDG_DATA_HOME/mise/shims"
    export PATH="$BASE_PATH"

    bd_bootstrap_path

    local idx_shims idx_rustup idx_brew
    idx_shims=$(tr ':' '\n' <<< "$PATH" | grep -nxF "$XDG_DATA_HOME/mise/shims" | head -1 | cut -d: -f1)
    idx_rustup=$(tr ':' '\n' <<< "$PATH" | grep -nxF "$HOME/.linuxbrew/opt/rustup/bin" | head -1 | cut -d: -f1)
    idx_brew=$(tr ':' '\n' <<< "$PATH" | grep -nxF "$HOME/.linuxbrew/bin" | head -1 | cut -d: -f1)

    [[ -n "$idx_shims" && -n "$idx_rustup" && -n "$idx_brew" ]]
    [[ "$idx_shims" -lt "$idx_rustup" ]]
    [[ "$idx_rustup" -lt "$idx_brew" ]]
}

# ── CLI check ────────────────────────────────────────────────────────

@test "bin-doctor check exits 0 when every binary has one path" {
    run env BIN_DOCTOR_PACKAGES="$PKGS" BIN_DOCTOR_ALLOW="$ALLOW" "$REAL_DOTFILES_DIR/bin/bin-doctor" check
    [[ $status -eq 0 ]]
    [[ "$output" == *"one install path"* ]]
}

@test "bin-doctor check exits 1 and names the fix for each category" {
    exe "$T/.linuxbrew/bin/jq"
    exe "$XDG_DATA_HOME/mise/installs/aqua-jq/1.8/jq"
    export PATH="$T/.linuxbrew/bin:$XDG_DATA_HOME/mise/installs/aqua-jq/1.8:$BASE_PATH"

    run env BIN_DOCTOR_PACKAGES="$PKGS" BIN_DOCTOR_ALLOW="$ALLOW" "$REAL_DOTFILES_DIR/bin/bin-doctor" check
    [[ $status -eq 1 ]]
    [[ "$output" == *"shadow — fix:"* ]]
    [[ "$output" == *"1 finding(s)"* ]]
}

# ── repo wiring ──────────────────────────────────────────────────────

@test "the shipped allowlist gives every entry a known kind" {
    local line
    while IFS= read -r line; do
        line="${line%%#*}"
        line="${line// /}"
        [[ -z "$line" ]] && continue
        [[ "$line" =~ ^(brew|cargo|uv|npm|shadow):[^:]+$ ]] || {
            echo "bad allowlist line: $line" >&2
            return 1
        }
    done < "$REAL_DOTFILES_DIR/packages/bin-doctor.allow"
}

@test "the weekly job runs bin-doctor clean on both platforms, resolved to the primary clone" {
    [[ -n "$CHEZMOI" ]] || skip "chezmoi not installed"
    local src="$REAL_DOTFILES_DIR/chezmoi" rendered primary_root
    export HOME="$REAL_HOME"
    export PATH="$REAL_PATH"
    # A mise shim finds its tools under XDG_DATA_HOME, so chezmoi needs the real value.
    if [[ -n "$REAL_XDG_DATA_HOME" ]]; then export XDG_DATA_HOME="$REAL_XDG_DATA_HOME"; else unset XDG_DATA_HOME; fi
    command -v git >/dev/null 2>&1 || skip "git not installed"
    # A worktree's git-common-dir points at the main repo's .git, so its
    # parent is the primary clone — not this worktree, even though the
    # template renders from this worktree's chezmoi source.
    primary_root="$(dirname "$(git -C "$REAL_DOTFILES_DIR" rev-parse --path-format=absolute --git-common-dir)")"
    rendered=$("$CHEZMOI" --source "$src" execute-template < "$src/dot_config/systemd/user/bin-doctor-clean.service.tmpl")
    [[ "$rendered" == *"ExecStart=\"$primary_root/bin/bin-doctor\" clean"* ]]
    grep -qx "OnCalendar=weekly" "$src/dot_config/systemd/user/bin-doctor-clean.timer"
    grep -qx "Persistent=true" "$src/dot_config/systemd/user/bin-doctor-clean.timer"
    rendered=$("$CHEZMOI" --source "$src" execute-template < "$src/Library/LaunchAgents/com.dotfiles.bin-doctor-clean.plist.tmpl")
    [[ "$rendered" == *"<string>$primary_root/bin/bin-doctor</string>"* ]]
    [[ "$rendered" == *"<string>clean</string>"* ]]
}

@test "chezmoiignore keeps each platform's job off the other platform" {
    local ignore="$REAL_DOTFILES_DIR/chezmoi/.chezmoiignore"
    grep -q 'Library/LaunchAgents/com.dotfiles.bin-doctor-clean.plist' "$ignore"
    grep -q '.config/systemd/user/bin-doctor-clean.timer' "$ignore"
    grep -q '.config/systemd/user/bin-doctor-clean.service' "$ignore"
}
