#!/bin/bash
# setup/steps/cron.sh — Step 6: cron schedule

# Adds the daily missed-run check to root's crontab, once.
_cron_add_stale_check() {
    local check_line="30 9 * * *  bash ${STATUS_SCRIPT} --alert-if-stale >> /var/log/pabs-cron.log 2>&1"

    if crontab -l 2>/dev/null | grep -qF "${STATUS_SCRIPT} --alert-if-stale"; then
        _ok "The daily missed-run check is already scheduled"
        return
    fi
    _info "A daily check alerts you when no recent complete backup exists."
    _info "Will add: $check_line"
    if _ask_yn "Add the daily missed-run check?"; then
        (crontab -l 2>/dev/null || true; echo "$check_line") | crontab -
        _ok "Daily missed-run check added"
    else
        _dim "Cron line:    $check_line"
    fi
}

# Adds the monthly offsite restore check to root's crontab, once. Only the
# restic engine has this check.
_cron_add_restore_check() {
    [[ "$(_cfg_get "OFFSITE_ENGINE")" == "restic" && -n "$(_cfg_get "RCLONE_REMOTE")" ]] || return 0
    local check_line="15 4 1 * *  bash ${BACKUP_SCRIPT} --verify-offsite >> /var/log/pabs-cron.log 2>&1"

    if crontab -l 2>/dev/null | grep -qF "${BACKUP_SCRIPT} --verify-offsite"; then
        _ok "The monthly offsite restore check is already scheduled"
        return
    fi
    _info "A monthly check restores the offsite copy to scratch space and compares"
    _info "every file with its checksum. It downloads the whole backup."
    _info "Will add: $check_line"
    if _ask_yn "Add the monthly offsite restore check?"; then
        (crontab -l 2>/dev/null || true; echo "$check_line") | crontab -
        _ok "Monthly offsite restore check added"
    else
        _dim "Cron line:    $check_line"
    fi
}

_step_cron() {
    [[ -n "$JUMP_STEP" && "$JUMP_STEP" != "cron" ]] && return
    _header "Step 6 of 7 — Cron Schedule"

    local existing_cron
    existing_cron=$(crontab -l 2>/dev/null | grep -F "$BACKUP_SCRIPT" | grep -vF -- "--verify-offsite" || true)

    if [[ -n "$existing_cron" ]]; then
        _ok "PABS is already scheduled:"
        _dim "  $existing_cron"
        if ! _ask_yn "Update the schedule?" "n"; then
            _cron_add_stale_check
            _cron_add_restore_check
            return
        fi
    fi

    _step "Choose a backup schedule"

    local schedule_choice
    schedule_choice=$(_ask_choice "Schedule" "1" \
        "Weekly  — Sunday at 03:00    (recommended)" \
        "Weekly  — Saturday at 02:00" \
        "Daily   — every day at 03:00" \
        "Monthly — 1st of month at 03:00" \
        "Custom cron expression")

    local cron_expr max_age=8
    case "$schedule_choice" in
        1) cron_expr="0 3 * * 0" ;;
        2) cron_expr="0 2 * * 6" ;;
        3) cron_expr="0 3 * * *"; max_age=2 ;;
        4) cron_expr="0 3 1 * *"; max_age=32 ;;
        5)
            _info "Format: minute  hour  day-of-month  month  day-of-week"
            _info "Example: '0 3 * * 0'  = every Sunday at 03:00"
            _info "         '30 2 * * 1' = every Monday at 02:30"
            cron_expr=$(_ask "Cron expression" "0 3 * * 0")
            max_age=$(_ask "Alert when the newest backup is older than how many days" "8")
            ;;
    esac

    if _cfg_set_raw "BACKUP_MAX_AGE_DAYS" "$max_age"; then
        _ok "A backup older than $max_age days raises an alert"
    else
        _warn "Could not set BACKUP_MAX_AGE_DAYS in config.sh"
    fi

    local cron_line="${cron_expr}  bash ${BACKUP_SCRIPT} >> /var/log/pabs-cron.log 2>&1"
    _info "Will add: $cron_line"

    if _ask_yn "Add this to root's crontab?"; then
        (crontab -l 2>/dev/null | grep -v "$BACKUP_SCRIPT" || true; echo "$cron_line") \
            | crontab -
        if crontab -l 2>/dev/null | grep -qF "$BACKUP_SCRIPT"; then
            _ok "Cron job added and verified"
        else
            _warn "Could not verify crontab entry — check with: crontab -l"
        fi
    else
        _info "Skipping cron setup"
        _dim "Add manually: crontab -e"
        _dim "Cron line:    $cron_line"
    fi

    _cron_add_stale_check
    _cron_add_restore_check

    echo ""
    _ok "Cron schedule configured"
}
