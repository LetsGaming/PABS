#!/bin/bash
# setup/steps/run.sh — Step 7: config summary, health check, first backup run

_print_config_summary() {
    local usb_mount target_uuid keep_backups stage_base
    local discord email rclone enc_pw agent_lines

    usb_mount=$(_cfg_get "USB_MOUNT")
    target_uuid=$(_cfg_get "TARGET_UUID")
    keep_backups=$(_cfg_get "KEEP_BACKUPS")
    stage_base=$(_cfg_get "LOCAL_STAGE_BASE")
    discord=$(_cfg_get "DISCORD_WEBHOOK")
    email=$(_cfg_get "NOTIFY_EMAIL")
    rclone=$(_cfg_get "RCLONE_REMOTE")
    enc_pw=$(_cfg_get "RCLONE_ENCRYPTION_PASSWORD")
    agent_lines=$(_cfg_vm_agents | wc -l)

    printf "  %-25s %s\n" "USB_MOUNT"        "${usb_mount:-not set}"
    printf "  %-25s %s\n" "TARGET_UUID"      "${target_uuid:-not set (unsafe)}"
    printf "  %-25s %s\n" "KEEP_BACKUPS"     "${keep_backups:-4}"
    printf "  %-25s %s\n" "LOCAL_STAGE_BASE" "${stage_base:-/var/tmp/pabs-stage}"
    printf "  %-25s %s\n" "VM_AGENTS"        "${agent_lines} configured"
    printf "  %-25s %s\n" "Discord"          "$([[ -n "$discord" ]] && echo "configured" || echo "disabled")"
    printf "  %-25s %s\n" "Email"            "$([[ -n "$email"   ]] && echo "$email"     || echo "disabled")"
    printf "  %-25s %s\n" "Offsite remote"   "${rclone:-disabled}"
    printf "  %-25s %s\n" "Offsite encrypt"  "$([[ -n "$enc_pw"  ]] && echo "enabled"    || echo "disabled")"
}

_run_backup() {
    local mode="$1"  # "--dry-run" or ""
    echo ""
    _info "Running backup${mode:+ ($mode)}..."
    echo ""
    bash "$BACKUP_SCRIPT" $mode 2>&1 | sed 's/^/  /'
    # setup.sh runs without pipefail, so the pipeline status is the one of sed.
    if [[ ${PIPESTATUS[0]} -ne 0 ]]; then
        _warn "Backup reported errors. Check the log"
        return 1
    fi
    _ok "Backup complete"
}

# Runs the first full backup and proves that it can be read back.
_run_first_backup() {
    _run_backup "" || return 1
    if bash "$BACKUP_SCRIPT" --verify 2>&1 | sed 's/^/  /'; [[ ${PIPESTATUS[0]} -eq 0 ]]; then
        _ok "The first backup is verified: every file matches its checksum"
    else
        _err "The first backup could NOT be verified. Check the USB drive and the log"
        return 1
    fi
}

_no_first_backup() {
    _warn "No backup exists yet. The first one runs on the schedule"
    _dim "Run it now: bash $BACKUP_SCRIPT"
}

_step_run() {
    [[ -n "$JUMP_STEP" && "$JUMP_STEP" != "run" ]] && return
    _header "Step 7 of 7 — First Backup"

    _step "Configuration summary"
    echo ""
    _print_config_summary
    echo ""

    _step "Health check"
    echo ""
    bash "$STATUS_SCRIPT" 2>&1 | sed 's/^/  /'
    local health=${PIPESTATUS[0]}
    echo ""
    case $health in
        0) _ok "Health check passed" ;;
        2) _warn "Health check passed with warnings (see above)" ;;
        *) _err "Health check found errors above. You can still run the backup" ;;
    esac
    echo ""

    _step "Ready to run"
    echo ""
    echo "  ${BOLD}Options:${RESET}"
    echo "  ${GREEN}1)${RESET} Dry run     — verify everything, no data written"
    echo "  ${GREEN}2)${RESET} Full backup — run the complete backup now"
    echo "  ${GREEN}3)${RESET} Skip        — exit (backup will run on schedule)"
    echo ""

    local choice
    choice=$(_ask "Choose" "1")

    case "$choice" in
        1)
            local full_default="y"
            if _run_backup "--dry-run"; then
                echo ""
                _ok "Dry run complete. Check output above"
            else
                full_default="n"
            fi
            if _ask_yn "Run full backup now?" "$full_default"; then
                _run_first_backup || true
            else
                _no_first_backup
            fi
            ;;
        2) _run_first_backup || true ;;
        *) _no_first_backup ;;
    esac

    echo ""
    _ok "Setup complete"
}
