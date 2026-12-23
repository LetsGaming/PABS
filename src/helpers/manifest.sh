#!/bin/bash
# =============================================================================
# lib/manifest.sh — SHA256 manifest generation/verification and backup rotation
# =============================================================================

# -----------------------------------------------------------------------------
# MANIFEST
# Generates checksums against STAGE_DIR (local SSD) and verifies them BEFORE
# the atomic USB write. A corrupt local write aborts cleanly; the USB is never
# touched with unverified data. A second verification runs post-USB-transfer.
# -----------------------------------------------------------------------------

# Records in the staged tree why this backup is not a full restore point.
mark_incomplete() {
    printf '%s\n' "$1" >> "$STAGE_DIR/INCOMPLETE"
}

generate_and_verify_manifest() {
    log "Generating SHA256 manifest in staging..."

    local manifest="$STAGE_DIR/MANIFEST.sha256"
    (
        cd "$STAGE_DIR" || die "Cannot cd into STAGE_DIR: $STAGE_DIR"
        # xargs -r (--no-run-if-empty, GNU) is load-bearing: without it, an
        # EMPTY staging dir makes xargs run `sha256sum` once with no args,
        # which hashes stdin and emits one line for filename '-'. That single
        # line made file_count=1 and defeated the "all sections failed" guard
        # below (audit BUG-05). With -r, empty find output → empty manifest
        # → the guard fires as designed.
        find . -type f ! -name "MANIFEST.sha256" -print0 \
            | sort -z \
            | xargs -0 -r sha256sum \
            > MANIFEST.sha256
    )

    local file_count
    file_count=$(wc -l < "$manifest")
    # The INCOMPLETE marker alone is not a backup.
    if ! grep -qv '[ *]\./INCOMPLETE$' "$manifest"; then
        die "Manifest is empty — all backup sections may have failed. Aborting."
    fi
    log "  Manifest written ($file_count files). Verifying on local stage..."

    if ( cd "$STAGE_DIR" && sha256sum --quiet --check MANIFEST.sha256 2>>"$LOG" ); then
        log "  ✓ All $file_count checksums verified on local stage"
    else
        # _on_exit (core.sh) will clean up STAGE_DIR and fire the alert
        die "Manifest verification FAILED on local stage. Aborting before USB write."
    fi
}

# -----------------------------------------------------------------------------
# extend_manifest_on_usb FILE [FILE...]
# Appends checksums for files generated AFTER the staging manifest was built
# (proxmox-restore.sh, README.txt, DISASTER-RECOVERY.md — they are written
# directly into FINAL_DIR post-commit). Without this they were the only files
# in a backup that --verify could not cover, so their silent corruption went
# undetectable (audit BUG-08). Paths are relative to FINAL_DIR and recorded
# in the same "./name" form the find-based generator uses.
# -----------------------------------------------------------------------------
extend_manifest_on_usb() {
    local manifest="$FINAL_DIR/MANIFEST.sha256"
    if [[ ! -f "$manifest" ]]; then
        log_warn "Cannot extend manifest — $manifest not found"
        return
    fi

    local f added=0
    for f in "$@"; do
        if [[ ! -f "$FINAL_DIR/$f" ]]; then
            log_warn "  Manifest extend: $f not found in $FINAL_DIR — skipping"
            continue
        fi
        if ( cd "$FINAL_DIR" && sha256sum "./$f" >> MANIFEST.sha256 ); then
            : $(( added++ ))
        else
            log_warn "  Manifest extend: checksum of $f failed"
        fi
    done
    if [[ $added -gt 0 ]]; then
        log "  ✓ Manifest extended with $added generated doc(s) — now covered by --verify"
    fi
    return 0
}

# Without this the check reads the copy just written from memory, not from the
# drive. dd with count=0 only advises the kernel to drop the file's pages, which
# works on clean pages, hence the sync first.
_drop_page_cache() {
    local file
    sync
    while IFS= read -r -d '' file; do
        dd if="$file" iflag=nocache count=0 status=none 2>/dev/null \
            || log_warn "Could not drop ${file#"$1"/} from the page cache"
    done < <(find "$1" -type f -print0)
}

verify_manifest_on_usb() {
    log "Re-verifying manifest on USB..."
    _drop_page_cache "$FINAL_DIR"
    if ( cd "$FINAL_DIR" && sha256sum --quiet --check MANIFEST.sha256 2>>"$LOG" ); then
        log "  ✓ USB transfer integrity verified"
    else
        log_err "Manifest verification FAILED on USB. Backup may be corrupt — do not rely on it."
        dispatch_alert "USB write verification FAILED for backup $DATE. It is kept as $DATE.bad. No offsite upload and no rotation."
        return 1
    fi
}

# Renames the new backup to <date>.bad so that nothing treats it as a restore
# point. Only the latest one is kept. If the rename fails, the backup is
# marked INCOMPLETE instead, so that it never counts as a complete backup.
set_aside_bad_backup() {
    local dir
    while IFS= read -r dir; do
        rm -rf "$dir"
    done < <(list_bad_backups "$BACKUP_ROOT")
    if mv "$FINAL_DIR" "$FINAL_DIR.bad" 2>>"$LOG"; then
        log "  Backup set aside: $FINAL_DIR.bad"
        return 0
    fi

    local state="It is marked INCOMPLETE."
    printf '%s\n' "This backup failed the check on the USB drive. Do not restore from it." \
        >> "$FINAL_DIR/INCOMPLETE" 2>>"$LOG" \
        || state="It could NOT be marked either, so it still looks like a normal backup."
    log_err "The corrupt backup $FINAL_DIR could not be renamed to .bad. $state"
    dispatch_alert "The corrupt backup $DATE could not be renamed to $DATE.bad. $state Do not restore from it. Check the USB drive."
}

# A run that lost power during the USB transfer leaves <date>.tmp behind. Call
# this only while holding the lock, so no other run is writing one.
remove_interrupted_transfers() {
    local dir
    while IFS= read -r dir; do
        log_warn "Removing interrupted transfer: $dir"
        rm -rf "$dir"
    done < <(list_interrupted_transfers "$BACKUP_ROOT")
}

# Removes what a killed run left in the staging area. The lock is held, so
# none of it belongs to a run that is still alive.
remove_staging_leftovers() {
    local d='[0-9][0-9]' item
    local stamp="$d$d-$d-${d}_$d-$d-$d"
    while IFS= read -r -d '' item; do
        log_warn "Removing staging leftover: $item"
        rm -rf "$item"
    done < <(find "$LOCAL_STAGE_BASE" -mindepth 1 -maxdepth 1 \
                \( -name ".tmp-$stamp" -o -name ".offsite-unpack-$stamp" \
                   -o -name ".restic-probe-$stamp" -o -name ".pabs-agent-notices-$stamp" \
                   -o -name ".offsite-verify-$stamp" \) \
                -print0 2>/dev/null)
}

# -----------------------------------------------------------------------------
# ROTATION
# Removes the oldest completed backup directories once we exceed KEEP_BACKUPS.
# Called only after a new backup has been successfully committed to USB.
# The newest complete backup always stays, so up to KEEP_BACKUPS + 1 remain.
# -----------------------------------------------------------------------------

rotate_old_backups() {
    # Guard against invalid values — KEEP_BACKUPS must be a positive integer.
    # head -n -0 is undefined behaviour on some GNU coreutils versions and would
    # mark ALL backups for deletion.
    if ! [[ "$KEEP_BACKUPS" =~ ^[1-9][0-9]*$ ]]; then
        log_warn "KEEP_BACKUPS='$KEEP_BACKUPS' is not a valid integer > 0 — rotation skipped"
        return
    fi

    log "Rotating old backups (keeping last $KEEP_BACKUPS)..."

    local dir protected
    local -a old_backups=()
    mapfile -t old_backups < <(list_backup_dirs "$BACKUP_ROOT" | head -n -"$KEEP_BACKUPS")

    if [[ ${#old_backups[@]} -eq 0 ]]; then
        log "  Nothing to rotate."
        return 0
    fi

    protected=$(newest_complete_backup "$BACKUP_ROOT")
    for dir in "${old_backups[@]}"; do
        if [[ "$dir" == "$protected" ]]; then
            log "  Keeping: $dir (newest complete backup)"
            continue
        fi
        log "  Removing: $dir"
        rm -rf "$dir"
    done
    sync
}