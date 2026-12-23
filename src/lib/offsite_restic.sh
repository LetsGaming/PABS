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
OFFSITE_RESTIC_MARGIN_BYTES="${OFFSITE_RESTIC_MARGIN_BYTES:-$(( 64 * 1048576 ))}"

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
# Fails when restic cannot list them, so that a caller never takes an
# unreadable list for an empty one.
_offsite_restic_ids() {
    local json
    json=$(_restic snapshots --tag "$1" --json 2>>"$LOG") || return 1
    { grep -o '"short_id":"[0-9a-f]*"' <<< "$json" || true; } | cut -d'"' -f4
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
    local tree="$1" bundle doc
    local scratch="$LOCAL_STAGE_BASE/.offsite-unpack-$DATE"

    rm -rf "$scratch"
    mkdir -p "$scratch" || return 1
    _OFFSITE_UNPACK_LEFT=$(_offsite_unpack_budget)
    while IFS= read -r -d '' bundle; do
        _offsite_unpack_bundle "$bundle" "$scratch"
    done < <(find "$tree/vm-agents" -mindepth 2 -maxdepth 2 -type f -name '*.tar.zst' -print0 2>/dev/null)
    rm -rf "$scratch"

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

# Bytes the unpacked bundles of one run may take in the staging area.
_offsite_unpack_budget() {
    local free_kb
    free_kb=$(df -Pk "$LOCAL_STAGE_BASE" 2>/dev/null | awk 'NR==2{print $4}') || free_kb=""
    [[ "$free_kb" =~ ^[0-9]+$ ]] || free_kb=0
    local left_kb=$(( free_kb - ${VM_AGENT_STAGE_MIN_FREE_KB:-524288} ))
    (( left_kb > 0 )) || left_kb=0
    echo $(( left_kb * 1024 ))
}

# Bytes FILE holds once decompressed. Prints nothing when that is more than
# the budget that is left, or when FILE is not valid zstd data. Reads at most
# one byte past the budget.
_offsite_unpacked_size() {
    local size
    size=$(
        set -o pipefail
        zstd -dqc -- "$1" 2>>"$LOG" | head -c "$(( _OFFSITE_UNPACK_LEFT + 1 ))" | wc -c
    ) || return 0
    (( size <= _OFFSITE_UNPACK_LEFT )) || return 0
    echo "$size"
}

# _offsite_tree_fits DIR: true when DIR is within the budget that is left, and
# then _OFFSITE_TREE_BYTES holds its size. The size is the larger of what DIR
# takes on the disk and what its files hold, with every hard link counted. A
# size that cannot be read, or that is too long for shell arithmetic, does
# not fit.
_offsite_tree_fits() {
    local apparent disk
    apparent=$(du -sbl "$1" 2>/dev/null | cut -f1) || return 1
    disk=$(du -sk "$1" 2>/dev/null | cut -f1) || return 1
    [[ "$apparent" =~ ^[0-9]{1,18}$ && "$disk" =~ ^[0-9]{1,15}$ ]] || return 1
    disk=$(( disk * 1024 ))
    _OFFSITE_TREE_BYTES=$(( apparent > disk ? apparent : disk ))
    (( _OFFSITE_TREE_BYTES <= _OFFSITE_UNPACK_LEFT ))
}

# Files and folders the tar stream of a compressed bundle creates, or nothing
# on failure. Every part of every listed path counts, because tar also makes
# the folders above an entry that the stream does not list.
_offsite_entry_count() {
    (
        set -o pipefail
        zstd -dqc -- "$1" 2>>"$LOG" | tar -t 2>>"$LOG" \
            | awk -F/ '{ for (i = 1; i <= NF; i++) if ($i != "" && $i != ".") n++ } END { print n + 0 }'
    ) || true
}

# Inodes that have to stay free in the staging filesystem after an unpack.
OFFSITE_INODE_RESERVE=10000

# True when the staging filesystem has COUNT inodes free on top of the
# reserve. A filesystem without a fixed inode table reports a total of 0 and
# has no such limit.
_offsite_inodes_free() {
    local total="" free=""
    read -r total free < <(df -Pi "$LOCAL_STAGE_BASE" 2>/dev/null | awk 'NR==2{print $2, $4}') || true
    [[ "$total" =~ ^[0-9]+$ && "$free" =~ ^[0-9]+$ ]] || return 0
    (( total > 0 )) || return 0
    (( $1 + OFFSITE_INODE_RESERVE < free ))
}

# _offsite_unpack_bundle BUNDLE SCRATCH
# Replaces BUNDLE by BUNDLE.unpacked. The guest made the bundle, so nothing in
# it is trusted: the work happens in SCRATCH, no more than the budget is
# written, and a bundle that fails stays as the packed file it was. An inner
# archive is written to SCRATCH first and moved in only when nothing sits at
# its place, so a link planted there is never followed.
_offsite_unpack_bundle() {
    local bundle="$1" scratch="$2"
    local work="$scratch/bundle" tmp="$scratch/inner" inner dest size entries

    rm -rf "$work" "$tmp"
    mkdir "$work" || return 0
    # tar reports no error for a stream that was cut off, so the size is
    # measured first and the stream is then unpacked whole.
    # Every entry takes at least one block on the disk, however small it is.
    size=$(_offsite_unpacked_size "$bundle")
    entries=""
    [[ -z "$size" ]] || entries=$(_offsite_entry_count "$bundle")
    if [[ ! "$entries" =~ ^[0-9]{1,12}$ ]] || (( size + entries * 4096 > _OFFSITE_UNPACK_LEFT )) \
            || ! _offsite_inodes_free "$entries" \
            || ! zstd -dqc -- "$bundle" 2>>"$LOG" | tar -xf - -C "$work" 2>>"$LOG"; then
        rm -rf "$work"
        log_warn "Offsite: ${bundle##*/} cannot be unpacked within the staging space, it stays packed"
        return 0
    fi
    # A file with holes is larger to read than the stream that carried it.
    if ! _offsite_tree_fits "$work"; then
        rm -rf "$work"
        log_warn "Offsite: ${bundle##*/} unpacks to more than the staging space allows, it stays packed"
        return 0
    fi
    _OFFSITE_UNPACK_LEFT=$(( _OFFSITE_UNPACK_LEFT - _OFFSITE_TREE_BYTES ))

    while IFS= read -r -d '' inner; do
        dest="${inner%.zst}"
        [[ ! -e "$dest" && ! -L "$dest" ]] || continue
        size=$(_offsite_unpacked_size "$inner")
        [[ -n "$size" ]] || continue
        if zstd -dqc -- "$inner" > "$tmp" 2>>"$LOG" && mv -T "$tmp" "$dest"; then
            rm -f -- "$inner"
            _OFFSITE_UNPACK_LEFT=$(( _OFFSITE_UNPACK_LEFT - size ))
        else
            rm -f "$tmp"
        fi
    done < <(find "$work" -type f -name '*.tar.zst' -print0)

    if mv -T "$work" "$bundle.unpacked"; then
        rm -f -- "$bundle"
    else
        rm -rf "$work"
        log_warn "Offsite: ${bundle##*/} stays packed"
    fi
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

    local -a all=() complete=() drop=()
    local listed newest_complete="" i
    listed=$(_offsite_restic_ids pabs) || return 1
    [[ -z "$listed" ]] || mapfile -t all <<< "$listed"
    listed=$(_offsite_restic_ids pabs,complete) || return 1
    [[ -z "$listed" ]] || mapfile -t complete <<< "$listed"
    [[ ${#complete[@]} -eq 0 ]] || newest_complete="${complete[-1]}"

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

    # The reset removes the only offsite copy, so it happens only when the new
    # backup is known to fit on the emptied remote.
    local full free repo archives
    full=$(_offsite_restic_full_size "$tree")
    [[ -n "$full" ]] || return 1
    free=$(_offsite_free_bytes)
    repo=$(_offsite_restic_repo_bytes)
    archives=$(_offsite_usage_bytes "${RCLONE_REMOTE%/}")
    (( full + OFFSITE_RESTIC_MARGIN_BYTES <= ${free:-0} + ${repo:-0} + ${archives:-0} )) || return 1

    local alert="Offsite: no room for the upload of $DATE. Removing the offsite repository first. There is no offsite copy until that upload succeeds."
    log_warn "$alert"
    dispatch_alert "$alert"
    _OFFSITE_RESTIC_RESET_DONE=true
    rclone purge "$(_offsite_restic_root)" 2>>"$LOG" || return 1
    _offsite_restic_remove_archives
    rm -f "$BACKUP_ROOT/.offsite-last-complete"
    rm -rf "$LOCAL_STAGE_BASE/.restic-cache"
    _offsite_restic_ensure_repo || return 1

    need=$(_offsite_restic_need "$tree")
    [[ -n "$need" ]] && _offsite_restic_fits "$need"
}

# Bytes TREE takes in an empty repository, or nothing on failure. Measured with
# a dry run against an empty repository in the staging area.
_offsite_restic_full_size() {
    local probe="$LOCAL_STAGE_BASE/.restic-probe-$DATE" size=""
    rm -rf "$probe"
    if RESTIC_PASSWORD="$RCLONE_ENCRYPTION_PASSWORD" restic -r "$probe" init -q >/dev/null 2>>"$LOG"; then
        size=$(
            cd "$1" && RESTIC_PASSWORD="$RCLONE_ENCRYPTION_PASSWORD" \
                restic -r "$probe" --no-cache backup . --dry-run --json 2>>"$LOG" | tail -1 \
                | _json_number data_added_packed
        )
    fi
    rm -rf "$probe"
    [[ -z "$size" ]] || echo "$size"
}

_OFFSITE_RESTIC_RESET_DONE=false

_offsite_restic_fail() {
    local state="The earlier offsite copy is unchanged. The USB backup is intact."
    [[ "$_OFFSITE_RESTIC_RESET_DONE" != "true" ]] \
        || state="The offsite copy was removed before this upload, so there is NO offsite copy now. The USB backup is intact."
    log_err "Offsite: $1"
    dispatch_alert "Offsite upload $DATE FAILED: $1. $state Review: $LOG"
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
        _offsite_restic_fail "the upload ($(( need / 1048576 ))MB) does not fit on the remote"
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

    # The check reads the structure of the repository, and reads back a share
    # of the stored data to compare it with its checksums.
    local -a check_args=(check)
    local percent="${OFFSITE_CHECK_DATA_PERCENT:-2}"
    [[ $percent -le 0 ]] || check_args+=(--read-data-subset "${percent}%")
    if ! _restic "${check_args[@]}" >/dev/null 2>>"$LOG"; then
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

# -----------------------------------------------------------------------------
# offsite_restic_verify: public entry point of backup.sh --verify-offsite
# Restores the newest complete snapshot into the staging area, compares every
# file with OFFSITE-MANIFEST.sha256 and removes the restored tree. A success
# is recorded in $BACKUP_ROOT/.offsite-last-restore-check.
# -----------------------------------------------------------------------------
offsite_restic_verify() {
    if ! offsite_keeps_stage; then
        log_err "--verify-offsite needs OFFSITE_ENGINE=restic and RCLONE_REMOTE"
        return 1
    fi

    local target="$LOCAL_STAGE_BASE/.offsite-verify-$DATE"
    local problem ids id="" files=0
    problem=$(offsite_restic_problem)

    if [[ -z "$problem" ]]; then
        if ids=$(_offsite_restic_ids pabs,complete); then
            id=$(tail -1 <<< "$ids")
            [[ -n "$id" ]] || problem="the repository holds no complete snapshot"
        else
            problem="cannot list the snapshots at $(_offsite_restic_root)"
        fi
    fi

    if [[ -z "$problem" ]]; then
        log "Offsite restore check: restoring snapshot $id..."
        rm -rf "$target"
        if ! _restic restore "$id" --target "$target" >/dev/null 2>>"$LOG"; then
            problem="restic could not restore snapshot $id"
        elif [[ ! -s "$target/OFFSITE-MANIFEST.sha256" ]]; then
            problem="snapshot $id holds no checksum list"
        elif ! ( cd "$target" && sha256sum --quiet --check OFFSITE-MANIFEST.sha256 ) >/dev/null 2>>"$LOG"; then
            problem="snapshot $id does not match its checksum list"
        else
            files=$(wc -l < "$target/OFFSITE-MANIFEST.sha256")
        fi
    fi
    rm -rf "$target"

    if [[ -n "$problem" ]]; then
        log_err "Offsite restore check FAILED: $problem"
        dispatch_alert "OFFSITE RESTORE CHECK FAILED: $problem. The offsite copy may not be usable. Review: $LOG"
        return 1
    fi

    printf '%s %s\n' "$DATE" "$id" > "$BACKUP_ROOT/.offsite-last-restore-check" \
        || log_warn "Offsite: could not record the restore check"
    log "  ✓ Offsite restore check passed: snapshot $id, $files file(s) match their checksums"
}
