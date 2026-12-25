#!/usr/bin/env bats
# Tests for bin/disk-guard.
#
# WHY these matter: on the shared devbox /home filled to 100% and no timer
# runs there. The watcher must warn early, and the prune must never delete
# the build cache of a worktree that a person or a process still uses.

# shellcheck disable=SC2016  # stub bodies stay literal until the stub runs
DISK_GUARD="${DISK_GUARD_OVERRIDE:-$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)/bin/disk-guard}"

# `run !` needs 1.5.0. A bare `! cmd` cannot fail a test unless it is the last command.
bats_require_minimum_version 1.5.0

setup() {
    T=$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/diskguard.XXXXXX")" && pwd -P)
    unset SSH_AUTH_SOCK DBUS_SESSION_BUS_ADDRESS TMUX TMUX_PANE XAUTHORITY
    unset DISK_GUARD_ONCE DISK_GUARD_RUN_INTERVAL DISK_GUARD_CHECK_INTERVAL
    unset WT_SWEEP_NOW WT_SWEEP_PROC_ROOT WT_SWEEP_SAFE_IDLE_DAYS
    export HOME="$T/home" TZ=UTC
    export XDG_STATE_HOME="$T/state" XDG_CONFIG_HOME="$T/config" XDG_CACHE_HOME="$T/cache" XDG_RUNTIME_DIR="$T/runtime"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    export WT_SWEEP_T3_DB="$T/t3/state.sqlite" WT_SWEEP_T3_ROOT="$T/t3/worktrees"
    export DISK_GUARD_MOUNTINFO="$T/mountinfo"
    mkdir -p "$HOME" "$T/stubs" "$T/proc" "$T/t3/worktrees" "$T/config" "$T/cache" "$T/runtime"
    printf '1 0 0:1 / / rw - tmpfs tmpfs rw\n' > "$DISK_GUARD_MOUNTINFO"
    cd "$T" || return 1
    STATE="$T/state/disk-guard"
    CALLS="$T/calls.log"
    : > "$CALLS"
    export CALLS
    export PATH="$T/stubs:$PATH"
    export DISK_GUARD_PROC="$T/proc"
    mkdir -p "$T/proc/self"
    ln -s "$T" "$T/proc/self/cwd"
    export DISK_GUARD_REPOS="$T/repo"
    export DISK_GUARD_MOUNT="$T"
    if [[ "$OSTYPE" == darwin* ]]; then
        local tool
        export DISK_GUARD_TOOLS="$BATS_TEST_DIRNAME/lib/disk_guard_tools.py"
        for tool in flock setsid timeout; do
            command -v "$tool" >/dev/null || stub "$tool" 'exec python3 "$DISK_GUARD_TOOLS" "${0##*/}" "$@"'
        done
    fi
    stub bin-doctor 'echo "bin-doctor $*" >> "$CALLS"'
    stub wt-sweep 'echo "wt-sweep $*" >> "$CALLS"'
    stub df 'printf "Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/x 100 %s 10 %s%% /home\n" "${FAKE_USE:-10}" "${FAKE_USE:-10}"'
    BG_PID=
    make_repo
}

teardown() {
    [[ -z "${BG_PID:-}" ]] || kill "$BG_PID" 2>/dev/null || true
    stop_disk_guard
    rm -rf "$T"
}

# in_test_dir PID — the process works in this test's directory, so this test owns it.
in_test_dir() {
    [[ "$(readlink "/proc/$1/cwd" 2>/dev/null)" == "$T" ]] ||
        { [[ "$OSTYPE" == darwin* ]] && /usr/sbin/lsof -a -p "$1" -d cwd -Fn | grep -Fxq "n$T"; }
}

# stop_disk_guard — stop the disk-guard processes of this test and wait until they are gone.
# A daemon from `ensure` leads its own process group, so the group signal also stops
# its children. A process that has not called setsid yet is still in the bats group:
# signal that one alone.
stop_disk_guard() {
    local own pid pgid args target attempt alive
    local -a targets=()
    own="$(ps -o pgid= -p "$$")"
    own="${own// /}"
    for ((attempt = 0; attempt < 100; attempt++)); do
        alive=0
        while read -r pid pgid args; do
            [[ "$args" == *'disk-guard daemon'* || "$args" == *'disk-guard ensure'* ]] || continue
            in_test_dir "$pid" || continue
            target="$pid"
            [[ "$pgid" == "$own" ]] || target="-$pgid"
            targets+=("$target")
            alive=1
        done < <(ps -A -ww -o pid=,pgid=,args=)
        for target in ${targets[@]+"${targets[@]}"}; do
            # kill fails when the target has already exited.
            if kill -- "$target" 2>/dev/null; then alive=1; fi
        done
        ((alive)) || return 0
        sleep 0.1
    done
    echo "disk-guard processes did not stop: ${targets[*]}" >&2
    return 1
}

stub() {
    printf '#!/usr/bin/env bash\n%s\n' "$2" > "$T/stubs/$1"
    chmod +x "$T/stubs/$1"
}

# Copy an ordinary repo, never a linked worktree with absolute Git pointers.
setup_file() (
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    local repo="$BATS_FILE_TMPDIR/repo"
    git init --quiet "$repo"
    printf '/.nx/cache/\n/.nx/workspace-data/\n' > "$repo/.gitignore"
    git -C "$repo" add .gitignore
    git -C "$repo" -c user.email=t@e -c user.name=t commit --quiet -m init
)

make_repo() {
    cp -R "$BATS_FILE_TMPDIR/repo" "$T/repo"
    git -C "$T/repo" worktree add --quiet "$T/wt1" -b wt1
    WT="$T/wt1"
    mkdir -p "$WT/.nx/cache" "$WT/.nx/workspace-data" "$WT/src" "$WT/node_modules/pkg" "$WT/dist"
    echo data > "$WT/.nx/cache/blob"
    echo data > "$WT/.nx/workspace-data/blob"
    # Age everything so the worktree starts idle.
    find "$WT" -exec touch -t 200001010000 {} +
}

@test "check is silent below 85 percent" {
    FAKE_USE=84 run "$DISK_GUARD" check
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "check warns at 85 percent" {
    FAKE_USE=85 run "$DISK_GUARD" check
    [[ "$output" == *"85%"* ]]
    [[ "$output" != *CRITICAL* ]]
}

@test "check is loud at 95 percent" {
    FAKE_USE=95 run "$DISK_GUARD" check
    [[ "$output" == *CRITICAL* ]]
    [[ "$output" == *"95%"* ]]
}

@test "run --dry-run passes the flag on and deletes nothing" {
    run "$DISK_GUARD" run --dry-run
    [ "$status" -eq 0 ]
    grep -qx 'bin-doctor clean --dry-run' "$CALLS"
    grep -qx "wt-sweep --dry-run --strict --path $T/repo" "$CALLS"
    [[ "$output" == *"$WT/.nx/cache"* ]]
    [ -f "$WT/.nx/cache/blob" ]
    [ -f "$WT/.nx/workspace-data/blob" ]
}

@test "run deletes .nx caches of an idle worktree" {
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    grep -qx 'bin-doctor clean' "$CALLS"
    grep -qx "wt-sweep --auto --strict --path $T/repo" "$CALLS"
    [ ! -e "$WT/.nx/cache" ]
    [ ! -e "$WT/.nx/workspace-data" ]
}

@test "run keeps a same-named cache that Git does not ignore" {
    printf '/.nx/workspace-data/\n' > "$WT/.gitignore"
    touch -t 200001010000 "$WT/.gitignore"
    printf 'user bytes\n' > "$WT/.nx/cache/user-note"
    find "$WT/.nx/cache" -exec touch -t 200001010000 {} +
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ "$(<"$WT/.nx/cache/user-note")" = 'user bytes' ]
    [ ! -e "$WT/.nx/workspace-data" ]
}

@test "run keeps .nx when a source file changed within 24 hours" {
    touch "$WT/src/app.ts"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
}

@test "run keeps a cache when the linked Git pointer is recent" {
    touch "$WT/.git"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
}

@test "run ignores recent build outputs but keeps a recent cache" {
    touch "$WT/node_modules/pkg/index.js" "$WT/dist/out.js" "$WT/.nx/cache/blob"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
    [ ! -e "$WT/.nx/workspace-data" ]
}

@test "run keeps .nx when a process has its cwd inside the worktree" {
    mkdir -p "$T/proc/4242"
    ln -s "$WT/src" "$T/proc/4242/cwd"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
}

@test "run goes on after a failed step" {
    stub bin-doctor 'exit 1'
    run "$DISK_GUARD" run
    grep -qx "wt-sweep --auto --strict --path $T/repo" "$CALLS"
    [ ! -e "$WT/.nx/cache" ]
}

@test "run keeps caches in a Git-locked worktree" {
    git -C "$T/repo" worktree lock "$WT"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
    [ -f "$WT/.nx/workspace-data/blob" ]
}

@test "run keeps a worktree owned by T3" {
    mkdir -p "$(dirname "$WT_SWEEP_T3_DB")"
    sqlite3 "$WT_SWEEP_T3_DB" 'create table projection_threads (worktree_path text, archived_at text, deleted_at text);'
    sqlite3 "$WT_SWEEP_T3_DB" "insert into projection_threads values ('$WT', null, null);"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
}

@test "run keeps uncertain T3 ownership" {
    export WT_SWEEP_T3_ROOT="$T"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
}

@test "run keeps caches when process state is unavailable" {
    export DISK_GUARD_PROC="$T/missing-proc"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
}

@test "run keeps caches when a process cwd is unreadable" {
    mkdir -p "$T/proc/4242"
    ln -s "$T/missing" "$T/proc/4242/cwd"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
    [ -f "$WT/.nx/workspace-data/blob" ]
}

@test "run skips process probes for worktrees without .nx" {
    mv "$WT/.nx" "$T/cache-fixture"
    export DISK_GUARD_PROC="$T/missing-proc"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [[ "$output" != *'the process probe failed'* ]]
}

@test "macOS run keeps a live cache when lsof omits a whole PID or reports a Data alias" {
    [[ "$OSTYPE" == darwin* ]] || skip "requires macOS"
    unset DISK_GUARD_PROC
    mkdir "$WT-sibling"
    export PROCESS_INVENTORY="$T/ps" LSOF_ROWS="$T/lsof" LSOF_DONE="$T/lsof-done" LATE_TEST_PID=
    stub ps 'cat "$PROCESS_INVENTORY" || exit
printf "%s\n" "$$"
if [[ -n "$LATE_TEST_PID" && -f "$LSOF_DONE" ]]; then printf "%s\n" "$LATE_TEST_PID"; fi'
    stub lsof 'cat "$LSOF_ROWS" || exit
if [[ -n "$LATE_TEST_PID" ]]; then : > "$LSOF_DONE"; fi'
    (cd "$WT/src" && touch "$T/child-ready" && exec sleep 300) >/dev/null 2>&1 3>&- &
    BG_PID=$!
    local attempt
    for ((attempt = 0; attempt < 50; attempt++)); do
        [[ -f "$T/child-ready" ]] && break
        sleep 0.1
    done
    [ -f "$T/child-ready" ]
    kill -0 "$BG_PID"
    printf '%s\n' "$$" "$BG_PID" > "$PROCESS_INVENTORY"
    printf 'p%s\nfcwd\nn%s\n' "$$" "$WT-sibling" > "$LSOF_ROWS"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
    [[ "$output" == *'the process probe failed'* ]]

    printf '%s\n' "$$" > "$PROCESS_INVENTORY"
    LATE_TEST_PID="$BG_PID"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
    [ -f "$WT/.nx/workspace-data/blob" ]
    [[ "$output" == *'the process probe failed'* ]]
    LATE_TEST_PID=
    printf '%s\n' "$$" "$BG_PID" > "$PROCESS_INVENTORY"

    local alias="/System/Volumes/Data$T/WT1/src"
    [[ "$alias" -ef "$WT/src" ]] || alias="/System/Volumes/Data$WT/src"
    [[ "$alias" -ef "$WT/src" ]]
    printf 'p%s\nfcwd\nn%s\n' "$BG_PID" "$alias" >> "$LSOF_ROWS"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]

    kill "$BG_PID"
    wait "$BG_PID" || true
    BG_PID=
    printf '%s\n' "$$" > "$PROCESS_INVENTORY"
    # lsof still reports the exited process. The live sibling is not inside WT.
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ ! -e "$WT/.nx/cache" ]
}

@test "run shares a nonblocking prune lock and removes after release" {
    mkdir -p "$STATE"
    exec 7>"$STATE/prune.lock"
    flock -n 7
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
    flock -u 7
    exec 7>&-
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ ! -e "$WT/.nx/cache" ]
}

@test "run and preview keep exact data behind .nx and target symlinks" {
    mkdir -p "$T/outside/cache" "$T/outside/workspace-data"
    printf 'outside cache bytes\n' > "$T/outside/cache/blob"
    printf 'outside workspace bytes\n' > "$T/outside/workspace-data/blob"
    find "$T/outside" -exec touch -t 200001010000 {} +
    mv "$WT/.nx" "$WT/nx-old"
    ln -s "$T/outside" "$WT/.nx"
    run "$DISK_GUARD" run --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" != *"would delete"*"$WT/.nx/cache"* ]]
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -L "$WT/.nx" ]
    [ "$(<"$T/outside/cache/blob")" = 'outside cache bytes' ]
    [ "$(<"$T/outside/workspace-data/blob")" = 'outside workspace bytes' ]
    rm "$WT/.nx"
    mv "$WT/nx-old" "$WT/.nx"
    mv "$WT/.nx/cache" "$WT/cache-old"
    ln -s "$T/outside/cache" "$WT/.nx/cache"
    run "$DISK_GUARD" run --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" != *"would delete"*"$WT/.nx/cache"* ]]
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -L "$WT/.nx/cache" ]
    [ "$(<"$T/outside/cache/blob")" = 'outside cache bytes' ]
    [ -f "$WT/cache-old/blob" ]
}

@test "run and preview keep caches at simulated nested mounts" {
    local point
    for point in "$WT" "$WT/.nx" "$WT/.nx/cache" "$WT/.nx/cache/nested"; do
        printf '1 0 0:1 / / rw - tmpfs tmpfs rw\n2 1 0:2 / %s rw - tmpfs tmpfs rw\n' "$point" > "$DISK_GUARD_MOUNTINFO"
        run "$DISK_GUARD" run --dry-run
        [ "$status" -eq 0 ]
        [[ "$output" != *"would delete"*"$WT/.nx/cache"* ]]
        run "$DISK_GUARD" run
        [ "$status" -eq 0 ]
        [ -f "$WT/.nx/cache/blob" ]
    done
}

@test "macOS mount check keeps a nested mount with a Data-volume and case alias" {
    [[ "$OSTYPE" == darwin* ]] || skip "requires macOS"
    local helper
    helper="$(dirname "$DISK_GUARD")/../scripts/disk-guard-prune.py"
    run python3 "$helper" --check-subtree "$WT"
    [ "$status" -eq 0 ]
    printf '1 0 0:1 / / rw - tmpfs tmpfs rw\n2 1 0:2 / %s rw - tmpfs tmpfs rw\n' \
        "/System/Volumes/Data$T/WT1/.nx/cache/nested" > "$DISK_GUARD_MOUNTINFO"
    run python3 "$helper" --check-subtree "$WT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"mount in worktree"* ]]
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ "$(<"$WT/.nx/cache/blob")" = data ]
}

@test "run keeps a mounted cache through the real strict sweep" {
    local branch
    branch="$(git -C "$T/repo" branch --show-current)"
    git init --bare -b "$branch" --quiet "$T/origin.git"
    git -C "$T/repo" remote add origin "$T/origin.git"
    GIT_ALLOW_PROTOCOL='file' git -C "$T/repo" push --quiet origin "$branch"
    git -C "$T/repo" remote set-head origin "$branch"
    export GIT_ALLOW_PROTOCOL=file WT_SWEEP_FETCH_PR_HEADS=0
    export WT_SWEEP_NOW="$(($(date +%s) + 3 * 86400))"
    export WT_SWEEP_PROC_ROOT="$T/sweep-proc"
    mkdir -p "$WT_SWEEP_PROC_ROOT/self"
    ln -s "$T" "$WT_SWEEP_PROC_ROOT/self/cwd"
    export PR_HEAD="$(git -C "$WT" rev-parse HEAD)"
    stub gh 'printf "wt1\tMERGED\t%s\t5\n" "$PR_HEAD"'
    export REAL_SWEEP="$(dirname "$DISK_GUARD")/wt-sweep"
    stub wt-sweep 'exec "$REAL_SWEEP" "$@"'
    printf '1 0 0:1 / / rw - tmpfs tmpfs rw\n2 1 0:2 / %s rw - tmpfs tmpfs rw\n' "$WT/.nx/cache" > "$DISK_GUARD_MOUNTINFO"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -d "$WT" ]
    [ "$(<"$WT/.nx/cache/blob")" = data ]
    [[ "$output" == *'action: keep: mount in worktree or uncertain mount state'* ]]
}

@test "run keeps a nested checkout in a cache" {
    mkdir "$WT/.nx/cache/child"
    printf 'nested git metadata\n' > "$WT/.nx/cache/child/.git"
    find "$WT/.nx/cache" -exec touch -t 200001010000 {} +
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ "$(<"$WT/.nx/cache/child/.git")" = 'nested git metadata' ]
}

@test "a fixture can add mounts but cannot hide a real host mount" {
    local helper
    helper="$(dirname "$DISK_GUARD")/../scripts/disk-guard-prune.py"
    run python3 "$helper" --check-subtree "$WT"
    [ "$status" -eq 0 ]
    run python3 "$helper" --check-subtree /dev
    [ "$status" -eq 1 ]
    [[ "$output" == *"mount in worktree"* ]]
}

@test "private helper rejects unknown target and ambiguous preview flag" {
    mkdir -p "$WT/.nx/notes"
    printf 'keep bytes\n' > "$WT/.nx/notes/blob"
    find "$WT/.nx" -exec touch -t 200001010000 {} +
    run python3 "$(dirname "$DISK_GUARD")/../scripts/disk-guard-prune.py" "$WT" notes false
    [ "$status" -eq 2 ]
    [ "$(<"$WT/.nx/notes/blob")" = 'keep bytes' ]
    run python3 "$(dirname "$DISK_GUARD")/../scripts/disk-guard-prune.py" "$WT" cache --dry-run
    [ "$status" -eq 2 ]
    [ -f "$WT/.nx/cache/blob" ]
}

@test "ensure does nothing on Darwin" {
    stub uname 'echo Darwin'
    stub systemctl 'exit 1'
    run "$DISK_GUARD" ensure
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$STATE/daemon.pid" ]
}

@test "ensure does nothing where systemd user services work" {
    stub uname 'echo Linux'
    stub systemctl 'exit 0'
    run "$DISK_GUARD" ensure
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$STATE/daemon.pid" ]
}

# wait_pid — wait until the daemon writes its pid file, then print the pid.
wait_pid() {
    for _ in $(seq 50); do [ -s "$STATE/daemon.pid" ] && break; sleep 0.1; done
    cat "$STATE/daemon.pid"
}

@test "ensure starts one daemon and a second ensure keeps it" {
    stub uname 'echo Linux'
    stub systemctl 'exit 1'
    export DISK_GUARD_CHECK_INTERVAL=1 DISK_GUARD_RUN_INTERVAL=1000
    run "$DISK_GUARD" ensure
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    pid="$(wait_pid)"
    [ -n "$pid" ]
    run "$DISK_GUARD" ensure
    [ -z "$output" ]
    sleep 0.5
    [ "$(cat "$STATE/daemon.pid")" = "$pid" ]
    kill -0 "$pid"
    run ! flock -n "$STATE/daemon.lock" true
}

@test "concurrent ensure calls leave one daemon" {
    stub uname 'echo Linux'
    stub systemctl 'exit 1'
    export DISK_GUARD_CHECK_INTERVAL=1 DISK_GUARD_RUN_INTERVAL=1000
    for _ in 1 2 3 4 5; do "$DISK_GUARD" ensure & done
    wait
    pid="$(wait_pid)"
    sleep 0.5
    run ! flock -n "$STATE/daemon.lock" true
    kill -0 "$pid"
}

@test "ensure replaces a stale pid file" {
    stub uname 'echo Linux'
    stub systemctl 'exit 1'
    export DISK_GUARD_CHECK_INTERVAL=1 DISK_GUARD_RUN_INTERVAL=1000
    mkdir -p "$STATE"
    echo 1 > "$STATE/daemon.pid"
    run "$DISK_GUARD" ensure
    for _ in $(seq 50); do [ "$(cat "$STATE/daemon.pid")" != 1 ] && break; sleep 0.1; done
    pid="$(cat "$STATE/daemon.pid")"
    [ "$pid" != 1 ]
    kill -0 "$pid"
}

@test "a second daemon exits while the first holds the lock" {
    export DISK_GUARD_CHECK_INTERVAL=1 DISK_GUARD_RUN_INTERVAL=1000
    # setsid makes the daemon a group leader, so the stop also reaches its children.
    setsid "$DISK_GUARD" daemon </dev/null >/dev/null 2>&1 &
    first=$!
    for _ in $(seq 50); do [ -s "$STATE/daemon.pid" ] && break; sleep 0.1; done
    [ "$(cat "$STATE/daemon.pid")" = "$first" ]
    DISK_GUARD_ONCE=1 run timeout 5 "$DISK_GUARD" daemon
    stop_disk_guard
    wait "$first" 2>/dev/null || true
    [ "$status" -eq 0 ]
    [ "$(cat "$STATE/daemon.pid")" = "$first" ]
}

@test "daemon caps the log at 1 MB" {
    mkdir -p "$STATE"
    head -c 1200000 /dev/zero | tr '\0' 'x' > "$STATE/disk-guard.log"
    DISK_GUARD_ONCE=1 run "$DISK_GUARD" daemon
    [ "$status" -eq 0 ]
    [ -f "$STATE/disk-guard.log.1" ]
    [ "$(wc -c < "$STATE/disk-guard.log")" -lt 1048576 ]
}
