#!/bin/bash
# setup/steps/usb.sh — Step 2: USB target, UUID, fstab, retention, staging

# _usb_luks_format DEVICE PASSPHRASE VOLUME_LABEL
# Creates the LUKS2 container, its keyfile and the ext4 filesystem, adds the
# crypttab line and sets PABS_LUKS_MAPPER. Keyfile and mapper are named after the
# container UUID, so a second stick never takes over those of the first.
_usb_luks_format() {
    local format_dev="$1" luks_pw="$2" vol_label="$3"
    local key_dir="${PABS_LUKS_KEY_DIR:-/etc/pabs}" crypttab="${PABS_CRYPTTAB:-/etc/crypttab}"
    local luks_uuid keyfile mapper_name

    _info "Creating LUKS2 container on $format_dev..."
    # Not piped through sed: without pipefail that would hide a failure.
    if ! printf '%s' "$luks_pw" | cryptsetup luksFormat --type luks2 --batch-mode "$format_dev" -; then
        _err "luksFormat failed — drive may be in an inconsistent state. Check $format_dev."
        return 1
    fi

    luks_uuid=$(cryptsetup luksUUID "$format_dev")
    if [[ -z "$luks_uuid" ]]; then
        _err "Could not read the UUID of the new container on $format_dev"
        return 1
    fi
    keyfile="$key_dir/luks-$luks_uuid.key"
    mapper_name="pabs-backup-${luks_uuid%%-*}"

    # Generate a random keyfile and register it as a second key slot
    mkdir -p "$key_dir" && chmod 700 "$key_dir"
    ( umask 077; head -c 64 /dev/urandom > "$keyfile" )
    chmod 400 "$keyfile"
    if ! printf '%s' "$luks_pw" | cryptsetup luksAddKey "$format_dev" "$keyfile" -; then
        _err "Could not add the keyfile to the container"
        return 1
    fi
    _ok "LUKS container created; keyfile at $keyfile (root-only)"

    # mkfs only on a mapper that this call opened.
    if ! cryptsetup open --key-file "$keyfile" "$format_dev" "$mapper_name"; then
        _err "Could not open the new container — no filesystem created"
        return 1
    fi
    if mkfs.ext4 -L "$vol_label" -m 0 "/dev/mapper/$mapper_name"; then
        tune2fs -c 0 -i 0 "/dev/mapper/$mapper_name" >/dev/null 2>&1 || true
        _ok "Formatted encrypted volume as ext4 (label: $vol_label)"
    else
        _warn "mkfs.ext4 on mapper failed"
    fi
    cryptsetup close "$mapper_name" 2>/dev/null || true

    # Persist crypttab so the drive auto-unlocks on boot via the keyfile.
    if ! grep -qiE "^[^#]*[[:space:]]UUID=${luks_uuid}([[:space:]]|$)" "$crypttab" 2>/dev/null; then
        echo "$mapper_name UUID=$luks_uuid $keyfile luks,nofail" >> "$crypttab"
        _ok "Added $crypttab entry (auto-unlock on boot via keyfile)"
    fi
    _info "fstab should reference /dev/mapper/$mapper_name (handled below)."
    # Record the mapper device so the fstab step targets it.
    PABS_LUKS_MAPPER="/dev/mapper/$mapper_name"
    export PABS_LUKS_MAPPER

    echo ""
    _warn "IMPORTANT: keep the LUKS passphrase in your password manager."
    _warn "If $keyfile is lost, the passphrase is the only way back into the drive."
}

_step_usb() {
    [[ -n "$JUMP_STEP" && "$JUMP_STEP" != "usb" ]] && return
    _header "Step 2 of 7 — USB Backup Target"

    # --- Show block devices so the user knows what's connected ---
    _step "Connected block devices"
    echo ""
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,LABEL 2>/dev/null | head -30 | sed 's/^/    /'
    echo ""
    _info "Identify your USB drive above (look for a small removable disk)."
    _info "PABS requires ext4 — it is the only format that supports symlinks,"
    _info "Unix permissions, and filesystem health checks. See docs/usb-health.md."

    # --- Format ---
    _step "Format USB drive"
    _info "If your drive is already formatted as ext4 you can skip this step."
    _info "Formatting will ERASE ALL DATA on the selected partition."
    echo ""
    if _ask_yn "Format a partition as ext4 now?" "n"; then
        _info "Enter the partition to format (e.g. /dev/sde1)."
        _info "Double-check the device name above — this will erase everything on it."
        local format_dev
        format_dev=$(_ask "Partition to format (e.g. /dev/sde1)")

        if [[ -z "$format_dev" ]]; then
            _warn "No device entered — skipping format"
        elif [[ ! -b "$format_dev" ]]; then
            _warn "$format_dev is not a block device — skipping format"
        else
            local current_fstype
            current_fstype=$(blkid -s TYPE -o value "$format_dev" 2>/dev/null || echo "unknown")
            local current_label
            current_label=$(blkid -s LABEL -o value "$format_dev" 2>/dev/null || true)

            echo ""
            _warn "About to format $format_dev (currently: ${current_fstype}${current_label:+, label: $current_label})"
            _warn "ALL DATA ON $format_dev WILL BE PERMANENTLY ERASED."
            echo ""

            if _ask_yn "Are you sure? This cannot be undone" "n"; then
                _info "Unmounting $format_dev if currently mounted..."
                umount "$format_dev" 2>/dev/null || true

                local vol_label="PABS-BACKUP"

                # --- Optional LUKS at-rest encryption -----------------------
                # Wraps the partition in LUKS2 so the USB stick is unreadable
                # if lost or stolen. A keyfile (root-only, 0400) is added so
                # unattended cron backups can unlock the drive without a prompt;
                # a passphrase is also set as a human-usable recovery factor.
                echo ""
                _info "LUKS encryption protects the USB contents if the stick is lost or stolen."
                _info "PABS stores a root-only keyfile so scheduled backups unlock it automatically."
                local use_luks=false
                if _ask_yn "Encrypt this drive with LUKS (at-rest encryption)?" "n"; then
                    if ! command -v cryptsetup &>/dev/null; then
                        _warn "cryptsetup not installed — required for LUKS."
                        if _ask_yn "Install cryptsetup now?" "y"; then
                            apt-get install -y cryptsetup 2>&1 | sed 's/^/    /' \
                                && _ok "cryptsetup installed" \
                                || _warn "cryptsetup install failed — continuing without LUKS"
                        fi
                    fi
                    command -v cryptsetup &>/dev/null && use_luks=true
                fi

                if $use_luks; then
                    local luks_pw luks_pw2
                    luks_pw=$(_ask_secret "LUKS recovery passphrase (also stored as keyfile)")
                    luks_pw2=$(_ask_secret "Confirm passphrase")
                    if [[ -z "$luks_pw" || "$luks_pw" != "$luks_pw2" ]]; then
                        _err "Passphrase empty or mismatched — LUKS setup aborted, drive untouched"
                        return
                    fi

                    _usb_luks_format "$format_dev" "$luks_pw" "$vol_label"                         || _warn "LUKS setup did not finish. Check $format_dev before you use it."
                else
                    _info "Formatting $format_dev as ext4 (label: $vol_label)..."
                    if mkfs.ext4 -L "$vol_label" -m 0 "$format_dev" 2>&1 | sed 's/^/    /'; then
                        _ok "Formatted $format_dev as ext4 (label: $vol_label)"
                        _info "Enabling filesystem features for long-term USB use..."
                        # Disable automatic fsck after N mounts — unnecessary for a backup drive
                        # that PABS already monitors via the health check
                        tune2fs -c 0 -i 0 "$format_dev" >/dev/null 2>&1 \
                            && _ok "Disabled automatic fsck mount-count interval" || true
                    else
                        _warn "mkfs.ext4 failed — check the device name and try again"
                    fi
                fi
            else
                _info "Format cancelled"
            fi
        fi
    else
        _info "Skipping format — make sure the drive is already ext4 before running backups"
    fi

    # --- Mount point ---
    _step "Mount point"
    local current_mount
    current_mount=$(_cfg_get "USB_MOUNT")
    _info "This is the directory where your USB drive will be mounted."
    _info "Default (/mnt/backup-usb) is fine for most setups."

    local mount_point
    mount_point=$(_ask "Mount point path" "${current_mount:-/mnt/backup-usb}")

    if [[ "$mount_point" != "$current_mount" ]]; then
        if _cfg_set "USB_MOUNT" "$mount_point"; then
            _ok "USB_MOUNT set to $mount_point"
        else
            _err "USB_MOUNT was NOT saved. Edit it in $CONFIG by hand."
        fi
    fi

    if [[ ! -d "$mount_point" ]]; then
        _info "Directory $mount_point does not exist yet."
        if _ask_yn "Create $mount_point now?"; then
            mkdir -p "$mount_point"
            _ok "Created $mount_point"
        fi
    fi

    # --- Mount the drive ---
    _step "Mount the USB drive"
    if mountpoint -q "$mount_point" 2>/dev/null; then
        _ok "Drive already mounted at $mount_point"
    else
        _warn "No drive is currently mounted at $mount_point"
        _info "To mount now, enter the partition device (e.g. /dev/sde1)."
        _info "Leave empty to skip — you can mount the drive and re-run this step later."
        local device
        device=$(_ask "Device to mount (empty to skip)")
        if [[ -n "$device" ]]; then
            if [[ -b "$device" ]]; then
                if mount "$device" "$mount_point"; then
                    _ok "Mounted $device at $mount_point"
                else
                    _warn "Mount failed — check the device name and filesystem type"
                fi
            else
                _warn "$device is not a block device — skipping mount"
                _info "Available devices shown in the list above (look for your USB partition)"
            fi
        else
            _info "Skipping mount — remember to mount the USB before running backups"
        fi
    fi

    # --- UUID detection & targeting ---
    _step "UUID targeting (recommended)"
    local current_uuid
    current_uuid=$(_cfg_get "TARGET_UUID")

    if [[ -n "$current_uuid" ]]; then
        _ok "TARGET_UUID already set: $current_uuid"
    else
        local detected_uuid=""
        if mountpoint -q "$mount_point" 2>/dev/null; then
            local dev
            dev=$(findmnt -n -o SOURCE "$mount_point" 2>/dev/null || true)
            [[ -n "$dev" ]] && detected_uuid=$(blkid -s UUID -o value "$dev" 2>/dev/null || true)
        fi

        if [[ -n "$detected_uuid" ]]; then
            _info "UUID protects against accidentally writing to the wrong drive."
            _ok "Detected UUID: $detected_uuid"
            if _ask_yn "Lock backups to this UUID? (strongly recommended)"; then
                if _cfg_set "TARGET_UUID" "$detected_uuid"; then
                    _ok "TARGET_UUID set to $detected_uuid"
                else
                    _err "TARGET_UUID was NOT saved. Edit it in $CONFIG by hand."
                fi
            else
                _warn "No UUID set — PABS will write to any drive mounted at $mount_point"
            fi
        else
            _warn "Cannot detect UUID (drive may not be mounted)."
            _info "You can set TARGET_UUID manually — run 'blkid /dev/sdX1' to find it."
            local manual_uuid
            manual_uuid=$(_ask "UUID (leave empty to skip)")
            if [[ -n "$manual_uuid" ]]; then
                if _cfg_set "TARGET_UUID" "$manual_uuid"; then
                    _ok "TARGET_UUID set to $manual_uuid"
                else
                    _err "TARGET_UUID was NOT saved. Edit it in $CONFIG by hand."
                fi
            else
                _warn "No UUID set — PABS will write to any drive mounted at $mount_point"
            fi
        fi
    fi

    # --- fstab ---
    _step "Auto-mount on boot"

    # When the drive was just LUKS-encrypted, the filesystem lives on the mapper
    # device (unlocked at boot via /etc/crypttab), not the raw partition UUID.
    if [[ -n "${PABS_LUKS_MAPPER:-}" ]]; then
        if grep -q "$PABS_LUKS_MAPPER" /etc/fstab 2>/dev/null; then
            _ok "fstab entry already present for $PABS_LUKS_MAPPER"
        elif grep -qE "^[^#[:space:]]+[[:space:]]+${mount_point}[[:space:]]" /etc/fstab 2>/dev/null; then
            _warn "/etc/fstab already mounts another device at $mount_point."
            _info "Nothing changed. For the new drive, replace that line with:"
            _dim "  $PABS_LUKS_MAPPER  $mount_point  ext4  defaults,nofail  0  0"
        elif _ask_yn "Add fstab entry for the encrypted volume? (recommended)"; then
            echo "$PABS_LUKS_MAPPER  $mount_point  ext4  defaults,nofail  0  0" >> /etc/fstab
            _ok "fstab entry added (encrypted volume $PABS_LUKS_MAPPER)"
            _info "crypttab unlocks the drive at boot; fstab then mounts the mapper device."
            _info "Run 'systemctl daemon-reload && mount -a' to activate without rebooting."
        fi
    else
        local uuid_for_fstab
        uuid_for_fstab=$(_cfg_get "TARGET_UUID")

    if [[ -n "$uuid_for_fstab" ]]; then
        if grep -q "$uuid_for_fstab" /etc/fstab 2>/dev/null; then
            _ok "fstab entry already present — USB will auto-mount on boot"
        else
            _info "Without an fstab entry, you must manually run 'mount $mount_point'"
            _info "before each backup (or the cron job will fail)."
            if _ask_yn "Add fstab entry so the USB auto-mounts on boot? (recommended)"; then
                local dev_for_fs fs_type
                dev_for_fs=$(blkid -U "$uuid_for_fstab" 2>/dev/null || true)
                fs_type=$(blkid -s TYPE -o value "$dev_for_fs" 2>/dev/null || echo "auto")
                echo "UUID=$uuid_for_fstab  $mount_point  $fs_type  defaults,nofail  0  0" >> /etc/fstab
                _ok "fstab entry added (filesystem: $fs_type)"
                _info "Run 'mount -a' to activate without rebooting"
            fi
        fi
    else
        _info "Skipping fstab (no TARGET_UUID set)"
    fi
    fi

    # --- Retention ---
    _step "Backup retention"
    local current_keep
    current_keep=$(_cfg_get "KEEP_BACKUPS")
    _info "How many completed backups to keep on the USB drive."
    _info "Older backups are deleted automatically to free space."

    local keep
    keep=$(_ask "Number of backups to keep" "${current_keep:-4}")
    if [[ "$keep" != "$current_keep" ]]; then
        if _cfg_set_raw "KEEP_BACKUPS" "$keep"; then
            _ok "Will keep $keep backup(s) on USB"
        else
            _err "KEEP_BACKUPS was NOT saved. Edit it in $CONFIG by hand."
        fi
    fi

    # --- Staging directory ---
    _step "Local staging directory"
    _info "PABS assembles each backup here (on the Proxmox host's own disk) before"
    _info "writing to USB in a single fast pass. This avoids USB wear from small writes."
    echo ""

    local current_stage suggestion="/var/tmp/pabs-stage"
    current_stage=$(_cfg_get "LOCAL_STAGE_BASE")

    local root_avail_gb
    root_avail_gb=$(df -BG / --output=avail 2>/dev/null | tail -1 | tr -d 'G ' || echo 0)
    if [[ "$root_avail_gb" =~ ^[0-9]+$ && "$root_avail_gb" -lt 20 ]]; then
        _warn "Root partition only has ${root_avail_gb}GB free — staging there may be tight."
        if command -v zpool &>/dev/null && zpool list &>/dev/null 2>&1; then
            local pool
            pool=$(zpool list -H -o name 2>/dev/null | head -1 || true)
            if [[ -n "$pool" ]]; then
                suggestion="/rpool/data/pabs-stage"
                _info "ZFS detected — suggested path: $suggestion"
            fi
        fi
        if ls /mnt/pve/ &>/dev/null 2>&1; then
            _info "Proxmox storage detected under /mnt/pve/ — that's another option."
        fi
    else
        _info "Root has ${root_avail_gb}GB free — default staging path is fine."
    fi

    _info "This must be a directory path (e.g. /var/tmp/pabs-stage)."
    _info "It needs ~500 MB – 3 GB free space (more if you have large VM agents)."

    local stage_dir
    stage_dir=$(_ask "Staging directory path" "${current_stage:-$suggestion}")
    if [[ "$stage_dir" != "$current_stage" ]]; then
        if _cfg_set "LOCAL_STAGE_BASE" "$stage_dir"; then
            _ok "Staging directory set to $stage_dir"
        else
            _err "LOCAL_STAGE_BASE was NOT saved. Edit it in $CONFIG by hand."
        fi
    fi

    echo ""
    _ok "USB configuration complete"
}
