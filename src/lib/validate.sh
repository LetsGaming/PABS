#!/bin/bash
# =============================================================================
# lib/validate.sh — Central configuration validation
#
# Sourced by backup.sh after config.sh and core.sh. Entry point:
#   validate_config   — checks every config value once, up front, so a typo in
#                       config.sh fails loudly at startup instead of producing
#                       a subtly-wrong backup (or a confusing mid-run abort).
#
# Hard errors call die(). Soft problems call log_warn() and continue.
# =============================================================================

# Helper: true if $1 is a non-negative integer
_is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
# Helper: true if $1 is a positive integer (>= 1)
_is_pint() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

# expanding_secrets FILE
# Prints the names of secrets whose double-quoted value holds an unescaped "$"
# or backtick. The shell expands those, so the secret in use differs from the
# text in the file. Never prints a value.
expanding_secrets() {
    local line value
    local re='^[[:space:]]*([A-Za-z0-9_]*(PASSWORD|PASSPHRASE|SECRET|TOKEN|WEBHOOK)[A-Za-z0-9_]*)="(.*)$'
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ $re ]] || continue
        value="${BASH_REMATCH[3]//\\?/}"
        value="${value%%\"*}"
        if [[ "$value" == *'$'* || "$value" == *'`'* ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}"
        fi
    done < "$1"
}

# warn_expanding_secrets FILE WARN_FUNCTION
warn_expanding_secrets() {
    local name
    [[ -f "$1" ]] || return 0
    while IFS= read -r name; do
        "$2" "$name is double-quoted and holds \$ or a backtick, so the shell changes it. The value in use is not the text in config.sh. Check which one you have stored before you change that line."
    done < <(expanding_secrets "$1")
}

validate_config() {
    local errors=0

    warn_expanding_secrets "${PABS_DIR:-}/config.sh" log_warn

    # --- Required paths ---
    [[ -n "${USB_MOUNT:-}" ]]        || { log_err "USB_MOUNT is empty in config.sh"; : $(( errors++ )); }
    [[ -n "${LOCAL_STAGE_BASE:-}" ]] || { log_err "LOCAL_STAGE_BASE is empty in config.sh"; : $(( errors++ )); }
    [[ -n "${BACKUP_ROOT:-}" ]]      || { log_err "BACKUP_ROOT is empty (derived from USB_MOUNT)"; : $(( errors++ )); }

    # --- Integers ---
    _is_pint "${KEEP_BACKUPS:-}" \
        || { log_err "KEEP_BACKUPS must be an integer ≥ 1 (got '${KEEP_BACKUPS:-}')"; : $(( errors++ )); }

    [[ -z "${BACKUP_MAX_AGE_DAYS:-}" ]] || _is_pint "$BACKUP_MAX_AGE_DAYS" \
        || { log_err "BACKUP_MAX_AGE_DAYS must be an integer ≥ 1 (got '$BACKUP_MAX_AGE_DAYS')"; : $(( errors++ )); }

    # (VM_AGENT_KEEP_BUNDLES was removed in 3.6 — a leftover value in an old
    # config.sh is harmless and simply ignored.)
    for var in VM_AGENT_MAX_PARALLEL VM_AGENT_TIMEOUT VM_AGENT_PULL_TIMEOUT \
               VM_AGENT_STAGE_MIN_FREE_KB LOCAL_STAGE_WARN_GB; do
        local val="${!var:-}"
        [[ -z "$val" ]] && continue   # optional — defaults applied elsewhere
        _is_uint "$val" || { log_err "$var must be a non-negative integer (got '$val')"; : $(( errors++ )); }
    done

    # --- Booleans ---
    case "${BACKUP_ZFS:-true}" in
        true|false) ;;
        *) log_err "BACKUP_ZFS must be 'true' or 'false' (got '${BACKUP_ZFS:-}')"; : $(( errors++ )) ;;
    esac

    case "${RCLONE_REPLACE_WHEN_FULL:-false}" in
        true|false) ;;
        *) log_err "RCLONE_REPLACE_WHEN_FULL must be 'true' or 'false' (got '${RCLONE_REPLACE_WHEN_FULL:-}')"; : $(( errors++ )) ;;
    esac

    # --- TARGET_UUID format (if set) ---
    if [[ -n "${TARGET_UUID:-}" ]]; then
        # ext-style UUID: 8-4-4-4-12 hex. Loose check — just catch obvious typos.
        [[ "$TARGET_UUID" =~ ^[0-9a-fA-F-]{8,}$ ]] \
            || log_warn "TARGET_UUID '$TARGET_UUID' does not look like a UUID — double-check 'blkid'"
    fi

    # --- Offsite retention coherence ---
    local keep_min="${RCLONE_KEEP_MIN:-1}"
    local keep_max="${RCLONE_KEEP_MAX:-4}"
    local max_gb="${RCLONE_MAX_STORAGE_GB:-0}"
    _is_uint "$keep_min" || { log_err "RCLONE_KEEP_MIN must be a non-negative integer (got '$keep_min')"; : $(( errors++ )); }
    _is_uint "$keep_max" || { log_err "RCLONE_KEEP_MAX must be a non-negative integer (got '$keep_max')"; : $(( errors++ )); }
    _is_uint "$max_gb"   || { log_err "RCLONE_MAX_STORAGE_GB must be a non-negative integer (got '$max_gb')"; : $(( errors++ )); }
    if _is_uint "$keep_min" && _is_uint "$keep_max" && [[ $keep_max -gt 0 && $keep_min -gt $keep_max ]]; then
        log_warn "RCLONE_KEEP_MIN ($keep_min) > RCLONE_KEEP_MAX ($keep_max) — KEEP_MIN wins, max is effectively raised"
    fi

    # --- Offsite encryption method (new in 3.5) ---
    if [[ -n "${RCLONE_ENCRYPTION_METHOD:-}" ]]; then
        case "$RCLONE_ENCRYPTION_METHOD" in
            symmetric|gpg-key) ;;
            *) log_err "RCLONE_ENCRYPTION_METHOD must be 'symmetric' or 'gpg-key' (got '$RCLONE_ENCRYPTION_METHOD')"; : $(( errors++ )) ;;
        esac
        if [[ "$RCLONE_ENCRYPTION_METHOD" == "gpg-key" && -z "${RCLONE_ENCRYPTION_RECIPIENT:-}" ]]; then
            log_err "RCLONE_ENCRYPTION_METHOD=gpg-key requires RCLONE_ENCRYPTION_RECIPIENT (key id / email / fingerprint)"
            : $(( errors++ ))
        fi
    fi

    # --- Offsite engine ---
    case "${OFFSITE_ENGINE:-archive}" in
        archive) ;;
        restic)
            if [[ -n "${RCLONE_REMOTE:-}" ]]; then
                if [[ "${RCLONE_ENCRYPTION_METHOD:-}" == "gpg-key" ]]; then
                    log_err "OFFSITE_ENGINE=restic cannot use RCLONE_ENCRYPTION_METHOD=gpg-key. Use OFFSITE_ENGINE=archive for public-key encryption"
                    : $(( errors++ ))
                elif [[ -z "${RCLONE_ENCRYPTION_PASSWORD:-}" ]]; then
                    log_err "OFFSITE_ENGINE=restic needs RCLONE_ENCRYPTION_PASSWORD, restic always encrypts"
                    : $(( errors++ ))
                fi
            fi
            ;;
        *) log_err "OFFSITE_ENGINE must be 'archive' or 'restic' (got '${OFFSITE_ENGINE:-}')"; : $(( errors++ )) ;;
    esac
    if [[ -n "${OFFSITE_CHECK_DATA_PERCENT:-}" ]] \
            && { ! _is_uint "$OFFSITE_CHECK_DATA_PERCENT" || [[ $OFFSITE_CHECK_DATA_PERCENT -gt 100 ]]; }; then
        log_err "OFFSITE_CHECK_DATA_PERCENT must be an integer from 0 to 100 (got '$OFFSITE_CHECK_DATA_PERCENT')"
        : $(( errors++ ))
    fi
    case "${OFFSITE_RESET_WHEN_FULL:-false}" in
        true|false) ;;
        *) log_err "OFFSITE_RESET_WHEN_FULL must be 'true' or 'false' (got '${OFFSITE_RESET_WHEN_FULL:-}')"; : $(( errors++ )) ;;
    esac

    # --- VM_AGENTS entries: shape + label charset ---
    if [[ -n "${VM_AGENTS[*]:-}" ]]; then
        local seen_labels=" "
        for entry in "${VM_AGENTS[@]}"; do
            local l h u p
            read -r l h u p <<< "$entry"
            if [[ -z "$l" || -z "$h" || -z "$u" || -z "$p" ]]; then
                log_err "VM_AGENTS entry malformed (need 'label host user path'): '$entry'"
                : $(( errors++ )); continue
            fi
            if [[ ! "$l" =~ ^[A-Za-z0-9._-]+$ ]]; then
                log_err "VM_AGENTS label '$l' has unsafe characters (allowed: A-Z a-z 0-9 . _ -)"
                : $(( errors++ ))
            fi
            local port_var="VM_SSH_PORT_${l//[^A-Za-z0-9_]/_}"
            if [[ -n "${!port_var:-}" ]] && ! _is_pint "${!port_var}"; then
                log_err "$port_var must be a port number (got '${!port_var}')"
                : $(( errors++ ))
            fi
            if [[ "$seen_labels" == *" $l "* ]]; then
                log_err "VM_AGENTS has duplicate label '$l' — labels must be unique"
                : $(( errors++ ))
            fi
            seen_labels+="$l "
        done
    fi

    if [[ $errors -gt 0 ]]; then
        die "$errors configuration error(s) found in config.sh — fix the items above and re-run."
    fi

    log "Config validation passed"
}
