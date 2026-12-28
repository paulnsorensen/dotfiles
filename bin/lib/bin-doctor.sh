# shellcheck shell=bash
# bin-doctor.sh — find binaries that bypass the one-install-path contract, and
# run the package managers' own cache cleanups.
#
# The contract: mise (chezmoi/dot_config/mise/config.toml) owns every tool it
# can pin; packages/packages.yaml owns the brew/cask/npm/uv/cargo/gh-extension
# remainder. A binary from any other path is a finding. Two copies of one
# command from two managers is a finding even when the right one wins PATH,
# because the loser silently takes over the day PATH order changes.
#
# Check functions print findings as TSV lines: <category>\t<name>\t<detail>.
# The bin/bin-doctor CLI formats them. Nothing here uninstalls anything.
#
# Functions only — sourcing also loads managed-uv.sh and has no other side
# effects. Written for bash 3.2 (macOS /bin/bash): no associative arrays, no
# ${var,,}, no mapfile.

# shellcheck source=bin/lib/managed-uv.sh
source "$(dirname "${BASH_SOURCE[0]}")/managed-uv.sh" || return 1

# bd_resolve <path> — follow every symlink in <path> (portable stand-in for
# GNU `readlink -f`, which BSD readlink lacks). A relative link target stays
# joined to its link's directory without `..` normalization: callers only
# match path fragments, and skipping `cd -P` keeps a PATH scan fork-light.
bd_resolve() {
    local path="$1" target
    while [[ -L "$path" ]]; do
        target="$(readlink "$path")" || return 1
        if [[ "$target" == /* ]]; then
            path="$target"
        else
            path="${path%/*}/$target"
        fi
    done
    printf '%s\n' "$path"
}

# bd_manager_of <path> — name the manager that owns the command at <path>.
# Classify the unresolved path first: mise shims resolve to the mise binary
# itself (a brew file), and dotfiles wrappers deliberately shadow real tools.
bd_manager_of() {
    local path="$1" resolved cargo_home
    cargo_home="${CARGO_HOME:-$HOME/.cargo}"
    case "$path" in
        "${DOTFILES_DIR:-$HOME/Dev/dotfiles}"/bin/*) echo wrapper; return ;;
        */mise/shims/*) echo mise; return ;;
    esac
    resolved="$(bd_resolve "$path")"
    case "${resolved##*/}" in
        rustup | rustup-init) echo rustup; return ;;
    esac
    case "$resolved" in
        */opt/rustup/* | */Cellar/rustup/*) echo rustup ;;
        "$HOME"/.bun/*) echo bun ;;
        */lib/node_modules/*) echo npm ;;
        */mise/installs/*) echo mise ;;
        */uv/tools/*) echo uv ;;
        */pipx/venvs/*) echo pipx ;;
        */Cellar/* | */Caskroom/* | /opt/homebrew/* | */.linuxbrew/*) echo brew ;;
        "$cargo_home"/bin/*) echo cargo ;;
        "${GOBIN:-$HOME/go/bin}"/*) echo go ;;
        /usr/* | /bin/* | /sbin/* | /System/* | /snap/*) echo system ;;
        "$HOME"/.local/bin/*) echo local ;;
        *) echo other ;;
    esac
}

# bd_path_dirs — the unique, existing directories on PATH, in PATH order.
bd_path_dirs() {
    local dir seen=":"
    local IFS=:
    for dir in $PATH; do
        [[ -n "$dir" && -d "$dir" ]] || continue
        [[ "$seen" == *":$dir:"* ]] && continue
        seen="$seen$dir:"
        printf '%s\n' "$dir"
    done
}

# bd_mise_bin_dirs — mise's active bin dirs, one per line, minus any that
# resolve into $CARGO_HOME/bin. mise's `rust` entry is a symlink there, so
# counting it would claim every `cargo install` binary for mise too.
bd_mise_bin_dirs() {
    local dir cargo_bin
    command -v mise >/dev/null 2>&1 || return 0
    cargo_bin="${CARGO_HOME:-$HOME/.cargo}/bin"
    mise bin-paths 2>/dev/null | while IFS= read -r dir; do
        [[ "$(bd_resolve "$dir")" == "$cargo_bin"* ]] && continue
        [[ "$dir" == "$cargo_bin"* ]] && continue
        printf '%s\n' "$dir"
    done
}

# bd_check_shadows [allow-file] — one `shadow` finding per command that two
# or more managers provide. System copies (/usr/bin and friends) and dotfiles
# wrappers are expected and never count. A mise shim stands for the file it
# forwards to: the command in the first real mise bin dir that holds it. A
# shim with no such file only forwards to another manager's copy and is
# skipped. The detail lists each manager's first copy as manager=path, in
# PATH order, so the winner comes first.
bd_check_shadows() {
    local allow="${1:-}" dir entry name path manager managers copies current
    local mise_dirs hits
    mise_dirs="$(bd_mise_bin_dirs)"
    hits="$(
        bd_path_dirs | while IFS= read -r dir; do
            case "$dir" in
                (/usr/* | /bin | /sbin | /System/* | /snap/*) continue ;;
                ("${DOTFILES_DIR:-$HOME/Dev/dotfiles}"/bin) continue ;;
            esac
            for entry in "$dir"/*; do
                [[ -f "$entry" && -x "$entry" ]] || continue
                name="${entry##*/}"
                if [[ "$dir" == */mise/shims ]]; then
                    entry="$(bd__find_in_dirs "$name" "$mise_dirs")" || continue
                fi
                printf '%s\t%s\n' "$name" "$entry"
            done
        done
    )"
    [[ -n "$hits" ]] || return 0
    printf '%s\n' "$hits" | awk -F'\t' '
        { name[NR] = $1; line[NR] = $0; count[$1]++ }
        END { for (i = 1; i <= NR; i++) if (count[name[i]] > 1) print line[i] }
    ' | sort -s -t"$(printf '\t')" -k1,1 | {
        current=""
        managers=""
        copies=""
        while IFS=$'\t' read -r name path; do
            if [[ "$name" != "$current" ]]; then
                bd__emit_shadow "$allow" "$current" "$managers" "$copies"
                current="$name"
                managers=""
                copies=""
            fi
            manager="$(bd_manager_of "$path")"
            case "$manager" in system | wrapper) continue ;; esac
            [[ " $managers " == *" $manager "* ]] && continue
            managers="${managers:+$managers }$manager"
            copies="${copies:+$copies, }$manager=$path"
        done
        bd__emit_shadow "$allow" "$current" "$managers" "$copies"
    }
}

# bd__find_in_dirs <name> <newline-separated dirs> — print <dir>/<name> for
# the first dir that holds an executable <name>; fail when none does.
bd__find_in_dirs() {
    local name="$1" dir
    while IFS= read -r dir; do
        [[ -n "$dir" && -x "$dir/$name" ]] && { printf '%s\n' "$dir/$name"; return 0; }
    done <<< "$2"
    return 1
}

bd__emit_shadow() {
    local allow="$1" name="$2" managers="$3" copies="$4"
    [[ -n "$name" ]] || return 0
    # shellcheck disable=SC2086  # word-split the space-joined manager list
    set -- $managers
    [[ $# -ge 2 ]] || return 0
    bd_allowed "$allow" shadow "$name" && return 0
    printf 'shadow\t%s\t%s\n' "$name" "$copies"
}

# bd_declared <packages.yaml> <source> — the names packages.yaml declares for
# <source> (brew covers bare strings, `source: brew`, cask, and tap entries).
# Both the key and any `pkg:` value are printed, since npm/uv entries install
# under their package name.
bd_declared() {
    local file="$1" source="$2"
    command -v yq >/dev/null 2>&1 || return 1
    [[ -f "$file" ]] || return 1
    if [[ "$source" == brew ]]; then
        yq -r '.packages[] | select(kind == "scalar")' "$file"
        yq -r '.packages[] | select(kind == "map") | to_entries[0] | select((.value.source // "brew") == "brew" or .value.source == "cask" or .value.source == "tap") | .key' "$file"
    else
        yq -r ".packages[] | select(kind == \"map\") | to_entries[0] | select(.value.source == \"$source\") | (.key, (.value.pkg // \"\"))" "$file" | grep -v '^$'
    fi
}

# bd_allowed <allow-file> <kind> <name> — succeed when the allowlist accepts
# <kind>:<name>. Lines look like `brew:docker  # reason`; <kind> is a manager
# name or `shadow`.
bd_allowed() {
    local file="$1" manager="$2" name="$3"
    [[ -f "$file" ]] || return 1
    sed 's/#.*//' "$file" | tr -d ' \t' | grep -qxF "$manager:$name"
}

# bd__strays <category> <manager> <allow-file> <declared> <installed> — one
# finding per installed name that is neither declared nor allowlisted.
bd__strays() {
    local category="$1" manager="$2" allow="$3" declared="$4" installed="$5" name
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        grep -qxF -- "$name" <<< "$declared" && continue
        bd_allowed "$allow" "$manager" "$name" && continue
        printf '%s\t%s\t%s\n' "$category" "$name" "$manager install not declared in packages.yaml"
    done <<< "$installed"
}

# bd_cargo_install_list — `cargo install --list` as TSV: <crate>\t<bin>.
bd_cargo_install_list() {
    command -v cargo >/dev/null 2>&1 || return 0
    cargo install --list 2>/dev/null | awk '
        /^[^ \t]/ { crate = $1; next }
        /^[ \t]+/ { gsub(/^[ \t]+/, ""); print crate "\t" $0 }
    '
}

# bd_check_cargo <packages.yaml> <allow-file> — stray crates, stale install
# metadata (cargo lists a binary that is gone), and untracked files in
# $CARGO_HOME/bin that no crate owns and that are not rustup proxies.
bd_check_cargo() {
    local file="$1" allow="$2" bin_dir list list_bins declared crate bin entry name
    command -v cargo >/dev/null 2>&1 || return 0
    bin_dir="${CARGO_HOME:-$HOME/.cargo}/bin"
    list="$(bd_cargo_install_list)"
    list_bins="$(cut -f2 <<< "$list")"
    declared="$(bd_declared "$file" cargo || true)"
    bd__strays cargo-stray cargo "$allow" "$declared" "$(printf '%s\n' "$list" | cut -f1 | sort -u)"
    while IFS=$'\t' read -r crate bin; do
        [[ -n "$crate" ]] || continue
        [[ -e "$bin_dir/$bin" ]] && continue
        printf 'cargo-stale\t%s\t%s\n' "$crate" "cargo lists $bin but $bin_dir/$bin is missing"
    done <<< "$list"
    [[ -d "$bin_dir" ]] || return 0
    for entry in "$bin_dir"/*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        name="${entry##*/}"
        grep -qxF -- "$name" <<< "$list_bins" && continue
        [[ "$(bd_manager_of "$entry")" == rustup ]] && continue
        bd_allowed "$allow" cargo "$name" && continue
        printf 'cargo-untracked\t%s\t%s\n' "$name" "$entry is owned by no installed crate"
    done
}

# bd_check_uv <packages.yaml> <allow-file> — uv tools not in packages.yaml.
bd_check_uv() {
    local installed
    command -v uv >/dev/null 2>&1 || return 0
    installed="$(uv tool list 2>/dev/null | awk '/^[^ \t-]/ { print $1 }')"
    bd__strays uv-stray uv "$2" "$(bd_declared "$1" uv || true)" "$installed"
}

# bd_check_npm <packages.yaml> <allow-file> — global npm packages (active
# prefix only) not in packages.yaml. npm and corepack ship with node.
bd_check_npm() {
    local installed
    command -v npm >/dev/null 2>&1 || return 0
    installed="$(npm ls -g --depth=0 --parseable 2>/dev/null |
        sed -n 's|.*/node_modules/||p' | grep -vxE 'npm|corepack' || true)"
    bd__strays npm-stray npm "$2" "$(bd_declared "$1" npm || true)" "$installed"
}

# bd_check_brew <packages.yaml> <allow-file> — brew leaves not declared, and
# the `rust` formula installed beside rustup (two toolchains, one PATH).
bd_check_brew() {
    local leaves declared name short
    command -v brew >/dev/null 2>&1 || return 0
    leaves="$(brew leaves 2>/dev/null || true)"
    declared="$(bd_declared "$1" brew || true)"
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        short="${name##*/}"
        grep -qxF -e "$name" -e "$short" <<< "$declared" && continue
        bd_allowed "$2" brew "$short" && continue
        printf 'brew-stray\t%s\t%s\n' "$name" "brew leaf not declared in packages.yaml or the allowlist"
    done <<< "$leaves"
    if grep -qxF rust <<< "$leaves" && brew list --formula rustup >/dev/null 2>&1; then
        printf 'conflict\t%s\t%s\n' rust "brew formula rust shadows the rustup toolchains"
    fi
}

# bd_check_unmanaged — managers packages.yaml has no source for. Every
# binary they installed is outside the contract.
bd_check_unmanaged() {
    local go_bin entry name
    if command -v pipx >/dev/null 2>&1; then
        pipx list --short 2>/dev/null | while read -r name _; do
            [[ -n "$name" ]] && printf 'unmanaged\t%s\t%s\n' "$name" "pipx install; packages.yaml has no pipx source (use source: uv)"
        done
    fi
    go_bin="${GOBIN:-$HOME/go/bin}"
    if [[ -d "$go_bin" ]]; then
        for entry in "$go_bin"/*; do
            [[ -f "$entry" ]] || continue
            printf 'unmanaged\t%s\t%s\n' "${entry##*/}" "go install in $go_bin; packages.yaml has no go source"
        done
    fi
    if [[ -d "$HOME/.bun/bin" ]]; then
        for entry in "$HOME/.bun/bin"/*; do
            name="${entry##*/}"
            case "$name" in bun | bunx | '*') continue ;; esac
            printf 'unmanaged\t%s\t%s\n' "$name" "bun global install; packages.yaml has no bun source"
        done
    fi
}

# bd_clean_steps — the cache cleanups to run on this machine, one per line as
# <manager>\t<command>. Each command only deletes data its manager can
# re-download or rebuild, runs without a prompt, and leaves installed
# versions alone. Managers that are not installed are skipped.
#
# Cargo has no step. `cargo cache --autoclean` deletes all of
# ~/.cargo/registry/src, and a running build compiles each registry crate with
# its source directory as the working directory. A clean during a build fails
# it with "No such file or directory". Cargo 1.88+ runs its own automatic GC,
# which deletes only sources that no build used for a month.
bd_clean_steps() {
    if command -v brew >/dev/null 2>&1; then
        printf 'brew\tbrew cleanup --prune=30\n'
    fi
    if command -v mise >/dev/null 2>&1; then
        printf 'mise\tmise cache prune\n'
    fi
    if command -v uv >/dev/null 2>&1 || command -v mise >/dev/null 2>&1 ||
        managed_mise_config_present; then
        printf 'uv\tuv cache prune\n'
    fi
    command -v npm >/dev/null 2>&1 && printf 'npm\tnpm cache verify\n'
    command -v pnpm >/dev/null 2>&1 && printf 'pnpm\tpnpm store prune\n'
    command -v bun >/dev/null 2>&1 && printf 'bun\tbun pm cache rm\n'
    command -v go >/dev/null 2>&1 && printf 'go\tgo clean -cache -testcache\n'
    return 0
}

# bd_sync_steps — the cleanups `dots sync` runs: the clean steps, plus
# `mise prune` and the Docker prunes. The user starts a sync by hand, so it
# may uninstall unpinned mise versions; the weekly timer job must not.
# Docker keeps tagged images, because -a would delete the devbox image.
bd_sync_steps() {
    bd_clean_steps
    if command -v mise >/dev/null 2>&1; then
        printf 'mise\tmise prune -y\n'
    fi
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        printf 'docker\tdocker image prune -f\n'
        printf 'docker\tdocker builder prune -f --filter unused-for=168h\n'
    fi
    return 0
}

# bd_run_step <argv...> — run one clean step. Some steps need a wrapper; the
# plan still prints the real command.
bd_run_step() {
    case "$*" in
        "bun pm cache rm") bd_bun_cache_rm ;;
        "mise prune -y") bd_mise_prune ;;
        # bd_uv_cache_prune owns uv cache commands: root checks, the managed pin
        # and the lock timeout.
        "uv cache "*)
            echo "bin-doctor: uv step is not routed through bd_uv_cache_prune: $*" >&2
            return 1 ;;
        *) "$@" ;;
    esac
}

# bd_mise_prune — run `mise prune -y` only after bd_unlink_mise_rust succeeds.
# If the unlink fails, prune could uninstall rustup toolchains, so skip it.
# bd_refresh_stale_agents runs first, so a restarted agent server no longer
# keeps its old version.
# Both prune calls trust the tracked manifest. mise keeps every version that an
# untrusted config needed before, so each pin bump would leave the old version.
bd_mise_prune() {
    if ! bd_unlink_mise_rust; then
        echo "bin-doctor: could not unlink the unused mise rust installs; mise prune skipped" >&2
        return 1
    fi
    local manifest="${DOTFILES_DIR:-$HOME/Dev/dotfiles}/chezmoi/dot_config/mise/config.toml"
    local -x MISE_TRUSTED_CONFIG_PATHS="${MISE_TRUSTED_CONFIG_PATHS:+$MISE_TRUSTED_CONFIG_PATHS:}$manifest"
    bd_refresh_stale_agents
    mise prune -y
}

# bd_kept_running — print <pid>\t<tool@version> for each old mise version that
# `mise prune` keeps because a running process was started from it. mise
# reports this only as text, so parse its dry run without colour codes.
bd_kept_running() {
    mise prune --dry-run --tools 2>&1 |
        sed -E $'s/\x1b\\[[0-9;]*m//g' |
        sed -nE $'s/.* ([^ ]+@[^ ]+) is kept: still running as pid ([0-9]+).*/\\2\t\\1/p'
}

# bd_refresh_stale_agents — move agents off old mise versions before a prune.
# The devbox Remote Control server (`claude remote-control` under
# /opt/devbox/rc-loop) is stopped: rc-loop starts it again through the mise
# shims, so it comes back on the pinned version, and session-salvage resumes
# the sessions it hosted. An interactive session has no supervisor, and a stop
# would end its turn, so it is only reported with a way to restart it.
# Never fails: a session that keeps its version only delays that prune.
bd_refresh_stale_agents() {
    local pid tool args parent
    while IFS=$'\t' read -r pid tool; do
        args="$(ps -o args= -p "$pid" 2>/dev/null)" || continue
        parent="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
        parent="$(ps -o args= -p "${parent:-0}" 2>/dev/null)"
        if [[ "$args" == *"claude remote-control"* && "$parent" == *rc-loop* ]]; then
            if kill -TERM "$pid" 2>/dev/null && bd_wait_exit "$pid" 30; then
                echo "bin-doctor: restarted the Remote Control server (pid $pid, $tool); rc-loop starts it on the pinned version"
            else
                echo "bin-doctor: could not stop the Remote Control server (pid $pid, $tool); mise keeps its version" >&2
            fi
        else
            bd_report_stale_agent "$pid" "$tool"
        fi
    done < <(bd_kept_running)
    return 0
}

# bd_wait_exit <pid> <seconds> — wait until the process ends.
bd_wait_exit() {
    local pid="$1" tries=$(($2 * 10))
    while kill -0 "$pid" 2>/dev/null; do
        ((tries-- > 0)) || return 1
        sleep 0.1
    done
}

# bd_report_stale_agent <pid> <tool@version> — name an interactive agent that
# still runs an old version. Claude records its session id and tmux pane in
# ~/.claude/sessions/<pid>.json, so a Claude session gets its resume command.
bd_report_stale_agent() {
    local pid="$1" tool="$2" file="$HOME/.claude/sessions/$1.json" sid="" pane=""
    if [[ -r "$file" ]] && command -v jq >/dev/null 2>&1; then
        sid="$(jq -r '.sessionId // empty' "$file" 2>/dev/null)"
        pane="$(jq -r '.tmux // empty' "$file" 2>/dev/null)"
    fi
    local hint="restart it to use the pinned version"
    [[ -n "$sid" ]] && hint="to use the pinned version, exit it and run: claude --resume $sid"
    echo "bin-doctor: pid $pid still runs $tool${pane:+ in tmux $pane}; $hint" >&2
}

# bd_unlink_mise_rust — rustup owns the Rust toolchains. A mise rust install is
# only a symlink to $CARGO_HOME/bin, but `mise prune` removes an unused one with
# `rustup toolchain uninstall`. Remove each symlink that no config selects, so
# prune never uninstalls a rustup toolchain. A selected version keeps its link.
bd_unlink_mise_rust() {
    local json path rc=0
    command -v jq >/dev/null 2>&1 || return 1
    json="$(mise -C "$HOME" ls --json rust)" || return 1
    while IFS= read -r path; do
        if [[ -L "$path" ]]; then rm -f -- "$path" || rc=1; fi
    done < <(jq -r '.[]? | select(.source == null) | .install_path // empty' <<< "$json")
    return "$rc"
}

# bd_bun_cache_rm — bun 1.3 exits 1 on `bun pm cache rm` when the working
# directory has no package.json, although the command clears the global cache.
bd_bun_cache_rm() {
    local dir rc=0
    dir="$(mktemp -d "${TMPDIR:-/tmp}/bd-bun.XXXXXX")" || return 1
    printf '{}\n' > "$dir/package.json"
    (cd "$dir" && bun pm cache rm) || rc=$?
    rm -rf "$dir"
    return "$rc"
}

# bd_uv_cache_path PATH — print the absolute directory without following
# links. Return 1 for an absent path and 2 for an unsafe path.
bd_uv_cache_path() {
    local path="$1" root="" part
    [[ "$path" == /* && "$path" != *$'\n'* ]] || return 2
    while [[ -n "$path" ]]; do
        path=${path#/}
        part=${path%%/*}
        path=${path#"$part"}
        case "$part" in
            "" | .) continue ;;
            ..) root=${root%/*}; continue ;;
        esac
        root="$root/$part"
        [[ ! -L "$root" ]] || return 2
        [[ -e "$root" ]] || return 1
        [[ -d "$root" && -x "$root" ]] || return 2
    done
    [[ -n "$root" ]] || return 2
    printf '%s\n' "$root"
}

# uv prune removes unrelated files in its target. A .lock or the generic
# CACHEDIR.TAG alone is not enough to identify a custom cache directory.
bd_uv_cache_safe() {
    local root="$1" standard="$2" agent="$3" entry name signature="" known=false custom=true
    [[ -O "$root" && -r "$root" ]] || return 1
    [[ "$root" == "$standard" || "$root" == "$agent" ]] && custom=false
    # Inspect only the top level. uv manages links inside its buckets.
    for entry in "$root"/* "$root"/.[!.]* "$root"/..?*; do
        [[ ! -L "$entry" ]] || return 1
        [[ -e "$entry" ]] || continue
        name=${entry##*/}
        case "$name" in
            .git | Cargo.toml | pyproject.toml | package.json | uv.lock | setup.py | uv.toml | pyvenv.cfg) return 1 ;;
            .lock | CACHEDIR.TAG | .gitignore)
                [[ -f "$entry" && -O "$entry" ]] || return 1 ;;
            .tmp*) ;;
            *)
                if [[ "$name" =~ ^(archive|built-wheels|interpreter|sdists|simple|wheels)-v[0-9]+$ ]]; then
                    [[ -d "$entry" && -O "$entry" ]] || return 1
                    known=true
                elif [[ "$custom" == true ]]; then
                    # uv prune deletes every entry it does not know, so a custom
                    # root may hold only what uv creates.
                    [[ "$name" =~ ^[a-z0-9-]+-v[0-9]+$ && -d "$entry" && -O "$entry" ]] || return 1
                fi ;;
        esac
    done
    [[ "$custom" == false ]] && return 0

    [[ "$known" == true && -f "$root/.lock" && -f "$root/CACHEDIR.TAG" ]] || return 1
    # uv writes the tag without a trailing newline.
    IFS= read -r -n 43 signature < "$root/CACHEDIR.TAG" || return 1
    [[ "$signature" == 'Signature: 8a477f597d28d172789f06886806bc55' ]]
}

# uv holds a shared cache lock while uv run or uvx is active. Prune must
# take the exclusive lock, never override it with --force. uv treats an empty
# or relative XDG_CACHE_HOME as unset, and so does this function.
bd_uv_cache_prune() {
    local dry_run="$1" path root home standard agent xdg rc failed=0 err uv lock_timeout=10
    local roots=() valid=()
    if ! home="$(bd_uv_cache_path "$HOME")"; then
        printf '↷ skipped [uv] invalid home directory: %q\n' "$HOME"
        return 0
    fi
    standard="$home/.cache/uv"
    agent="$home/.cache/codex-tmp/uv-cache"

    if [[ ${UV_CACHE_DIR+x} ]]; then
        roots=("$UV_CACHE_DIR")
    elif [[ -n "${XDG_CACHE_HOME:-}" && "$XDG_CACHE_HOME" == /* ]]; then
        if xdg="$(bd_uv_cache_path "$XDG_CACHE_HOME")"; then
            roots=("$xdg/uv")
            [[ "$xdg/uv" == "$standard" ]] && roots+=("$agent")
        else
            rc=$?
            ((rc == 1)) && return 0
            printf '↷ skipped [uv] invalid cache root: %q\n' "$XDG_CACHE_HOME"
            return 0
        fi
    else
        roots=("$standard" "$agent")
    fi

    for path in "${roots[@]}"; do
        if root="$(bd_uv_cache_path "$path")"; then
            if [[ "$root" != "$home/"* ]] || ! bd_uv_cache_safe "$root" "$standard" "$agent"; then
                printf '↷ skipped [uv] invalid cache root: %q\n' "$path"
                continue
            fi
            valid+=("$root")
        else
            rc=$?
            if ((rc == 2)); then
                printf '↷ skipped [uv] invalid cache root: %q\n' "$path"
            fi
        fi
    done
    ((${#valid[@]} > 0)) || return 0

    rc=0
    uv="$(managed_uv_binary uv)" || rc=$?
    if ((rc == 127)); then
        printf '↷ skipped [uv] uv cache prune: no managed uv\n'
        return 0
    elif ((rc != 0)); then
        return 1
    fi

    for root in "${valid[@]}"; do
        if [[ "$dry_run" == true ]]; then
            printf 'would run [uv] UV_LOCK_TIMEOUT=%s %q cache prune --no-config --cache-dir %q\n' "$lock_timeout" "$uv" "$root"
            continue
        fi
        printf '▸ [uv] %q cache prune --no-config --cache-dir %q\n' "$uv" "$root"
        rc=0
        {
            err="$(
                unset UV_CONFIG_FILE UV_NO_CACHE UV_PROJECT UV_WORKING_DIR
                UV_LOCK_TIMEOUT="$lock_timeout" UV_OFFLINE=true "$uv" cache prune --no-config --cache-dir "$root" 2>&1 1>&3
            )" || rc=$?
        } 3>&1
        if ((rc != 0)) && [[ $'\n'"$err" == *$'\nerror: Timeout ('"$lock_timeout"$'s) when waiting for lock on '* ]]; then
            printf '↷ skipped [uv] uv cache prune: cache lock is busy for %q\n' "$root"
            continue
        fi
        [[ -z "$err" ]] || printf '%s\n' "$err" >&2
        if ((rc != 0)); then
            printf '✗ [uv] uv cache prune failed for %q\n' "$root" >&2
            failed=1
        fi
    done
    return "$failed"
}

# bd_outdated_steps — read-only update reports, one per line as
# <manager>\t<command>. Pinned surfaces (mise, packages.yaml) still move only
# through Renovate PRs; these reports show what the pins lag behind.
bd_outdated_steps() {
    command -v mise >/dev/null 2>&1 && printf 'mise\tmise outdated\n'
    command -v brew >/dev/null 2>&1 && printf 'brew\tbrew outdated\n'
    if command -v cargo >/dev/null 2>&1 && cargo install-update --version >/dev/null 2>&1; then
        printf 'cargo\tcargo install-update --list\n'
    fi
    command -v uv >/dev/null 2>&1 && printf 'uv\tuv tool list --outdated\n'
    command -v npm >/dev/null 2>&1 && printf 'npm\tnpm outdated -g\n'
    return 0
}

# bd_bootstrap_path — prepend every manager's bin dir that exists, so later
# entries win: mise shims first, then rustup proxies ahead of brew. launchd
# and systemd start jobs with a bare PATH and never read shell rc files.
# BIN_DOCTOR_KEEP_PATH=1 keeps PATH as is (tests use it).
bd_bootstrap_path() {
    local dir
    [[ "${BIN_DOCTOR_KEEP_PATH:-}" == 1 ]] && return 0
    for dir in \
        "$HOME/.local/bin" \
        "${CARGO_HOME:-$HOME/.cargo}/bin" \
        /home/linuxbrew/.linuxbrew/bin \
        /home/linuxbrew/.linuxbrew/opt/rustup/bin \
        "$HOME/.linuxbrew/bin" \
        "$HOME/.linuxbrew/opt/rustup/bin" \
        /usr/local/bin \
        /opt/homebrew/bin \
        /opt/homebrew/opt/rustup/bin \
        "${XDG_DATA_HOME:-$HOME/.local/share}/mise/shims"; do
        [[ -d "$dir" && ":$PATH:" != *":$dir:"* ]] && PATH="$dir:$PATH"
    done
    export PATH
}
