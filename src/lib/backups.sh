#!/bin/bash
# =============================================================================
# lib/backups.sh: read-only queries on the backups under BACKUP_ROOT
#
# Needs only the VM_AGENTS array from config.sh, so backup.sh and pabs-status.sh can both source it.
# =============================================================================

# True while another process holds the lock on FILE. The file itself stays
# behind after every run, so its presence says nothing.
lock_is_held() {
    [[ -e "$1" ]] || return 1
    ! ( exec 8<"$1" && flock -n 8 ) 2>/dev/null
}

# Date-named directories under ROOT with the given suffix, oldest first.
_list_dated_dirs() {
    local root="$1" suffix="$2"
    local d='[0-9][0-9]'

    [[ -d "$root" ]] || return 0
    find "$root" -mindepth 1 -maxdepth 1 -type d \
        -name "$d$d-$d-${d}_$d-$d-$d$suffix" | sort
}

# Prints every committed backup directory under ROOT, oldest first. Only
# date-named directories count: rotation and purge delete what this returns.
list_backup_dirs() { _list_dated_dirs "$1" ""; }

# A backup is complete when its run recorded no failure (INCOMPLETE marker) and
# it holds data for every agent configured now.
backup_is_complete() {
    local dir="$1" entry label

    [[ ! -e "$dir/INCOMPLETE" ]] || return 1
    for entry in ${VM_AGENTS[@]+"${VM_AGENTS[@]}"}; do
        read -r label _ <<< "$entry"
        [[ -n "$label" ]] || continue
        [[ -n "$(ls -A "$dir/vm-agents/$label" 2>/dev/null)" ]] || return 1
    done
}

# Prints the newest complete backup under ROOT, or nothing.
newest_complete_backup() {
    local dir newest=""
    while IFS= read -r dir; do
        if backup_is_complete "$dir"; then
            newest="$dir"
        fi
    done < <(list_backup_dirs "$1")
    if [[ -n "$newest" ]]; then
        printf '%s\n' "$newest"
    fi
}

# Prints the USB transfers that never reached the final rename.
list_interrupted_transfers() { _list_dated_dirs "$1" ".tmp"; }

# Prints the backups set aside after they failed verification on the USB.
list_bad_backups() { _list_dated_dirs "$1" ".bad"; }

# Whole days since the time in a backup name (YYYY-MM-DD_HH-MM-SS, with or
# without a suffix). Prints nothing for a name that holds no such time.
backup_age_days() {
    local name="${1##*/}" epoch
    epoch=$(date -d "${name:0:10} ${name:11:2}:${name:14:2}:${name:17:2}" +%s 2>/dev/null) || return 0
    local seconds=$(( $(date +%s) - epoch ))
    # Bash division rounds toward zero, which would turn a date up to a day
    # ahead into age 0.
    if (( seconds < 0 )); then echo -1; else echo $(( seconds / 86400 )); fi
}

# stale_backup_problems MAX_DAYS
# Prints one line for each reason why no recent complete backup exists, on the
# USB drive and, with a remote configured, offsite.
stale_backup_problems() {
    local max="$1" newest age name

    if ! mountpoint -q "$USB_MOUNT" 2>/dev/null; then
        echo "The backup drive is not mounted at $USB_MOUNT"
        return 0
    fi

    newest=$(newest_complete_backup "$BACKUP_ROOT")
    if [[ -z "$newest" ]]; then
        echo "No complete backup exists in $BACKUP_ROOT"
    else
        age=$(backup_age_days "$newest")
        if [[ -z "$age" || $age -lt 0 ]]; then
            echo "The date of the newest complete backup (${newest##*/}) cannot be trusted"
        elif [[ $age -gt $max ]]; then
            echo "The newest complete backup (${newest##*/}) is $age days old, the limit is $max"
        fi
    fi

    [[ -n "${RCLONE_REMOTE:-}" ]] || return 0
    if [[ ! -s "$BACKUP_ROOT/.offsite-last-complete" ]]; then
        echo "No complete offsite copy is recorded for $RCLONE_REMOTE"
        return 0
    fi
    name=$(< "$BACKUP_ROOT/.offsite-last-complete")
    age=$(backup_age_days "$name")
    if [[ -z "$age" || $age -lt 0 ]]; then
        echo "The date of the newest complete offsite copy (${name:0:60}) cannot be trusted"
    elif [[ $age -gt $max ]]; then
        echo "The newest complete offsite copy ($name) is $age days old, the limit is $max"
    fi
}
