#!/bin/bash
# =============================================================================
# PABS — Proxmox Automated Backup System
# Version defined in src/lib/env.sh (PABS_VERSION)
#
# Entry point. Sources config and library files, then runs the backup.
# The only logic here is the top-level execution sequence.
#
# File layout:
#   backup.sh                    ← you are here (run this)
#   config.sh                    ← edit this to configure your setup
#   setup.sh                     ← interactive setup wizard (start here)
#   src/lib/env.sh               ← PATH normalization, command probes (sourced first)
#   src/lib/core.sh              ← logging, lock, trap, notifications
#   src/lib/backups.sh           ← queries on the backups on USB
#   src/lib/ssh.sh               ← SSH options for VM agent connections
#   src/lib/offsite.sh           ← rclone encryption, upload, retention pruning
#   src/lib/preflight.sh         ← pre-flight validation checks
#   src/lib/sections.sh          ← 8 backup section functions + helpers
#   src/lib/host_health.sh       ← Proxmox host drive health checks (SMART, NVMe, dmesg)
#   src/lib/usb_health.sh        ← USB backup drive health checks (status + pre-backup probe)
#   src/helpers/manifest.sh      ← SHA256 manifest generation/verification, rotation
#   src/helpers/output.sh        ← generates restore script and README inside each backup
#   src/vm-agent/agent.sh        ← deployed to VMs/LXCs for lightweight agent backups
#   install-agent.sh             ← one-time setup: deploys vm-agent to a VM over SSH
#   src/setup/                   ← wizard modules (ui, config_editor, step handlers)
#
# Usage:
#   ./backup.sh               — normal backup run
#   ./backup.sh --dry-run     : preflight, section log and agent SSH check, no writes
#   ./backup.sh --verify      : re-check the newest backup on the USB
#   ./backup.sh --verify-offsite : restore the newest complete offsite snapshot
#                               to scratch space and check it (restic engine)
#   (schedule with cron: 0 3 * * 0 /path/to/pabs/backup.sh)
# =============================================================================

set -euo pipefail

# Backups hold private keys and secrets: nothing written here is for other users.
umask 077

# Resolve the directory this script lives in, regardless of how it was called
PABS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# PATH first, before config or any external command. cron hands this script
# PATH=/usr/bin:/bin, which does not contain blkid, qm, pct or zpool.
# shellcheck source=src/lib/env.sh
source "$PABS_DIR/src/lib/env.sh"
normalize_path

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
DRY_RUN=false
VERIFY_MODE=false
VERIFY_TARGET=""
VERIFY_OFFSITE=false
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --verify-offsite) VERIFY_OFFSITE=true ;;
        --verify)  VERIFY_MODE=true ;;
        --verify=*) VERIFY_MODE=true; VERIFY_TARGET="${arg#*=}" ;;
        --help|-h)
            echo "Usage: $0 [--dry-run] [--verify[=BACKUP_DIR]] [--verify-offsite]"
            echo "  --dry-run  Run preflight checks and log what would be backed up."
            echo "             Writes nothing and sends no alerts. Checks that each"
            echo "             VM agent host answers over SSH (exit 1 if one does not)."
            echo "  --verify   Verify the MANIFEST.sha256 of the latest backup on USB"
            echo "             (or of =BACKUP_DIR if given) without running a backup."
            echo "             Exit: 0 = all checksums OK, 1 = failure/corruption."
            echo "  --verify-offsite"
            echo "             Restore the newest complete offsite snapshot into the staging"
            echo "             area, compare every file with its checksum, and remove it."
            echo "             Needs OFFSITE_ENGINE=restic. Sends an alert on failure."
            echo "             Exit: 0 = the snapshot restores and matches, 1 = it does not."
            exit 0
            ;;
        *) echo "Unknown argument: $arg"; exit 1 ;;
    esac
done
export DRY_RUN

# Source config first — defines all variables consumed by the libs
source "$PABS_DIR/config.sh"

# Run-time vars — computed here so DATE is always the moment this run starts,
# never the moment config.sh was last sourced.
# SCRIPT_VERSION is kept as the name the libs and generated docs already use.
SCRIPT_VERSION="$PABS_VERSION"
DATE=$(date +"%Y-%m-%d_%H-%M-%S")
STAGE_DIR="$LOCAL_STAGE_BASE/.tmp-$DATE"
FINAL_DIR="$BACKUP_ROOT/$DATE"
readonly SCRIPT_VERSION DATE

# Source libs in dependency order:
#   core.sh sets up logging and the ERR/EXIT trap; everything after needs log()
source "$PABS_DIR/src/lib/core.sh"
source "$PABS_DIR/src/lib/backups.sh"
source "$PABS_DIR/src/lib/ssh.sh"
source "$PABS_DIR/src/lib/offsite.sh"
source "$PABS_DIR/src/lib/preflight.sh"
source "$PABS_DIR/src/lib/sections.sh"
source "$PABS_DIR/src/lib/usb_health.sh"
source "$PABS_DIR/src/lib/validate.sh"
source "$PABS_DIR/src/helpers/manifest.sh"
source "$PABS_DIR/src/helpers/output.sh"

# ---------------------------------------------------------------------------
# Dry-run wrapper: logs what would run, skips all writes
# ---------------------------------------------------------------------------
maybe_run() {
    # Usage: maybe_run <description> <function_or_command> [args...]
    # In dry-run mode: prints the description and returns without executing.
    local desc="$1"; shift
    if [[ "$DRY_RUN" == "true" ]]; then
        log "  [DRY-RUN] would run: $desc"
    else
        "$@"
    fi
}

# =============================================================================
# MAIN
# =============================================================================

check_root
check_dependencies
check_usb_mounted

# ---------------------------------------------------------------------------
# --verify mode: re-check a backup's manifest and exit. No lock, no writes.
# This closes the loop on "is my backup actually restorable" by catching
# bit-rot / silent USB corruption between backup runs, on demand or via cron.
# ---------------------------------------------------------------------------
if [[ "$VERIFY_MODE" == "true" ]]; then
    target="$VERIFY_TARGET"
    if [[ -z "$target" ]]; then
        target=$(list_backup_dirs "$BACKUP_ROOT" | tail -1)
    fi
    [[ -n "$target" && -d "$target" ]] || die "No backup found to verify (looked in $BACKUP_ROOT)."
    [[ -f "$target/MANIFEST.sha256" ]] || die "No MANIFEST.sha256 in $target — cannot verify."

    log "Verifying backup: $target"
    if ( cd "$target" && sha256sum --quiet --check MANIFEST.sha256 2>>"$LOG" ); then
        file_count=$(wc -l < "$target/MANIFEST.sha256")
        log "  ✓ Integrity OK — all $file_count file(s) match their checksums"
        trap - ERR EXIT
        exit 0
    else
        log_err "Integrity FAILURE in $target — checksums do not match. Backup may be corrupt."
        dispatch_alert "VERIFY FAILED for $(basename "$target") — checksum mismatch. Backup may be corrupt."
        trap - ERR EXIT
        exit 1
    fi
fi

# Validate config before doing anything destructive or slow.
validate_config

maybe_run "mkdir $BACKUP_ROOT $LOCAL_STAGE_BASE" mkdir -p "$BACKUP_ROOT" "$LOCAL_STAGE_BASE"
check_stage_base_owner
maybe_run "restrict $BACKUP_ROOT to root" restrict_backup_root

# Log rotation — when backup.log exceeds 2 MB, shift existing rotated logs
# (.1 → .2 → ... → .5) and move the current log to .1. backup.log.5 is
# discarded when a .6 would be created. Keeps up to 5 archived logs.
if [[ "$DRY_RUN" != "true" && -f "$LOG" ]] && [[ $(stat -c%s "$LOG" 2>/dev/null || echo 0) -gt 2097152 ]]; then
    for i in 4 3 2 1; do
        [[ -f "${LOG}.${i}" ]] && mv "${LOG}.${i}" "${LOG}.$((i+1))"
    done
    mv "$LOG" "${LOG}.1"
fi

[[ "$DRY_RUN" == "true" ]] && log "======== DRY-RUN MODE — no writes will occur ========"
maybe_run "acquire lock $LOCK_FILE" acquire_lock

# --verify-offsite: prove that the offsite copy restores, then exit. It holds
# the lock, because a backup run removes snapshots.
if [[ "$VERIFY_OFFSITE" == "true" ]]; then
    verify_rc=0
    offsite_restic_verify || verify_rc=1
    release_lock
    trap - ERR EXIT
    exit "$verify_rc"
fi
maybe_run "remove interrupted USB transfers" remove_interrupted_transfers
maybe_run "remove staging leftovers" remove_staging_leftovers

log "========================================"
log "PABS backup started — $DATE"
log "Version        : $SCRIPT_VERSION"
log "Host           : $(hostname)"
log "USB mount      : $USB_MOUNT"
log "Local stage    : $LOCAL_STAGE_BASE"
log "VM agents      : ${#VM_AGENTS[@]} configured"
[[ "$DRY_RUN" == "true" ]] && log "Mode           : DRY-RUN (no data written)"
log "========================================"

check_local_stage_space
check_usb_space

# --- USB health probe (audit BUG-04) ---------------------------------------
# The full health check lives in pabs-status.sh, but nothing guarantees it
# ever runs on a schedule. A dying backup drive must be flagged on the path
# that DOES run on a schedule — this one. The probe covers the always-reliable
# read-only signals (ro-remount, dmesg, ext superblock); problems raise a
# warning and an alert, but the backup still proceeds — a failing drive is a
# reason to attempt the backup MORE urgently, not less.
probe_failures=0
usb_health_quick_probe "$USB_MOUNT" || probe_failures=$?
if [[ $probe_failures -gt 0 ]]; then
    dispatch_alert "USB drive health warning before backup $DATE: $probe_failures failing signal(s) — the drive may be failing. The backup will still be attempted. Details: $LOG"
fi

# Collected by section_vm_agents from PABS-NOTICE agent output — items that
# exist but were NOT backed up. Folded into the final summary and the alert.
RUN_NOTICES=()

maybe_run "mkdir staging $STAGE_DIR" mkdir -p "$STAGE_DIR"

# --- Backup sections — all output goes to STAGE_DIR on local SSD --------
phase_begin sections
maybe_run "section_proxmox_configs"   section_proxmox_configs
maybe_run "section_vm_ct_definitions" section_vm_ct_definitions
maybe_run "section_cron_jobs"         section_cron_jobs
maybe_run "section_firewall"          section_firewall
maybe_run "section_ssh_keys"          section_ssh_keys
maybe_run "section_system_state"      section_system_state
maybe_run "section_custom_scripts"    section_custom_scripts
phase_begin agents
maybe_run "section_vm_agents"         section_vm_agents
phase_end

if [[ "$DRY_RUN" == "true" ]]; then
    check_agent_reachability
    log "========================================"
    log "DRY-RUN complete — no data written."
    log "Warnings : $WARNINGS"
    log "Errors   : $ERRORS"
    log "========================================"
    trap - ERR EXIT
    exit $(( ERRORS > 0 ? 1 : 0 ))
fi

if [[ $ERRORS -gt 0 ]]; then
    mark_incomplete "$ERRORS error(s) while staging. See backup.log."
fi

# Verify integrity on local SSD before a single byte goes to USB.
# A failed check aborts cleanly; _on_exit cleans up STAGE_DIR.
phase_begin manifest
generate_and_verify_manifest

# --- Atomic USB commit sequence -----------------------------------------

phase_begin usb_transfer
ensure_usb_space

log "Flushing local write buffers..."
sync

log "Transferring verified backup to USB..."
# Detach the cleanup trap before the transfer. From here we handle errors
# manually so we can distinguish "local stage still exists" from "already on USB".
trap - ERR EXIT

# --whole-file disables rsync's delta algorithm — this is a local copy, not a
# network transfer, so there are no checksums to compare and no partial files
# to resume. A direct sequential stream is faster and kinder to flash storage.
# --inplace is intentionally NOT used: it writes in-place, leaving a
# partial/corrupt file indistinguishable from a complete one after power loss.
# Atomicity is provided by the .tmp → mv rename below.
#
# ext4 is required on the USB drive (setup wizard enforces this). It supports
# symlinks, Unix permissions, and filesystem health checks — none of which are
# available on exFAT/FAT32/NTFS. The preflight check warns if another filesystem
# is detected. See docs/usb-health.md for filesystem requirements.
if rsync -a --whole-file "$STAGE_DIR/" "$FINAL_DIR.tmp/" 2>>"$LOG"; then
    log "  Transfer complete."
else
    log "FATAL: rsync to USB failed. Cleaning up."
    rm -rf "$FINAL_DIR.tmp" "$STAGE_DIR"
    dispatch_alert "FAILED: rsync to USB failed during transfer. Backup not committed."
    release_lock
    exit 1
fi

sync

# Atomic rename — backup only becomes "visible" after all bytes are on flash
mv "$FINAL_DIR.tmp" "$FINAL_DIR" || {
    log "FATAL: atomic rename failed. Partial backup at $FINAL_DIR.tmp — remove manually."
    rm -rf "$FINAL_DIR.tmp" "$STAGE_DIR"
    dispatch_alert "FAILED: mv rename failed. Partial backup at $FINAL_DIR.tmp."
    release_lock
    exit 1
}
sync

# The restic offsite engine uploads from the staged tree, so it stays until
# that step is over.
offsite_keeps_stage || rm -rf "$STAGE_DIR"

# Re-attach trap for post-commit work (generate_restore_script, verification)
trap '_on_exit' ERR EXIT

phase_begin usb_verify
generate_restore_script
generate_readme
generate_dr_playbook

# The three docs above are generated AFTER the manifest was built, so without
# this they'd be the only files --verify could not cover (audit BUG-08).
extend_manifest_on_usb "proxmox-restore.sh" "README.txt" "DISASTER-RECOVERY.md"
sync

# Belt-and-suspenders: re-verify the manifest against what landed on USB.
# This now also covers the generated docs appended above.
if ! verify_manifest_on_usb; then
    set_aside_bad_backup
    rm -rf "$STAGE_DIR"
    release_lock
    trap - ERR EXIT
    exit 1
fi

# Offsite sync — runs only if RCLONE_REMOTE is configured, non-fatal on failure
phase_begin offsite
offsite_sync
rm -rf "$STAGE_DIR"

# Rotate old backups only after the new one is successfully committed
phase_begin rotation
rotate_old_backups
phase_end

release_lock
trap - ERR EXIT

# --- Summary ----------------------------------------------------------------
BACKUP_SIZE=$(du -sh "$FINAL_DIR" 2>/dev/null | cut -f1 || echo "unknown")
log "========================================"
log "Backup complete!"
log "Location : $FINAL_DIR"
log "Size     : $BACKUP_SIZE"
log "Warnings : $WARNINGS"
log "Errors   : $ERRORS"
log "========================================"

phase_table
run_result=success
[[ $ERRORS -eq 0 ]] || run_result=errors
write_run_summary "$FINAL_DIR" "$run_result" 2>>"$LOG" \
    || log_warn "Could not write RUN-SUMMARY.json to $FINAL_DIR"

# Skipped-item report (audit BUG-01/03): everything an agent reported as NOT
# backed up is repeated here and appended to the alert, so a data gap can
# never hide behind a SUCCESS exit or an unread mid-run log line.
alert_suffix=""
if [[ ${#RUN_NOTICES[@]} -gt 0 ]]; then
    log "⚠  ${#RUN_NOTICES[@]} item(s) reported as NOT backed up / needing attention:"
    for notice in "${RUN_NOTICES[@]}"; do
        log "     - $notice"
    done
    log "========================================"
    notice_preview=$(printf '%s; ' "${RUN_NOTICES[@]:0:3}")
    notice_preview="${notice_preview%; }"
    [[ ${#RUN_NOTICES[@]} -gt 3 ]] && notice_preview+=" (+$(( ${#RUN_NOTICES[@]} - 3 )) more, see log)"
    alert_suffix=" | ⚠ ${#RUN_NOTICES[@]} item(s) NOT backed up: $notice_preview"
fi

if [[ $ERRORS -gt 0 ]]; then
    log "⚠  Backup finished with $ERRORS error(s). Review the log."
    dispatch_alert "Backup $DATE finished with $ERRORS error(s). Review: $LOG$alert_suffix"
    trap - ERR EXIT
    exit 1
fi

[[ $WARNINGS -gt 0 ]] && log "ℹ  $WARNINGS warning(s) — non-fatal, review log if unexpected."

# A clean success is no reason to send mail.
mail_mode=no-mail
[[ ${#RUN_NOTICES[@]} -eq 0 ]] || mail_mode=""
dispatch_alert "SUCCESS: backup $DATE complete. Size: $BACKUP_SIZE. Warnings: $WARNINGS$alert_suffix" "$mail_mode"

exit 0
