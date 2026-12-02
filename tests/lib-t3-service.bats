#!/usr/bin/env bats
# Unit tests for packages/lib-t3-service.sh
#
# The T3 service runs its own runtime copy, not the mise-installed CLI.
# sync_t3_service must move that runtime to the manifest pin, then repair
# the service state that `t3 update` leaves behind on a protocol change.

load test_helper
bats_require_minimum_version 1.5.0

LIB="$REAL_DOTFILES_DIR/packages/lib-t3-service.sh"

# shellcheck disable=SC2329  # log_* stubs run inside the sourced lib.
setup() {
    setup_test_env
    log_info() { echo "INFO $1"; }
    log_success() { echo "OK $1"; }
    log_warning() { echo "WARN $1" >&2; }
    # shellcheck disable=SC1090
    source "$LIB"
    # The tests have no terminal. Most cases assume that one is attached.
    t3_has_terminal() { return 0; }

    export T3CODE_HOME="$TEST_HOME/.t3"
    export CALLS="$TEST_HOME/t3-calls"
    export DOTFILES_STATE_DIR="$TEST_HOME/state"
    MANIFEST="$TEST_HOME/config.toml"

    # Never touch the real user systemd manager. The stub reports the unit
    # slice from T3_TEST_SLICE; the systemd default is app.slice. An empty
    # value makes the stub print no slice.
    mkdir -p "$TEST_HOME/stubs"
    cat > "$TEST_HOME/stubs/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$CALLS"
case "$*" in *"-p Slice --value"*) echo "${T3_TEST_SLICE-app.slice}" ;; esac
EOF
    chmod +x "$TEST_HOME/stubs/systemctl"
    export PATH="$TEST_HOME/stubs:$PATH"
}

teardown() {
    teardown_test_env
}

write_manifest() {
    printf '[tools]\n"npm:t3" = "%s"\n"npm:other" = "9.9.9"\n' "$1" > "$MANIFEST"
}

# write_runtime <active_version> <service_status>
# The stub keeps the service status in $T3CODE_HOME/status.
# `update` copies itself to the new version and leaves the state stale, as
# t3 0.0.44 does. `install` marks the service installed.
# UPDATE_EXIT and INSTALL_EXIT force failures.
# The stub prints a Memory protection line only when
# $T3CODE_HOME/protection exists, as on Linux. `service protect` sets it to
# on. PROTECT_KEEP_OFF leaves it off, and PROTECT_EXIT forces a failure.
write_runtime() {
    local dir="$T3CODE_HOME/runtime/versions/$1"
    mkdir -p "$dir"
    printf '{\n  "protocol": 2,\n  "activeVersion": "%s"\n}\n' "$1" \
        > "$T3CODE_HOME/runtime/service-state.json"
    printf '%s\n' "$2" > "$T3CODE_HOME/status"
    cat > "$dir/t3" <<'EOF'
#!/bin/bash
echo "$*" >> "$CALLS"
case "$1 $2" in
"service status")
    echo "T3 Code service"
    echo "  Status: $(cat "$T3CODE_HOME/status") · t3@x"
    [[ -f "$T3CODE_HOME/protection" ]] && echo "  Memory protection: $(cat "$T3CODE_HOME/protection")"
    exit "${STATUS_EXIT:-0}"
    ;;
"service protect")
    [[ -n "${PROTECT_EXIT:-}" ]] && exit "$PROTECT_EXIT"
    [[ -n "${PROTECT_KEEP_OFF:-}" ]] || echo "on, user.slice grants 2G" > "$T3CODE_HOME/protection"
    ;;
"service install")
    [[ -n "${INSTALL_EXIT:-}" ]] && exit "$INSTALL_EXIT"
    echo installed > "$T3CODE_HOME/status"
    ;;
update*)
    [[ -n "${UPDATE_EXIT:-}" ]] && exit "$UPDATE_EXIT"
    mkdir -p "$T3CODE_HOME/runtime/versions/$2"
    cp "$0" "$T3CODE_HOME/runtime/versions/$2/t3"
    echo "needs an update or repair" > "$T3CODE_HOME/status"
    ;;
esac
EOF
    chmod +x "$dir/t3"
}

@test "t3_pinned_version reads only the npm:t3 pin" {
    write_manifest 0.0.44
    run t3_pinned_version "$MANIFEST"
    [ "$status" -eq 0 ]
    [ "$output" = "0.0.44" ]
}

@test "sync_t3_service updates to the pin and repairs the stale state" {
    write_manifest 0.0.44
    write_runtime 0.0.42 installed
    run sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    grep -qx 'update 0.0.44 --yes' "$CALLS"
    grep -qx 'systemctl --user reset-failed t3code.service' "$CALLS"
    grep -qx 'service install' "$CALLS"
    [ "$(cat "$T3CODE_HOME/status")" = installed ]
    [[ "$output" == *"OK t3 service updated to 0.0.44"* ]]
}

@test "sync_t3_service does nothing when a healthy service matches the pin" {
    write_manifest 0.0.42
    write_runtime 0.0.42 installed
    run sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^update\|^service install' "$CALLS")" -eq 0 ]
    [[ "$output" == *"already at 0.0.42"* ]]
}

@test "sync_t3_service repairs a service left broken by an earlier update" {
    write_manifest 0.0.44
    write_runtime 0.0.44 "needs an update or repair"
    run sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^update' "$CALLS")" -eq 0 ]
    grep -qx 'service install' "$CALLS"
    [[ "$output" == *"already at 0.0.44"* ]]
}

@test "sync_t3_service never downgrades a newer service" {
    write_manifest 0.0.42
    write_runtime 0.0.44 installed
    run sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^update' "$CALLS")" -eq 0 ]
    [[ "$output" == *"newer than pin 0.0.42"* ]]
}

@test "sync_t3_service skips when no service is installed" {
    write_manifest 0.0.44
    write_runtime 0.0.42 "not installed"
    run sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(grep -c '^update\|^service install' "$CALLS")" -eq 0 ]
}

@test "sync_t3_service continues under errexit when service status fails" {
    write_manifest 0.0.44
    write_runtime 0.0.42 "not installed"
    # dots sync runs under set -euo pipefail; bats run does not.
    # shellcheck disable=SC2016  # $1 and $2 expand inside the child shell.
    STATUS_EXIT=1 run bash -euo pipefail -c '
        log_info() { :; }; log_success() { :; }; log_warning() { :; }
        source "$1"; sync_t3_service "$2"; echo reached' _ "$LIB" "$MANIFEST"
    [ "$status" -eq 0 ]
    [ "$output" = reached ]
}
@test "sync_t3_service skips when T3 has no runtime state" {
    write_manifest 0.0.44
    run sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$CALLS" ]
}

@test "sync_t3_service warns and continues when the update fails" {
    write_manifest 0.0.44
    write_runtime 0.0.42 installed
    UPDATE_EXIT=1 run --separate-stderr sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"WARN t3 update 0.0.44 failed"* ]]
}

@test "sync_t3_service warns when the repair cannot fix the service" {
    write_manifest 0.0.44
    write_runtime 0.0.42 installed
    INSTALL_EXIT=1 run --separate-stderr sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'service install' "$CALLS")" -eq 2 ]
    [[ "$stderr" == *"WARN t3 0.0.44 installed but the service is unhealthy"* ]]
}

@test "sync_t3_protect protects an unprotected Linux service once" {
    write_runtime 0.0.42 installed
    echo "off, user.slice grants none. Run \`t3 service protect\`." > "$T3CODE_HOME/protection"
    run sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'service protect --yes' "$CALLS")" -eq 1 ]
    [[ "$output" == *"OK t3 service protected"* ]]

    run sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'service protect --yes' "$CALLS")" -eq 1 ]
}

@test "sync_t3_protect asks once for each T3 version when the status stays off" {
    write_runtime 0.0.42 installed
    echo "off, user.slice grants none." > "$T3CODE_HOME/protection"
    PROTECT_KEEP_OFF=1 run sync_t3_protect
    [ "$status" -eq 0 ]
    PROTECT_KEEP_OFF=1 run sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'service protect --yes' "$CALLS")" -eq 1 ]
    [[ "$output" == *"memory protection is off after protect"* ]]

    write_runtime 0.0.44 installed
    PROTECT_KEEP_OFF=1 run sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'service protect --yes' "$CALLS")" -eq 2 ]
}

@test "sync_t3_protect prints the command and skips sudo without a terminal" {
    write_runtime 0.0.42 installed
    echo "off, user.slice grants none." > "$T3CODE_HOME/protection"
    t3_has_terminal() { return 1; }
    run --separate-stderr sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -c '^service protect' "$CALLS")" -eq 0 ]
    [[ "$stderr" == *"WARN t3 service memory protection is off; run: t3 service protect"* ]]
    [ ! -e "$DOTFILES_STATE_DIR/t3-protect-attempted" ]
}

@test "sync_t3_protect skips when a host slice contains the service" {
    write_runtime 0.0.42 installed
    echo "off, user.slice grants none." > "$T3CODE_HOME/protection"
    T3_TEST_SLICE=agents.slice run --separate-stderr sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -c '^service protect' "$CALLS")" -eq 0 ]
    [ -z "$stderr" ]
    [[ "$output" == *"agents.slice owns the service"* ]]
}

@test "sync_t3_protect runs when systemd reports no slice" {
    write_runtime 0.0.42 installed
    echo "off, user.slice grants none." > "$T3CODE_HOME/protection"
    T3_TEST_SLICE='' run sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'service protect --yes' "$CALLS")" -eq 1 ]
}

@test "sync_t3_protect skips sudo when it cannot record the attempt" {
    write_runtime 0.0.42 installed
    echo "off, user.slice grants none." > "$T3CODE_HOME/protection"
    printf 'not a directory\n' > "$TEST_HOME/state-file"
    DOTFILES_STATE_DIR="$TEST_HOME/state-file" run --separate-stderr sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -c '^service protect' "$CALLS")" -eq 0 ]
    [[ "$stderr" == *"WARN cannot record the t3 protect attempt"* ]]
}

@test "sync_t3_protect skips when the status has no protection line" {
    write_runtime 0.0.42 installed
    run sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -c '^service protect' "$CALLS")" -eq 0 ]
}

@test "sync_t3_protect skips when no service is installed" {
    write_runtime 0.0.42 "not installed"
    echo "off, user.slice grants none." > "$T3CODE_HOME/protection"
    run sync_t3_protect
    [ "$status" -eq 0 ]
    [ "$(grep -c '^service protect' "$CALLS")" -eq 0 ]
}

@test "sync_t3_service leaves memory protection to sync_t3_protect" {
    write_manifest 0.0.44
    write_runtime 0.0.42 installed
    echo "off, user.slice grants none." > "$T3CODE_HOME/protection"
    run sync_t3_service "$MANIFEST"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK t3 service updated to 0.0.44"* ]]
    [ "$(grep -c '^service protect' "$CALLS")" -eq 0 ]
}

@test "sync_t3_protect warns and continues under errexit when protect fails" {
    write_runtime 0.0.42 installed
    echo "off, user.slice grants none." > "$T3CODE_HOME/protection"
    # shellcheck disable=SC2016  # $1 expands inside the child shell.
    PROTECT_EXIT=1 run --separate-stderr bash -euo pipefail -c '
        log_info() { :; }; log_success() { :; }; log_warning() { echo "WARN $1" >&2; }
        source "$1"; t3_has_terminal() { return 0; }; sync_t3_protect; echo reached' _ "$LIB"
    [ "$status" -eq 0 ]
    [ "${lines[${#lines[@]}-1]}" = reached ]
    [[ "$stderr" == *"WARN t3 service protect failed"* ]]
    [ "$(cat "$DOTFILES_STATE_DIR/t3-protect-attempted")" = 0.0.42 ]
}
