#!/bin/bash
# =============================================================================
# lib/offsite.sh — Offsite sync: archive, encryption, upload, retention pruning
#
# Sourced by backup.sh after core.sh and config.sh.
# Entry point: offsite_sync() — called once per backup run after USB commit.
# Non-fatal: a remote failure never aborts a backup that is already on USB.
#
# Each backup is uploaded as a single compressed archive:
#   <DATE>.tar.zst        (plain)
#   <DATE>.tar.zst.gpg    (GPG-encrypted when RCLONE_ENCRYPTION_PASSWORD is set)
#
# This avoids rclone syncing a directory tree full of tiny files, eliminates
# symlink/permission issues on cloud targets, and makes encryption trivial —
# one file in, one file out.
# =============================================================================

# shellcheck source=src/lib/offsite_restic.sh
source "${BASH_SOURCE[0]%/*}/offsite_restic.sh"

# ---------------------------------------------------------------------------
# offsite_encryption_mode
# Prints none, symmetric or gpg-key: what offsite_sync does with this config.
# ---------------------------------------------------------------------------
offsite_encryption_mode() {
    if [[ "${RCLONE_ENCRYPTION_METHOD:-}" == "gpg-key" && -n "${RCLONE_ENCRYPTION_RECIPIENT:-}" ]]; then
        echo "gpg-key"
    elif [[ -n "${RCLONE_ENCRYPTION_PASSWORD:-}" ]]; then
        echo "symmetric"
    else
        echo "none"
    fi
}

# ---------------------------------------------------------------------------
# offsite_encryption_problem
# Prints why the configured encryption cannot happen, or nothing. offsite_sync
# then uploads nothing: it never falls back to sending the plain archive.
# ---------------------------------------------------------------------------
offsite_encryption_problem() {
    if [[ "$(offsite_encryption_mode)" != "none" ]]; then
        command -v gpg >/dev/null 2>&1 || echo "encryption is configured but gpg is not installed (apt install gnupg)"
    elif [[ -n "${RCLONE_ENCRYPTION_METHOD:-}" ]]; then
        echo "RCLONE_ENCRYPTION_METHOD=$RCLONE_ENCRYPTION_METHOD is set but there is no passphrase or recipient"
    fi
}

# ---------------------------------------------------------------------------
# _offsite_list_backups REMOTE_ROOT
# Lists PABS archive filenames on the remote, sorted oldest-first.
# Matches <DATE>.tar.zst and <DATE>.tar.zst.gpg
# ---------------------------------------------------------------------------
_offsite_list_backups() {
    local remote_root="$1"
    rclone lsf "$remote_root" \
        --files-only \
        2>/dev/null \
        | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\.tar\.zst(\.gpg)?$' \
        | sort
}

# ---------------------------------------------------------------------------
# _offsite_usage_bytes REMOTE_ROOT → total bytes used by PABS on the remote
# ---------------------------------------------------------------------------
_offsite_usage_bytes() {
    { _offsite_file_sizes "$1" || true; } \
        | awk '$1 ~ /^[0-9]+$/ { total += $1 } END { printf "%.0f\n", total }'
}

# ---------------------------------------------------------------------------
# _offsite_usage_gb REMOTE_ROOT → human-readable GB (2 dp)
# ---------------------------------------------------------------------------
_offsite_usage_gb() {
    local bytes
    bytes=$(_offsite_usage_bytes "$1")
    _bytes_to_gb "$bytes"
}

_bytes_to_gb() {
    awk -v bytes="$1" 'BEGIN { printf "%.2f\n", bytes / 1073741824 }'
}

# ---------------------------------------------------------------------------
# _offsite_file_sizes REMOTE_ROOT
# Prints "<size_bytes> <filename>" for every PABS archive, oldest-first.
# Used so storage-cap pruning works from real per-file sizes instead of a
# fixed guess. Falls back gracefully (size 0) if rclone can't report a size.
# ---------------------------------------------------------------------------
_offsite_file_sizes() {
    local remote_root="$1"
    # rclone lsf --format "sp" → "<size>;<path>" per line
    rclone lsf "$remote_root" --files-only --format "sp" --separator ";" 2>/dev/null \
        | grep -E ';[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\.tar\.zst(\.gpg)?$' \
        | awk -F';' '{ size=$1; sub(/^[^;]*;/,""); print size" "$0 }' \
        | sort -k2
}

# ---------------------------------------------------------------------------
# _offsite_prune REMOTE_ROOT [NEW_UPLOAD]
# NEW_UPLOAD and the archive named in $BACKUP_ROOT/.offsite-last-complete are
# never pruned, even when that leaves the remote above a limit.
# ---------------------------------------------------------------------------
_offsite_prune() {
    local remote_root="$1"
    local keep_min="${RCLONE_KEEP_MIN:-1}"
    local keep_max="${RCLONE_KEEP_MAX:-4}"
    local max_gb="${RCLONE_MAX_STORAGE_GB:-0}"

    local -a remote_backups=()
    mapfile -t remote_backups < <(_offsite_list_backups "$remote_root")
    local count="${#remote_backups[@]}"
    [[ $count -eq 0 ]] && return 0

    log "  Offsite: $count archive(s) on remote"

    local -a to_delete=()

    # Local membership test — replaces the previous broken construct that wrapped
    # each element in literal quotes (so grep -qxF never matched, allowing the
    # same file to be marked twice). Returns 0 if $1 is already in to_delete.
    _already_marked() {
        local needle="$1" d
        for d in ${to_delete[@]+"${to_delete[@]}"}; do
            [[ "$d" == "$needle" ]] && return 0
        done
        return 1
    }

    local new_upload="${2:-}" last_complete=""
    if [[ -f "$BACKUP_ROOT/.offsite-last-complete" ]]; then
        last_complete=$(< "$BACKUP_ROOT/.offsite-last-complete")
    fi

    _is_protected() {
        [[ "$1" == "$new_upload" || "$1" == "$last_complete" ]]
    }

    # --- Count-based pruning: mark the oldest (count - keep_max) ---
    if [[ $keep_max -gt 0 && $count -gt $keep_max ]]; then
        local excess=$(( count - keep_max ))
        log "  Offsite: count $count > RCLONE_KEEP_MAX $keep_max — marking $excess for pruning"
        local name
        for name in "${remote_backups[@]}"; do
            [[ $excess -gt 0 ]] || break
            _is_protected "$name" && continue
            to_delete+=("$name")
            excess=$(( excess - 1 ))
        done
    fi

    # --- Storage-cap pruning: use REAL per-file sizes, oldest-first ---
    local -A size_of=()
    local used_bytes=0 cap_bytes=0
    if [[ $max_gb -gt 0 ]]; then
        local line fsize
        while IFS= read -r line; do
            fsize="${line%% *}"
            [[ "$fsize" =~ ^[0-9]+$ ]] || fsize=0
            size_of["${line#* }"]=$fsize
            used_bytes=$(( used_bytes + fsize ))
        done < <(_offsite_file_sizes "$remote_root")

        cap_bytes=$(( 10#$max_gb * 1073741824 ))
        log "  Offsite: remote usage $(_bytes_to_gb "$used_bytes")GB / ${max_gb}GB cap"

        # What the count rule marked is already on its way out.
        local projected=$used_bytes fname
        for fname in ${to_delete[@]+"${to_delete[@]}"}; do
            projected=$(( projected - ${size_of[$fname]:-0} ))
        done

        if [[ $projected -gt $cap_bytes ]]; then
            log "  Offsite: storage cap exceeded, marking oldest for pruning"
            for fname in "${remote_backups[@]}"; do
                [[ $projected -gt $cap_bytes ]] || break
                if ! _already_marked "$fname" && ! _is_protected "$fname"; then
                    to_delete+=("$fname")
                    projected=$(( projected - ${size_of[$fname]:-0} ))
                fi
            done
        fi
    fi

    # --- KEEP_MIN rescue: never drop below keep_min survivors ---
    # Rescue the NEWEST marked entries first (to_delete is oldest-first, so pop
    # from the end), guaranteeing the oldest backups are the ones actually pruned.
    local survivors=$(( count - ${#to_delete[@]} ))
    while [[ $survivors -lt $keep_min && ${#to_delete[@]} -gt 0 ]]; do
        log "  Offsite: rescued ${to_delete[-1]} from pruning (RCLONE_KEEP_MIN=$keep_min)"
        unset 'to_delete[-1]'
        to_delete=("${to_delete[@]}")
        survivors=$(( survivors + 1 ))
    done

    if [[ $cap_bytes -gt 0 ]]; then
        local kept_bytes=$used_bytes marked
        for marked in ${to_delete[@]+"${to_delete[@]}"}; do
            kept_bytes=$(( kept_bytes - ${size_of[$marked]:-0} ))
        done
        if [[ $kept_bytes -gt $cap_bytes ]]; then
            local over
            over="Offsite usage stays at $(_bytes_to_gb "$kept_bytes")GB, above RCLONE_MAX_STORAGE_GB=$max_gb. The newest upload, the last complete one and RCLONE_KEEP_MIN archives are never pruned. Raise the cap or reduce the backup size."
            log_warn "$over"
            dispatch_alert "$over"
        fi
    fi

    if [[ ${#to_delete[@]} -eq 0 ]]; then
        log "  Offsite: nothing to prune"
        return 0
    fi

    for f in "${to_delete[@]}"; do
        log "  Offsite: pruning $f"
        if rclone deletefile "${remote_root}/${f}" 2>>"$LOG"; then
            log "  Offsite:   ✓ removed $f"
        else
            log_warn "Offsite: failed to remove $f — will retry next run"
        fi
    done
}

# ---------------------------------------------------------------------------
# _offsite_make_room REMOTE_ROOT NEW_BYTES
# Pruning follows a successful upload, so a remote with no room left for the new
# archive would refuse every later run. Frees room first and keeps the last
# complete archive, or the newest one while none is recorded. With
# RCLONE_REPLACE_WHEN_FULL=true that one goes too if nothing else makes room.
# ---------------------------------------------------------------------------
_offsite_make_room() {
    local remote_root="$1" new_bytes="$2"
    local max_gb="${RCLONE_MAX_STORAGE_GB:-0}"
    local keep_min="${RCLONE_KEEP_MIN:-1}"
    [[ $max_gb -gt 0 ]] || return 0

    local -a names=() sizes=()
    local line used=0
    while IFS= read -r line; do
        sizes+=("${line%% *}")
        names+=("${line#* }")
        used=$(( used + ${line%% *} ))
    done < <(_offsite_file_sizes "$remote_root")

    local count=${#names[@]}
    [[ $count -gt 0 ]] || return 0
    local cap=$(( 10#$max_gb * 1073741824 ))
    (( used + new_bytes > cap )) || return 0

    local keeper="${names[$(( count - 1 ))]}"
    if [[ -f "$BACKUP_ROOT/.offsite-last-complete" ]]; then
        keeper=$(< "$BACKUP_ROOT/.offsite-last-complete")
    fi

    local i survivors=$count
    for (( i = 0; i < count; i++ )); do
        (( used + new_bytes > cap && survivors > keep_min )) || break
        [[ "${names[$i]}" != "$keeper" ]] || continue
        log "  Offsite: removing ${names[$i]} to make room for the upload"
        if rclone deletefile "${remote_root}/${names[$i]}" 2>>"$LOG"; then
            used=$(( used - sizes[i] ))
            survivors=$(( survivors - 1 ))
        else
            log_warn "Offsite: failed to remove ${names[$i]}"
        fi
    done

    # Only a complete backup may take the place of the kept archive, and only
    # when the new archive fits under the cap on its own.
    [[ "${RCLONE_REPLACE_WHEN_FULL:-false}" == "true" ]] || return 0
    (( used + new_bytes > cap && new_bytes <= cap )) || return 0
    backup_is_complete "$FINAL_DIR" || return 0

    local alert="Offsite: no room for two archives. Removing $keeper before the upload of $DATE. There is no complete offsite copy until that upload succeeds."
    log_warn "$alert"
    dispatch_alert "$alert"
    if rclone deletefile "${remote_root}/${keeper}" 2>>"$LOG"; then
        rm -f "$BACKUP_ROOT/.offsite-last-complete"
    else
        log_warn "Offsite: failed to remove $keeper"
    fi
}

# ---------------------------------------------------------------------------
# _offsite_write_archive MODE FILE
# Writes the archive on stdin to FILE, encrypted as MODE says.
# ---------------------------------------------------------------------------
_offsite_write_archive() {
    case "$1" in
        gpg-key)
            # --trust-model always: no interactive trust prompt. The recipient
            # public key has to be in root's keyring (gpg --import).
            gpg --batch --yes \
                --trust-model always \
                --recipient "$RCLONE_ENCRYPTION_RECIPIENT" \
                --cipher-algo AES256 \
                --encrypt \
                --output "$2"
            ;;
        symmetric)
            # stdin carries the archive. echo, because the bytes gpg reads must
            # stay the same for archives and passphrases that already exist.
            gpg --batch --yes \
                --passphrase-fd 3 \
                --symmetric \
                --cipher-algo AES256 \
                --output "$2" \
                3< <(echo "$RCLONE_ENCRYPTION_PASSWORD")
            ;;
        *)
            cat > "$2"
            ;;
    esac
}

# ---------------------------------------------------------------------------
# offsite_sync — public entry point
# ---------------------------------------------------------------------------
offsite_sync() {
    [[ -z "${RCLONE_REMOTE:-}" ]] && return 0

    if [[ "$(offsite_engine)" == "restic" ]]; then
        offsite_restic_sync
        return 0
    fi

    if ! command -v rclone &>/dev/null; then
        log_warn "RCLONE_REMOTE is set but rclone is not installed — skipping offsite sync"
        log_warn "  Install with: apt install rclone"
        return 0
    fi

    # Encryption method:
    #   symmetric (default) — AES-256 with RCLONE_ENCRYPTION_PASSWORD. Simple,
    #                         but the passphrase must exist to both encrypt and
    #                         decrypt, so it lives on (or near) the backed-up host.
    #   gpg-key             — asymmetric: encrypt to RCLONE_ENCRYPTION_RECIPIENT's
    #                         public key. The private key needed to DECRYPT never
    #                         touches this host, which is the stronger model for
    #                         the "host is compromised / USB is lost" threat.
    local enc_method
    enc_method=$(offsite_encryption_mode)

    local problem
    problem=$(offsite_encryption_problem)
    if [[ -n "$problem" ]]; then
        log_err "Offsite: $problem. Upload skipped, nothing is sent unencrypted."
        dispatch_alert "Offsite upload $DATE SKIPPED: $problem. Nothing was sent. The USB backup is intact."
        return 0
    fi

    log "Offsite sync starting"
    log "  Remote   : $RCLONE_REMOTE"
    log "  Encryption: $enc_method"

    # --- Build archive on the staging filesystem (audit SEC-02) -------------
    # NOT /tmp: on many Proxmox installs /tmp is tmpfs (RAM-backed), so an
    # agent-heavy archive could eat gigabytes of RAM or fail outright.
    # LOCAL_STAGE_BASE is already sized to hold a full backup; OFFSITE_TMP_DIR
    # overrides it for setups that want a different scratch disk.
    local offsite_tmp_root="${OFFSITE_TMP_DIR:-$LOCAL_STAGE_BASE}"
    mkdir -p "$offsite_tmp_root"

    # Clear leftovers from a previously interrupted run. Safe: the lock in
    # core.sh guarantees no concurrent PABS run owns these files.
    find "$offsite_tmp_root" -maxdepth 1 -type f -name 'pabs-offsite-*.tar.zst*' -delete 2>/dev/null || true

    local upload_name="${DATE}.tar.zst"
    [[ "$enc_method" == "none" ]] || upload_name+=".gpg"
    local upload_file="${offsite_tmp_root}/pabs-offsite-${upload_name}"

    # The archive is at most about as large as the backup itself, as most of a
    # backup is compressed already.
    local size_kb free_kb needed_kb
    size_kb=$(du -sk "$FINAL_DIR" 2>/dev/null | cut -f1) || size_kb=""
    free_kb=$(df -Pk "$offsite_tmp_root" 2>/dev/null | awk 'NR==2{print $4}') || free_kb=""
    [[ "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
    [[ "$free_kb" =~ ^[0-9]+$ ]] || free_kb=0
    needed_kb=$(( size_kb + size_kb / 100 + 1024 ))
    if (( free_kb < needed_kb )); then
        local space="not enough space in $offsite_tmp_root for the archive ($(( needed_kb / 1024 ))MB needed, $(( free_kb / 1024 ))MB free)"
        log_err "Offsite: $space. Upload skipped."
        dispatch_alert "Offsite upload $DATE SKIPPED: $space. The USB backup is intact."
        return 0
    fi

    # One stream into one file: a plain copy of the archive never lies on disk
    # next to the encrypted one.
    log "  Writing the archive..."
    if ! (
        set -o pipefail
        tar -C "$(dirname "$FINAL_DIR")" -cf - "$(basename "$FINAL_DIR")" \
            | zstd -3 -T0 -q -c \
            | _offsite_write_archive "$enc_method" "$upload_file"
    ) 2>>"$LOG"; then
        log_err "Offsite: failed to create the archive, skipping upload"
        rm -f "$upload_file"
        return 0
    fi

    local size_mb
    size_mb=$(du -sm "$upload_file" 2>/dev/null | cut -f1)
    log "  Archive ready: ${size_mb}MB"

    # --- Upload single file via rclone --------------------------------------
    local dest="${RCLONE_REMOTE%/}/${upload_name}"
    # shellcheck disable=SC2206  # intentional: split RCLONE_EXTRA_OPTS into separate flags
    local -a extra_opts=($RCLONE_EXTRA_OPTS)

    _offsite_make_room "${RCLONE_REMOTE%/}" "$(( $(wc -c < "$upload_file") ))"

    log "  Uploading ${upload_name} to ${RCLONE_REMOTE}..."
    if rclone copyto "$upload_file" "$dest" \
            "${extra_opts[@]}" \
            --log-file="$LOG" \
            --log-level INFO \
            2>>"$LOG"; then
        log "  ✓ Offsite upload complete (${size_mb}MB)"
    else
        log_err "Offsite sync to $RCLONE_REMOTE failed — USB backup is intact"
        dispatch_alert "WARNING — offsite sync $DATE FAILED to $RCLONE_REMOTE. USB backup intact. Review: $LOG"
        rm -f "$upload_file"
        return 0
    fi

    rm -f "$upload_file"

    if backup_is_complete "$FINAL_DIR"; then
        printf '%s\n' "$upload_name" > "$BACKUP_ROOT/.offsite-last-complete" \
            || log_warn "Offsite: could not record $upload_name as the last complete upload"
    elif [[ ! -f "$BACKUP_ROOT/.offsite-last-complete" ]]; then
        # Nothing is recorded as complete, so the newest earlier archive stands
        # in for it, in this run and in later ones.
        local previous
        previous=$(_offsite_list_backups "${RCLONE_REMOTE%/}" | grep -vxF "$upload_name" | tail -1) || true
        if [[ -n "$previous" ]]; then
            printf '%s\n' "$previous" > "$BACKUP_ROOT/.offsite-last-complete" \
                || log_warn "Offsite: could not record $previous as the archive to keep"
        fi
    fi

    _offsite_prune "${RCLONE_REMOTE%/}" "$upload_name"
}