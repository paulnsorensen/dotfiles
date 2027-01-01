# shellcheck shell=bash
# worktree.sh — shared worktree helpers, sourced by bin/wt-sweep, bin/wt-find, and bin/wt.
#
# Parallels the .sync <-> .sync-lib.sh "lib beside script" precedent, scoped to
# bin/. Every consumer sources this via its own resolved dir; bats tests source
# it directly. Functions only — no top-level side effects, so sourcing is safe.

# wt_env <suffix> <default> — read a setting that was renamed from CCW_* to WT_*.
# Echoes the first non-empty value of WT_<suffix>, CCW_<suffix>, then <default>,
# so scripts and shells that still export the former name keep working.
wt_env() {
    local new="WT_$1" old="CCW_$1"
    if [[ -n "${!new:-}" ]]; then
        printf '%s\n' "${!new}"
    elif [[ -n "${!old:-}" ]]; then
        printf '%s\n' "${!old}"
    else
        printf '%s\n' "$2"
    fi
}

# Require a cwd for every final PID except the ps process we waited for.
# Keep only final cwds, and require at least one PID in both inventories.
wt_parse_lsof_cwds() {
    LC_ALL=C awk -v final_ps_pid="$1" '
        /^--$/ && section == 0 && before_count { section++; next }
        /^--$/ && section == 1 && !field && cwd_count { section++; next }
        section != 1 && /^[[:blank:]]*[1-9][0-9]*[[:blank:]]*$/ {
            if (section == 0 && !($1 in before)) { before[$1] = 1; before_count++; next }
            if (section == 2 && !($1 in after)) { after[$1] = 1; next }
        }
        section == 1 && field == 0 && /^p[1-9][0-9]*$/ {
            pid = substr($0, 2)
            if (!(pid in cwds)) { field++; next }
        }
        section == 1 && field == 1 && /^fcwd$/ { field++; next }
        # Darwin cwd paths can reach their 1024-byte buffer limit.
        section == 1 && field == 2 && /^n\// && length($0) < 1024 && !/[\\[:cntrl:]]/ {
            cwds[pid] = substr($0, 2)
            cwd_count++
            field = 0
            next
        }
        { invalid = 1; exit 1 }
        END {
            if (invalid || section != 2) exit 1
            delete after[final_ps_pid]
            for (pid in after) {
                if (!(pid in cwds)) exit 1
                if (pid in before) surviving++
            }
            if (!surviving) exit 1
            for (pid in after)
                if (!printed[cwds[pid]]++) print cwds[pid]
        }'
}

wt_physical_process_cwd() (
    cd -P -- "$1" && [[ "$PWD" == /* && ! "$PWD" =~ [[:cntrl:]] && . -ef "$PWD" ]] &&
        printf '%s\n' "$PWD"
)

# Exit 0 when the snapshot can omit <proc-dir>, whose cwd find could not read:
# the process is gone, is a zombie (which has no cwd), belongs to another user,
# or denies the read to this user. systemd --user, ssh-agent, sshd sessions, and
# containers always deny it, so a strict rule would keep every worktree forever.
# Append this user's denied processes to the caller's `denied`. Root can read
# every cwd, so root omits no live process. The <uid> argument is for tests.
wt_unreadable_cwd_is_ignorable() {
    local dir="$1" uid="${2:-$EUID}" key value state='' threads='' name='' error
    [[ -d "$dir" ]] || return 0
    [[ $uid -eq 0 || -O "$dir" ]] || return 0
    while read -r key value _; do
        case "$key" in
            State:) state="$value" ;;
            Threads:) threads="$value"; break ;;
        esac
    done < "$dir/status"
    [[ -d "$dir" ]] || return 0
    # A process whose main thread exited also shows Z, but its other threads live.
    [[ "$state" == [ZX] && "$threads" == [01] ]] && return 0
    # A successful read means that the error had another cause.
    if [[ $uid -eq 0 ]] || error="$(LC_ALL=C readlink -v "$dir/cwd" 2>&1)" ||
        [[ "$error" != *'Permission denied' ]]; then
        return 1
    fi
    read -r name < "$dir/comm" || :
    denied+=" ${name//[^[:graph:]]/?}[${dir##*/}]"
}

# Print one physical cwd per process, then at most one `denied:` line that names
# this user's processes that the output omits. The caller must check the exit
# status before using any output.
wt_process_cwds() {
    local root="$1" dir cwd errors error_re="^find: '?(/proc/[1-9][0-9]*)(/cwd)?'?: "
    if [[ -n "$root" ]]; then
        # Metadata in procfs is not a process. The self link is mandatory.
        [[ -r "$root" && -x "$root" ]] || return 1
        for dir in "$root/self" "$root"/[0-9]*; do
            [[ "$dir" == "$root/self" || "${dir##*/}" =~ ^[0-9]+$ ]] || continue
            [[ -L "$dir/cwd" ]] || return 1
            wt_physical_process_cwd "$dir/cwd" || return 1
        done
    elif [[ "$OSTYPE" == darwin* ]]; then
        local before snapshot final_ps_pid paths
        before="$(ps -ax -o pid= 2>&1)" || return 1
        # Keep the same capture shell alive across lsof and the final ps.
        snapshot="$(
            lsof -a -d cwd -Fn 2>&1 || exit 1
            printf '%s\n' --
            ps -ax -o pid= 2>&1 &
            final_ps_pid=$!
            wait "$final_ps_pid" || exit 1
            printf 'probe=%s\n' "$final_ps_pid"
        )" || return 1
        # Only the line appended after wait can identify the probe.
        final_ps_pid="${snapshot##*$'\n'probe=}"
        [[ "$final_ps_pid" =~ ^[1-9][0-9]*$ ]] || return 1
        paths="$(printf '%s\n' "$before" -- "${snapshot%$'\n'probe=*}" | wt_parse_lsof_cwds "$final_ps_pid")" || return 1
        while IFS= read -r cwd; do
            wt_physical_process_cwd "$cwd" || return 1
        done <<< "$paths"
    else
        # Newlines can occur in directory names, so validate paths before
        # emitting lines. The text after the last NUL is the exit status of find
        # and then its errors. find exits 1 for each link that it cannot read, so
        # accept that status only when every error names a process to omit.
        [[ -L /proc/self/cwd ]] || return 1
        {
            {
                errors="$(LC_ALL=C find /proc -ignore_readdir_race -mindepth 2 -maxdepth 2 -name cwd -type l -printf '%l\0' 2>&1 1>&3)"
                printf '%s\n%s' "$?" "$errors"
            } 3>&1
        } | {
            local unread=0 found=0 denied='' line
            while IFS= read -r -d '' cwd; do
                if [[ -z "$cwd" ]]; then
                    unread=$((unread + 1))
                    continue
                fi
                [[ "$cwd" == /* && ! "$cwd" =~ [[:cntrl:]] ]] || return 1
                printf '%s\n' "$cwd"
                found=1
            done
            [[ $found -eq 1 && "$cwd" == [01]$'\n'* ]] || return 1
            errors="${cwd#*$'\n'}"
            [[ "$cwd" == 0* || -n "$errors" ]] || return 1
            while IFS= read -r line; do
                [[ -n "$line" ]] || continue
                [[ "$line" =~ $error_re ]] || return 1
                wt_unreadable_cwd_is_ignorable "${BASH_REMATCH[1]}" || return 1
                # An error for the process directory explains no link.
                [[ -z "${BASH_REMATCH[2]}" ]] || unread=$((unread - 1))
            done <<< "$errors"
            # A link without an error has no explanation.
            [[ $unread -le 0 ]] || return 1
            [[ -z "$denied" ]] || printf 'denied:%s\n' "$denied"
        }
    fi
}

# An empty snapshot means the probe could not establish complete coverage.
# Warn once per run about processes that the snapshot cannot cover.
wt_load_process_cwds() {
    local cwds last
    WT_PROCESS_CWDS=
    # A process that exits during the scan can make one probe fail, so try twice.
    cwds="$(wt_process_cwds "$1" 2>/dev/null)" ||
        cwds="$(wt_process_cwds "$1" 2>/dev/null)" || return 1
    last="${cwds##*$'\n'}"
    if [[ "$last" == denied:* ]]; then
        cwds="${cwds%$'\n'*}"
        if [[ -z "${WT_DENIED_WARNED:-}" ]]; then
            printf 'warning: cannot read the working directory of your processes:%s; ignoring them\n' "${last#denied:}" >&2
            WT_DENIED_WARNED=1
        fi
    fi
    [[ -n "$cwds" ]] || return 1
    WT_PROCESS_CWDS=$'\n'"${cwds}"$'\n'
}

# Return 0 for a match, 1 for no match, or 2 when we cannot establish idleness.
wt_process_cwd_inside() {
    local path cwd ancestor last_path=
    [[ -n "${WT_PROCESS_CWDS:-}" ]] || return 2
    for path; do
        [[ "$path" == /* && ! "$path" =~ [[:cntrl:]] && -d "$path" && -x "$path" ]] || return 2
        [[ "$path" != "$last_path" ]] || continue
        last_path="$path"
        path="${path%/}"
        if [[ "$WT_PROCESS_CWDS" == *$'\n'"$path"$'\n'* ||
            "$WT_PROCESS_CWDS" == *$'\n'"$path"/* ]]; then
            return 0
        fi
        [[ "$OSTYPE" == darwin* ]] || continue
        # Directory identity covers firmlinks and APFS case and Unicode aliases.
        while IFS= read -r cwd; do
            [[ -n "$cwd" ]] || continue
            ancestor="$cwd"
            while :; do
                [[ -d "$ancestor" && -x "$ancestor" ]] || return 2
                [[ "$ancestor" -ef "$path" ]] && return 0
                [[ "$ancestor" != / ]] || break
                ancestor="${ancestor%/*}"
                ancestor="${ancestor:-/}"
            done
        done <<< "$WT_PROCESS_CWDS"
    done
    return 1
}

# Read active T3 worktree paths. A failed query cannot prove that any external
# worktree is unowned; an absent DB is uncertain under the configured T3 root.
# load_t3_owned <state-db> <t3-root>
load_t3_owned() {
    local db="$1" root="$2" rows row phys
    T3_OWNED=$'\n'
    T3_ALL_OWNED=false
    T3_ROOT_CANON="$(cd -P "$root" 2>/dev/null && pwd)" || T3_ROOT_CANON="$root"
    if [[ ! -e "$db" ]]; then
        T3_ROOT_UNCERTAIN=true
        return 0
    fi
    T3_ROOT_UNCERTAIN=false
    if command -v sqlite3 >/dev/null 2>&1 \
        && rows="$(sqlite3 -readonly -cmd '.timeout 5000' "$db" \
            "select distinct worktree_path from projection_threads where worktree_path is not null and archived_at is null and deleted_at is null" \
            2>/dev/null)"; then
        while IFS= read -r row; do
            [[ -n "$row" ]] || continue
            row="${row%/}"
            T3_OWNED+="${row}"$'\n'
            phys="$(cd -P "$row" 2>/dev/null && pwd)" || continue
            [[ "$phys" == "$row" ]] || T3_OWNED+="${phys}"$'\n'
        done <<<"$rows"
    else
        T3_ALL_OWNED=true
        printf 'warning: cannot read T3 state DB %s; treating worktrees as possibly owned\n' "$db" >&2
    fi
}

# is_t3_owned <path> <canonical-path> <t3-root> — active ownership or uncertain state.
is_t3_owned() {
    local wt="$1" canon="$2" root="$3"
    if [[ "$T3_OWNED" == *$'\n'"$wt"$'\n'* || "$T3_OWNED" == *$'\n'"$canon"$'\n'* ]]; then
        return 0
    fi
    if $T3_ALL_OWNED; then return 0; fi
    $T3_ROOT_UNCERTAIN && [[ "$wt" == "$root"/* || "$canon" == "$T3_ROOT_CANON"/* ]]
}
# Resolve the repo's default branch (main / master / trunk / …) from
# refs/remotes/origin/HEAD. If that's not set, probe the conventional
# alternatives explicitly before defaulting — falling back to a literal
# "main" against a repo whose actual default is "master" or "trunk" would
# silently make every worktree look NOT-merged.
# Refs are shared across a repo's worktrees, so a worktree path works as the
# -C target here just as the main checkout does.
# Echoes the branch name without the "origin/" prefix and returns 0 on
# success; echoes nothing and returns 1 when no remote default resolves,
# so the caller can skip the repo rather than guess.
resolve_default_branch() {
    local repo_root="$1"
    local head_ref candidate
    head_ref="$(git -C "$repo_root" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)"
    if [[ -n "$head_ref" ]]; then
        echo "${head_ref#refs/remotes/origin/}"
        return 0
    fi
    for candidate in main master trunk develop; do
        if git -C "$repo_root" rev-parse --verify --quiet "refs/remotes/origin/$candidate" >/dev/null 2>&1; then
            echo "$candidate"
            return 0
        fi
    done
    echo ""
    return 1
}

# wt_list_nested <wt_path> — emit every git worktree nested inside <wt_path>,
# at any depth and under any directory name (for example
# <wt_path>/.claude/worktrees/x). Paths come from `git worktree list
# --porcelain`. A glob of <wt_path>/.worktrees/*/ adds children that belong to a
# different repo, because the target's own list does not show them. The target
# itself is excluded. One path per line.
wt_list_nested() {
    local wt_path="$1" canon line child seen=$'\n'
    canon="$(cd -P "$wt_path" 2>/dev/null && pwd)" || return 0
    while IFS= read -r line; do
        [[ "$line" == "worktree ${canon}/"* ]] || continue
        line="${line#worktree }"
        seen+="${line}"$'\n'
        printf '%s\n' "$line"
    done < <(git -C "$canon" worktree list --porcelain 2>/dev/null)
    for child in "$canon"/.worktrees/*/; do
        [[ -d "$child" ]] || continue
        [[ -e "${child}.git" ]] || continue
        child="${child%/}"
        [[ "$seen" == *$'\n'"${child}"$'\n'* ]] && continue
        printf '%s\n' "$child"
    done
}

# wt_repo_name <repo-root> — the repository name from the origin URL
# (git@github.com:o/easy-cheese.git -> easy-cheese), else the checkout dir name.
wt_repo_name() {
    local url name=""
    url="$(git -C "$1" remote get-url origin 2>/dev/null || true)"
    if [[ -n "$url" ]]; then
        name="${url%/}"
        name="${name%.git}"
        name="${name##*/}"
        name="${name##*:}"
    fi
    if [[ -z "$name" ]]; then
        name="${1%/}"
        name="${name##*/}"
    fi
    printf '%s\n' "$name"
}

# wt_regen_select <repo-name> <entry>... — print the regenerable entries that
# apply to <repo-name>, one per line. "name<TAB><glob>" matches any path
# component. "path<TAB><glob>" matches from the worktree root: the entry has a
# "/", and a leading "/" is dropped. "<repo>:<pattern>" applies to that repo only.
wt_regen_select() {
    local repo="$1" entry pat
    shift
    for entry in "$@"; do
        pat="$entry"
        if [[ "$entry" == *:* ]]; then
            [[ "${entry%%:*}" == "$repo" ]] || continue
            pat="${entry#*:}"
        fi
        if [[ "$pat" == */* ]]; then
            pat="${pat#/}"
            [[ -n "$pat" ]] && printf 'path\t%s\n' "$pat"
        elif [[ -n "$pat" ]]; then
            printf 'name\t%s\n' "$pat"
        fi
    done
    return 0
}

# wt_path_under <relative-path> <glob> — exit 0 when the path matches the glob
# or lies under a match (website/content/docs/x.md is under website/content/docs).
wt_path_under() {
    # shellcheck disable=SC2053  # $2 is a glob on purpose; [[ ]] never expands it to files
    [[ "$1" == $2 || "$1" == $2/* ]]
}

# wt_path_inside <path> <dir> — exit 0 when <path> is <dir> or lies below it.
# <path> need not exist: its nearest existing ancestor resolves symlinks.
wt_path_inside() {
    local p="$1" rest="" d
    while [[ ! -d "$p" ]]; do
        rest="/${p##*/}${rest}"
        p="$(dirname "$p")"
    done
    p="$(cd -P "$p" && pwd)${rest}" || return 1
    d="$(cd -P "$2" 2>/dev/null && pwd)" || return 1
    [[ "$p" == "$d" || "$p" == "$d"/* ]]
}

# wt_cheese_class <path> — classify one file under .cheese/ (<path> is relative
# to .cheese/). Exit 1 for throwaway: a file under cut/ or a review or scratch
# dir, or a loose top-level file other than a wheypoint record. Exit 2 for a
# cook/ or press/ report: throwaway once the branch is merged, keep-worthy
# before. Exit 0 for keep-worthy: wheypoint*/wp-intent* records and every other
# dir, known or not.
wt_cheese_class() {
    local rel="$1"
    if [[ "$rel" != */* ]]; then
        case "$rel" in
            wheypoint*|wp-intent*) return 0 ;;
            *) return 1 ;;
        esac
    fi
    case "${rel%%/*}" in
        age|plate|affinage|cure|cut|reviews|press-history|press-decisions|scratch|tmp) return 1 ;;
        cook|press) return 2 ;;
    esac
    return 0
}

# wt_cheese_archive_dir <base> <repo> <slug> <head-sha> — echo the first free
# copy destination: <base>/<repo>/<slug>, then <slug>-<sha8>, then
# <slug>-<sha8>-<n> from n=2.
wt_cheese_archive_dir() {
    local dest="$1/$2/$3" base n=2
    if [[ -e "$dest" || -L "$dest" ]]; then
        base="${dest}-${4:0:8}"
        dest="$base"
        while [[ -e "$dest" || -L "$dest" ]]; do
            dest="${base}-${n}"
            n=$((n + 1))
        done
    fi
    printf '%s\n' "$dest"
}

# wt_cheese_tracked_changed <worktree> — exit 0 when a tracked or staged file
# under .cheese/ differs from HEAD and is still on disk. Deleted files have
# nothing to copy, so they do not count.
wt_cheese_tracked_changed() {
    [[ -n "$(git -C "$1" diff --name-only --diff-filter=d HEAD -- .cheese 2>/dev/null)" ]]
}

# wt_child_blocks_removal <child_path> — exit 0 (blocks) when the nested child
# has work that must not be lost: uncommitted changes, staged changes, untracked
# files, or commits not yet on its remote default branch. Exit 1 when the child
# is clean and fully merged (safe to drop with its parent). Predicates mirror
# wt-sweep's check_worktree (git diff [--cached], ls-files --others, rev-list
# against origin/<default>).
wt_child_blocks_removal() {
    local child="$1"

    # Uncommitted (unstaged) changes.
    if ! git -C "$child" diff --quiet HEAD 2>/dev/null; then
        return 0
    fi
    # Staged but uncommitted changes.
    if ! git -C "$child" diff --cached --quiet 2>/dev/null; then
        return 0
    fi
    # Untracked files.
    if [[ -n "$(git -C "$child" ls-files --others --exclude-standard 2>/dev/null)" ]]; then
        return 0
    fi
    # .cheese/ notes — gitignored, so ls-files --exclude-standard above never
    # sees them, but a handoff note there is still work to lose.
    if [[ -n "$(git -C "$child" ls-files --others -- .cheese 2>/dev/null)" ]]; then
        return 0
    fi
    # Unmerged commits: ahead of the remote default branch.
    # Deliberately omits the gh squash-merge check that check_worktree runs: a
    # squash-merged child still ahead of origin/default is flagged as blocking.
    # That over-blocks (never under-blocks), which is the safe bias here.
    local default
    if default="$(resolve_default_branch "$child")" && [[ -n "$default" ]]; then
        local ahead
        ahead="$(git -C "$child" rev-list --count "origin/${default}..HEAD" 2>/dev/null || echo 0)"
        if (( ahead > 0 )); then
            return 0
        fi
    fi
    return 1
}

# wt_main_checkout <worktree> — print the main worktree of <worktree>'s repo:
# the first `git worktree list --porcelain` entry. That is the checkout for a
# normal or separate-gitdir repo and the repo dir for a bare repo; never derive
# it with `dirname` of the common dir. Exit 1 outside a git repo.
wt_main_checkout() {
    local line=""
    IFS= read -r line < <(git -C "$1" worktree list --porcelain 2>/dev/null) || true
    [[ "$line" == "worktree "* ]] || return 1
    printf '%s\n' "${line#worktree }"
}

# wt_is_locked <worktree> — exit 0 when `git worktree lock` holds it (git keeps
# a `locked` file in the worktree's own admin dir).
wt_is_locked() {
    local git_dir
    git_dir="$(git -C "$1" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || return 1
    [[ -e "${git_dir}/locked" ]]
}

# wt_archive_tag <repo> <slug> <head-sha> — echo the first archive tag that is
# free or already points at <head-sha>: archive/<slug>, then
# archive/<slug>-<sha8>, then archive/wt-<sha12> (when <slug> is not a valid
# ref name). Two worktrees with one basename so get distinct tags. Exit 1 when
# none is usable.
wt_archive_tag() {
    local repo="$1" slug="$2" head="$3" tag
    for tag in "archive/${slug}" "archive/${slug}-${head:0:8}" "archive/wt-${head:0:12}"; do
        git check-ref-format "refs/tags/${tag}" || continue
        if ! git -C "$repo" show-ref --verify --quiet "refs/tags/${tag}" \
            || [[ "$(git -C "$repo" rev-parse --verify --quiet "refs/tags/${tag}^{commit}")" == "$head" ]]; then
            echo "$tag"
            return 0
        fi
    done
    return 1
}

# wt_find [--root DIR] [--branch S] [--slug S] [--repo NAME] [--stale DAYS]
# Mechanical cross-repo worktree search under DIR (default ~/Dev), discovered via
# the <repo>/.worktrees/<slug>/ convention (same glob basis as ccw()). Emits one
# tab-separated `path<TAB>status` row per matching worktree, where status is
# "<branch> (<relative-age>)". All provided criteria are ANDed:
#   --branch/--slug : substring match on the worktree branch / dir name
#   --repo          : exact match on the repo directory name
#   --stale DAYS    : only worktrees whose last commit is older than DAYS days
wt_find() {
    local root="${HOME}/Dev"
    local f_branch="" f_slug="" f_repo="" f_stale=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --root)   root="$2"; shift 2 ;;
            --branch) f_branch="$2"; shift 2 ;;
            --slug)   f_slug="$2"; shift 2 ;;
            --repo)   f_repo="$2"; shift 2 ;;
            --stale)  f_stale="$2"; shift 2 ;;
            *) echo "wt_find: unknown option: $1" >&2; return 2 ;;
        esac
    done

    if [[ -n "$f_stale" && ! "$f_stale" =~ ^[0-9]+$ ]]; then
        echo "wt_find: --stale expects a number of days, got: $f_stale" >&2
        return 2
    fi

    [[ -d "$root" ]] || return 0

    local now wt_root repo_root repo_name child branch last_epoch last_rel
    now="$(date +%s)"

    while IFS= read -r wt_root; do
        repo_root="$(dirname "$wt_root")"
        repo_name="$(basename "$repo_root")"
        if [[ -n "$f_repo" && "$repo_name" != "$f_repo" ]]; then
            continue
        fi
        for child in "$wt_root"/*/; do
            [[ -d "$child" ]] || continue
            [[ -e "${child}.git" ]] || continue
            child="${child%/}"

            if [[ -n "$f_slug" && "${child##*/}" != *"$f_slug"* ]]; then
                continue
            fi

            branch="$(git -C "$child" symbolic-ref --short --quiet HEAD 2>/dev/null || echo '(detached)')"
            if [[ -n "$f_branch" && "$branch" != *"$f_branch"* ]]; then
                continue
            fi

            if [[ -n "$f_stale" ]]; then
                last_epoch="$(git -C "$child" log -1 --format='%ct' 2>/dev/null || echo 0)"
                if (( last_epoch == 0 || (now - last_epoch) < f_stale * 86400 )); then
                    continue
                fi
            fi

            last_rel="$(git -C "$child" log -1 --format='%cr' 2>/dev/null || echo 'unknown')"
            printf '%s\t%s (%s)\n' "$child" "$branch" "$last_rel"
        done
    done < <(find "$root" -maxdepth 3 -type d -name '.worktrees' 2>/dev/null)
}
