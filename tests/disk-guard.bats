#!/usr/bin/env bats
# Tests for bin/disk-guard.
#
# WHY these matter: on the shared devbox /home filled to 100% and no timer
# runs there. The watcher must warn early, and the prune must never delete
# the build cache of a worktree that a person or a process still uses.

# shellcheck disable=SC2016  # stub bodies stay literal until the stub runs
DISK_GUARD="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)/bin/disk-guard"

setup() {
    T=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/diskguard.XXXXXX")" && pwd)
    export HOME="$T/home"
    export XDG_STATE_HOME="$T/state"
    mkdir -p "$HOME" "$T/stubs" "$T/proc"
    STATE="$T/state/disk-guard"
    CALLS="$T/calls.log"
    : > "$CALLS"
    export CALLS
    export PATH="$T/stubs:$PATH"
    export DISK_GUARD_PROC="$T/proc"
    export DISK_GUARD_REPOS="$T/repo"
    export DISK_GUARD_MOUNT="$T"
    stub bin-doctor 'echo "bin-doctor $*" >> "$CALLS"'
    stub wt-sweep 'echo "wt-sweep $*" >> "$CALLS"'
    stub df 'printf "Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/x 100 %s 10 %s%% /home\n" "${FAKE_USE:-10}" "${FAKE_USE:-10}"'
    make_repo
}

teardown() {
    if [[ -f "$STATE/daemon.pid" ]]; then
        kill "$(cat "$STATE/daemon.pid")" 2>/dev/null || true
    fi
    rm -rf "$T"
}

stub() {
    printf '#!/usr/bin/env bash\n%s\n' "$2" > "$T/stubs/$1"
    chmod +x "$T/stubs/$1"
}

# A repo with one linked worktree; both carry .nx caches.
make_repo() {
    git init --quiet "$T/repo"
    git -C "$T/repo" -c user.email=t@e -c user.name=t commit --quiet --allow-empty -m init
    git -C "$T/repo" worktree add --quiet "$T/wt1" -b wt1
    WT="$T/wt1"
    mkdir -p "$WT/.nx/cache" "$WT/.nx/workspace-data" "$WT/src" "$WT/node_modules/pkg" "$WT/dist"
    echo data > "$WT/.nx/cache/blob"
    echo data > "$WT/.nx/workspace-data/blob"
    # Age everything so the worktree starts idle.
    find "$WT" -exec touch -d '3 days ago' {} +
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

@test "run keeps .nx when a source file changed within 24 hours" {
    touch "$WT/src/app.ts"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ -f "$WT/.nx/cache/blob" ]
}

@test "run ignores changes under node_modules, dist and .nx" {
    touch "$WT/node_modules/pkg/index.js" "$WT/dist/out.js" "$WT/.nx/cache/blob"
    run "$DISK_GUARD" run
    [ "$status" -eq 0 ]
    [ ! -e "$WT/.nx/cache" ]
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
    [ "$(pgrep -fc "$DISK_GUARD daemon")" -eq 1 ]
}

@test "concurrent ensure calls leave one daemon" {
    stub uname 'echo Linux'
    stub systemctl 'exit 1'
    export DISK_GUARD_CHECK_INTERVAL=60 DISK_GUARD_RUN_INTERVAL=1000
    for _ in 1 2 3 4 5; do "$DISK_GUARD" ensure & done
    wait
    pid="$(wait_pid)"
    sleep 0.5
    [ "$(pgrep -fc "$DISK_GUARD daemon")" -eq 1 ]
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
    export DISK_GUARD_CHECK_INTERVAL=60 DISK_GUARD_RUN_INTERVAL=1000
    "$DISK_GUARD" daemon </dev/null >/dev/null 2>&1 &
    first=$!
    for _ in $(seq 50); do [ -s "$STATE/daemon.pid" ] && break; sleep 0.1; done
    [ "$(cat "$STATE/daemon.pid")" = "$first" ]
    DISK_GUARD_ONCE=1 run timeout 5 "$DISK_GUARD" daemon
    kill "$first" 2>/dev/null || true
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
