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
