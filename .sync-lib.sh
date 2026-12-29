#!/usr/bin/env bash
# Shared sync helpers sourced by .sync.
# Logging, skip-list dispatch, per-entry sync, and bootstrap installers.
#
# Variables provided by the sourcing script: dir, olddir
# shellcheck disable=SC2154

# Colors
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Append "<epoch> <dotfiles HEAD sha>" to the sync history log.
# Append " dirty" to the line when the working tree has uncommitted changes.
# Skip with a warning when HEAD cannot be read. Never fail the sync.
record_sync_history() {
    local sha mark=""
    sha=$(git -C "$dir" rev-parse HEAD 2>/dev/null) || sha=""
    if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
        log_warning "Cannot read dotfiles HEAD; skipping sync history entry"
        return 0
    fi
    [[ -n "$(git -C "$dir" status --porcelain 2>/dev/null)" ]] && mark=" dirty"
    mkdir -p "${DOTFILES_STATE_DIR}" || return 0
    printf '%s %s%s\n' "$(date +%s)" "$sha" "$mark" >> "${DOTFILES_STATE_DIR}/sync-history.log" ||
        log_warning "Cannot write sync history entry"
    return 0
}

# Append "<epoch> <tilth commit>" to the tilth deploy log.
# The commit is the short SHA that `tilth --version` prints after the plus sign.
# Write nothing when tilth is not installed.
# Record "<epoch> unknown" with a warning when the installed tilth names no commit:
# a reader must not assume that the last known build still runs. Never fail the sync.
record_tilth_history() {
    local version sha
    command -v tilth >/dev/null 2>&1 || return 0
    version=$(tilth --version 2>/dev/null) || version=""
    sha="${version##*+}"
    if [[ "$version" != *+* || ! "$sha" =~ ^[0-9a-f]{7,40}$ ]]; then
        log_warning "Cannot read the tilth build commit; recording an unknown tilth build"
        sha="unknown"
    fi
    mkdir -p "${DOTFILES_STATE_DIR}" || return 0
    printf '%s %s\n' "$(date +%s)" "$sha" >> "${DOTFILES_STATE_DIR}/tilth-history.log" ||
        log_warning "Cannot write tilth history entry"
    return 0
}

bootstrap_chezmoi_linux() {
    [[ "$(uname -s)" == "Linux" ]] || return 0
    command -v chezmoi &>/dev/null && return 0

    local bin_dir="$HOME/.local/bin"
    mkdir -p "$bin_dir"
    echo "  Installing chezmoi → $bin_dir (no system package available)"
    if ! curl -fsSL https://get.chezmoi.io | sh -s -- -b "$bin_dir"; then
        echo "  ERROR: chezmoi install script failed" >&2
        return 1
    fi
    hash -r 2>/dev/null || true
}

migrate_legacy_symlink() {
    local target="$1" dotfiles_root="$2"
    [[ -L "$target" ]] || return 0

    local link_dest abs_dest
    link_dest=$(readlink "$target")
    case "$link_dest" in
        /*) abs_dest="$link_dest" ;;
        *)  abs_dest="$(cd "$(dirname "$target")" 2>/dev/null && pwd)/$link_dest" ;;
    esac

    if [[ ! -e "$target" ]] || [[ "$abs_dest" == "$dotfiles_root"/* ]]; then
        echo "  Removed legacy dotfiles symlink: $target -> $link_dest"
        rm -f "$target"
    fi
}

migrate_legacy_chezmoi_symlinks() {
    local dotfiles_root="$1"
    migrate_legacy_symlink "$HOME/.gitconfig" "$dotfiles_root"
}

prepare_chezmoi_wiring() {
    local dotfiles_root="$1" source_dir="$2"
    local config_dir="$HOME/.config/chezmoi"
    local config_file="$config_dir/chezmoi.toml"
    local stale_stub=false
    export CHEZMOI_WIRING_SKIP=false

    bootstrap_chezmoi_linux || return 1
    migrate_legacy_chezmoi_symlinks "$dotfiles_root" || return 1

    if [[ -f "$config_file" ]] && ! grep -q '^\[data\]' "$config_file"; then
        stale_stub=true
    fi

    if $stale_stub; then
        if command -v chezmoi &>/dev/null && [[ -t 0 ]] && [[ -f "$source_dir/.chezmoi.toml.tmpl" ]]; then
            echo "  Detected stale chezmoi.toml stub (no [data]); re-running chezmoi init"
            rm -f "$config_file"
        else
            echo "  ERROR: chezmoi.toml has no [data] block — chezmoi apply will fail." >&2
            echo "  Re-run 'dots sync' from a real terminal to repopulate the prompts," >&2
            echo "  or delete $config_file and run 'chezmoi init --source $source_dir'." >&2
            return 1
        fi
    fi

    [[ -f "$config_file" ]] && return 0
    if ! command -v chezmoi &>/dev/null; then
        echo "  Skipping chezmoi setup (chezmoi not installed)"
        export CHEZMOI_WIRING_SKIP=true
        return 0
    fi

    mkdir -p "$config_dir"
    if [[ ! -t 0 ]] && [[ -f "$source_dir/.chezmoi.toml.tmpl" ]]; then
        echo "  ERROR: chezmoi.toml is missing and no TTY available to run init." >&2
        echo "  Re-run 'dots sync' (or 'chezmoi init --source $source_dir')" >&2
        echo "  from a real terminal so the first-time prompts can fire." >&2
        return 1
    fi

    if [[ -f "$source_dir/.chezmoi.toml.tmpl" ]]; then
        echo "  First-run chezmoi init (prompts for email and work-machine flag)"
        chezmoi init --source "$source_dir"
        echo "  Wrote chezmoi.toml from .chezmoi.toml.tmpl"
    else
        cat > "$config_file" <<EOF
# Generated by dots sync (chezmoi/.sync) on first setup.
sourceDir = "$source_dir"
EOF
        echo "  Wrote chezmoi.toml -> sourceDir=$source_dir (no template found)"
    fi
}

assemble_chezmoi_sources() {
    local dotfiles_root="$1" source_dir="$2"
    if ! sync_claude_chezmoi_sources "$dotfiles_root" "$source_dir"; then
        echo "  ERROR: claude chezmoi source assembly failed — aborting chezmoi apply" >&2
        return 1
    fi
    if ! sync_codex_chezmoi_sources "$dotfiles_root" "$source_dir"; then
        echo "  ERROR: codex chezmoi source assembly failed — aborting chezmoi apply" >&2
        return 1
    fi
    if ! sync_omp_chezmoi_sources "$dotfiles_root" "$source_dir"; then
        echo "  ERROR: OMP chezmoi source assembly failed — aborting chezmoi apply" >&2
        return 1
    fi
}

# Land the tracked mise manifest before package convergence reads it.
#
# mise loads ~/.config/mise/config.toml *after* any --source manifest and lets
# it win, so convergence resolves the live pins rather than the tracked ones.
# Leaving that copy to the final apply deadlocks every pin bump: the stale file
# pins the old version, `mise install` therefore never requests the new one,
# and the harness-version gate — seeing the old binary — skips the very apply
# that would refresh it. The manifest is an input to convergence, not an
# output of it, so it has to land first.
apply_mise_manifest() {
    local source_dir="$1"
    local target="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    command -v chezmoi &>/dev/null || return 0
    if chezmoi --source "$source_dir" apply --force "$target"; then
        echo "  Applied tracked mise manifest -> $target"
    else
        # Non-fatal: the harness-version gate stays the authority on whether
        # convergence actually produced the pinned harnesses.
        echo "  WARNING: could not apply $target — package convergence may read stale pins" >&2
    fi
}

apply_chezmoi_source() {
    local source_dir="$1" chezmoi_status=0
    if command -v chezmoi &>/dev/null; then
        if (set -o pipefail; chezmoi --source "$source_dir" apply --force 2>&1 | sed 's/^/  /'); then
            echo "  chezmoi apply complete"
        else
            chezmoi_status=$?
            echo "  ERROR: chezmoi apply failed (exit $chezmoi_status) — alphabetically-later run_onchange installers were skipped" >&2
            echo "         See the specific error above for the cause. Common ones:" >&2
            echo "           • corrupt live harness settings file → fix or remove it (unknown keys only warn)." >&2
            echo "           • 'gh auth status' failing → run 'gh auth login', then re-run 'dots sync'." >&2
        fi
    else
        echo "  Skipping chezmoi apply (chezmoi not installed); chezmoi-managed files will not sync"
    fi
    return "$chezmoi_status"
}

# Directory names that are never symlinked or dispatched to.
# Documented in the wiki (operations/sync-and-chezmoi.md) — keep in sync.
# `cursor` stays skipped: the ignored cursor/ dir holds leftover Cursor runtime
# state from before removal. A whole-dir symlink would leak it back into the repo.
# Old checkouts can retain an ignored agent-profile/.venv. Never link it over ~/.agent-profile.
SYNC_SKIP_LIST=(".git" ".local" ".worktrees" "reference" "packages" "brew" "apt" "agents" "agent-profile" "codex" "cursor")

# Failure ledger — every .sync script that exits non-zero appends its name
# here. .sync inspects this at the end of run_sync, prints a
# summary, and exits non-zero so a partial sync doesn't masquerade as green.
SYNC_FAILURES=()

is_skipped() {
    local name="$1"
    local skip
    for skip in "${SYNC_SKIP_LIST[@]}"; do
        [[ "$name" == "$skip" ]] && return 0
    done
    return 1
}

# Validate the shared sync option set before any caller mutates state.
validate_sync_args() {
    SYNC_HELP=false
    while (( $# )); do
        case "$1" in
            dev|q|refresh|r|--no-upgrade) ;;
            help|--help|-h) SYNC_HELP=true ;;
            *)
                printf 'Unsupported sync argument: %s\n' "$1" >&2
                printf '%s\n' "Preview managed files with chezmoi --source \"\$DOTFILES_DIR/chezmoi\" diff; preview cleanup with mise prune --dry-run." >&2
                return 2
                ;;
        esac
        shift
    done
}

# Parse run_sync arguments into exported env vars.
parse_sync_args() {
    validate_sync_args "$@" || return $?
    [[ "$SYNC_HELP" == true ]] && return 0
    export DOTFILES_DEV=false
    export UPGRADE_MODE=true

    while (( $# )); do
        case "$1" in
            dev)
                echo "Setting dev=true"
                export DOTFILES_DEV=true
                ;;
            refresh|r)
                echo "Setting force_packages=true"
                export FORCE_PACKAGES=true
                ;;
            --no-upgrade)
                echo "Setting upgrade=false"
                export UPGRADE_MODE=false
                ;;
        esac
        shift
    done
}


# True when $dir is a *linked* git worktree rather than the primary clone.
# Home-directory symlinks (~/.zshrc, ~/.zshenv, …) must only ever point at the
# primary clone: syncing from an ephemeral worktree (Conductor/ccw) repoints
# them at a path that dangles the moment the worktree is removed, silently
# breaking the shell — DOTFILES_DIR (derived from ~/.zshrc's resolved target)
# then points at a dead path, dropping bin/ off PATH. Fails open (returns
# non-linked) when git is unavailable or $dir is not a repo, so non-git
# deploys and the test harness are unaffected.
dir_is_linked_worktree() {
    local d="${1:-$dir}" gitdir common
    command -v git &>/dev/null || return 1
    gitdir=$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null) || return 1
    common=$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
    [[ "$gitdir" != "$common" ]]
}

# Symlink a single file/dir, or dispatch to its .sync script if present
sync_entry() {
    local file="$1"

    is_skipped "$file" && return 0

    # Directories with .sync scripts manage their own setup (e.g. claude/.sync
    # symlinks items INTO ~/.claude without replacing the whole directory)
    if [[ -d "$dir/$file" && -f "$dir/$file/.sync" ]]; then
        log_info "Running .sync for $file."
        if ! bash "$dir/$file/.sync"; then
            log_error "sync for $file FAILED (continuing — will report at end)"
            SYNC_FAILURES+=("$file")
        fi
        return 0
    fi

    # Guard against the worktree-hijack: never create (or destroy) a global home
    # symlink while syncing from a linked worktree. Removing the existing block
    # too is deliberate — otherwise we'd delete the good primary-pointing link
    # (line below) before bailing. Warn once, not per-file.
    if dir_is_linked_worktree; then
        if [[ "${_WORKTREE_SYMLINK_WARNED:-}" != "1" ]]; then
            log_warning "Skipping home symlinks: syncing from a linked git worktree ($dir)."
            log_warning "  Run 'dots sync' from the primary clone so ~/.zshrc etc. don't dangle when this worktree is removed."
            _WORKTREE_SYMLINK_WARNED=1
        fi
        return 0
    fi

    if [[ -h ~/."$file" ]]; then
        log_info "Removing old link to $file"
        rm ~/."$file"
    fi
    if [[ -f ~/."$file" || -d ~/."$file" ]]; then
        log_info "Moving existing $file from ~ to $olddir"
        rm -rf "${olddir:?}/.$file" 2>/dev/null || true
        mv ~/."$file" "$olddir"
    fi

    log_info "Creating symlink to $file in home directory."
    ln -s "$dir/$file" ~/."$file"
}

# Dispatch hidden directories that own a .sync script.
# Globbing skips hidden dirs by default, so we iterate them explicitly.
sync_hidden_dirs() {
    local entry name
    for entry in "$dir"/.*/; do
        [[ -d "$entry" ]] || continue
        name="$(basename "$entry")"
        [[ "$name" == "." || "$name" == ".." ]] && continue
        is_skipped "$name" && continue
        [[ -f "$entry.sync" ]] || continue

        log_info "Running .sync for $name."
        if ! bash "$entry.sync"; then
            log_error "sync for $name FAILED (continuing — will report at end)"
            SYNC_FAILURES+=("$name")
        fi
    done
}

# Remove each dead ~/.<name> link to a top-level repo entry that is gone.
# sync_entry visits only entries that exist, so it never sees these links.
# Every other dead link stays, including one to an older clone path.
prune_dead_home_links() {
    dir_is_linked_worktree && return 0
    local link name target
    for link in "$HOME"/.*; do
        [[ -L "$link" && ! -e "$link" ]] || continue
        name="${link##*/.}"
        target="$(readlink "$link")"
        [[ "$target" == /*/"$name" && ! -L "$target" ]] || continue
        # -ef also matches a clone path that goes through a symlink.
        [[ "${target%/*}" -ef "$dir" ]] || continue
        log_info "Removing dead link ~/.$name ($target is gone)"
        rm "$link"
    done
    return 0
}

# Run ordinary symlink and .sync dispatch after package convergence.
sync_post_package_entries() {
    local file
    for file in *; do
        [[ "$file" == "chezmoi" ]] && continue
        sync_entry "$file"
    done
    prune_dead_home_links
    sync_hidden_dirs
}

# Install TPM (tmux plugin manager) if not present, then run install_plugins
# on every sync — it's idempotent (skips already-installed plugins), so this
# also repairs machines where the plugin dir predates newly added plugins.
# Upgrade mode (the `dots sync` default) then runs update_plugins, because an
# installed plugin never moves on its own.
install_tpm() {
    command -v tmux &>/dev/null || return 0

    if [[ ! -d "$HOME/.tmux/plugins/tpm" ]]; then
        log_info "Installing TPM (tmux plugin manager)..."
        git clone https://github.com/tmux-plugins/tpm "$HOME/.tmux/plugins/tpm" 2>&1 | while read -r line; do
          log_info "  $line"
        done
    fi

    local install_plugins="$HOME/.tmux/plugins/tpm/bin/install_plugins"
    [[ -x "$install_plugins" ]] || return 0

    log_info "Installing tmux plugins..."
    "$install_plugins" 2>&1 | while read -r line; do
      log_info "  $line"
    done

    local update_plugins="$HOME/.tmux/plugins/tpm/bin/update_plugins"
    if [[ "${UPGRADE_MODE:-false}" == "true" && -x "$update_plugins" ]]; then
        log_info "Updating tmux plugins..."
        "$update_plugins" all 2>&1 | while read -r line; do
          log_info "  $line"
        done
    fi
}

# ── claude chezmoi source assembly ──────────────────────────────────────────
# sync_claude_chezmoi_sources <dotfiles_root> [<chezmoi_source_dir>]
#
# Assembles the registry-selected ~/.claude file payload into chezmoi source
# state as exact_ directories, so `chezmoi apply` DELETES anything live that
# is no longer selected (spec: chezmoi-authoritative-claude, decisions D1/G1).
#
#   dot_claude/exact_skills     ← skills/<name> per claude.yaml `skills`
#                                 + vendored external skills (skills/_registry.yaml)
#   dot_claude/exact_agents     ← agents/agent_definitions/<name>.md per
#                                 claude.yaml `agents`, frontmatter rendered
#                                 from agents/registry.yaml metadata
#   dot_claude/exact_commands   ← claude/commands
#   dot_claude/exact_hooks      ← claude/hooks + agents/hooks/*.sh
#   dot_claude/exact_lib        ← agents/lib
#   dot_claude/exact_reference  ← claude/reference + agents/reference
#   dot_claude/exact_workflows  ← claude/workflows
#
# The assembled trees are DERIVED state (gitignored); the repo dirs stay the
# single source of truth. Runs inside `dots sync` before `chezmoi apply`.

# Encode one path component for chezmoi source state.
#   _cz_encode_name <name> <is_dir> <is_executable>
_cz_encode_name() {
    local name="$1" is_dir="$2" is_exec="$3" prefix=""
    [[ "$is_dir" == true ]] && prefix+="exact_"
    [[ "$is_dir" != true && "$is_exec" == true ]] && prefix+="executable_"
    if [[ "$name" == .* ]]; then
        prefix+="dot_"
        name="${name#.}"
    fi
    # Escape a literal name that collides with a chezmoi attribute prefix.
    if [[ "$name" =~ ^(dot_|literal_|exact_|private_|readonly_|executable_|empty_|encrypted_|create_|modify_|remove_|symlink_|run_|once_|onchange_|before_|after_) ]]; then
        prefix+="literal_"
    fi
    printf '%s%s' "$prefix" "$name"
}

# Recursively copy a directory's CONTENTS into a chezmoi source dir, encoding
# every component. Symlinks are dereferenced; .git/.DS_Store are skipped.
# Fail-loud: a cp/mkdir failure propagates so a partial staging tree can never
# swap in (exact_ semantics would DELETE the missing live entries).
#   _cz_copy_encoded <src_dir> <dst_dir>
_cz_copy_encoded() {
    local src="$1" dst="$2" entry name enc
    mkdir -p "$dst" || return 1
    for entry in "$src"/* "$src"/.*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        name="$(basename "$entry")"
        [[ "$name" == "." || "$name" == ".." || "$name" == ".git" || "$name" == ".DS_Store" ]] && continue
        if [[ -d "$entry" ]]; then
            enc="$(_cz_encode_name "$name" true false)"
            _cz_copy_encoded "$entry" "$dst/$enc" || return 1
        elif [[ -f "$entry" ]]; then
            local is_exec=false
            [[ -x "$entry" ]] && is_exec=true
            enc="$(_cz_encode_name "$name" false "$is_exec")"
            if ! cp -L "$entry" "$dst/$enc"; then
                log_error "claude source assembly: copy failed: $entry"
                return 1
            fi
        else
            # Dangling symlink or special file: it can't be vendored, and
            # dropping it silently would delete the live copy on apply.
            log_warning "claude source assembly: skipping unreadable entry: $entry"
        fi
    done
    return 0
}

# Render one claude sub-agent file: YAML frontmatter from agents/registry.yaml
# metadata + the instruction body from body_path.
#   _cz_render_claude_agent <registry_yaml> <name> <dotfiles_root> <out_file>
_cz_render_claude_agent() {
    local registry="$1" name="$2" root="$3" out="$4"
    local body_path
    body_path=$(yq -r ".agents.\"$name\".body_path // \"\"" "$registry")
    if [[ -z "$body_path" || ! -f "$root/$body_path" ]]; then
        log_error "claude agent '$name': body_path missing (registry: $registry)"
        return 1
    fi
    {
        echo "---"
        echo "name: $name"
        yq -o=json ".agents.\"$name\"" "$registry" | jq -r '
            def line(k; v): if v == null then empty else k + ": " + v end;
            line("description";     .description),
            line("tools";           (if .tools == null then null elif (.tools | length) == 0 then "[]" else (.tools | join(", ")) end)),
            line("disallowedTools"; (if .disallowedTools then "[" + (.disallowedTools | join(", ")) + "]" else null end)),
            line("model";           .models.claude),
            line("color";           .color),
            line("effort";          .effort),
            line("autoCompactWindow"; (if .autoCompactWindow then (.autoCompactWindow | tostring) else null end)),
            line("skills";          (if .skills then "[" + (.skills | join(", ")) + "]" else null end))
        '
        echo "---"
        cat "$root/$body_path"
    } > "$out"
}

# Copy the Claude-only built-in shadows (claude/agents/*.md) next to the
# rendered registry agents. A shadow must not reuse a registry agent's name:
# the copy would silently replace the rendered file.
#   _cz_copy_claude_agent_shadows <src_dir> <dst_dir>
_cz_copy_claude_agent_shadows() {
    local src="$1" dst="$2" file name
    [[ -d "$src" ]] || return 0
    mkdir -p "$dst" || return 1
    for file in "$src"/*.md; do
        [[ -f "$file" ]] || continue
        name=$(basename "$file")
        if [[ -e "$dst/$name" ]]; then
            log_error "claude agent shadow '$name' collides with a rendered registry agent"
            return 1
        fi
        if ! cp -L "$file" "$dst/$name"; then
            log_error "claude source assembly: copy failed: $file"
            return 1
        fi
    done
    return 0
}

# Vendor external skills from skills/_registry.yaml into <dst>. Clones each
# source into a cache dir; offline falls back to the cached checkout with a
# warning. A source that has never been cloned and cannot be cloned fails the
# assembly (loud, per fail-fast). Unpinned sources float to latest of their
# default branch on every sync (offline → cached checkout); a pin change is
# always honored, an unchanged pin costs no network. Per-source `skills_path`
# (default "skills") relocates the in-repo skills dir the source is scanned
# under, for sources that bundle skills at a nested path (e.g. plugin repos).
# Idempotent, best-effort: if github.com already has a git credential
# helper configured, or gh can wire one, wire it before vendoring runs so a
# private skill source's clone can authenticate instead of hitting an
# interactive prompt. Never fails the sync — a missing/unauthenticated gh
# just gets one log_warning; callers do not need to check the return.
#   _cz_ensure_github_credential_helper
_cz_ensure_github_credential_helper() {
    [[ -n "${_CZ_GITHUB_CRED_HELPER_CHECKED:-}" ]] && return 0
    _CZ_GITHUB_CRED_HELPER_CHECKED=1

    git config --get credential.https://github.com.helper &>/dev/null && return 0

    if command -v gh &>/dev/null && gh auth status &>/dev/null; then
        if gh auth setup-git &>/dev/null; then
            log_info "wired gh as the git credential helper for github.com"
        else
            log_warning "gh auth setup-git failed — private skill sources may fail to clone"
        fi
        return 0
    fi

    log_warning "no git credential helper for github.com — a private skill source may fail to clone (run 'gh auth login' then 'gh auth setup-git')"
}

# Fail when a vendored skill's wedge.toml names a build target but the
# skill lacks scripts/<name>.pyz. A source-only branch gitignores the
# archives, so the skill installs but each helper command fails (#1489).
# wedge.toml holds one top-level `name` or a `[[target]]` list.
#   _cz_check_skill_archives <source> <skill-dir>
_cz_check_skill_archives() {
    local source="$1" dir="$2" skill names name
    skill=$(basename "$dir")
    [[ -f "$dir/wedge.toml" ]] || return 0
    if ! names=$(yq -p toml -oy -r '(.name // ""), ((.target // [])[] | .name // "")' "$dir/wedge.toml" 2>/dev/null); then
        log_error "external skill source $source: cannot parse $skill/wedge.toml"
        return 1
    fi
    local -a missing=()
    while IFS= read -r name; do
        [[ -n "$name" && ! -f "$dir/scripts/$name.pyz" ]] && missing+=("scripts/$name.pyz")
    done <<< "$names"
    (( ${#missing[@]} == 0 )) && return 0
    log_error "external skill source $source: skill '$skill' lacks ${missing[*]} named in its wedge.toml (the source branch ships no built archives)"
    return 1
}

_cz_vendor_external_skills() {
    local registry="$1" dst="$2" harness="$3"
    [[ -f "$registry" ]] || return 0
    local cache_root="${XDG_CACHE_HOME:-$HOME/.cache}/dotfiles/claude-skill-sources"
    mkdir -p "$cache_root"

    local source
    while IFS= read -r source; do
        [[ -z "$source" ]] && continue
        # Per-source harness filter: absent means every harness.
        local harnesses
        harnesses=$(yq -r ".sources.\"$source\".harnesses // [] | join(\" \")" "$registry")
        [[ -z "$harnesses" || " $harnesses " == *" $harness "* ]] || continue
        # Per-source host filter: absent means every machine. A listed source
        # is skipped whole (no clone, no vendor) on an unlisted short hostname.
        local hosts
        hosts=$(yq -r ".sources.\"$source\".hosts // [] | join(\" \")" "$registry")
        [[ -z "$hosts" || " $hosts " == *" ${DOTFILES_HOSTNAME:-$(hostname -s)} "* ]] || continue

        local pin cache sp
        pin=$(yq -r ".sources.\"$source\".pin // \"\"" "$registry")
        sp=$(yq -r ".sources.\"$source\".skills_path // \"skills\"" "$registry")
        # skills_path is interpolated into cache paths — reject values that
        # would escape the source's cache subtree (fail loud, per fail-fast).
        if [[ -z "$sp" || "$sp" == /* || "$sp" == *..* ]]; then
            log_error "external skill source $source: invalid skills_path '$sp' (must be relative, no '..')"
            return 1
        fi
        cache="$cache_root/${source//\//__}"

        if [[ ! -d "$cache/.git" ]]; then
            local -a clone_args=(clone --depth 1)
            [[ -n "$pin" ]] && clone_args+=(--branch "$pin")
            if ! GIT_TERMINAL_PROMPT=0 git "${clone_args[@]}" "https://github.com/$source" "$cache"; then
                log_error "external skill source $source: clone failed and no cache exists (a private source needs a git credential helper — run 'gh auth setup-git')"
                return 1
            fi
            [[ -n "$pin" ]] && echo "$pin" > "$cache/.dotfiles-pin"
        elif [[ -n "$pin" ]]; then
            # Pin = branch or tag per the registry schema. Branch pins move,
            # so refresh on every sync: fetch the pin and re-checkout when the
            # remote sha differs (tag pins resolve to the same sha — no churn).
            # Offline (fetch fails) falls back to the cached checkout unless
            # the pin value itself changed, matching the unpinned path.
            if GIT_TERMINAL_PROMPT=0 git -C "$cache" fetch --depth 1 origin "$pin" >/dev/null 2>&1; then
                if [[ "$(git -C "$cache" rev-parse HEAD)" != "$(git -C "$cache" rev-parse FETCH_HEAD)" ]]; then
                    if ! git -C "$cache" checkout --detach FETCH_HEAD >/dev/null 2>&1; then
                        log_error "external skill source $source: cannot check out pin '$pin'"
                        return 1
                    fi
                fi
                echo "$pin" > "$cache/.dotfiles-pin"
            elif [[ "$(cat "$cache/.dotfiles-pin" 2>/dev/null)" != "$pin" ]]; then
                log_error "external skill source $source: cannot fetch changed pin '$pin'"
                return 1
            else
                log_warning "external skill source $source: fetch failed, using cached checkout"
            fi
        else
            # Unpinned: float to the remote default branch on every sync.
            # `pull --ff-only` only follows the clone-time branch, so compare
            # that branch with the remote HEAD and re-attach when they differ.
            # This covers a source that changes its default branch (#1489:
            # skillz moved main -> dist) and a cache left by a removed pin,
            # which carries a .dotfiles-pin marker. Offline (ls-remote fails)
            # keeps the cached branch. A pin removal is a pin change, so it
            # must re-attach or fail loud like the pinned path.
            local def cur
            def=$(GIT_TERMINAL_PROMPT=0 git -C "$cache" ls-remote --symref origin HEAD 2>/dev/null \
                | awk '/^ref:/ { sub("refs/heads/", "", $2); print $2; exit }')
            cur=$(git -C "$cache" symbolic-ref -q --short HEAD 2>/dev/null || true)
            if [[ -f "$cache/.dotfiles-pin" || ( -n "$def" && "$def" != "$cur" ) ]]; then
                if [[ -z "$def" ]] \
                    || ! git -C "$cache" remote set-branches origin "$def" >/dev/null 2>&1 \
                    || ! GIT_TERMINAL_PROMPT=0 git -C "$cache" fetch --depth 1 origin "$def" >/dev/null 2>&1 \
                    || ! git -C "$cache" checkout -q -B "$def" --track "origin/$def" >/dev/null 2>&1; then
                    log_error "external skill source $source: cannot re-attach '${cur:-detached HEAD}' to the default branch '${def:-unknown}'"
                    return 1
                fi
                rm -f "$cache/.dotfiles-pin"
            fi
            # Offline (pull fails) falls back to the existing cached checkout.
            GIT_TERMINAL_PROMPT=0 git -C "$cache" pull --ff-only >/dev/null 2>&1 \
                || log_warning "external skill source $source: pull failed, using cached checkout"
        fi

        # Explicit skill list, else every skills/<name>/SKILL.md in the source.
        local -a names=()
        local n
        while IFS= read -r n; do
            [[ -n "$n" && "$n" != "null" ]] && names+=("$n")
        done < <(yq -r ".sources.\"$source\".skills // [] | .[]" "$registry")
        if (( ${#names[@]} == 0 )); then
            local d
            for d in "$cache/$sp"/*/; do
                [[ -f "$d/SKILL.md" ]] && names+=("$(basename "$d")")
            done
        fi

        local skill
        for skill in "${names[@]:-}"; do
            [[ -z "$skill" ]] && continue
            if [[ ! -d "$cache/$sp/$skill" ]]; then
                log_warning "external skill source $source: skill '$skill' not found, skipping"
                continue
            fi
            local dst_path
            dst_path="$dst/$(_cz_encode_name "$skill" true false)"
            [[ -e "$dst_path" ]] && log_warning "external skill source $source: skill '$skill' overwrites a local skill of the same name (claude.skills in chezmoi/.chezmoidata/claude.yaml)"
            _cz_check_skill_archives "$source" "$cache/$sp/$skill" || return 1
            _cz_copy_encoded "$cache/$sp/$skill" "$dst_path" || return 1
        done
    done < <(yq -r '.sources | keys | .[]' "$registry")
}

sync_claude_chezmoi_sources() {
    local root="$1"
    local src="${2:-$root/chezmoi}"
    local claude_reg="$src/.chezmoidata/claude.yaml"

    if ! command -v yq &>/dev/null; then
        log_warning "yq not found — skipping claude chezmoi source assembly"
        return 0
    fi
    if [[ ! -f "$claude_reg" ]]; then
        log_error "claude registry not found: $claude_reg"
        return 1
    fi

    local staging
    staging=$(mktemp -d "${TMPDIR:-/tmp}/claude-cz-src.XXXXXX") || return 1
    # shellcheck disable=SC2064
    trap "rm -rf '$staging'" RETURN

    # skills — registry-selected local + vendored external
    local name
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        if [[ ! -d "$root/skills/$name" ]]; then
            log_error "claude registry selects unknown skill: $name (no skills/$name)"
            return 1
        fi
        _cz_copy_encoded "$root/skills/$name" "$staging/exact_skills/$(_cz_encode_name "$name" true false)" || return 1
    done < <(yq -r '.claude.skills // [] | .[]' "$claude_reg")
    _cz_ensure_github_credential_helper
    _cz_vendor_external_skills "$root/skills/_registry.yaml" "$staging/exact_skills" claude || return 1
    mkdir -p "$staging/exact_skills"

    # agents — rendered from agents/registry.yaml
    mkdir -p "$staging/exact_agents"
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        _cz_render_claude_agent "$root/agents/registry.yaml" "$name" "$root" \
            "$staging/exact_agents/$name.md" || return 1
    done < <(yq -r '.claude.agents // [] | .[]' "$claude_reg")
    # Claude-only shadows of built-in agents (Explore, Plan, general-purpose).
    # A user agent with a built-in's name overrides that built-in, so these
    # files give the built-ins the registry's autoCompactWindow.
    _cz_copy_claude_agent_shadows "$root/claude/agents" "$staging/exact_agents" || return 1

    # commands / hooks / lib / reference / workflows
    _cz_copy_encoded "$root/claude/commands"  "$staging/exact_commands" || return 1
    _cz_copy_encoded "$root/claude/hooks"     "$staging/exact_hooks" || return 1
    # Registry hooks (agents/hooks/registry.yaml): copy the script of every
    # claude-harness entry (default harness set includes claude).
    local hook_scripts hook_script
    if ! hook_scripts=$(yq -r '.hooks[] | select(.script != null) | select([(.harnesses // ["claude", "codex"])[] == "claude"] | any) | .script' "$root/agents/hooks/registry.yaml"); then
        log_error "claude source assembly: reading hook registry ($root/agents/hooks/registry.yaml) failed — hook assembly aborted"
        return 1
    fi
    if [[ -n "$hook_scripts" ]]; then
        while IFS= read -r hook_script; do
            [[ -z "$hook_script" || "$hook_script" == "null" ]] && continue
            if [[ ! -f "$root/$hook_script" ]]; then
                log_error "hook registry references missing script: $hook_script"
                return 1
            fi
            if ! cp -L "$root/$hook_script" "$staging/exact_hooks/$(_cz_encode_name "$(basename "$hook_script")" false true)"; then
                log_error "claude source assembly: hook copy failed: $hook_script"
                return 1
            fi
        done <<<"$hook_scripts"
    fi
    _cz_copy_encoded "$root/agents/lib"       "$staging/exact_lib" || return 1
    _cz_copy_encoded "$root/claude/reference" "$staging/exact_reference" || return 1
    _cz_copy_encoded "$root/agents/reference" "$staging/exact_reference" || return 1
    _cz_copy_encoded "$root/claude/workflows" "$staging/exact_workflows" || return 1

    # Swap staged trees into the chezmoi source dir (all-or-nothing per dir).
    local tree
    for tree in exact_skills exact_agents exact_commands exact_hooks exact_lib exact_reference exact_workflows; do
        if ! rm -rf "${src:?}/dot_claude/$tree" \
            || ! mkdir -p "$src/dot_claude" \
            || ! mv "$staging/$tree" "$src/dot_claude/$tree"; then
            log_error "claude source assembly: staging swap failed for $tree — source state may be incomplete; rerun dots sync before chezmoi apply"
            return 1
        fi
    done
    log_info "Assembled claude chezmoi source state (dot_claude/exact_*)"
    return 0
}

# ── codex chezmoi source assembly ───────────────────────────────────────────
# sync_codex_chezmoi_sources <dotfiles_root> [<chezmoi_source_dir>]
#
# Assembles the registry-selected ~/.codex payload into chezmoi source state as
# exact_ directories, so `chezmoi apply` DELETES anything live that is no longer
# selected (spec: chezmoi-authoritative-codex). Mirrors
# sync_claude_chezmoi_sources.
#
#   private_dot_codex/exact_agents    ← agents/agent_definitions/<name>.md per
#                               codex.yaml `agents`, rendered to TOML from
#                               agents/registry.yaml metadata
#   private_dot_codex/exact_hooks     ← script of every codex-harness registry hook
#   private_dot_codex/exact_lib       ← those hooks' shared_assets under agents/lib
#   private_dot_codex/exact_reference ← those hooks' shared_assets under agents/reference
#   private_dot_codex/hooks.json      ← derived hook wiring
#
# config.toml is deliberately NOT assembled here: it carries Codex-CLI runtime
# state (projects trust, hooks.state hashes, marketplaces, plugins) that a
# wholesale rewrite would destroy, so private_dot_codex/modify_private_config.toml merges it in
# place instead.
#
# The assembled trees are DERIVED state (gitignored); the repo dirs stay the
# single source of truth. Runs inside `dots sync` before `chezmoi apply`.

# Render a Codex agent as TOML. Set sandbox_mode to read-only only when
# no write tool remains reachable: every write tool is either
# banned by disallowedTools or excluded by a tools whitelist. Banning `Write`
# alone must NOT imply read-only, or agents that write through
# mcp__tilth__tilth_write (coder, researcher, reviewer, explorer's overflow
# artifact) would be sandboxed out of their own job.
#   _cz_render_codex_agent <registry_yaml> <name> <dotfiles_root> <out_file>
_cz_render_codex_agent() {
    local registry="$1" name="$2" root="$3" out="$4"
    local body_path body
    body_path=$(yq -r ".agents.\"$name\".body_path // \"\"" "$registry") || return 1
    if [[ -z "$body_path" || "$body_path" == "null" || ! -f "$root/$body_path" ]]; then
        log_error "codex agent '$name': body_path missing (registry: $registry)"
        return 1
    fi
    body=$(cat "$root/$body_path") || return 1
    if ! yq -o=json ".agents.\"$name\"" "$registry" \
        | jq --arg name "$name" --arg body "$body" '
            def wt: ["Edit","Write","MultiEdit","NotebookEdit","mcp__tilth__tilth_write"];
            def covers($entry; $tool): ($entry == $tool)
                or (($entry | endswith("*")) and ($tool | startswith($entry[0:-1])));
            def available($tool; $tools; $dis):
                (($dis | any(covers(.; $tool))) | not)
                and ($tools == null or ($tools | any(covers(.; $tool))));
            def read_only:
                .tools as $tools
                | ((.disallowedTools // [])) as $dis
                | (wt | any(available(.; $tools; $dis))) | not;
            { name: $name, description: (.description // "") }
            + (if (.models.codex // "") != "" then { model: .models.codex } else {} end)
            + (if (.effort // "") != "" then { model_reasoning_effort: .effort } else {} end)
            + (if read_only then { sandbox_mode: "read-only" } else {} end)
            + { developer_instructions: ($body + (if read_only then "\n\nYou are read-only. Do not edit files or cause side effects. When tests require scratch files, use isolated temporary scratch only. Do not change repository files or external state.\n" else "" end)) }
        ' \
        | yq -p=json -o=toml '.' > "$out"; then
        log_error "codex source assembly: rendering agent '$name' failed"
        return 1
    fi
    return 0
}

# Render shared role bodies into OpenCode's native agent map.
#   _cz_opencode_agents_json <registry_yaml> <dotfiles_root>
_cz_opencode_agents_json() {
    local registry="$1" root="$2" roles bash_rules name body_path model body entry agents='{}'
    roles=$(yq -o=json '.agents' "$registry") || return 1
    bash_rules=$(yq -o=json '.opencode.config.permission.bash' "$root/chezmoi/.chezmoidata/opencode.yaml") || return 1
    if ! jq -e 'type == "object" and length > 0' <<<"$roles" >/dev/null; then
        printf 'opencode agents: registry must contain roles\n' >&2
        return 1
    fi
    if ! jq -e 'type == "object" and .["*"] == "allow"' <<<"$bash_rules" >/dev/null; then
        printf 'opencode agents: global bash permission map missing\n' >&2
        return 1
    fi
    while IFS=$'\t' read -r name body_path model; do
        if [[ ! "$name" =~ ^[a-z][a-z0-9-]*$ || ! "$body_path" =~ ^agents/agent_definitions/[a-z0-9-]+\.md$ || ! -f "$root/$body_path" ]]; then
            printf "opencode agent '%s': invalid or missing body_path\n" "$name" >&2
            return 1
        fi
        if [[ ! "$model" =~ ^gpt-6-(luna|astra)$|^gpt-6\.1-sol$ ]]; then
            printf "opencode agent '%s': models.opencode missing or invalid\n" "$name" >&2
            return 1
        fi
        body=$(<"$root/$body_path") || return 1
        entry=$(jq -c --arg name "$name" --arg body "$body" --arg model "$model" --argjson bash_rules "$bash_rules" '
            .[$name] | .tools as $tools | (.disallowedTools // []) as $dis |
            def covers($entry; $tool):
                $entry == $tool or
                ($entry == "mcp__tilth" and ($tool | startswith("mcp__tilth__"))) or
                (($entry | endswith("*")) and ($tool | startswith($entry[0:-1])));
            def available($tool):
                ($dis | any(covers(.; $tool)) | not) and
                ($tools == null or ($tools | any(covers(.; $tool))));
            def mcp_key($tool):
                ($tool | split("__")) as $parts |
                if ($parts | length) == 2 then $parts[1] + "_*"
                else $parts[1] + "_" + ($parts[2:] | join("__")) end;
            def denied_tools:
                reduce $dis[] as $tool ({};
                    . + (if $tool == "Skill" then {skill: "deny"}
                         elif $tool == "AskUserQuestion" then {question: "deny"}
                         elif $tool == "WebSearch" then {websearch: "deny"}
                         elif $tool == "WebFetch" then {webfetch: "deny"}
                         elif $tool == "Bash" then {bash: "deny"}
                         elif ($tool | startswith("mcp__")) then {(mcp_key($tool)): "deny"}
                         else {} end));
            def grants:
                (if available("Bash") then {bash: $bash_rules} else {} end) +
                (if available("WebFetch") then {webfetch: "allow"} else {} end) +
                (if available("WebSearch") then {websearch: "allow"} else {} end) +
                (if available("mcp__tilth__tilth_read") then {tilth_tilth_read: "allow"} else {} end) +
                (if available("mcp__tilth__tilth_search") then {tilth_tilth_search: "allow"} else {} end) +
                (if available("mcp__tilth__tilth_write") then {tilth_tilth_write: "allow"} else {} end);
            {
                ($name): {
                    description: .description,
                    mode: "subagent",
                    model: ("openai/" + $model),
                    prompt: $body,
                    permission: (if $tools != null then {"*": "deny", task: "deny"} + grants
                                 else {task: "deny"} + denied_tools end)
                }
            }
        ' <<<"$roles") || return 1
        agents=$(jq -cn --argjson current "$agents" --argjson entry "$entry" '$current + $entry') || return 1
    done <<<"$(jq -r 'to_entries[] | [.key, (.value.body_path // ""), (.value.models.opencode // "")] | @tsv' <<<"$roles")"
    printf '%s\n' "$agents"
}

# Build ~/.codex/hooks.json from the codex-harness entries of the hook
# registry. Codex requires a JSON OBJECT with a top-level `hooks` map (event →
# matcher groups → command handlers); a flat array parses as JSON but Codex
# rejects it (see .hallouminate/wiki/harnesses/codex-hooks-schema.md).
# Commands are absolute: Codex runs hook commands from the session working
# directory, not from ~/.codex, so a relative path would never resolve.
#   _cz_codex_hooks_json <hook_registry_yaml> <deployed_hooks_dir>
_cz_codex_hooks_json() {
    local registry="$1" hooks_dir="$2"
    yq -o=json '.hooks' "$registry" | jq --arg dir "$hooks_dir" '
        to_entries
        | map(select([((.value.harnesses // ["claude","codex"])[]) == "codex"] | any))
        | map(.value)
        | map(select(.script != null))
        | group_by(.event)
        | map({ (.[0].event): [ .[] | {
                hooks: [ { type: "command",
                           command: ("env DOTFILES_HARNESS=codex bash " + $dir + "/" + (.script | split("/") | last)) }
                         + (if .timeout then { timeout: .timeout } else {} end) ] }
              + (if .matcher then { matcher: .matcher } else {} end) ] })
        | add
        | { hooks: (. // {}) }
    '
}

# Stage one hook shared_asset. Assets are declared repo-relative under agents/
# (e.g. agents/lib/git-guard.js); the deployed layout strips that prefix so the
# self-locating hook scripts resolve them (HARNESS_ROOT = ~/.codex). Every path
# component is chezmoi-encoded.
#   _cz_stage_codex_asset <dotfiles_root> <asset_rel_path> <staging_dir>
_cz_stage_codex_asset() {
    local root="$1" asset="$2" staging="$3"
    if [[ ! -f "$root/$asset" ]]; then
        log_error "hook registry references missing shared_asset: $asset"
        return 1
    fi
    local rest="${asset#agents/}"
    if [[ "$rest" == "$asset" ]]; then
        log_error "codex source assembly: shared_asset outside agents/: $asset"
        return 1
    fi
    # First component selects the tree (lib → exact_lib); the rest is nested.
    local tree="${rest%%/*}" remainder="${rest#*/}" dir enc comp
    dir="$staging/exact_$tree"
    while [[ "$remainder" == */* ]]; do
        comp="${remainder%%/*}"
        remainder="${remainder#*/}"
        enc="$(_cz_encode_name "$comp" true false)"
        dir="$dir/$enc"
    done
    mkdir -p "$dir" || return 1
    local is_exec=false
    [[ -x "$root/$asset" ]] && is_exec=true
    enc="$(_cz_encode_name "$remainder" false "$is_exec")"
    if ! cp -L "$root/$asset" "$dir/$enc"; then
        log_error "codex source assembly: shared_asset copy failed: $asset"
        return 1
    fi
    return 0
}

sync_codex_chezmoi_sources() {
    local root="$1" src="${2:-$1/chezmoi}"
    local codex_reg="$src/.chezmoidata/codex.yaml"
    local hook_reg="$root/agents/hooks/registry.yaml"

    if ! command -v yq >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        log_error "codex source assembly needs yq and jq — skipping would delete live ~/.codex state (exact_ semantics)"
        return 1
    fi
    if [[ ! -f "$codex_reg" ]]; then
        log_error "codex registry not found: $codex_reg"
        return 1
    fi
    if [[ ! -f "$hook_reg" ]]; then
        log_error "hook registry not found: $hook_reg"
        return 1
    fi

    local staging
    staging=$(mktemp -d "${TMPDIR:-/tmp}/codex-cz-src.XXXXXX") || return 1
    # shellcheck disable=SC2064
    trap "rm -rf '$staging'" RETURN

    # agents — rendered from agents/registry.yaml, validated against it
    local name harnesses
    mkdir -p "$staging/exact_agents"
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        if [[ "$(yq -r ".agents | has(\"$name\")" "$root/agents/registry.yaml")" != "true" ]]; then
            log_error "codex registry selects unknown agent: $name (not in agents/registry.yaml)"
            return 1
        fi
        harnesses=$(yq -r ".agents.\"$name\" | [((.harnesses // [\"claude\",\"codex\"])[]) == \"codex\"] | any" \
            "$root/agents/registry.yaml")
        if [[ "$harnesses" != "true" ]]; then
            log_error "codex registry selects agent '$name', but its registry entry does not declare the codex harness"
            return 1
        fi
        _cz_render_codex_agent "$root/agents/registry.yaml" "$name" "$root" \
            "$staging/exact_agents/$name.toml" || return 1
    done < <(yq -r '.codex.agents // [] | .[]' "$codex_reg")

    # hooks — scripts + shared_assets of every codex-harness registry entry
    mkdir -p "$staging/exact_hooks" "$staging/exact_lib" "$staging/exact_reference"
    local hook_scripts hook_script
    if ! hook_scripts=$(yq -r '.hooks[] | select(.script != null) | select([((.harnesses // ["claude", "codex"])[]) == "codex"] | any) | .script' "$hook_reg"); then
        log_error "codex source assembly: reading hook registry ($hook_reg) failed — hook assembly aborted"
        return 1
    fi
    if [[ -n "$hook_scripts" ]]; then
        while IFS= read -r hook_script; do
            [[ -z "$hook_script" || "$hook_script" == "null" ]] && continue
            if [[ ! -f "$root/$hook_script" ]]; then
                log_error "hook registry references missing script: $hook_script"
                return 1
            fi
            if ! cp -L "$root/$hook_script" "$staging/exact_hooks/$(_cz_encode_name "$(basename "$hook_script")" false true)"; then
                log_error "codex source assembly: hook copy failed: $hook_script"
                return 1
            fi
        done <<<"$hook_scripts"
    fi

    local asset
    while IFS= read -r asset; do
        [[ -z "$asset" || "$asset" == "null" ]] && continue
        _cz_stage_codex_asset "$root" "$asset" "$staging" || return 1
    done < <(yq -r '.hooks[] | select([((.harnesses // ["claude", "codex"])[]) == "codex"] | any) | (.shared_assets // [])[]' "$hook_reg")

    # hooks.json — derived wiring, absolute command paths
    if ! _cz_codex_hooks_json "$hook_reg" "$HOME/.codex/hooks" > "$staging/hooks.json"; then
        log_error "codex source assembly: building hooks.json failed"
        return 1
    fi

    # Swap staged trees into the chezmoi source dir (all-or-nothing per dir).
    local tree
    for tree in exact_agents exact_hooks exact_lib exact_reference; do
        if ! rm -rf "${src:?}/private_dot_codex/$tree" \
            || ! mkdir -p "$src/private_dot_codex" \
            || ! mv "$staging/$tree" "$src/private_dot_codex/$tree"; then
            log_error "codex source assembly: staging swap failed for $tree — source state may be incomplete; rerun dots sync before chezmoi apply"
            return 1
        fi
    done
    if ! mv "$staging/hooks.json" "$src/private_dot_codex/hooks.json"; then
        log_error "codex source assembly: staging swap failed for hooks.json"
        return 1
    fi
    log_info "Assembled codex chezmoi source state (private_dot_codex/exact_*, hooks.json)"
    return 0
}

# Assemble the OMP-native skills payload from the same selected sources as
# Claude. OMP also discovers universal skills under ~/.agents/skills, which the
# non-Claude installer now reconciles against each source checkout.
#   sync_omp_chezmoi_sources <dotfiles_root> [<chezmoi_source_dir>]
sync_omp_chezmoi_sources() {
    local root="$1"
    local src="${2:-$root/chezmoi}"
    local claude_reg="$src/.chezmoidata/claude.yaml"

    if ! command -v yq &>/dev/null; then
        log_warning "yq not found — skipping OMP chezmoi source assembly"
        return 0
    fi
    if [[ ! -f "$claude_reg" ]]; then
        log_error "claude registry not found: $claude_reg"
        return 1
    fi

    local staging
    staging=$(mktemp -d "${TMPDIR:-/tmp}/omp-cz-src.XXXXXX") || return 1
    # shellcheck disable=SC2064
    trap "rm -rf '$staging'" RETURN

    local name
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        if [[ ! -d "$root/skills/$name" ]]; then
            log_error "OMP skill selection references unknown skill: $name (no skills/$name)"
            return 1
        fi
        _cz_copy_encoded "$root/skills/$name" "$staging/exact_skills/$(_cz_encode_name "$name" true false)" || return 1
    done < <(yq -r '.claude.skills // [] | .[]' "$claude_reg")
    _cz_ensure_github_credential_helper
    _cz_vendor_external_skills "$root/skills/_registry.yaml" "$staging/exact_skills" omp || return 1
    mkdir -p "$staging/exact_skills"

    if ! rm -rf "${src:?}/dot_omp/private_agent/exact_skills" \
        || ! mkdir -p "$src/dot_omp/private_agent" \
        || ! mv "$staging/exact_skills" "$src/dot_omp/private_agent/exact_skills"; then
        log_error "OMP source assembly: staging swap failed for exact_skills — source state may be incomplete; rerun dots sync before chezmoi apply"
        return 1
    fi
    log_info "Assembled OMP chezmoi source state (dot_omp/private_agent/exact_skills)"
    return 0
}

# ── harness version gate ────────────────────────────────────────────────────
# Each pin is read from the file that installs the harness, so the gate cannot
# drift from the installer. Before this, .sync carried a second copy of each
# pin, and a bump that moved one copy but not the other broke every sync.
# $1 is the dotfiles root. Each function prints the bare version, or nothing.
harness_pin_omp() {
    sed -n 's/^OMP_PIN="v\{0,1\}\([^"]*\)"$/\1/p' "$1/packages/sync.sh" 2>/dev/null
}

harness_pin_codex() {
    sed -n 's/^"aqua:openai\/codex"[[:space:]]*=[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' \
        "$1/chezmoi/dot_config/mise/config.toml" 2>/dev/null
}

harness_pin_pi() {
    sed -n 's/^[[:space:]]*- pi:.*[{,][[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' \
        "$1/packages/packages.yaml" 2>/dev/null
}

# _verify_harness_version NAME EXPECTED PHASE
# Compare `NAME --version` with EXPECTED. Log the cause and return 1 on a miss.
_verify_harness_version() {
    local name="$1" expected="$2" phase="$3" actual
    if ! command -v "$name" >/dev/null 2>&1; then
        log_error "$name unavailable $phase"
        return 1
    fi
    if ! actual="$("$name" --version)"; then
        log_error "$name --version failed $phase"
        return 1
    fi
    if [[ "$actual" != "$expected" ]]; then
        log_error "$name version mismatch $phase: expected $expected, got $actual"
        return 1
    fi
}

# verify_harness_versions [PHASE]
# Check omp, codex, and pi against their installer pins.
verify_harness_versions() {
    local phase="${1:-after package convergence}"
    local root="${HARNESS_PIN_ROOT:-$dir}" omp codex pi
    omp="$(harness_pin_omp "$root")"
    codex="$(harness_pin_codex "$root")"
    pi="$(harness_pin_pi "$root")"
    if [[ -z "$omp" || -z "$codex" || -z "$pi" ]]; then
        log_error "cannot read harness pins under $root (omp='$omp' codex='$codex' pi='$pi')"
        return 1
    fi
    _verify_harness_version omp "omp/$omp" "$phase" || return 1
    _verify_harness_version codex "codex-cli $codex" "$phase" || return 1
    _verify_harness_version pi "$pi" "$phase" || return 1
}

# ── harness settings drift ──────────────────────────────────────────────────
# The chezmoi settings guards (chezmoi/lib/drift-gate.sh) keep unknown live
# keys and record them under $DOTFILES_STATE_DIR/harness-drift/. Repeat them
# after the apply so they do not scroll away in the chezmoi output.
report_harness_drift() {
    # shellcheck disable=SC2153 # .sync exports DOTFILES_DIR
    local drift_gate="$DOTFILES_DIR/chezmoi/lib/drift-gate.sh"
    [[ -f "$drift_gate" ]] || return 0
    # shellcheck source=chezmoi/lib/drift-gate.sh
    source "$drift_gate"
    local drift_tmp
    drift_tmp=$(mktemp)
    if drift_print_recorded "    " > "$drift_tmp"; then
        cat "$drift_tmp"
    fi
    rm -f "$drift_tmp"
}

# Install or update packages declared in Pi's managed settings. Exact npm
# versions stay pinned because Pi does not float versioned package sources.
sync_pi_packages() {
    if ! command -v pi &>/dev/null; then
        log_warning "pi not found — skipping Pi package reconcile"
        return 0
    fi

    log_info "Reconciling Pi packages"
    if ! pi update --extensions; then
        log_error "Pi package reconcile failed"
        return 1
    fi
}

# Reconcile native Antigravity CLI plugins declared in
# chezmoi/.chezmoidata/agy.yaml via `agy plugin install/uninstall`.
#   sync_agy_plugins <dotfiles_root>
sync_agy_plugins() {
    local root="$1"
    local reg="$root/chezmoi/.chezmoidata/agy.yaml"
    local lib="$root/chezmoi/lib/agy-plugin-reconcile.sh"

    if ! command -v agy &>/dev/null; then
        log_warning "agy not found — skipping Antigravity plugin reconcile"
        return 0
    fi
    _sync_agy_apparmor_check "$root"
    if ! command -v yq &>/dev/null; then
        log_warning "yq not found — skipping Antigravity plugin reconcile"
        return 0
    fi
    if [[ ! -f "$reg" ]]; then
        log_error "agy registry not found: $reg"
        return 1
    fi
    if [[ ! -f "$lib" ]]; then
        log_error "agy plugin reconcile lib not found: $lib"
        return 1
    fi

    log_info "Reconciling Antigravity native plugins..."
    # shellcheck source=chezmoi/lib/agy-plugin-reconcile.sh
    source "$lib"

    local invalid desired
    if ! invalid=$(yq -r '.agy.plugins // {} | to_entries | .[] | select((.value.source | tag) != "!!str" or .value.source == "") | .key' "$reg"); then
        log_error "could not parse agy registry: $reg"
        return 1
    fi
    if [[ -n "$invalid" ]]; then
        log_error "agy registry entries without a source: ${invalid//$'\n'/, }"
        return 1
    fi
    if ! desired=$(yq -r '.agy.plugins // {} | to_entries | .[] | [.key, .value.source] | @tsv' "$reg"); then
        log_error "could not parse agy registry: $reg"
        return 1
    fi

    agy_plugin_reconcile "$desired" "$HOME/.gemini/config/.chezmoi-plugin-manifest"
}

# Warn when the host needs the Antigravity AppArmor profile and it is missing or
# stale. Sync never runs sudo; bin/linux-install installs the profile.
#   _sync_agy_apparmor_check <dotfiles_root>
_sync_agy_apparmor_check() {
    local lib="$1/bin/lib/agy-apparmor.sh"
    [[ -f "$lib" ]] || return 0
    # shellcheck source=bin/lib/agy-apparmor.sh
    source "$lib"
    agy_apparmor_needed || return 0
    local target="${AGY_APPARMOR_DIR:-/etc/apparmor.d}/antigravity" rendered
    rendered=$(agy_apparmor_render 2>&1) || {
        log_warning "Antigravity AppArmor profile cannot render: $rendered"
        return 0
    }
    if [[ ! -f "$target" || "$(<"$target")" != "$rendered" ]]; then
        log_warning "Antigravity AppArmor profile is missing or stale at $target; agy auto mode stays off. Run bin/linux-install to install it."
    fi
    return 0
}

# Reconcile OMP marketplace plugins and pinned npm plugins against the
# `.omp.plugins` and `.omp.npmPlugins` subtrees of
# chezmoi/.chezmoidata/omp.yaml. Runs after chezmoi apply so the mcp.json
# cutover (context7 only) lands with the plugin-owned MCP servers that replace
# it. Idempotent: a converged state makes zero `omp` mutating calls. Marketplace
# entries are exact-owned; unrelated npm plugins are preserved.
#   sync_omp_plugins <dotfiles_root>
sync_omp_plugins() {
    local root="$1"
    local reg="$root/chezmoi/.chezmoidata/omp.yaml"

    if ! command -v omp &>/dev/null; then
        log_warning "omp not found — skipping OMP plugin reconcile"
        return 0
    fi
    if ! command -v yq &>/dev/null; then
        log_warning "yq not found — skipping OMP plugin reconcile"
        return 0
    fi
    if ! command -v jq &>/dev/null; then
        log_warning "jq not found — skipping OMP plugin reconcile"
        return 0
    fi
    if [[ ! -f "$reg" ]]; then
        log_error "omp registry not found: $reg"
        return 1
    fi

    log_info "Reconciling OMP native plugins..."

    # Desired marketplace plugins: name\tmarketplace\tsource.
    local desired
    desired=$(yq -r '.omp.plugins // {} | to_entries | .[] | select(.value.marketplace and .value.source) | [.key, .value.marketplace, .value.source] | @tsv' "$reg")

    # Desired npm plugins: package\tversion.
    local desired_npm
    desired_npm=$(yq -r '.omp.npmPlugins // {} | to_entries | .[] | [.key, .value] | @tsv' "$reg")

    local desired_marketplaces
    desired_marketplaces=$(printf '%s\n' "$desired" | awk -F'\t' 'NF{print $2}' | sort -u)

    # Current marketplaces (empty if the file doesn't exist yet). Guarded:
    # under the caller's `set -e`, an unguarded jq failure on a malformed
    # file would abort the whole sync with no diagnostic.
    local current_marketplaces=""
    if [[ -f "$HOME/.omp/marketplaces.json" ]]; then
        if ! current_marketplaces=$(jq -r '.marketplaces[].name' "$HOME/.omp/marketplaces.json" 2>/dev/null); then
            log_warning "  ~/.omp/marketplaces.json malformed or missing .marketplaces — treating as none"
            current_marketplaces=""
        fi
    fi

    local plugin_state
    plugin_state=$(omp plugin list --json 2>/dev/null) || plugin_state='{}'

    # Current marketplace-installed plugin ids (e.g. "milknado@milknado").
    local current_installed
    current_installed=$(jq -r '.marketplace[]?.id' <<<"$plugin_state" 2>/dev/null) || current_installed=""

    # Current npm plugin package/version pairs.
    local current_npm
    current_npm=$(jq -r '
        .npm[]? | [.name, .version] | @tsv
    ' <<<"$plugin_state" 2>/dev/null) || current_npm=""

    # --- Additions: marketplace add, then plugin install ---------------
    local name marketplace source
    while IFS=$'\t' read -r name marketplace source; do
        [[ -z "$name" ]] && continue

        if ! grep -qxF "$marketplace" <<<"$current_marketplaces"; then
            log_info "  Adding OMP marketplace: $source"
            if ! omp plugin marketplace add "$source" >/dev/null 2>&1; then
                log_error "omp plugin marketplace add $source failed"
                return 1
            fi
            current_marketplaces=$(printf '%s\n%s' "$current_marketplaces" "$marketplace")
        fi

        if ! grep -qxF "${name}@${marketplace}" <<<"$current_installed"; then
            log_info "  Installing OMP plugin: ${name}@${marketplace}"
            if ! omp plugin install "${name}@${marketplace}" >/dev/null 2>&1; then
                log_error "omp plugin install ${name}@${marketplace} failed"
                return 1
            fi
        fi
    done <<<"$desired"

    # --- Pinned npm plugins: install missing packages and exact upgrades ---
    local package version
    while IFS=$'\t' read -r package version; do
        [[ -z "$package" ]] && continue
        if ! grep -qxF "$package"$'\t'"$version" <<<"$current_npm"; then
            log_info "  Installing OMP npm plugin: ${package}@${version}"
            if ! omp plugin install "${package}@${version}" >/dev/null 2>&1; then
                log_error "omp plugin install ${package}@${version} failed"
                return 1
            fi
        fi
    done <<<"$desired_npm"

    # --- Removals: uninstall plugins, then remove marketplaces no longer
    # referenced by any registry entry. Restricted to marketplace-sourced
    # ids (never touches `.npm`). ---------------------------------------
    local id
    while IFS= read -r id; do
        [[ -z "$id" ]] && continue
        if ! printf '%s\n' "$desired" | awk -F'\t' -v id="$id" '$1"@"$2 == id {found=1} END{exit !found}'; then
            log_info "  Uninstalling OMP plugin no longer in registry: $id"
            if ! omp plugin uninstall "$id" >/dev/null 2>&1; then
                log_error "omp plugin uninstall $id failed"
                return 1
            fi
        fi
    done <<<"$current_installed"

    local mp
    while IFS= read -r mp; do
        [[ -z "$mp" ]] && continue
        if ! grep -qxF "$mp" <<<"$desired_marketplaces"; then
            log_info "  Removing OMP marketplace no longer in registry: $mp"
            if ! omp plugin marketplace remove "$mp" >/dev/null 2>&1; then
                log_error "omp plugin marketplace remove $mp failed"
                return 1
            fi
        fi
    done <<<"$current_marketplaces"

    return 0
}

# Install prek pre-commit hooks (clears conflicting core.hooksPath first)
install_prek_hooks() {
    if ! command -v prek &>/dev/null; then
        log_warning "prek not installed, skipping pre-commit hooks"
        return 0
    fi

    if git config --local core.hooksPath &>/dev/null; then
      log_info "Unsetting local core.hooksPath (conflicts with prek)..."
      git config --local --unset core.hooksPath
    fi
    log_info "Installing prek pre-commit hooks..."
    local output status line scope_diagnostic=false retry_scope=false
    while true; do
        if [[ "$retry_scope" == true ]]; then
            if output=$(prek install --scope repo 2>&1); then status=0; else status=$?; fi
        else
            if output=$(prek install 2>&1); then status=0; else status=$?; fi
        fi
        if [[ -n "$output" ]]; then
            while IFS= read -r line; do
                log_info "  $line"
                if [[ "$line" == "error: Worktree-scoped hooks require Git 2.54 or later. To install for all worktrees, run \`prek install --scope repo\`." ]]; then
                    scope_diagnostic=true
                fi
            done <<< "$output"
        fi
        if (( status == 0 )); then return 0; fi
        if [[ "$retry_scope" == true || "$scope_diagnostic" == false ]]; then return "$status"; fi
        retry_scope=true
    done
}

# Install tilth's claude-code integration (edit-mode MCP entry). Prune the
# retired inject-cwd.js hook first; current tilth warns whenever it remains.
install_tilth_claude_code() {
    if ! command -v tilth &>/dev/null; then
        log_warning "tilth not installed, skipping claude-code install"
        return 0
    fi
    rm -f "$HOME/.claude/tilth/inject-cwd.js"
    log_info "Installing tilth claude-code integration (tilth install claude-code --edit)..."
    tilth install claude-code --edit 2>&1 | while read -r line; do
        log_info "  $line"
    done
}


# Re-reconcile user-scope claude MCPs as the FINAL write of every sync.
#
# WHY unconditional (unlike the hash-gated run_onchange reconcile):
# install_tilth_claude_code runs `tilth install claude-code`, which rewrites the
# tilth entry in ~/.claude.json with tilth's OWN defaults (no --edit, no env,
# absolute command path) — clobbering the registry-authoritative shape. The
# chezmoi run_onchange reconcile only fires when the registry `mcps` hash
# changes, so it can't heal this. Running the reconcile here restores the
# registry shape after every tilth install. It's idempotent, so already-correct
# entries are no-ops.
reconcile_claude_mcps() {
    local lib="$dir/chezmoi/lib/claude-mcp-reconcile.sh"
    if ! command -v claude &>/dev/null || ! command -v yq &>/dev/null || [[ ! -f "$lib" ]]; then
        log_warning "Skipping claude MCP reconcile (claude, yq, or reconcile lib missing)"
        return 0
    fi

    log_info "Reconciling claude MCPs (restore registry shape after tilth install)..."
    # shellcheck source=chezmoi/lib/claude-mcp-reconcile.sh
    source "$lib"

    local mcps_json
    mcps_json=$(yq -o=json '.claude.mcps' "$dir/chezmoi/.chezmoidata/claude.yaml")

    claude_mcp_reconcile \
        "$mcps_json" \
        "$HOME/.claude.json" \
        "$HOME/.claude/.chezmoi-mcp-manifest" 2>&1 | while read -r line; do
        log_info "  $line"
    done
}
