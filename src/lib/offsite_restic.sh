#!/bin/bash
# =============================================================================
# lib/offsite_restic.sh: offsite engine "restic"
#
# Sourced by offsite.sh. Entry point: offsite_restic_sync(), called by
# offsite_sync() when OFFSITE_ENGINE=restic.
#
# The backup goes into a restic repository at <RCLONE_REMOTE>/restic, reached
# through rclone. restic splits the data into blocks and uploads only blocks
# the repository does not hold yet, so a run uploads what changed since the
# last one. restic always encrypts, with RCLONE_ENCRYPTION_PASSWORD.
#
# Order of a run: build the tree, check the room, upload, check the
# repository, record the snapshot, and only then remove older snapshots. A
# failure before the record leaves the earlier snapshots as they were.
# =============================================================================

# Room that has to stay free on the remote after the upload.
OFFSITE_RESTIC_MARGIN_BYTES=$(( 64 * 1048576 ))

offsite_engine() { echo "${OFFSITE_ENGINE:-archive}"; }

# True when the offsite step needs the staged tree after the USB commit.
offsite_keeps_stage() {
    [[ -n "${RCLONE_REMOTE:-}" && "$(offsite_engine)" == "restic" ]]
}

# Prints why the restic engine cannot run with this config, or nothing.
offsite_restic_problem() {
    if ! command -v restic >/dev/null 2>&1; then
        echo "OFFSITE_ENGINE=restic is set but restic is not installed (apt install restic)"
    elif [[ "${RCLONE_ENCRYPTION_METHOD:-}" == "gpg-key" ]]; then
        echo "OFFSITE_ENGINE=restic cannot use RCLONE_ENCRYPTION_METHOD=gpg-key"
    elif [[ -z "${RCLONE_ENCRYPTION_PASSWORD:-}" ]]; then
        echo "OFFSITE_ENGINE=restic needs RCLONE_ENCRYPTION_PASSWORD, restic always encrypts"
    fi
}

_offsite_restic_root() { echo "${RCLONE_REMOTE%/}/restic"; }

# The passphrase travels in the environment of the restic process, which only
# root can read. It is never an argument.
_restic() {
    RESTIC_PASSWORD="$RCLONE_ENCRYPTION_PASSWORD" \
    RESTIC_CACHE_DIR="$LOCAL_STAGE_BASE/.restic-cache" \
        restic -r "rclone:$(_offsite_restic_root)" \
            -o "rclone.args=serve restic --stdio --b2-hard-delete ${RCLONE_EXTRA_OPTS:-}" \
            "$@"
}

# restic exits with 10 when no repository exists at the location. Any other
# failure, a wrong passphrase included, must not lead to a new repository.
_offsite_restic_ensure_repo() {
    local rc=0
    _restic cat config >/dev/null 2>>"$LOG" || rc=$?
    case $rc in
        0)  return 0 ;;
        10) log "  Offsite: creating the restic repository"
            _restic init -q >/dev/null 2>>"$LOG" ;;
        *)  return 1 ;;
    esac
}

# Free bytes on the remote, or nothing when the remote does not report them.
_offsite_free_bytes() {
    rclone about "${RCLONE_REMOTE%/}" --json 2>/dev/null \
        | sed -n 's/.*"free": *\([0-9][0-9]*\).*/\1/p' | head -1
}

_offsite_restic_repo_bytes() {
    rclone size "$(_offsite_restic_root)" --json 2>/dev/null \
        | sed -n 's/.*"bytes": *\([0-9][0-9]*\).*/\1/p' | head -1
}

# _json_number FIELD: the value of a numeric field in the JSON line on stdin.
_json_number() {
    sed -n "s/.*\"$1\": *\([0-9][0-9]*\).*/\1/p" | head -1
}

# Short ids of the PABS snapshots that carry all of TAGS, oldest first.
_offsite_restic_ids() {
    _restic snapshots --tag "$1" --json 2>>"$LOG" \
        | grep -o '"short_id":"[0-9a-f]*"' | cut -d'"' -f4
}

# -----------------------------------------------------------------------------
# offsite_build_tree TREE
# Turns the staged tree into what goes offsite.
#
# A .tar.zst bundle changes almost completely from run to run, even when the
# data inside it barely changed, so restic would upload all of it again. Each
# one is therefore unpacked, and so are the .tar.zst archives inside it. A
# plain .tar bundle stays as it is.
#
# OFFSITE-MANIFEST.sha256 lists every file of the tree, so a restore can be
# verified without the USB drive.
# -----------------------------------------------------------------------------
offsite_build_tree() {
    local tree="$1" bundle dir inner doc

    while IFS= read -r -d '' bundle; do
        dir="$bundle.unpacked"
        mkdir "$dir" || return 1
        tar -I zstd -xf "$bundle" -C "$dir" 2>>"$LOG" || return 1
        rm -f "$bundle"
        while IFS= read -r -d '' inner; do
            zstd -dq --rm "$inner" 2>>"$LOG" || return 1
        done < <(find "$dir" -type f -name '*.tar.zst' -print0)
    done < <(find "$tree/vm-agents" -mindepth 2 -maxdepth 2 -type f -name '*.tar.zst' -print0 2>/dev/null)

    # These are written to the USB after the staged tree was copied there.
    for doc in proxmox-restore.sh README.txt DISASTER-RECOVERY.md MANIFEST.sha256; do
        [[ ! -f "$FINAL_DIR/$doc" ]] || cp -p "$FINAL_DIR/$doc" "$tree/$doc" || return 1
    done

    (
        cd "$tree" || exit 1
        find . -type f ! -name OFFSITE-MANIFEST.sha256 -print0 \
            | sort -z \
            | xargs -0 -r sha256sum > OFFSITE-MANIFEST.sha256
    )
}

# _offsite_restic_fits NEED_BYTES: true when the remote has room for them, or
# does not report its free space.
_offsite_restic_fits() {
    local free
    free=$(_offsite_free_bytes)
    [[ -n "$free" ]] || return 0
    (( $1 + OFFSITE_RESTIC_MARGIN_BYTES <= free ))
}

# Bytes the upload of TREE would add to the repository, or nothing on failure.
_offsite_restic_need() {
    ( cd "$1" && _restic backup . --dry-run --json 2>>"$LOG" | tail -1 ) \
        | _json_number data_added_packed
}

# Removes the snapshots beyond RCLONE_KEEP_MAX, oldest first, and frees their
# data. The newest complete snapshot always stays.
_offsite_restic_forget() {
    local keep="${RCLONE_KEEP_MAX:-4}"
    [[ $keep -gt 0 ]] || return 0

    local -a all=() drop=()
    mapfile -t all < <(_offsite_restic_ids pabs)
    local newest_complete i
    newest_complete=$(_offsite_restic_ids pabs,complete | tail -1)

    for (( i = 0; i < ${#all[@]} - keep; i++ )); do
        [[ "${all[$i]}" == "$newest_complete" ]] || drop+=("${all[$i]}")
    done
    [[ ${#drop[@]} -gt 0 ]] || return 0

    log "  Offsite: removing ${#drop[@]} older snapshot(s)"
    _restic forget "${drop[@]}" --prune >/dev/null 2>>"$LOG"
}

# Removes the archives the archive engine left on the remote.
_offsite_restic_remove_archives() {
    local name
    while IFS= read -r name; do
        log "  Offsite: removing the old archive $name"
        rclone deletefile "${RCLONE_REMOTE%/}/$name" 2>>"$LOG" \
            || log_warn "Offsite: failed to remove $name"
    done < <(_offsite_list_backups "${RCLONE_REMOTE%/}")
}

# _offsite_restic_make_room TREE NEED_BYTES
# Frees room for an upload that does not fit. Returns 1 when it still does not
# fit. Only OFFSITE_RESET_WHEN_FULL=true, and only for a complete backup,
# removes the offsite copy to get there.
_offsite_restic_make_room() {
    local tree="$1" need="$2"

    _offsite_restic_forget || true
    _restic prune >/dev/null 2>>"$LOG" || true
    ! _offsite_restic_fits "$need" || return 0

    [[ "${OFFSITE_RESET_WHEN_FULL:-false}" == "true" ]] || return 1
    backup_is_complete "$FINAL_DIR" || return 1

    # What the upload adds is the least the new repository will hold. If even
    # that is more than the remote has in total, a reset gains nothing.
    local free repo archives
    free=$(_offsite_free_bytes)
    repo=$(_offsite_restic_repo_bytes)
    archives=$(_offsite_usage_bytes "${RCLONE_REMOTE%/}")
    (( need <= ${free:-0} + ${repo:-0} + ${archives:-0} )) || return 1

    local alert="Offsite: no room for the upload of $DATE. Removing the offsite repository first. There is no offsite copy until that upload succeeds."
    log_warn "$alert"
    dispatch_alert "$alert"
    rclone purge "$(_offsite_restic_root)" 2>>"$LOG" || return 1
    _offsite_restic_remove_archives
    rm -f "$BACKUP_ROOT/.offsite-last-complete"
    rm -rf "$LOCAL_STAGE_BASE/.restic-cache"
    _offsite_restic_ensure_repo || return 1

    need=$(_offsite_restic_need "$tree")
    [[ -n "$need" ]] && _offsite_restic_fits "$need"
}

_offsite_restic_fail() {
    log_err "Offsite: $1"
    dispatch_alert "Offsite upload $DATE FAILED: $1. The USB backup is intact. Review: $LOG"
}

# -----------------------------------------------------------------------------
# offsite_restic_sync: public entry point
# -----------------------------------------------------------------------------
offsite_restic_sync() {
    [[ -n "${RCLONE_REMOTE:-}" ]] || return 0

    local problem
    problem=$(offsite_restic_problem)
    if [[ -n "$problem" ]]; then
        log_err "Offsite: $problem. Upload skipped."
        dispatch_alert "Offsite upload $DATE SKIPPED: $problem. Nothing was sent. The USB backup is intact."
        return 0
    fi

    log "Offsite sync starting"
    log "  Remote   : $RCLONE_REMOTE"
    log "  Engine   : restic"

    local tree="$STAGE_DIR"
    if [[ ! -d "$tree" ]]; then
        _offsite_restic_fail "the staged backup is gone"
        return 0
    fi

    if ! _offsite_restic_ensure_repo; then
        _offsite_restic_fail "cannot open the restic repository at $(_offsite_restic_root)"
        return 0
    fi

    log "  Preparing the offsite tree..."
    if ! offsite_build_tree "$tree"; then
        _offsite_restic_fail "cannot prepare the offsite tree in $LOCAL_STAGE_BASE"
        return 0
    fi

    local need
    need=$(_offsite_restic_need "$tree")
    if [[ -z "$need" ]]; then
        _offsite_restic_fail "cannot work out the size of the upload"
        return 0
    fi
    log "  Upload size: $(( need / 1048576 ))MB"

    if ! _offsite_restic_fits "$need" && ! _offsite_restic_make_room "$tree" "$need"; then
        _offsite_restic_fail "the upload ($(( need / 1048576 ))MB) does not fit on the remote. The earlier offsite copy stays"
        return 0
    fi

    local state=incomplete
    ! backup_is_complete "$FINAL_DIR" || state=complete

    log "  Uploading to the restic repository..."
    if ! ( cd "$tree" && _restic backup . --json --tag pabs --tag "$state" --host "$(hostname)" ) \
            >/dev/null 2>>"$LOG"; then
        _offsite_restic_fail "restic could not upload the backup"
        return 0
    fi

    if ! _restic check >/dev/null 2>>"$LOG"; then
        _offsite_restic_fail "the restic check of the repository found a problem. Nothing was removed"
        return 0
    fi
    log "  ✓ Offsite snapshot verified ($state)"

    if [[ "$state" == complete ]]; then
        printf '%s\n' "$DATE.restic" > "$BACKUP_ROOT/.offsite-last-complete" \
            || log_warn "Offsite: could not record $DATE as the last complete upload"
        _offsite_restic_remove_archives
    fi

    _offsite_restic_forget || log_warn "Offsite: could not remove older snapshots, will retry next run"
}
