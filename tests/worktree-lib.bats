#!/usr/bin/env bats
# Tests for bin/lib/worktree.sh — the shared worktree helpers used by
# wt-sweep (nested detection) and wt-find (cross-repo search).
#
# WHY these matter: wt_child_blocks_removal is the predicate that stops
# wt-sweep from deleting a parent worktree that nests unmerged/dirty work.
# A false "doesn't block" here means real, unpushed work gets destroyed —
# so every blocking condition (dirty / staged / untracked / unmerged) gets
# a test, plus the clean-and-merged negative case.

load worktree-fixture

DOTFILES_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"

setup() {
  source "$DOTFILES_DIR/bin/lib/worktree.sh"
  SCAN=$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/wtlib.XXXXXX")" && pwd -P)
}

teardown() {
  if [[ -n "${CHILD:-}" ]]; then
    kill "$CHILD" 2>/dev/null || true
    wait "$CHILD" 2>/dev/null || true
  fi
  [[ -n "${SCAN:-}" ]] || return 0
  rm -rf "$SCAN"
}

@test "a partial lsof report cannot prove a worktree is idle" {
  run wt_parse_lsof_cwds 702 <<'ROWS'
123
456
--
p123
fcwd
n/first dir
p456
fcwd
--
123
456
ROWS
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "the final inventory excludes only the completed probe and discards exited cwds" {
  run wt_parse_lsof_cwds 702 <<'ROWS'
  123
  456
  417
  701
--
p123
fcwd
n/first dir
p456
fcwd
n/exited
p417
fcwd
n/second
p901
fcwd
n/new process
--
  123
  417
  702
  901
ROWS
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | LC_ALL=C sort)" = $'/first dir\n/new process\n/second' ]
}

@test "a final PID without a cwd is uncertain even if it started after the first inventory" {
  run wt_parse_lsof_cwds 702 <<'ROWS'
101
--
p101
fcwd
n/private/tmp
--
101
202
702
ROWS
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "escaped, control, and potentially truncated lsof paths are uncertain" {
  local path long_path
  printf -v long_path '/%01022d' 0
  for path in '/escaped\x09path' $'/control\tpath' "$long_path"; do
    run wt_parse_lsof_cwds 702 <<< "$(printf '123\n--\np123\nfcwd\nn%s\n--\n123' "$path")"
    [ "$status" -eq 1 ]
    [ -z "$output" ]
  done
}

@test "proc override ignores metadata but rejects a PID with no cwd" {
  mkdir -p "$SCAN/proc/self" "$SCAN/proc/123" "$SCAN/live"
  ln -s "$SCAN" "$SCAN/proc/self/cwd"
  ln -s "$SCAN/live" "$SCAN/proc/123/cwd"
  touch "$SCAN/proc/cpuinfo"
  run wt_process_cwds "$SCAN/proc"
  [ "$status" -eq 0 ]
  [ "$output" = "$SCAN"$'\n'"$SCAN/live" ]
  mkdir "$SCAN/proc/456"
  if wt_load_process_cwds "$SCAN/proc"; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
}

@test "a failed lsof with plausible output clears an earlier process snapshot" {
  OSTYPE=darwin
  ps() { printf '123\n'; }
  lsof() { printf 'p123\nfcwd\nn%s\n' "$SCAN"; }
  wt_load_process_cwds ""
  wt_process_cwd_inside "$SCAN"
  lsof() { printf 'p123\nfcwd\nn%s\n' "$SCAN"; return 9; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
  run wt_process_cwd_inside "$SCAN"
  [ "$status" -eq 2 ]
}

# find_error PID MESSAGE — the error that GNU find prints for an unreadable cwd link.
find_error() {
  printf "find: '/proc/%s/cwd': %s\n" "$1" "$2" >&2
}
@test "the Linux process probe discards valid paths followed by failure or invalid data" {
  [[ -L /proc/self/cwd ]] || skip "requires Linux procfs"
  find() { printf '%s\0' "$SCAN"; }
  wt_load_process_cwds ""
  wt_process_cwd_inside "$SCAN"
  local failure
  # Status 1 without an error message has no explanation.
  for failure in 1 9; do
    find() { printf '%s\0' "$SCAN"; return "$failure"; }
    if wt_load_process_cwds ""; then return 1; fi
    [ -z "$WT_PROCESS_CWDS" ]
  done
  find() { printf '%s' "$SCAN"; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
  find() { printf '%s\0' "$SCAN"$'\n/second'; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
  # An exited process explains the status, but the snapshot is empty.
  find() { printf '\0'; find_error 999999999 'No such file or directory'; return 1; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
}

@test "a failed, empty, or malformed process inventory cannot prove idleness" {
  OSTYPE=darwin
  local final_case
  lsof() { printf 'p123\nfcwd\nn%s\n' "$SCAN"; : > "$SCAN/lsof-done"; }
  ps() { printf '123\n'; return 9; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
  ps() { printf '123\n[truncated]\n'; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
  ps() {
    if [[ ! -f "$SCAN/lsof-done" ]]; then printf '123\n'; return; fi
    case "$final_case" in
      failed) printf '123\n'; return 9 ;;
      empty) return 0 ;;
      warning) printf '123\n'; printf '[truncated]\n' >&2 ;;
      fake_probe) printf '123\n202\nprobe=202\n' ;;
    esac
  }
  for final_case in failed empty warning fake_probe; do
    rm -f "$SCAN/lsof-done"
    if wt_load_process_cwds ""; then return 1; fi
    [ -z "$WT_PROCESS_CWDS" ]
  done
}

@test "an unresolvable cwd or worktree path cannot prove idleness" {
  OSTYPE=darwin
  ps() { printf '123\n'; }
  lsof() { printf 'p123\nfcwd\nn%s/missing\n' "$SCAN"; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
  lsof() { printf 'p123\nfcwd\nn%s\n' "$SCAN"; }
  wt_load_process_cwds ""
  run wt_process_cwd_inside "$SCAN/missing"
  [ "$status" -eq 2 ]
}

# start_in DIR COMMAND... — run COMMAND with its cwd in DIR and set CHILD.
# COMMAND must exec the long-lived process, so CHILD is that process.
start_in() {
  local dir="$1" attempt
  shift
  rm -f "$SCAN/ready"
  (cd "$dir" && touch "$SCAN/ready" && exec "$@") >/dev/null 2>&1 3>&- &
  CHILD=$!
  for ((attempt = 0; attempt < 50; attempt++)); do
    [[ -f "$SCAN/ready" ]] && break
    sleep 0.1
  done
  [[ -f "$SCAN/ready" ]]
}

# A copy of sleep that this user can execute but not read. The kernel makes the
# process non-dumpable and denies its cwd, as for ssh-agent and sshd sessions.
start_denied_process() {
  [[ -L /proc/self/cwd && $EUID -ne 0 ]] || skip "requires Linux procfs and a user other than root"
  local attempt
  mkdir "$SCAN/bin" "$SCAN/denied"
  cp "$(readlink -f "$(command -v sleep)")" "$SCAN/bin/sleep"
  chmod 0111 "$SCAN/bin/sleep"
  start_in "$SCAN/denied" "$SCAN/bin/sleep" 300
  for ((attempt = 0; attempt < 50; attempt++)); do
    readlink "/proc/$CHILD/cwd" >/dev/null || break
    sleep 0.1
  done
  [ -O "/proc/$CHILD" ]
  run readlink "/proc/$CHILD/cwd"
  [ "$status" -ne 0 ]
}

@test "the native process probe sees a real child or refuses to prove idleness" {
  mkdir "$SCAN/live"
  start_in "$SCAN/live" sleep 300
  local loaded=false
  if wt_load_process_cwds ""; then loaded=true; fi
  run wt_process_cwd_inside "$SCAN/live"
  if $loaded; then
    [ "$status" -eq 0 ]
  else
    [ "$status" -eq 2 ]
  fi
}

@test "unreadable processes of other users do not make the Linux snapshot uncertain" {
  [[ -d /proc/1 && ! -O /proc/1 ]] || skip "requires Linux procfs and a user other than root"
  [[ ! -e /proc/1/cwd ]] || skip "requires an unreadable foreign process"
  mkdir "$SCAN/live" "$SCAN/idle"
  start_in "$SCAN/live" sleep 300
  wt_load_process_cwds ""
  wt_process_cwd_inside "$SCAN/live"
  run wt_process_cwd_inside "$SCAN/idle"
  [ "$status" -eq 1 ]
}

@test "a denied cwd of an own process is omitted with one warning that names it" {
  start_denied_process
  mkdir "$SCAN/idle"
  wt_load_process_cwds "" 2> "$SCAN/first"
  wt_load_process_cwds "" 2> "$SCAN/second"
  grep -F " sleep[$CHILD]" "$SCAN/first"
  [ ! -s "$SCAN/second" ]
  [[ "$WT_PROCESS_CWDS" != *denied:* ]]
  run wt_process_cwd_inside "$SCAN/idle"
  [ "$status" -eq 1 ]
  # A snapshot of denied processes only is empty.
  find() { printf '\0'; find_error "$CHILD" 'Permission denied'; return 1; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
}

@test "an own live process with an unreadable cwd for any other reason is uncertain" {
  [[ -L /proc/self/cwd ]] || skip "requires Linux procfs"
  start_in "$SCAN" sleep 300
  find() { printf '%s\0' "$SCAN" ''; find_error "$CHILD" 'Input/output error'; return 1; }
  readlink() { printf 'readlink: cwd: Input/output error\n' >&2; return 1; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
  run wt_process_cwd_inside "$SCAN"
  [ "$status" -eq 2 ]
}

@test "a readable cwd whose name contains Permission denied is not a denied cwd" {
  [[ -L /proc/self/cwd ]] || skip "requires Linux procfs"
  mkdir "$SCAN/Permission denied"
  start_in "$SCAN/Permission denied" sleep 300
  find() { printf '%s\0' "$SCAN" ''; find_error "$CHILD" 'Cannot allocate memory'; return 1; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
}

@test "a denied link does not excuse another find error or an unexplained link" {
  [[ -d /proc/1 && ! -O /proc/1 ]] || skip "requires Linux procfs and a user other than root"
  start_in "$SCAN" sleep 300
  find() { printf '%s\0' "$SCAN" ''; find_error 1 'Permission denied'; return 1; }
  wt_load_process_cwds ""
  find() { printf '%s\0' "$SCAN" ''; find_error 1 'Permission denied'; printf "find: '/proc': Input/output error\n" >&2; return 1; }
  if wt_load_process_cwds ""; then return 1; fi
  # find could not open the directory of a live process, so it printed no link.
  find() { printf '%s\0' "$SCAN" ''; find_error 1 'Permission denied'; printf "find: '/proc/%s': Cannot allocate memory\n" "$CHILD" >&2; return 1; }
  if wt_load_process_cwds ""; then return 1; fi
  find() { printf '%s\0' "$SCAN" '' ''; find_error 1 'Permission denied'; return 1; }
  if wt_load_process_cwds ""; then return 1; fi
  # An error for a directory does not explain an empty link.
  find() { printf '%s\0' "$SCAN" ''; printf "find: '/proc/999999999': No such file or directory\n" >&2; return 1; }
  if wt_load_process_cwds ""; then return 1; fi
  [ -z "$WT_PROCESS_CWDS" ]
}

@test "root does not omit a process that denies its cwd" {
  start_denied_process
  local denied=
  wt_unreadable_cwd_is_ignorable "/proc/$CHILD"
  [ "$denied" = " sleep[$CHILD]" ]
  run wt_unreadable_cwd_is_ignorable "/proc/$CHILD" 0
  [ "$status" -eq 1 ]
  # In the namespace EUID is 0, but the kernel still denies the host process.
  if unshare -r true 2>/dev/null; then
    run unshare -r bash -c 'source "$1"; [[ $EUID -eq 0 ]] && ! wt_load_process_cwds "" && [[ -z "$WT_PROCESS_CWDS" ]]' \
      _ "$DOTFILES_DIR/bin/lib/worktree.sh"
    [ "$status" -eq 0 ]
  fi
}

# wait_for_zombie PID — wait until the main thread of PID has exited.
wait_for_zombie() {
  local attempt
  for ((attempt = 0; attempt < 50; attempt++)); do
    grep -qs '^State:.Z' "/proc/$1/status" && return
    sleep 0.1
  done
  return 1
}

@test "a process that exits during the scan and a zombie are not errors" {
  [[ -L /proc/self/cwd ]] || skip "requires Linux procfs"
  # The background child exits after the exec, and sleep never reaps it.
  start_in "$SCAN" bash -c 'sleep 0.5 & echo $! > zombie; exec sleep 300'
  local zombie attempt
  for ((attempt = 0; attempt < 50; attempt++)); do
    [[ -s "$SCAN/zombie" ]] && break
    sleep 0.1
  done
  zombie="$(cat "$SCAN/zombie")"
  wait_for_zombie "$zombie"
  # No Linux PID can reach this number.
  find() {
    printf '%s\0' "$SCAN" '' ''
    find_error 999999999 'No such file or directory'
    find_error "$zombie" 'No such file or directory'
    return 1
  }
  wt_load_process_cwds ""
  wt_process_cwd_inside "$SCAN"
}

@test "a live process whose main thread exited is uncertain, not a zombie" {
  # A real process in this state would make the scans of parallel tests fail.
  mkdir "$SCAN/42"
  printf 'State:\tZ (zombie)\nThreads:\t1\n' > "$SCAN/42/status"
  wt_unreadable_cwd_is_ignorable "$SCAN/42"
  printf 'State:\tZ (zombie)\nThreads:\t2\n' > "$SCAN/42/status"
  run wt_unreadable_cwd_is_ignorable "$SCAN/42"
  [ "$status" -eq 1 ]
}

@test "a probe that fails once is tried again" {
  [[ -L /proc/self/cwd ]] || skip "requires Linux procfs"
  find() {
    printf '%s\0' "$SCAN"
    [[ ! -e "$SCAN/tried" ]] || return 0
    : > "$SCAN/tried"
    printf "find: '/proc/999999999/task': No such process\n" >&2
    return 1
  }
  wt_load_process_cwds ""
  wt_process_cwd_inside "$SCAN"
}

# ── wt_repo_name / wt_regen_select / wt_path_under ──────────────────────────

@test "wt_repo_name: reads the name from ssh, https, and path origins" {
  local url
  mkdir -p "$SCAN/clone"
  git -C "$SCAN/clone" init -q
  for url in git@github.com:o/easy-cheese.git https://github.com/o/easy-cheese \
             https://github.com/o/easy-cheese.git/ /srv/git/easy-cheese.git; do
    git -C "$SCAN/clone" remote remove origin 2>/dev/null || true
    git -C "$SCAN/clone" remote add origin "$url"
    run wt_repo_name "$SCAN/clone"
    [[ "$output" == "easy-cheese" ]] || { echo "$url -> $output"; return 1; }
  done
}

@test "wt_repo_name: falls back to the checkout dir name without an origin" {
  mkdir -p "$SCAN/local-only"
  git -C "$SCAN/local-only" init -q
  run wt_repo_name "$SCAN/local-only"
  [[ "$output" == "local-only" ]] || { echo "got: $output"; return 1; }
}

@test "wt_regen_select: splits names and anchored paths and keeps only this repo's entries" {
  run wt_regen_select tdbr target '*.pyz' .claude/workflows tdbr:/reports tdbr:.godot \
    easy-cheese:/vendor easy-cheese:website/content/docs /
  [[ "$output" == $'name\ttarget\nname\t*.pyz\npath\t.claude/workflows\npath\treports\nname\t.godot' ]] || {
    echo "got: $output"; return 1; }
}

@test "wt_path_under: matches the glob and paths below it, not name prefixes" {
  wt_path_under website/content/docs website/content/docs
  wt_path_under website/content/docs/skills/cook.md website/content/docs
  wt_path_under frontend/mold-review/test-results/r.json 'frontend/*/test-results'
  run wt_path_under website/content/docsx website/content/docs
  [[ $status -eq 1 ]] || { echo "name prefix matched"; return 1; }
  run wt_path_under sub/reports/x reports
  [[ $status -eq 1 ]] || { echo "nested path matched an anchored glob"; return 1; }
}

@test "wt_path_inside: resolves the nearest existing ancestor, not name prefixes" {
  mkdir -p "$SCAN/wt/sub" "$SCAN/wtx"
  ln -s "$SCAN/wt/sub" "$SCAN/link"
  wt_path_inside "$SCAN/wt" "$SCAN/wt"
  wt_path_inside "$SCAN/wt/new/deeper" "$SCAN/wt"
  wt_path_inside "$SCAN/link/new" "$SCAN/wt"
  run wt_path_inside "$SCAN/wtx/new" "$SCAN/wt"
  [[ $status -eq 1 ]] || { echo "name prefix matched"; return 1; }
  run wt_path_inside "$SCAN/other/new" "$SCAN/wt"
  [[ $status -eq 1 ]] || { echo "outside path matched"; return 1; }
}

# ── resolve_default_branch ───────────────────────────────────────────

@test "resolve_default_branch reads origin/HEAD" {
  create_repo "$SCAN/repo"
  run resolve_default_branch "$SCAN/repo"
  [[ $status -eq 0 ]]
  [[ "$output" == "main" ]]
}

@test "resolve_default_branch resolves a non-main default" {
  create_repo "$SCAN/repo" "master"
  run resolve_default_branch "$SCAN/repo"
  [[ "$output" == "master" ]]
}

@test "resolve_default_branch fails when no remote default resolves" {
  mkdir -p "$SCAN/bare"
  git -C "$SCAN/bare" init -b main --quiet
  git -C "$SCAN/bare" config user.email t@t.com
  git -C "$SCAN/bare" config user.name T
  echo x > "$SCAN/bare/f"; git -C "$SCAN/bare" add f; git -C "$SCAN/bare" commit -m i --quiet
  run resolve_default_branch "$SCAN/bare"
  [[ $status -eq 1 ]]
  [[ -z "$output" ]]
}

# ── wt_list_nested ───────────────────────────────────────────────────

@test "wt_list_nested finds children under .worktrees" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "parent"
  local parent="$SCAN/repo/.worktrees/parent"
  git -C "$parent" worktree add "$parent/.worktrees/childA" -b claude/childA --quiet 2>/dev/null

  run wt_list_nested "$parent"
  [[ $status -eq 0 ]]
  [[ "$output" == *".worktrees/childA"* ]]
}

@test "wt_list_nested emits nothing when there are no nested worktrees" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "lonely"
  run wt_list_nested "$SCAN/repo/.worktrees/lonely"
  [[ $status -eq 0 ]]
  [[ -z "$output" ]]
}

@test "wt_list_nested ignores a non-worktree dir without .git" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "parent"
  mkdir -p "$SCAN/repo/.worktrees/parent/.worktrees/notawt"
  run wt_list_nested "$SCAN/repo/.worktrees/parent"
  [[ -z "$output" ]]
}

# ── wt_child_blocks_removal ──────────────────────────────────────────

@test "wt_child_blocks_removal: clean merged child does NOT block" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "clean"
  run wt_child_blocks_removal "$SCAN/repo/.worktrees/clean"
  [[ $status -eq 1 ]]
}

@test "wt_child_blocks_removal: uncommitted changes block" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "dirty"
  echo "wip" >> "$SCAN/repo/.worktrees/dirty/README.md"
  run wt_child_blocks_removal "$SCAN/repo/.worktrees/dirty"
  [[ $status -eq 0 ]]
}

@test "wt_child_blocks_removal: staged changes block" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "staged"
  echo "new" > "$SCAN/repo/.worktrees/staged/new.txt"
  git -C "$SCAN/repo/.worktrees/staged" add new.txt
  run wt_child_blocks_removal "$SCAN/repo/.worktrees/staged"
  [[ $status -eq 0 ]]
}

@test "wt_child_blocks_removal: untracked files block" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "untracked"
  echo "scratch" > "$SCAN/repo/.worktrees/untracked/scratch.txt"
  run wt_child_blocks_removal "$SCAN/repo/.worktrees/untracked"
  [[ $status -eq 0 ]]
}

@test "wt_child_blocks_removal: gitignored .cheese/ notes block" {
  create_repo "$SCAN/repo"
  echo ".cheese/" > "$SCAN/repo/.gitignore"
  git -C "$SCAN/repo" add .gitignore
  git -C "$SCAN/repo" commit -m "gitignore" --quiet
  git -C "$SCAN/repo" push --quiet origin main
  add_worktree "$SCAN/repo" "noted"
  mkdir -p "$SCAN/repo/.worktrees/noted/.cheese/notes"
  echo "handoff" > "$SCAN/repo/.worktrees/noted/.cheese/notes/slug.md"
  run wt_child_blocks_removal "$SCAN/repo/.worktrees/noted"
  [[ $status -eq 0 ]]
}

# ── wt_cheese_class / wt_cheese_archive_dir ────────────────────────────────

@test "wt_cheese_class: review, cut, and scratch dirs and loose files are throwaway" {
  local rel
  for rel in age/r.md plate/state.json affinage/x cure/y.md reviews/a/b.md cut/c.json \
             cut/deep/c.json press-history/1.json press-decisions/d.md scratch/probe.sh \
             tmp/t notes.md state.json; do
    run wt_cheese_class "$rel"
    [[ $status -eq 1 ]] || { echo "not throwaway ($status): $rel"; return 1; }
  done
}

@test "wt_cheese_class: cook and press reports depend on the merge state" {
  local rel
  for rel in cook/c.md cook/slug/receipt.json press/p.json press/run/p.md; do
    run wt_cheese_class "$rel"
    [[ $status -eq 2 ]] || { echo "not merge-dependent ($status): $rel"; return 1; }
  done
}

@test "wt_cheese_class: work dirs, wheypoint records, and unknown dirs are keep-worthy" {
  local rel
  for rel in specs/s.md plans/p.md research/r.md notes/n.md issues/i.md glossary/g.md \
             mold/m.json durable/d.md build-optimize/b.md \
             wheypoint.json wheypoint-slug.md wp-intent.json unknown-dir/x \
             age-notes/x scratchpad/x cooking/x cut-notes/x; do
    run wt_cheese_class "$rel"
    [[ $status -eq 0 ]] || { echo "not keep-worthy ($status): $rel"; return 1; }
  done
}

@test "wt_cheese_archive_dir: uses the slug, then the short sha, then a counter" {
  local base="$SCAN/arch" sha=0123456789abcdef0123456789abcdef01234567
  run wt_cheese_archive_dir "$base" repo feat "$sha"
  [[ "$output" == "$base/repo/feat" ]] || { echo "got: $output"; return 1; }
  mkdir -p "$base/repo/feat"
  run wt_cheese_archive_dir "$base" repo feat "$sha"
  [[ "$output" == "$base/repo/feat-01234567" ]] || { echo "got: $output"; return 1; }
  mkdir -p "$base/repo/feat-01234567"
  run wt_cheese_archive_dir "$base" repo feat "$sha"
  [[ "$output" == "$base/repo/feat-01234567-2" ]] || { echo "got: $output"; return 1; }
}

@test "wt_cheese_tracked_changed: counts changed and staged files, not clean or deleted ones" {
  create_repo "$SCAN/repo"
  local r="$SCAN/repo"
  mkdir -p "$r/.cheese/specs"
  echo v1 > "$r/.cheese/specs/a.md"
  echo v1 > "$r/.cheese/specs/b.md"
  git -C "$r" add .cheese
  git -C "$r" commit -m cheese --quiet
  run wt_cheese_tracked_changed "$r"
  [[ $status -eq 1 ]] || { echo "clean tracked files counted"; return 1; }
  rm "$r/.cheese/specs/b.md"
  run wt_cheese_tracked_changed "$r"
  [[ $status -eq 1 ]] || { echo "a deleted file counted"; return 1; }
  echo v2 >> "$r/.cheese/specs/a.md"
  run wt_cheese_tracked_changed "$r"
  [[ $status -eq 0 ]] || { echo "a modified file missed"; return 1; }
  git -C "$r" checkout --quiet -- .cheese/specs/a.md
  echo new > "$r/.cheese/specs/c.md"
  git -C "$r" add .cheese/specs/c.md
  run wt_cheese_tracked_changed "$r"
  [[ $status -eq 0 ]] || { echo "a staged new file missed"; return 1; }
}

@test "wt_child_blocks_removal: unmerged commits block" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "ahead"
  echo "feature" > "$SCAN/repo/.worktrees/ahead/feature.txt"
  git -C "$SCAN/repo/.worktrees/ahead" add feature.txt
  git -C "$SCAN/repo/.worktrees/ahead" commit -m "feature" --quiet
  run wt_child_blocks_removal "$SCAN/repo/.worktrees/ahead"
  [[ $status -eq 0 ]]
}

# ── wt_find ──────────────────────────────────────────────────────────

@test "wt_find by slug substring returns the matching worktree path" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "alpha-feature"
  add_worktree "$SCAN/repo" "beta-fix"
  run wt_find --root "$SCAN" --slug alpha
  [[ $status -eq 0 ]]
  [[ "$output" == *"alpha-feature"* ]]
  [[ "$output" != *"beta-fix"* ]]
}

@test "wt_find by branch substring matches the worktree HEAD branch" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "wt1" "feat/login"
  add_worktree "$SCAN/repo" "wt2" "fix/logout"
  run wt_find --root "$SCAN" --branch login
  [[ "$output" == *"wt1"* ]]
  [[ "$output" != *"wt2"* ]]
}

@test "wt_find by repo name restricts to that repo" {
  create_repo "$SCAN/alpha"
  create_repo "$SCAN/bravo"
  add_worktree "$SCAN/alpha" "a-wt"
  add_worktree "$SCAN/bravo" "b-wt"
  run wt_find --root "$SCAN" --repo bravo
  [[ "$output" == *"b-wt"* ]]
  [[ "$output" != *"a-wt"* ]]
}

@test "wt_find emits path TAB status with branch and age" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "wt1" "claude/wt1"
  run wt_find --root "$SCAN" --slug wt1
  [[ "$output" == *"$SCAN/repo/.worktrees/wt1	claude/wt1 ("* ]]
}

@test "wt_find --stale excludes fresh worktrees" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "fresh"
  # Just committed, so 1-day staleness window must exclude it.
  run wt_find --root "$SCAN" --stale 1
  [[ -z "$output" ]]
}

# Positive complement to the exclude case above: a worktree whose last commit
# is older than the window MUST be returned. Without this, a --stale filter
# that always emitted nothing would still pass "excludes fresh".
@test "wt_find --stale includes a worktree older than the window" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "ancient"
  local old_epoch=$(( $(date +%s) - 30 * 86400 ))
  GIT_AUTHOR_DATE="@${old_epoch} +0000" GIT_COMMITTER_DATE="@${old_epoch} +0000" \
    git -C "$SCAN/repo/.worktrees/ancient" commit --allow-empty -m "old" --quiet
  run wt_find --root "$SCAN" --stale 7
  [[ $status -eq 0 ]]
  [[ "$output" == *"ancient"* ]]
}

# Criteria AND together (spec: "criteria AND together"). --slug matches both
# worktrees by substring; --branch narrows to one. An OR would return both —
# this locks the intersection.
@test "wt_find ANDs criteria: slug matches two, branch narrows to one" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "alpha-one" "feat/login"
  add_worktree "$SCAN/repo" "alpha-two" "fix/logout"
  run wt_find --root "$SCAN" --slug alpha --branch login
  [[ $status -eq 0 ]]
  [[ "$output" == *"alpha-one"* ]]
  [[ "$output" != *"alpha-two"* ]]
}

@test "wt_find returns nothing for a missing root" {
  run wt_find --root "/nonexistent/$$"
  [[ $status -eq 0 ]]
  [[ -z "$output" ]]
}

# A non-numeric --stale must fail loud, not be silently coerced to 0 (which
# would disable the stale filter and quietly return every worktree).
@test "wt_find --stale rejects a non-numeric value" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "alpha"
  run wt_find --root "$SCAN" --stale soon
  [[ $status -eq 2 ]]
  [[ "$output" == *"--stale expects a number"* ]]
  [[ "$output" != *"alpha"* ]]
}

# ── wt_main_checkout / wt_is_locked / wt_archive_tag ─────────────────────────────

@test "wt_main_checkout prints the main checkout for a linked worktree" {
  create_repo "$SCAN/repo"
  git -C "$SCAN/repo" worktree add --quiet "$SCAN/far/wt" -b far
  run wt_main_checkout "$SCAN/far/wt"
  [[ $status -eq 0 ]]
  # git reports physical paths; macOS TMPDIR crosses /var.
  [[ "$output" == "$(cd -P "$SCAN" && pwd)/repo" ]]
}

@test "wt_main_checkout prints the bare repo dir for a worktree of a bare repo" {
  create_repo "$SCAN/repo"
  git clone --quiet --bare "$SCAN/repo" "$SCAN/bare.git"
  git -C "$SCAN/bare.git" worktree add --quiet "$SCAN/bare-wt" -b wt
  run wt_main_checkout "$SCAN/bare-wt"
  [[ $status -eq 0 ]]
  [[ "$output" == "$(cd -P "$SCAN" && pwd)/bare.git" ]]
}

@test "wt_main_checkout fails outside a git repo" {
  mkdir -p "$SCAN/plain"
  run wt_main_checkout "$SCAN/plain"
  [[ $status -eq 1 ]]
  [[ -z "$output" ]]
}

@test "wt_is_locked follows git worktree lock and unlock" {
  create_repo "$SCAN/repo"
  add_worktree "$SCAN/repo" "wt"
  run wt_is_locked "$SCAN/repo/.worktrees/wt"
  [[ $status -eq 1 ]]
  git -C "$SCAN/repo" worktree lock "$SCAN/repo/.worktrees/wt"
  run wt_is_locked "$SCAN/repo/.worktrees/wt"
  [[ $status -eq 0 ]]
  git -C "$SCAN/repo" worktree unlock "$SCAN/repo/.worktrees/wt"
  run wt_is_locked "$SCAN/repo/.worktrees/wt"
  [[ $status -eq 1 ]]
}

@test "wt_archive_tag picks archive/<slug>, reuses a tag at HEAD, and suffixes on a collision" {
  create_repo "$SCAN/repo"
  local first second
  first="$(git -C "$SCAN/repo" rev-parse HEAD)"
  run wt_archive_tag "$SCAN/repo" "alpha" "$first"
  [[ "$output" == "archive/alpha" ]]

  git -C "$SCAN/repo" tag archive/alpha "$first"
  run wt_archive_tag "$SCAN/repo" "alpha" "$first"
  [[ "$output" == "archive/alpha" ]]

  git -C "$SCAN/repo" commit --quiet --allow-empty -m second
  second="$(git -C "$SCAN/repo" rev-parse HEAD)"
  run wt_archive_tag "$SCAN/repo" "alpha" "$second"
  [[ $status -eq 0 ]]
  [[ "$output" == "archive/alpha-${second:0:8}" ]]
}

@test "wt_archive_tag falls back to archive/wt-<sha12> for an invalid slug" {
  create_repo "$SCAN/repo"
  local head
  head="$(git -C "$SCAN/repo" rev-parse HEAD)"
  run wt_archive_tag "$SCAN/repo" "bad..slug" "$head"
  [[ $status -eq 0 ]]
  [[ "$output" == "archive/wt-${head:0:12}" ]]
}

# ── wt_env: renamed settings with a legacy fallback ────────────────────────────

@test "wt_env prefers WT_<suffix> over CCW_<suffix>" {
  WT_TEST_KNOB=new CCW_TEST_KNOB=old run wt_env TEST_KNOB fallback
  [[ "$output" == "new" ]]
}

@test "wt_env falls back to CCW_<suffix> when WT_<suffix> is unset or empty" {
  CCW_TEST_KNOB=old run wt_env TEST_KNOB fallback
  [[ "$output" == "old" ]]
  WT_TEST_KNOB='' CCW_TEST_KNOB=old run wt_env TEST_KNOB fallback
  [[ "$output" == "old" ]]
}

@test "wt_env returns the default when neither name is set" {
  run wt_env TEST_KNOB "two words"
  [[ "$output" == "two words" ]]
}
