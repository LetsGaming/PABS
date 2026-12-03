#!/bin/bash
# =============================================================================
# lib/backups.sh: read-only queries on the backups under BACKUP_ROOT
#
# Depends on nothing, so backup.sh and pabs-status.sh can both source it.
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

# Prints the USB transfers that never reached the final rename.
list_interrupted_transfers() { _list_dated_dirs "$1" ".tmp"; }
