#!/bin/bash
# =============================================================================
# lib/core.sh — Logging, lock management, trap, and alert dispatch
#
# Sourced by backup.sh after config.sh. All other lib files depend on the
# functions defined here (log, log_warn, log_err, die, dispatch_alert).
# Offsite sync functions live in lib/offsite.sh.
# =============================================================================

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

# $LOG lives on the USB drive, which is precisely what is gone when an early
# preflight check fails. Writing there unconditionally turned FATAL messages
# into "tee: ...: No such device" noise in the cron log. Fall back to a local
# file so the reason a run aborted is always recorded somewhere.
PABS_FALLBACK_LOG="${PABS_FALLBACK_LOG:-/var/log/pabs-local.log}"

_append_log() {
    [[ "${DRY_RUN:-false}" != "true" ]] || return 0
    local line="$1"
    local dir="${LOG%/*}"
    [[ "$dir" == "$LOG" ]] && dir="."

    if [[ -d "$dir" ]] && printf '%s\n' "$line" >> "$LOG" 2>/dev/null; then
        return 0
    fi
    printf '%s\n' "$line" >> "$PABS_FALLBACK_LOG" 2>/dev/null || true
}

log() {
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$line"
    _append_log "$line"
}

log_warn() {
    log "⚠  $*"
    : $(( WARNINGS++ ))
}

log_err() {
    log "✗  $*"
    # (( ERRORS++ )) returns exit 1 when ERRORS==0, aborting under set -e.
    # The : $(( )) form is safe: the arithmetic is evaluated but exit code is 0.
    : $(( ERRORS++ ))
}

die() {
    log "FATAL: $*"
    exit 1
}

have_command() {
    # Usage: have_command <cmd> <what-is-lost-without-it>
    #
    # Optional-dependency probe for sections that can degrade. On absence it
    # states what will be missing from the backup, so a degraded run is never
    # mistaken for a complete one. Callers that guard backup payload should
    # also push a RUN_NOTICE; callers that guard diagnostics need not.
    local cmd="$1" consequence="$2"

    command -v "$cmd" >/dev/null 2>&1 && return 0
    log_warn "$cmd not found in PATH — $consequence"
    return 1
}

# ---------------------------------------------------------------------------
# Phase timing
# ---------------------------------------------------------------------------

PHASE_NAMES=()
PHASE_SECS=()
_PHASE_OPEN=""
_PHASE_START=0

# Seconds since the run started.
_phase_now() { echo "$SECONDS"; }

# phase_begin NAME: closes the open phase and starts NAME.
phase_begin() {
    phase_end
    _PHASE_OPEN="$1"
    _PHASE_START=$(_phase_now)
}

phase_end() {
    [[ -n "$_PHASE_OPEN" ]] || return 0
    PHASE_NAMES+=("$_PHASE_OPEN")
    PHASE_SECS+=("$(( $(_phase_now) - _PHASE_START ))")
    _PHASE_OPEN=""
}

phase_table() {
    local i
    log "Phase timing:"
    for (( i = 0; i < ${#PHASE_NAMES[@]}; i++ )); do
        log "$(printf '  %-14s %6ss' "${PHASE_NAMES[$i]}" "${PHASE_SECS[$i]}")"
    done
    log "$(printf '  %-14s %6ss' total "$(_phase_now)")"
}

# Prints TEXT as a JSON string.
_json_string() {
    local s
    s=$(printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037')
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\t'/\\t}
    s=${s//$'\r'/\\r}
    printf '"%s"' "$s"
}

# write_run_summary DIR RESULT
# RUN-SUMMARY.json is written after the manifest, so the manifest does not
# list it and --verify does not cover it. pabs-status.sh reads the notices,
# one per line.
write_run_summary() {
    local dir="$1" result="$2" i sep="" notice
    {
        printf '{\n'
        printf '  "version": "%s",\n' "$SCRIPT_VERSION"
        printf '  "date": "%s",\n' "$DATE"
        printf '  "result": "%s",\n' "$result"
        printf '  "warnings": %d,\n' "$WARNINGS"
        printf '  "errors": %d,\n' "$ERRORS"
        printf '  "total_seconds": %d,\n' "$(_phase_now)"
        printf '  "phases": ['
        for (( i = 0; i < ${#PHASE_NAMES[@]}; i++ )); do
            printf '%s\n    {"name": "%s", "seconds": %d}' "$sep" "${PHASE_NAMES[$i]}" "${PHASE_SECS[$i]}"
            sep=","
        done
        printf '\n  ],\n'
        printf '  "notices": ['
        sep=""
        for notice in ${RUN_NOTICES[@]+"${RUN_NOTICES[@]}"}; do
            printf '%s\n    %s' "$sep" "$(_json_string "$notice")"
            sep=","
        done
        printf '\n  ]\n}\n'
    } > "$dir/RUN-SUMMARY.json"
}

# ---------------------------------------------------------------------------
# Notifications — dual-channel: Discord (primary) + mail (fallback)
# ---------------------------------------------------------------------------

# dispatch_alert MESSAGE [no-mail]
dispatch_alert() {
    local message="$1" mail_mode="${2:-}"
    local full_msg
    full_msg="[$(hostname)] Proxmox Backup v${SCRIPT_VERSION}: $message"

    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        log "  [DRY-RUN] would alert: $message"
        return 0
    fi

    # python3 handles JSON serialisation correctly for all edge cases (tabs,
    # control characters, non-ASCII, nested quotes). Message passed as argv —
    # never interpolated into Python code — so there is no injection surface.
    if [[ -n "${DISCORD_WEBHOOK:-}" ]]; then
        local json
        # Discord rejects content above 2000 characters, and the text holds names
        # that come from the guests, which must not mention anyone.
        json=$(python3 -c '
import json, sys
text = sys.argv[1]
if len(text) > 2000:
    text = text[:1980] + " [truncated]"
print(json.dumps({"content": text, "allowed_mentions": {"parse": []}}))' \
            "$full_msg")
        # The URL is a secret, so it goes in over stdin and not as an argument.
        # Delivery is best-effort and never fails the backup, but a permanently
        # broken webhook should be discoverable — record the outcome in the log.
        if curl -s --fail -X POST \
             -H "Content-Type: application/json" \
             -d "$json" \
             --max-time 10 \
             --config - >/dev/null 2>&1 <<< "url = \"$DISCORD_WEBHOOK\""; then
            : # delivered
        else
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] (notify) Discord webhook delivery failed (non-fatal)" >> "$LOG" 2>/dev/null || true
        fi
    fi

    # Fallback: local mail, for what needs attention.
    if [[ -n "${NOTIFY_EMAIL:-}" && "$mail_mode" != "no-mail" ]]; then
        if echo "$full_msg" \
            | mail -s "PABS Alert: $(hostname)" "$NOTIFY_EMAIL" 2>/dev/null; then
            : # delivered
        else
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] (notify) mail delivery to $NOTIFY_EMAIL failed (non-fatal)" >> "$LOG" 2>/dev/null || true
        fi
    fi
}

# ---------------------------------------------------------------------------
# Lock — prevents concurrent runs
# ---------------------------------------------------------------------------

LOCK_HELD=false

# The lock file is never deleted: a run that removes it lets the next one lock
# a new file while the first still holds the old one.
acquire_lock() {
    mkdir -p "$LOCAL_STAGE_BASE"
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
        # The traps clean up after the run that owns the lock, not this one.
        trap - ERR EXIT
        log "Another backup is already running (lock: $LOCK_FILE). Aborting."
        dispatch_alert "SKIPPED: another backup is still running, this run did not start."
        exit 1
    fi
    LOCK_HELD=true
}

release_lock() {
    [[ "$LOCK_HELD" == "true" ]] || return 0
    flock -u 9 2>/dev/null || true
    LOCK_HELD=false
}

# ---------------------------------------------------------------------------
# Trap — cleanup on unexpected exit
# ---------------------------------------------------------------------------

_on_exit() {
    local exit_code=$?

    # STAGE_DIR may already have been renamed to USB.
    # Only clean up if it still exists at the local staging path.
    if [[ -d "${STAGE_DIR:-}" ]]; then
        log "Cleaning up local staging directory after unexpected exit..."
        rm -rf "$STAGE_DIR"
    fi

    release_lock

    if [[ $exit_code -ne 0 ]]; then
        dispatch_alert "FAILED with exit code $exit_code. Review log: $LOG"
    fi
}

# Signal handler — fires on Ctrl-C / kill even during the atomic-commit window
# where the ERR/EXIT trap is intentionally detached. A half-written USB
# commit always lives under a .tmp suffix, so it is never mistaken for a complete
# backup; we remove staging and any orphaned .tmp, release the lock, then exit.
_on_signal() {
    local sig="$1"
    log "Received SIG${sig} — aborting and cleaning up..."
    [[ -d "${STAGE_DIR:-}" ]] && rm -rf "$STAGE_DIR"
    [[ -n "${FINAL_DIR:-}" && -d "${FINAL_DIR}.tmp" ]] && rm -rf "${FINAL_DIR}.tmp"
    release_lock
    trap - INT TERM ERR EXIT
    exit 130
}

# Attach on source — backup.sh detaches/reattaches the ERR/EXIT pair around the
# atomic commit, but INT/TERM stay armed for the whole run.
trap '_on_exit' ERR EXIT
trap '_on_signal INT'  INT
trap '_on_signal TERM' TERM
