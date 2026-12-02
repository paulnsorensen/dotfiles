#!/bin/bash
############################
# packages/lib-t3-service.sh
# Move the T3 Code background service to the pinned `npm:t3` version.
#
# mise installs the `t3` CLI from the manifest pin, but the service does not
# run that CLI. `t3 service install` writes a unit that runs its own runtime
# copy at $T3CODE_HOME/runtime/versions/<version>/t3. A pin bump alone never
# moves a headless server, so `dots sync` calls `t3 update <pin>` here.
#
# `t3 update` does not migrate service-state.json across a protocol change
# (0.0.42 -> 0.0.44 moved protocol 2 -> 3). The new launcher then exits in a
# loop until systemd hits its start limit. `t3 service install` from the new
# version rewrites the state, so sync repairs with it after every update.
#
# On Linux, `t3 service status` also reports the OOM memory protection.
# sync_t3_protect turns it on; see that function for its guards.
#
# Contract: the sourcing script must define log_info/log_success/log_warning.
############################

# Print the `npm:t3` pin from a mise TOML manifest, or nothing.
#   t3_pinned_version <manifest>
t3_pinned_version() {
    sed -n 's/^"npm:t3"[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -n1
}

# Print the service runtime version from service-state.json, or nothing.
#   t3_active_version <t3_home>
t3_active_version() {
    local state="$1/runtime/service-state.json"
    [[ -f "$state" ]] || return 0
    sed -n 's/.*"activeVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$state" | head -n1
}

# Print the `t3 service status` text, or nothing when the command fails.
# Always succeed: a failed status must not abort a sync that runs under
# `set -euo pipefail`. Empty text makes the callers skip.
#   t3_status_text <t3_bin>
t3_status_text() {
    "$1" service status </dev/null 2>/dev/null || true
}

# Print the service status from status text on stdin: installed, needs an
# update or repair, and so on.
t3_parse_status() {
    sed -n 's/^[[:space:]]*Status:[[:space:]]*\([^·]*\).*/\1/p' |
        sed 's/[[:space:]]*$//' | head -n1
}

# Print the first word of the `Memory protection:` line from status text on
# stdin ("off" when unprotected). Print nothing when the text has no such
# line (macOS).
t3_parse_memory_protection() {
    sed -n 's/^[[:space:]]*Memory protection:[[:space:]]*\([^,[:space:]]*\).*/\1/p' | head -n1
}

# Print the service status of one runtime.
#   t3_service_status <t3_bin>
t3_service_status() {
    t3_status_text "$1" | t3_parse_status
}

# Run `t3 service install` until the service reports installed.
# Clear the systemd start limit first: a crash loop blocks the restart.
#   t3_repair_service <t3_home> <t3_bin>
t3_repair_service() {
    local home="$1" bin="$2" unit="${T3_BOOT_SERVICE_UNIT:-t3code.service}" attempt
    for attempt in 1 2; do
        [[ "$(t3_service_status "$bin")" == installed ]] && return 0
        ((attempt == 1)) && log_info "Repairing t3 service state (t3 service install)..."
        if command -v systemctl >/dev/null 2>&1; then
            systemctl --user reset-failed "$unit" >/dev/null 2>&1 || true
        fi
        T3CODE_HOME="$home" "$bin" service install </dev/null >/dev/null 2>&1 || true
    done
    [[ "$(t3_service_status "$bin")" == installed ]]
}

# Report whether a terminal is attached, so that sudo can ask for a password.
t3_has_terminal() {
    [[ -t 0 ]]
}

# Print the systemd slice of the T3 service unit, or nothing.
t3_service_slice() {
    command -v systemctl >/dev/null 2>&1 || return 0
    systemctl --user show "${T3_BOOT_SERVICE_UNIT:-t3code.service}" -p Slice --value 2>/dev/null || true
}

# Update the installed T3 service to the manifest pin, then repair its state.
# Skip when no service is installed or when the service already runs a newer
# version (a manual `t3 update`). A failure only warns.
#   sync_t3_service <manifest>
sync_t3_service() {
    local manifest="$1"
    local home="${T3CODE_HOME:-$HOME/.t3}"
    local pin active bin status

    pin="$(t3_pinned_version "$manifest")"
    [[ -n "$pin" ]] || return 0
    active="$(t3_active_version "$home")"
    [[ -n "$active" ]] || return 0
    bin="$home/runtime/versions/$active/t3"
    [[ -x "$bin" ]] || return 0
    status="$(t3_service_status "$bin")"
    [[ "$status" == installed || "$status" == "needs an update or repair" ]] || return 0

    if [[ "$active" == "$pin" ]]; then
        if t3_repair_service "$home" "$bin"; then
            echo "  + t3 service already at $pin"
        else
            log_warning "t3 service $pin needs repair; run: t3 service install"
        fi
        return 0
    fi
    if [[ "$(printf '%s\n%s\n' "$pin" "$active" | sort -V | tail -n1)" == "$active" ]]; then
        log_info "t3 service runs $active, newer than pin $pin — leaving it"
        return 0
    fi

    log_info "Updating t3 service $active -> $pin..."
    if ! T3CODE_HOME="$home" "$bin" update "$pin" --yes </dev/null; then
        log_warning "t3 update $pin failed; run: t3 update $pin --yes && t3 service install"
        return 0
    fi
    bin="$home/runtime/versions/$pin/t3"
    if ! t3_repair_service "$home" "$bin"; then
        log_warning "t3 $pin installed but the service is unhealthy; run: t3 service install"
        return 0
    fi
    log_success "t3 service updated to $pin"
}

# Protect the installed T3 service from the OOM killer (Linux with systemd).
# Run `t3 service protect --yes` when `t3 service status` reports memory
# protection off. `--yes` also protects SSH and Tailscale. The command asks
# for sudo, so these guards apply:
# - Skip when the unit runs outside app.slice. A host policy then owns its
#   memory containment, and the T3 protection cannot take effect there.
# - Run at most once for each T3 version. A state file records the attempt,
#   because the status can stay off until the next service restart.
# - Run only with a terminal. Without one, print the command.
# The protection applies at the next service restart; sync does not restart,
# because a restart stops running threads. A failure only warns.
#   sync_t3_protect
sync_t3_protect() {
    local home="${T3CODE_HOME:-$HOME/.t3}"
    local active bin text slice marker

    active="$(t3_active_version "$home")"
    [[ -n "$active" ]] || return 0
    bin="$home/runtime/versions/$active/t3"
    [[ -x "$bin" ]] || return 0
    text="$(t3_status_text "$bin")"
    [[ "$(t3_parse_status <<<"$text")" == installed ]] || return 0
    [[ "$(t3_parse_memory_protection <<<"$text")" == off ]] || return 0

    slice="$(t3_service_slice)"
    if [[ -n "$slice" && "$slice" != app.slice ]]; then
        echo "  ~ t3 memory protection: $slice owns the service; skipped t3 service protect"
        return 0
    fi
    marker="${DOTFILES_STATE_DIR:-$HOME/.local/state/dotfiles}/t3-protect-attempted"
    if [[ -f "$marker" && "$(<"$marker")" == "$active" ]]; then
        echo "  ~ t3 memory protection is off after protect; restart the service or run: t3 service protect"
        return 0
    fi
    if ! t3_has_terminal; then
        log_warning "t3 service memory protection is off; run: t3 service protect"
        return 0
    fi

    # Record the attempt first. Without the record, each sync asks for sudo.
    if ! { mkdir -p "${marker%/*}" && printf '%s\n' "$active" > "$marker"; } 2>/dev/null; then
        log_warning "cannot record the t3 protect attempt; run: t3 service protect"
        return 0
    fi
    log_info "Protecting the t3 service from the OOM killer (asks for sudo)..."
    if T3CODE_HOME="$home" "$bin" service protect --yes </dev/null; then
        log_success "t3 service protected; it applies after: t3 service restart"
    else
        log_warning "t3 service protect failed; run: t3 service protect"
    fi
}
