#!/bin/bash
# =============================================================================
# lib/preflight.sh — Pre-flight validation checks
#
# All functions here run before any data is staged or written.
# They call die() on hard failures and log_warn() on soft ones.
# =============================================================================

check_root() {
    [[ $EUID -eq 0 ]] || die "Run this script as root."
}

# Commands without which a run cannot be trusted: drive identification, the
# USB transfer, and the integrity manifest. Proxmox-specific tools (qm, pct,
# zpool) are checked per-section instead, so one absent tool degrades one
# section loudly rather than aborting an otherwise usable backup.
PABS_REQUIRED_COMMANDS=(blkid findmnt lsblk mountpoint rsync tar sha256sum flock)

check_dependencies() {
    local -a missing=()
    mapfile -t missing < <(missing_commands "${PABS_REQUIRED_COMMANDS[@]}")

    [[ ${#missing[@]} -eq 0 ]] && return 0
    die "Missing required command(s): ${missing[*]}. PATH=$PATH"
}

# Anyone can create a directory in /var/tmp first, and would then own the parent
# of the staging tree and of the lock file. A link counts by its own owner and by
# that of its target.
check_stage_base_owner() {
    local base="$LOCAL_STAGE_BASE" owner
    [[ -e "$base" || -L "$base" ]] || return 0
    for owner in "$(stat -c %u "$base")" "$(stat -L -c %u "$base" 2>/dev/null)"; do
        [[ "$owner" == "$EUID" ]]             || die "LOCAL_STAGE_BASE $base is not owned by root (owner uid: ${owner:-unknown}). Check who created it, then remove it or set another LOCAL_STAGE_BASE."
    done
}

# Also covers backups written before they were restricted.
restrict_backup_root() {
    chmod 700 "$BACKUP_ROOT" 2>/dev/null         || log_warn "Could not restrict $BACKUP_ROOT to root: other users may read the backups"
}

check_usb_mounted() {
    # UUID validation — ensures we write to the exact partition we expect,
    # not just whatever happens to be mounted at USB_MOUNT.
    if [[ -n "$TARGET_UUID" ]]; then
        # An absent blkid and an absent drive are different failures. Reporting
        # both as "drive not connected" is what made the cron breakage look
        # like a hardware problem for weeks.
        command -v blkid >/dev/null 2>&1 \
            || die "blkid not found in PATH ($PATH) — cannot verify the backup drive UUID."

        local dev_path
        dev_path=$(blkid -U "$TARGET_UUID" 2>/dev/null || true)
        [[ -n "$dev_path" ]] \
            || die "UUID $TARGET_UUID not found. Wrong drive inserted or drive not connected. For a new stick, set TARGET_UUID in config.sh (see: blkid)."
    fi

    mountpoint -q "$USB_MOUNT" \
        || die "Nothing mounted at $USB_MOUNT. Mount the USB first: mount /dev/sdX1 $USB_MOUNT"

    _check_mounted_uuid

    # Write-test catches hardware read-only switches before we attempt a full backup
    if [[ "${DRY_RUN:-false}" != "true" ]]; then
        touch "$USB_MOUNT/.write_test" 2>/dev/null && rm -f "$USB_MOUNT/.write_test" \
            || die "USB at $USB_MOUNT is mounted read-only."
    fi

    # Filesystem capability check — warn on filesystems that cannot store symlinks
    # or Unix permissions. exFAT/FAT32/NTFS will cause the USB rsync transfer to
    # fail. The setup wizard offers to format to ext4; see docs/usb-health.md.
    local usb_dev usb_fstype
    usb_dev=$(findmnt -n -o SOURCE "$USB_MOUNT" 2>/dev/null || true)
    if [[ -n "$usb_dev" ]]; then
        usb_fstype=$(blkid -s TYPE -o value "$usb_dev" 2>/dev/null || true)
        case "${usb_fstype,,}" in
            ext2|ext3|ext4) ;;  # fully supported
            exfat|vfat|fat32|ntfs|ntfs-3g)
                log_warn "USB filesystem is ${usb_fstype} — PABS requires ext4."
                log_warn "  ext4 supports symlinks, Unix permissions, and filesystem health checks."
                log_warn "  Backups WILL FAIL during the USB transfer step on ${usb_fstype}."
                log_warn "  Re-run the setup wizard to format the drive: bash /opt/pabs/setup.sh --step usb"
                ;;
            "")
                log_warn "Could not detect USB filesystem type — proceeding cautiously"
                ;;
            *)
                log_warn "USB filesystem is ${usb_fstype} — ext4 is recommended for full PABS support"
                ;;
        esac
    fi
}

# The target being connected does not mean it is what is mounted. lsblk -s also
# lists what the mounted device sits on, so the UUID of a LUKS container counts
# as well as that of the filesystem inside it.
_check_mounted_uuid() {
    [[ -n "$TARGET_UUID" ]] || return 0

    local source uuids
    source=$(findmnt -n -o SOURCE "$USB_MOUNT" 2>/dev/null | tail -n 1 || true)
    source="${source%%\[*}"
    uuids=$(lsblk -nso UUID "$source" 2>/dev/null | tr -d ' ' || true)

    grep -qixF -- "$TARGET_UUID" <<< "$uuids" \
        || die "The drive at $USB_MOUNT (${source:-unknown device}) is not the TARGET_UUID drive $TARGET_UUID. If you replaced the stick, set TARGET_UUID in config.sh to the output of: blkid -s UUID -o value ${source:-/dev/sdX1}"
}

# Shared helper: estimate the total KB we expect to back up this run.
# Used by both space-check functions to avoid duplicating the path list.
_estimate_backup_kb() {
    local needed_kb=0

    for path in /etc/pve /etc/network /etc/ssh /root/.ssh \
                /etc/crontab /etc/cron.d /var/spool/cron/crontabs \
                /etc/nftables.conf /etc/iptables /usr/local/bin /root/scripts; do
        if [[ -e "$path" ]]; then
            local path_kb
            # du can print nothing on a permission error or a vanished-path race
            # (e.g. live pmxcfs). Default to 0 so the arithmetic never aborts.
            path_kb=$(du -sk "$path" 2>/dev/null | cut -f1)
            [[ "$path_kb" =~ ^[0-9]+$ ]] || path_kb=0
            needed_kb=$(( needed_kb + path_kb ))
        fi
    done

    # VM agent bundles are pulled at runtime and not easily pre-estimated.
    # Add a rough heuristic: 512MB per configured agent to account for HAOS
    # snapshots and large Docker volume exports. The 20% margin in the callers
    # is insufficient for agent-heavy setups, so over-estimate deliberately.
    local agent_count=0
    if [[ -n "${VM_AGENTS[*]:-}" ]]; then
        agent_count=${#VM_AGENTS[@]}
    fi
    needed_kb=$(( needed_kb + agent_count * 524288 ))  # 512MB per agent

    echo "$needed_kb"
}

check_local_stage_space() {
    local needed_kb
    needed_kb=$(_estimate_backup_kb)
    local needed_with_margin=$(( needed_kb * 12 / 10 ))

    # --dry-run does not create the stage, so measure its closest existing parent.
    local stage_dir="$LOCAL_STAGE_BASE"
    while [[ ! -d "$stage_dir" ]]; do
        stage_dir=$(dirname "$stage_dir")
    done

    local available_kb
    available_kb=$(df -k "$stage_dir" | awk 'NR==2{print $4}')

    if [[ $available_kb -lt $needed_with_margin ]]; then
        die "Not enough local staging space. Need ~$(( needed_with_margin / 1024 ))MB, \
have $(( available_kb / 1024 ))MB free. Adjust LOCAL_STAGE_BASE in config.sh."
    fi

    # Warn if staging is on the root device with low headroom
    local stage_dev root_dev
    stage_dev=$(df -k "$stage_dir" | awk 'NR==2{print $1}')
    root_dev=$(df -k / | awk 'NR==2{print $1}')
    local warn_threshold_kb=$(( LOCAL_STAGE_WARN_GB * 1024 * 1024 ))
    if [[ "$stage_dev" == "$root_dev" && $available_kb -lt $warn_threshold_kb ]]; then
        log_warn "Staging is on the root filesystem with only $(( available_kb / 1024 ))MB free." \
                 "Consider pointing LOCAL_STAGE_BASE at a larger volume (see config.sh)."
    fi

    log "Local stage space OK ($(( available_kb / 1024 ))MB available on $stage_dev)"
}

_usb_free_kb() {
    df -k "$USB_MOUNT" | awk 'NR==2{print $4}'
}

# Early warning only. It runs on an estimate, so it must not delete anything.
check_usb_space() {
    local needed_kb available_kb
    needed_kb=$(( $(_estimate_backup_kb) * 12 / 10 ))
    available_kb=$(_usb_free_kb)

    if [[ $available_kb -lt $needed_kb ]]; then
        log_warn "USB may be low on space: ~$(( needed_kb / 1024 ))MB estimated, $(( available_kb / 1024 ))MB free." \
            "The oldest backup is purged after staging if the real size does not fit."
    else
        log "USB space OK ($(( available_kb / 1024 ))MB available)"
    fi
}

# Runs after staging, when the real size is known. If the staged tree does not
# fit, set-aside .bad backups go first, then the oldest backup, but never the
# last restore point and never the newest complete backup.
#
# The purge precedes the commit of the new backup, so there is one restore point
# less until the transfer is done. The space has to exist before it can start.
ensure_usb_space() {
    local needed_kb available_kb
    needed_kb=$(du -sk "$STAGE_DIR" | cut -f1)
    needed_kb=$(( needed_kb * 12 / 10 ))
    available_kb=$(_usb_free_kb)
    [[ $available_kb -lt $needed_kb ]] || return 0

    local protected dir victim=""
    local -a bad=()
    mapfile -t bad < <(list_bad_backups "$BACKUP_ROOT")
    if [[ ${#bad[@]} -gt 0 ]]; then
        for dir in "${bad[@]}"; do
            log_warn "USB low on space. Removing backup that failed verification: $dir"
            rm -rf "$dir"
        done
        sync
        available_kb=$(_usb_free_kb)
        [[ $available_kb -lt $needed_kb ]] || return 0
    fi

    local -a existing=()
    mapfile -t existing < <(list_backup_dirs "$BACKUP_ROOT")
    protected=$(newest_complete_backup "$BACKUP_ROOT")
    if [[ ${#existing[@]} -gt 1 ]]; then
        for dir in "${existing[@]}"; do
            if [[ "$dir" != "$protected" ]]; then
                victim="$dir"
                break
            fi
        done
    fi
    [[ -n "$victim" ]] || die "Insufficient USB space and no backup that may be purged. Free space manually."

    log_warn "USB low on space. Auto-purging oldest backup: $victim"
    dispatch_alert "Low USB space: purging oldest backup (${victim##*/}) to make room. Restore points are reduced by one until this backup commits. If this repeats, lower KEEP_BACKUPS or use a larger drive."
    rm -rf "$victim"
    sync

    available_kb=$(_usb_free_kb)
    if [[ $available_kb -lt $needed_kb ]]; then
        die "Still not enough USB space after purging oldest backup. Free space manually."
    fi
    log "Space recovered. Continuing."
}
