#!/bin/bash
#
# install-external.sh — Install agent skills via `npx skills add` per source repo
#
# Reads SKILL_HARNESSES from .env (space-separated `skills`-CLI agent IDs, e.g.
# "claude-code cursor github-copilot codex") and installs the skills from each
# source repo in the given registry into every harness at user (global) scope.
# A per-source `harnesses:` list (ap harness names, e.g. [claude]) restricts
# installation to only those harnesses, overriding SKILL_HARNESSES for that entry.
#
# Why `npx skills` (the Vercel `skills` CLI) over `gh skill install`: gh fetched
# every file of every skill via individual GitHub blob-API calls — files ×
# skills × harnesses round-trips, any one of which could reset mid-stream and
# abort the whole sync. `npx skills add` does a single `git clone --depth 1` per
# source repo and installs to every requested agent in one invocation,
# collapsing the network surface to one connection per source.
#
# Usage:
#   install-external.sh <registry_path>           Install/update all skills
#   install-external.sh <registry_path> --dry-run Show what would change
#

set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <registry_path> [--dry-run]" >&2
    exit 2
fi

REGISTRY_FILE="$1"
shift

SCRIPT_DIR="$(cd "${BASH_SOURCE%/*}" && pwd)"
# Script lives at chezmoi/lib/, dotfiles root is two levels up.
DOTFILES_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=../../claude/lib/sync-common.sh
source "$DOTFILES_DIR/claude/lib/sync-common.sh"

sync_parse_args "$@"

# Legacy Codex skill mirror + shared agents skill root. The current `skills`
# CLI installs the codex agent's skills into the shared ~/.agents/skills; the
# old ~/.codex/skills mirror is a frozen fossil that Codex still reads, so sync
# evicts it wholesale (decision: chezmoi-authoritative-codex). The agents root
# also holds the copied local tree, so retired local skills are reconciled
# there. Both paths are overridable so the Bats suite can point them at a
# sandbox HOME.
AGENTS_SKILLS_DIR="${AGENTS_SKILLS_DIR:-$HOME/.agents/skills}"
LEGACY_CODEX_SKILLS_DIR="${LEGACY_CODEX_SKILLS_DIR:-$HOME/.codex/skills}"
LOCAL_MANIFEST_NAME=".dotfiles-local-managed"

# Native per-harness skill roots that older `skills` CLI releases populated by
# copy. Cursor and Pi now read the shared ~/.agents/skills, so a same-name
# copy in these roots is a frozen duplicate that can shadow the fresh one.
# Sync evicts only those duplicates; manifest-owned and harness-only skills
# stay. Overridable so the Bats suite can point them at a sandbox HOME.
LEGACY_CURSOR_SKILLS_DIR="${LEGACY_CURSOR_SKILLS_DIR:-$HOME/.cursor/skills}"
LEGACY_PI_SKILLS_DIR="${LEGACY_PI_SKILLS_DIR:-$HOME/.pi/agent/skills}"

# Skill sync needs npx (Node) + yq + jq. `npx skills add` clones each source and
# places skills into each agent's skill dir; npx fetches the `skills` CLI itself
# (float-to-latest, no pin).
for cmd in npx yq jq; do
    if ! command -v "$cmd" &> /dev/null; then
        case "$cmd" in
            npx) hint="Install Node (provides npm/npx)" ;;
            *)   hint="brew install $cmd" ;;
        esac
        echo -e "${RED}Error: $cmd not found. $hint${NC}" >&2
        exit 1
    fi
done

# Source .env for SKILL_HARNESSES
if [[ -f "$DOTFILES_DIR/.env" ]]; then
    env_line=0
    while IFS='=' read -r key val; do
        env_line=$((env_line + 1))
        key="${key#export }"
        [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]] && continue
        # `export` aborts the script on a key that is not a shell identifier —
        # a whitespace-only line or a `KEY = value` spacing slip is enough — so
        # reject those here instead of letting one stray line kill the install.
        if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            [[ "$key" =~ ^[[:space:]]*$ ]] ||
                echo -e "${YELLOW}Warning: ignoring .env line $env_line (not KEY=value)${NC}" >&2
            continue
        fi
        # Strip surrounding quotes from value (env loader is naive)
        val="${val%\"}"
        val="${val#\"}"
        export "$key=$val"
    done < "$DOTFILES_DIR/.env"
fi

if [[ ! -f "$REGISTRY_FILE" ]]; then
    echo -e "${RED}Error: Registry file not found at $REGISTRY_FILE${NC}" >&2
    exit 1
fi

echo -e "${BLUE}Skill Sync - Declarative Skill Management${NC}"
echo

HARNESSES="${SKILL_HARNESSES:-}"
# SKILL_EXCLUDE_AGENTS (space-separated agent IDs) subtracts from the harness
# list. `dots sync` passes claude-code: ~/.claude/skills is chezmoi-managed
# (exact_) and external skills are vendored into source state by
# sync_claude_chezmoi_sources — installing them live would just be deleted on
# the next apply (spec: chezmoi-authoritative-claude).
if [[ -n "${SKILL_EXCLUDE_AGENTS:-}" ]]; then
    _filtered=""
    for _h in $HARNESSES; do
        case " ${SKILL_EXCLUDE_AGENTS} " in
            *" ${_h} "*) echo "  Excluding harness: ${_h} (SKILL_EXCLUDE_AGENTS)" ;;
            *) _filtered="${_filtered:+$_filtered }$_h" ;;
        esac
    done
    HARNESSES="$_filtered"
fi
if [[ -z "$HARNESSES" ]]; then
    echo -e "${YELLOW}SKILL_HARNESSES is empty in .env — nothing to do.${NC}"
    echo "Set SKILL_HARNESSES in .env to a space-separated list of agent IDs."
    echo "Example: SKILL_HARNESSES=\"claude-code cursor codex\""
    exit 0
fi

echo -e "${BLUE}Harnesses:${NC} $HARNESSES"
echo

# Cache external sources when registry content + harness list match the last
# successful run. The local skills tree always runs after this cache check.
# Bust with --force, by deleting $CACHE_FILE, or by running
# `npx skills update --global -y` to pull upstream changes.
CACHE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/skill-external-hash"
REGISTRY_DIGEST=$(shasum -a 256 "$REGISTRY_FILE" | awk '{print $1}')
COMBINED_DIGEST=$(printf '%s\n%s\n' "$REGISTRY_DIGEST" "$HARNESSES" | shasum -a 256 | awk '{print $1}')

cache_hit=false
if ! $FORCE && ! $DRY_RUN && [[ -f "$CACHE_FILE" ]] && [[ "$(cat "$CACHE_FILE" 2>/dev/null)" == "$COMBINED_DIGEST" ]]; then
    echo -e "${GREEN}Registry + harnesses unchanged since last sync — skipping external sources.${NC}"
    echo "  Pass --force, delete $CACHE_FILE, or run 'npx --yes skills update --global -y' to refresh."
    cache_hit=true
fi

# Failure counter (one line per failed source).
FAIL_COUNTER=$(mktemp "${TMPDIR:-/tmp}/skill-fail.XXXXXX")
export FAIL_COUNTER
trap 'rm -f "$FAIL_COUNTER"' EXIT

# Repeated `--agent <id>` flags, one per harness. The CLI rejects a
# comma/space-joined value (and silently no-ops at exit 0 for a bad agent), so
# every agent is its own flag. Validate against the known set up-front:
# `npx skills add --agent <bogus>` would otherwise succeed (exit 0) having
# installed nothing, and the cache below would then be written as if the run
# worked — silently masking the misconfiguration until --force.
#
# The canonical set lives in agent-profile/agent_profile/skill_agents.txt,
# which fetch.py loads as SKILL_AGENT (keys) -> agent ID (values). Extracting
# the values here means the ap path and this legacy path share one source of
# truth — adding a harness in that file makes it valid in both, by design.
SKILL_AGENTS_FILE="$DOTFILES_DIR/agent-profile/agent_profile/skill_agents.txt"
if [[ ! -f "$SKILL_AGENTS_FILE" ]]; then
    echo -e "${RED}Error: canonical skill-agents map not found at $SKILL_AGENTS_FILE${NC}" >&2
    echo "  Expected the shared truth-source (fetch.py reads the same file)." >&2
    exit 1
fi
KNOWN_AGENTS=$(awk -F= '/^[[:space:]]*#/ {next} NF==2 {gsub(/[[:space:]]/, "", $2); print $2}' "$SKILL_AGENTS_FILE" | tr '\n' ' ')

AGENT_FLAGS=()
SKIPPED_AGENTS=()
SUPPORTED_HARNESSES=""
for harness in $HARNESSES; do
    if [[ " $KNOWN_AGENTS" != *" $harness "* ]]; then
        SKIPPED_AGENTS+=("$harness")
        continue
    fi
    AGENT_FLAGS+=(--agent "$harness")
    SUPPORTED_HARNESSES+="${SUPPORTED_HARNESSES:+ }$harness"
done

# Filter rather than fail: SKILL_HARNESSES can include agents unsupported by
# the `skills` CLI (for example antigravity). Skipping them with a loud warning
# lets supported agents continue instead of aborting the refresh.
if (( ${#SKIPPED_AGENTS[@]} > 0 )); then
    echo -e "${YELLOW}Skipping SKILL_HARNESSES agents the 'skills' CLI doesn't support: ${SKIPPED_AGENTS[*]}${NC}" >&2
    echo "  Supported: $KNOWN_AGENTS" >&2
    echo "  (canonical set: $SKILL_AGENTS_FILE — add an agent there to enable it)" >&2
fi

if (( ${#AGENT_FLAGS[@]} == 0 )); then
    echo -e "${YELLOW}No supported SKILL_HARNESSES agents to install into — nothing to do.${NC}" >&2
    exit 0
fi

# Repeated `--skill` flags for a source: the explicit registry list (one flag
# per name), or `--skill '*'` to install every skill in the repo (the CLI's
# native auto-discovery — no GitHub-API listing needed). Echoes one token per
# line so the caller can read them into an array safely.
skill_flags() {
    local repo="$1" explicit
    explicit=$(yq -o=json ".sources.\"$repo\".skills // []" "$REGISTRY_FILE" | jq -r '.[]?')
    if [[ -n "$explicit" ]]; then
        while IFS= read -r s; do
            [[ -z "$s" ]] && continue
            printf '%s\n%s\n' "--skill" "$s"
        done <<< "$explicit"
    else
        printf '%s\n%s\n' "--skill" "*"
    fi
}

# A per-source `hosts:` list (short hostnames) limits a source to those
# machines; absent means every machine. DOTFILES_HOSTNAME overrides the
# detected host for tests.
CURRENT_HOST="${DOTFILES_HOSTNAME:-$(hostname -s)}"
source_host_excluded() {
    local hosts
    hosts=$(yq -r ".sources.\"$1\".hosts // [] | join(\" \")" "$REGISTRY_FILE")
    [[ -n "$hosts" && " $hosts " != *" $CURRENT_HOST "* ]]
}

# Resolve the source's declarative skill set. Explicit lists are complete. A
# wildcard source uses the checkout refreshed by the chezmoi assembly step.
source_skill_names() {
    local repo="$1" explicit skills_path cache root d
    explicit=$(yq -r ".sources.\"$repo\".skills // [] | .[]" "$REGISTRY_FILE")
    if [[ -n "$explicit" ]]; then
        printf '%s\n' "$explicit"
        return 0
    fi

    skills_path=$(yq -r ".sources.\"$repo\".skills_path // \"skills\"" "$REGISTRY_FILE")
    cache="${XDG_CACHE_HOME:-$HOME/.cache}/dotfiles/claude-skill-sources/${repo//\//__}"
    if [[ ! -d "$cache" ]]; then
        echo -e "    ${YELLOW}Cannot reconcile retired skills for $repo: vendor cache not found at $cache${NC}" >&2
        return 1
    fi
    for root in "$cache/$skills_path" "$cache/.agents/skills"; do
        [[ -d "$root" ]] || continue
        for d in "$root"/*/; do
            [[ -f "$d/SKILL.md" ]] && basename "$d"
        done
    done
}

find_stale_source_skills() {
    local repo="$1" expected installed_file
    expected=$(source_skill_names "$repo") || return 1
    # `skills list --json` writes its full JSON payload with a single
    # process.stdout.write() and can exit before a pipe drains, truncating
    # output silently at the pipe buffer size when captured via $(...).
    # Redirecting to a regular file is a blocking write and avoids the race.
    installed_file=$(mktemp "${TMPDIR:-/tmp}/skill-installed.XXXXXX")
    trap 'rm -f "$installed_file"' RETURN
    if ! npx --yes skills list --global --json >"$installed_file" 2>&1; then
        echo -e "    ${RED}Could not list installed skills before reconciling $repo${NC}" >&2
        return 1
    fi
    if ! jq -r --arg source "$repo" --arg expected "$expected" '
        ($expected | split("\n") | map(select(length > 0))) as $keep
        | .[]
        | .name as $name
        | select(.source == $source and ($keep | index($name)) == null)
        | $name
    ' "$installed_file"; then
        echo -e "    ${RED}Could not parse installed skills while reconciling $repo${NC}" >&2
        return 1
    fi
}

remove_stale_source_skills() {
    local stale_output="$1" name
    [[ -n "$stale_output" ]] || return 0

    local -a stale=()
    while IFS= read -r name; do
        [[ -n "$name" ]] && stale+=("$name")
    done <<<"$stale_output"
    # `skills remove --global` also deletes <cwd>/<agent skills dir>/<name> for
    # agents without a global dir. Run it from an empty directory so a project
    # checkout (such as this repo's .agents/skills) keeps its own copies.
    local neutral_dir
    neutral_dir=$(mktemp -d "${TMPDIR:-/tmp}/skill-remove.XXXXXX")
    (cd "$neutral_dir" && npx --yes skills remove "${stale[@]}" --global -y >/dev/null)
    rmdir "$neutral_dir"
    echo -e "    ${GREEN}Removed retired skills:${NC} ${stale[*]}"
}

# Install every skill from one source repo into all harnesses in a single
# `npx skills add` (one shallow clone, repeated --agent for the harnesses).
# If the registry entry has a `harnesses:` list (ap harness names, e.g. [claude]),
# only those harnesses are targeted; otherwise falls back to all SKILL_HARNESSES.
install_source() {
    local repo="$1" pin="$2"
    local spec="$repo"
    [[ -n "$pin" && "$pin" != "null" ]] && spec="$repo@$pin"

    local skill_args=()
    while IFS= read -r tok; do
        [[ -z "$tok" ]] && continue
        skill_args+=("$tok")
    done < <(skill_flags "$repo")

    # Per-repo harness restriction: if `harnesses:` is set, build a filtered
    # agent-flags array from the ap harness names (mapped via skill_agents.txt).
    # Falls back to the global AGENT_FLAGS when unset.
    local repo_agent_flags=("${AGENT_FLAGS[@]}")
    local repo_supported="$SUPPORTED_HARNESSES"
    local raw_harnesses
    raw_harnesses=$(yq -o=json ".sources.\"$repo\".harnesses // []" "$REGISTRY_FILE" | jq -r '.[]?')
    if [[ -n "$raw_harnesses" ]]; then
        repo_agent_flags=()
        repo_supported=""
        local repo_excluded=0 repo_dropped_other=0
        while IFS= read -r ap_name; do
            [[ -z "$ap_name" ]] && continue
            local cli_id
            cli_id=$(awk -F= -v key="$ap_name" \
                '!/^[[:space:]]*#/ && NF==2 { gsub(/[[:space:]]/, "", $1); gsub(/[[:space:]]/, "", $2); if ($1 == key) print $2 }' \
                "$SKILL_AGENTS_FILE")
            if [[ -z "$cli_id" ]]; then
                echo -e "    ${YELLOW}Skipping unknown harness '$ap_name' for $repo (not in skill_agents.txt)${NC}" >&2
                repo_dropped_other=$((repo_dropped_other + 1))
                continue
            fi
            if [[ " $KNOWN_AGENTS" != *" $cli_id "* ]]; then
                echo -e "    ${YELLOW}Skipping '$ap_name' ($cli_id) for $repo (not a supported skills CLI agent)${NC}" >&2
                repo_dropped_other=$((repo_dropped_other + 1))
                continue
            fi
            if [[ " ${SKILL_EXCLUDE_AGENTS:-} " == *" $cli_id "* ]]; then
                echo -e "    ${BLUE}Excluding harness '$ap_name' ($cli_id) for $repo (SKILL_EXCLUDE_AGENTS)${NC}"
                repo_excluded=$((repo_excluded + 1))
                continue
            fi
            repo_agent_flags+=(--agent "$cli_id")
            repo_supported="${repo_supported:+$repo_supported }$cli_id"
        done <<< "$raw_harnesses"
        if (( ${#repo_agent_flags[@]} == 0 )); then
            # All-excluded (via SKILL_EXCLUDE_AGENTS) with no genuinely bad
            # harness is expected — e.g. a claude-only source on `dots sync`,
            # where claude skills are vendored via chezmoi, not this npx leg.
            # Only warn when a harness was actually unknown/unsupported.
            if (( repo_dropped_other == 0 && repo_excluded > 0 )); then
                echo -e "    ${BLUE}$repo → nothing for this leg (all harnesses excluded via SKILL_EXCLUDE_AGENTS).${NC}"
            else
                echo -e "    ${YELLOW}No valid harnesses for $repo — skipping.${NC}"
            fi
            return 0
        fi
    fi

    # `--yes` runs npx non-interactively (auto-installs the `skills` CLI); the
    # CLI's own `-y` skips its scope/confirmation prompts. `-g` = user scope,
    # `--copy` copies files (vs symlinking) to match the old overwrite contract.
    local args=(--yes skills add "$spec" "${skill_args[@]}" "${repo_agent_flags[@]}" -g --copy -y)

    if $DRY_RUN; then
        echo -e "    ${BLUE}[dry-run]${NC} npx ${args[*]}"
        return 0
    fi

    local output stale_output
    if ! stale_output=$(find_stale_source_skills "$repo"); then
        echo -e "    ${RED}✗${NC} $repo → cleanup failed"
        echo x >> "$FAIL_COUNTER"
        return 0
    fi

    if output=$(GIT_TERMINAL_PROMPT=0 npx "${args[@]}" 2>&1); then
        if remove_stale_source_skills "$stale_output"; then
            echo -e "    ${GREEN}✓${NC} $repo → $repo_supported"
        else
            echo -e "    ${RED}✗${NC} $repo → cleanup failed"
            echo x >> "$FAIL_COUNTER"
        fi
    else
        echo -e "    ${RED}✗${NC} $repo → $repo_supported"
        echo x >> "$FAIL_COUNTER"
        if [[ -n "$output" ]]; then
            echo "$output" | tail -5 | sed -e "s/^/      /"
        fi
    fi
}

# Reconcile retired local skills. install_local_tree copies the repo's skills/
# tree into the shared agents root via `npx skills add`, but the CLI never
# removes a skill dropped from that source: its lock records local skills with
# source: null, which also covers retired externals and other repos' skills, so
# a source-filtered cleanup cannot target them safely. Track the exact set we
# install in a manifest and remove only names we previously installed that the
# source no longer provides. A retired local name that a registry source now
# provides stays: the external install ran first and owns that directory. When
# a source's names cannot be resolved, skip removal and keep the manifest so
# the next sync retries. Bash 3.2 compatible (macOS /bin/bash).
reconcile_local_skills() {
    local local_dir="$1"
    local target="$AGENTS_SKILLS_DIR"
    local manifest="$target/$LOCAL_MANIFEST_NAME"
    [[ -d "$target" ]] || return 0

    local -a current=()
    local d
    for d in "$local_dir"/*/; do
        [[ -d "$d" ]] || continue
        [[ -f "$d/SKILL.md" ]] || continue
        current+=("$(basename "$d")")
    done

    if [[ -f "$manifest" ]]; then
        local external="" repo names
        for repo in $SOURCES; do
            source_host_excluded "$repo" && continue
            if ! names=$(source_skill_names "$repo"); then
                echo -e "    ${YELLOW}Skipping retired local skill cleanup: cannot resolve skills for $repo${NC}" >&2
                return 0
            fi
            external+="$names"$'\n'
        done

        local name
        while IFS= read -r name; do
            [[ -n "$name" ]] || continue
            if grep -Fxq "$name" < <(printf '%s\n' ${current[@]+"${current[@]}"}); then
                continue
            fi
            if grep -Fxq "$name" <<<"$external"; then
                echo -e "    ${BLUE}Retired local skill now external, kept:${NC} $name"
                continue
            fi
            if [[ -d "$target/$name" ]]; then
                rm -rf -- "${target:?}/${name:?}"
                echo -e "    ${GREEN}Removed retired local skill:${NC} $name"
            fi
        done < "$manifest"
    fi

    if ((${#current[@]})); then
        printf '%s\n' ${current[@]+"${current[@]}"} | LC_ALL=C sort > "$manifest"
    else
        : > "$manifest"
    fi
}

# Evict the legacy ~/.codex/skills mirror wholesale (see AGENTS_SKILLS_DIR
# note). Codex resolves skills through ~/.agents/skills, so this frozen root
# only serves stale copies — removing it each sync keeps instruction versions
# from mixing.
evict_legacy_codex_skills() {
    [[ -d "$LEGACY_CODEX_SKILLS_DIR" ]] || return 0
    if $DRY_RUN; then
        echo -e "  ${BLUE}[dry-run]${NC} rm -rf $LEGACY_CODEX_SKILLS_DIR (legacy Codex skill mirror)"
        return 0
    fi
    rm -rf -- "${LEGACY_CODEX_SKILLS_DIR:?}"
    echo -e "  ${GREEN}✓${NC} Removed legacy Codex skill mirror: $LEGACY_CODEX_SKILLS_DIR"
}

# Remove skill copies in a native harness root that the shared
# $AGENTS_SKILLS_DIR supersedes: the same name exists there and no
# .dotfiles-managed* manifest in the root owns the copy.
#   evict_superseded_skill_copies <label> <root>
evict_superseded_skill_copies() {
    local label="$1" root="$2"
    [[ -d "$root" ]] || return 0
    # An unreadable manifest is not an empty one: it may own a copy we would
    # otherwise delete, so a read failure skips this root entirely.
    local manifests="" manifest content
    for manifest in "$root"/.dotfiles-managed*; do
        [[ -e "$manifest" ]] || continue
        if ! content=$(cat "$manifest"); then
            echo -e "  ${YELLOW}Cannot read $manifest — skipping superseded-copy eviction for $root${NC}" >&2
            return 0
        fi
        manifests+="$content"$'\n'
    done
    local d name
    local -a removed=()
    for d in "$root"/*/; do
        [[ -f "$d/SKILL.md" ]] || continue
        name=$(basename "$d")
        [[ -f "$AGENTS_SKILLS_DIR/$name/SKILL.md" ]] || continue
        if grep -Fxq "$name" <<<"$manifests"; then
            continue
        fi
        if $DRY_RUN; then
            echo -e "  ${BLUE}[dry-run]${NC} rm -rf $root/$name (superseded by $AGENTS_SKILLS_DIR/$name)"
            continue
        fi
        rm -rf -- "${root:?}/${name:?}"
        removed+=("$name")
    done
    if ((${#removed[@]})); then
        echo -e "  ${GREEN}✓${NC} Removed superseded $label skill copies: ${removed[*]}"
    fi
}

# Install the repo's own skills/<name>/SKILL.md tree into every harness that
# isn't excluded. Unlike install_source, there is no per-source `harnesses:`
# restriction to honor here, so this reuses the same AGENT_FLAGS/
# SUPPORTED_HARNESSES already filtered for SKILL_HARNESSES + KNOWN_AGENTS +
# SKILL_EXCLUDE_AGENTS above (claude-code is excluded there: ~/.claude/skills
# is chezmoi-managed, same as install_source's per-repo path).
install_local_tree() {
    local local_dir="$DOTFILES_DIR/skills"
    if [[ ! -d "$local_dir" ]]; then
        echo -e "  ${YELLOW}No local skills tree at $local_dir — skipping.${NC}"
        return 0
    fi

    local args=(--yes skills add "$local_dir" --skill '*' "${AGENT_FLAGS[@]}" -g --copy -y)

    if $DRY_RUN; then
        echo -e "  ${BLUE}[dry-run]${NC} npx ${args[*]}"
        return 0
    fi

    local output
    if output=$(GIT_TERMINAL_PROMPT=0 npx "${args[@]}" 2>&1); then
        reconcile_local_skills "$local_dir"
        echo -e "  ${GREEN}✓${NC} local skills → $SUPPORTED_HARNESSES"
    else
        echo -e "  ${RED}✗${NC} local skills → $SUPPORTED_HARNESSES"
        echo x >> "$FAIL_COUNTER"
        if [[ -n "$output" ]]; then
            echo "$output" | tail -5 | sed -e "s/^/    /"
        fi
    fi
}

SOURCES=$(yq -o=json '.sources' "$REGISTRY_FILE" | jq -r 'keys[]')
if [[ -z "$SOURCES" ]]; then
    echo -e "${YELLOW}No sources defined in registry.${NC}"
elif ! $cache_hit; then
    for repo in $SOURCES; do
        if source_host_excluded "$repo"; then
            echo -e "${BLUE}Source:${NC} $repo (skipped: $CURRENT_HOST not listed in hosts)"
            echo
            continue
        fi
        description=$(yq -r ".sources.\"$repo\".description // \"\"" "$REGISTRY_FILE")
        pin=$(yq -r ".sources.\"$repo\".pin // \"\"" "$REGISTRY_FILE")

        echo -e "${BLUE}Source:${NC} $repo"
        [[ -n "$description" ]] && echo "  $description"

        install_source "$repo" "$pin"
        echo
    done
fi

echo -e "${BLUE}Local skills tree${NC}"
install_local_tree
echo

echo -e "${BLUE}Legacy Codex skill mirror${NC}"
evict_legacy_codex_skills
echo

echo -e "${BLUE}Superseded native skill copies${NC}"
evict_superseded_skill_copies cursor "$LEGACY_CURSOR_SKILLS_DIR"
evict_superseded_skill_copies pi "$LEGACY_PI_SKILLS_DIR"
echo

fail_count=0
if [[ -s "$FAIL_COUNTER" ]]; then
    fail_count=$(wc -l < "$FAIL_COUNTER" | tr -d ' ')
fi

if [[ "$fail_count" -gt 0 ]]; then
    # Fail loud: propagate non-zero so the chezmoi run_onchange records the
    # apply as failed and reruns next `dots sync` instead of marking success
    # and skipping until the skills tree hash changes (the silent partial
    # install regression mode).
    echo -e "${RED}$fail_count source(s) failed — cache not updated. Re-run to retry.${NC}" >&2
    exit 1
fi

if ! $DRY_RUN; then
    mkdir -p "$(dirname "$CACHE_FILE")"
    echo "$COMBINED_DIGEST" > "$CACHE_FILE"
fi

echo -e "${GREEN}Sync complete!${NC}"
echo
echo -e "${BLUE}Run 'npx --yes skills update --global -y' to refresh installed skills.${NC}"
