#!/bin/bash
# =============================================================================
# pabs-status.sh — PABS pre-flight status check
#
# Checks the current state of PABS without running a backup:
#   - USB mounted and space available
#   - USB drive health: kernel I/O errors, ro-remount, filesystem errors, SMART
#   - Most recent backup: date, size, manifest integrity
#   - All configured VM agents: SSH reachable
#   - Offsite remote reachable (if configured)
#   - Local stage disk space
#
# Usage:
#   ./pabs-status.sh
#   ./pabs-status.sh --alert-if-stale   : only checks that a recent complete
#                                         backup exists, and alerts if not
#
# Exit codes: 0 = OK, 1 = error, 2 = warning
# =============================================================================

set -euo pipefail

PABS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Health checks lean on smartctl, zpool, nvme and dumpe2fs, all under /usr/sbin.
# shellcheck source=src/lib/env.sh
source "$PABS_DIR/src/lib/env.sh"
normalize_path

JSON_MODE=false
STALE_MODE=false
for arg in "$@"; do
    case "$arg" in
        --json) JSON_MODE=true ;;
        --alert-if-stale) STALE_MODE=true ;;
        --help|-h)
            echo "Usage: $0 [--json | --alert-if-stale]"
            echo "  Checks PABS health without running a backup."
            echo "  --alert-if-stale  Check only that a complete backup newer than"
            echo "          BACKUP_MAX_AGE_DAYS exists (USB, and offsite if configured)."
            echo "          Sends an alert and exits 1 if not. Meant for a daily cron job."
            echo "  --json  Emit machine-readable output (one JSON object per check,"
            echo "          plus a final summary object). Suitable for monitoring."
            echo "  Exit: 0=OK  1=error  2=warning"
            exit 0 ;;
        *) echo "Unknown argument: $arg"; exit 1 ;;
    esac
done

source "$PABS_DIR/config.sh"
source "$PABS_DIR/src/lib/backups.sh"
source "$PABS_DIR/src/lib/ssh.sh"
source "$PABS_DIR/src/lib/offsite.sh"
source "$PABS_DIR/src/lib/usb_health.sh"
source "$PABS_DIR/src/lib/host_health.sh"

if [[ "$STALE_MODE" == "true" ]]; then
    mapfile -t stale_problems < <(stale_backup_problems "${BACKUP_MAX_AGE_DAYS:-8}")
    if [[ ${#stale_problems[@]} -eq 0 ]]; then
        echo "A recent complete backup exists."
        exit 0
    fi
    printf '%s\n' "${stale_problems[@]}"
    SCRIPT_VERSION="$PABS_VERSION"
    WARNINGS=0; ERRORS=0
    source "$PABS_DIR/src/lib/core.sh"
    trap - ERR EXIT INT TERM
    stale_text=$(printf '%s. ' "${stale_problems[@]}")
    dispatch_alert "NO RECENT BACKUP: ${stale_text% }"
    exit 1
fi

PASS="✓"; FAIL="✗"; WARN="⚠"
OVERALL=0  # 0=OK, 1=error, 2=warning

# Structured records collected for --json output: "status<TAB>message" per line.
# The human-readable echo still happens unless --json suppresses it.
_RECORDS=()
_record() {
    local status="$1"; shift
    _RECORDS+=("${status}"$'\t'"$*")
}
# In JSON mode, human prose lines (echoed section headers etc.) go to stderr so
# stdout stays a clean JSON stream that a collector can parse.
_say() { if [[ "$JSON_MODE" == "true" ]]; then echo "$@" >&2; else echo "$@"; fi; }

_note() { _say "     $*"; _record info "$*"; }
_ok()   { _say "  $PASS  $*"; _record ok   "$*"; }
_warn() { _say "  $WARN  $*"; _record warn "$*"; [[ $OVERALL -ne 0 ]] || OVERALL=2; }
_fail() { _say "  $FAIL  $*"; _record fail "$*"; OVERALL=1; }

_say ""
_say "=== PABS Status ==="

# In JSON mode, send ALL human-readable output (section headers, health-lib
# echoes) to stderr by pointing stdout at fd 2 for the duration of the checks.
# fd 3 keeps the original stdout so the final JSON stream can be written there.
if [[ "$JSON_MODE" == "true" ]]; then
    exec 3>&1 1>&2
fi

# ---------------------------------------------------------------------------
# Root
# ---------------------------------------------------------------------------
echo ""
echo "--- Environment ---"
[[ $EUID -eq 0 ]] && _ok "Running as root" || _warn "Not running as root — some checks may be inaccurate"

# ---------------------------------------------------------------------------
# USB
# ---------------------------------------------------------------------------
echo ""
echo "--- USB / Backup Storage ---"

USB_OK=false
if mountpoint -q "$USB_MOUNT" 2>/dev/null; then
    _ok "USB mounted at $USB_MOUNT"
    USB_OK=true

    USB_FREE_GB=$(df -k "$USB_MOUNT" | awk 'NR==2{ printf "%.0f", $4/1024/1024 }')
    USB_USED_PCT=$(df -k "$USB_MOUNT" | awk 'NR==2{ printf "%.0f", $3/$2*100 }')
    _ok "USB free: ${USB_FREE_GB}GB  (${USB_USED_PCT}% used)"

    BACKUP_COUNT=$(list_backup_dirs "$BACKUP_ROOT" | wc -l)
    _ok "$BACKUP_COUNT backup(s) in $BACKUP_ROOT"
else
    _fail "USB not mounted at $USB_MOUNT"
fi

# Run USB drive health checks only when the drive is mounted
if [[ "$USB_OK" == "true" ]]; then
    usb_health_check "$USB_MOUNT" "$BACKUP_ROOT"
fi

# ---------------------------------------------------------------------------
# Most recent backup
# ---------------------------------------------------------------------------
echo ""
echo "--- Most Recent Backup ---"

LATEST=""
if [[ "$USB_OK" == "true" ]]; then
    LATEST=$(list_backup_dirs "$BACKUP_ROOT" | tail -1)
fi

if [[ -n "$LATEST" ]]; then
    LATEST_SIZE=$(du -sh "$LATEST" 2>/dev/null | cut -f1 || echo "unknown")
    _ok "Latest: $(basename "$LATEST")  ($LATEST_SIZE)"

    if [[ -f "$LATEST/MANIFEST.sha256" ]]; then
        if ( cd "$LATEST" && sha256sum --quiet --check MANIFEST.sha256 2>/dev/null ); then
            _ok "Manifest: all checksums OK"
        else
            _fail "Manifest: checksum failures in $(basename "$LATEST")"
        fi
    else
        _warn "Manifest: MANIFEST.sha256 not found"
    fi

    [[ -f "$LATEST/DISASTER-RECOVERY.md" ]] \
        && _ok "DISASTER-RECOVERY.md present" \
        || _warn "DISASTER-RECOVERY.md missing from latest backup"
else
    _warn "No backups found in $BACKUP_ROOT"
fi

# ---------------------------------------------------------------------------
# Host drive health
# ---------------------------------------------------------------------------
host_health_check

# ---------------------------------------------------------------------------
# Local stage
# ---------------------------------------------------------------------------
echo ""
echo "--- Local Stage (SSD) ---"

mkdir -p "$LOCAL_STAGE_BASE" 2>/dev/null || true
STAGE_FREE_GB=$(df -k "$LOCAL_STAGE_BASE" | awk 'NR==2{ printf "%.0f", $4/1024/1024 }')
if [[ "$STAGE_FREE_GB" -lt 2 ]]; then
    _warn "Stage free: ${STAGE_FREE_GB}GB — low (< 2GB)"
else
    _ok "Stage free: ${STAGE_FREE_GB}GB"
fi

# ---------------------------------------------------------------------------
# VM agents
# ---------------------------------------------------------------------------
echo ""
echo "--- VM Agent Connectivity ---"

# What each agent type packs, and why that is enough. Filled per label below.
declare -A AGENT_TYPE=()
_agent_what() {
    case "$1" in
        docker)    echo "docker: compose files, .env files, named volumes, Docker daemon config" ;;
        haos)      echo "haos: a full Home Assistant backup (config, add-ons, database)" ;;
        minecraft) echo "minecraft: the world archives that minecraft-server-setup makes" ;;
        generic)   echo "generic: /etc, cron jobs, /usr/local/bin, /root/scripts, package list" ;;
        *)         echo "type not known (the agent did not answer)" ;;
    esac
}
_agent_why() {
    case "$1" in
        docker)    echo "the stacks start again from these. Images are downloaded again" ;;
        haos)      echo "Home Assistant restores itself from this one file" ;;
        minecraft) echo "each archive holds the whole server folder" ;;
        generic)   echo "enough to rebuild a plain Linux guest. Application data needs EXTRA_PATHS" ;;
        *)         echo "" ;;
    esac
}

if [[ ${#VM_AGENTS[@]} -eq 0 ]]; then
    _warn "No VM_AGENTS configured"
else
    for entry in "${VM_AGENTS[@]}"; do
        # agent_path is parsed but not used for the connectivity check (SC2034)
        # shellcheck disable=SC2034
        read -r label vm_host ssh_user agent_path <<< "$entry"
        [[ -z "$label" ]] && continue

        vm_ssh_opts "$label"

        if ssh "${VM_SSH_OPTS[@]}" -o ConnectTimeout=5 "$ssh_user@$vm_host" exit 2>/dev/null; then
            _ok "[$label] $ssh_user@$vm_host"
            reported_type=$(ssh "${VM_SSH_OPTS[@]}" -o ConnectTimeout=5 "$ssh_user@$vm_host" \
                "bash '$agent_path' --type" 2>/dev/null | tail -1) || reported_type=""
            case "$reported_type" in
                docker|haos|minecraft|generic) AGENT_TYPE[$label]="$reported_type" ;;
            esac
        else
            _fail "[$label] $ssh_user@$vm_host — unreachable"
        fi
    done
fi

# ---------------------------------------------------------------------------
# Offsite sync
# ---------------------------------------------------------------------------
echo ""
echo "--- Offsite Sync (rclone) ---"

if [[ -z "${RCLONE_REMOTE:-}" ]]; then
    _warn "RCLONE_REMOTE not configured — no offsite backup (3-2-1 incomplete)"
elif ! command -v rclone &>/dev/null; then
    _fail "RCLONE_REMOTE is set but rclone is not installed (apt install rclone)"
elif [[ "$(offsite_engine)" == "restic" ]]; then
    _ok "Engine: restic (uploads only changed data, always encrypted)"
    restic_problem=$(offsite_restic_problem)
    if [[ -n "$restic_problem" ]]; then
        _fail "$restic_problem. Uploads are skipped"
    elif ! rclone lsd "$RCLONE_REMOTE" --max-depth 1 &>/dev/null; then
        _fail "Remote unreachable: $RCLONE_REMOTE"
    else
        _ok "Remote reachable: $RCLONE_REMOTE"
        # Before the first backup the log folder does not exist, and the
        # helper cannot append to the log.
        if snapshot_ids=$(_offsite_restic_ids pabs 2>/dev/null); then
            snapshot_count=$(grep -c . <<< "$snapshot_ids" || true)
            repo_bytes=$(_offsite_restic_repo_bytes)
            _ok "Repository: ${snapshot_count} snapshot(s), $(_bytes_to_gb "${repo_bytes:-0}")GB used"
        else
            _warn "Repository: cannot be read yet (no upload so far, or a wrong passphrase)"
        fi
        free_bytes=$(_offsite_free_bytes)
        [[ -z "$free_bytes" ]] || _ok "Remote free: $(_bytes_to_gb "$free_bytes")GB"
        if [[ -s "$BACKUP_ROOT/.offsite-last-complete" ]]; then
            last_upload=$(< "$BACKUP_ROOT/.offsite-last-complete")
            _ok "Last verified complete upload: ${last_upload%.restic}"
        else
            _warn "No verified complete upload is recorded"
        fi
        if [[ -s "$BACKUP_ROOT/.offsite-last-restore-check" ]]; then
            read -r restore_check_date _ < "$BACKUP_ROOT/.offsite-last-restore-check"
            _ok "Last full restore check: $restore_check_date"
        else
            _warn "No full restore check so far (run: backup.sh --verify-offsite)"
        fi
        [[ "${OFFSITE_RESET_WHEN_FULL:-false}" != "true" ]] \
            || _warn "OFFSITE_RESET_WHEN_FULL=true: a run that does not fit removes the offsite copy before its upload"
    fi
else
    # Encryption status
    enc_mode=$(offsite_encryption_mode)
    enc_problem=$(offsite_encryption_problem)
    if [[ -n "$enc_problem" ]]; then
        _fail "Encryption: $enc_problem. Uploads are skipped"
    elif [[ "$enc_mode" != "none" ]]; then
        _ok "Encryption: enabled ($enc_mode)"
    else
        _warn "Encryption: disabled — provider can read your data (set RCLONE_ENCRYPTION_PASSWORD)"
    fi

    # Retention config summary
    keep_min="${RCLONE_KEEP_MIN:-1}"
    keep_max="${RCLONE_KEEP_MAX:-4}"
    max_gb="${RCLONE_MAX_STORAGE_GB:-0}"
    retention_msg="min=${keep_min}"
    [[ $keep_max -gt 0 ]] && retention_msg+=", max=${keep_max}" || retention_msg+=", max=unlimited"
    [[ $max_gb -gt 0 ]]   && retention_msg+=", cap=${max_gb}GB" || retention_msg+=", cap=unlimited"
    _ok "Retention policy: $retention_msg"

    # Reachability check
    if rclone lsd "$RCLONE_REMOTE" --max-depth 1 &>/dev/null; then
        _ok "Remote reachable: $RCLONE_REMOTE"

        # Count existing offsite archives and show storage usage.
        # Offsite backups are flat files: <DATE>.tar.zst[.gpg], not directories.
        offsite_count=$({ rclone lsf "$RCLONE_REMOTE" --files-only 2>/dev/null \
            | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\.tar\.zst(\.gpg)?$' \
            || true; } | wc -l)
        offsite_gb=$(_offsite_usage_gb "${RCLONE_REMOTE%/}")
        _ok "Remote backups: ${offsite_count} backup(s), ${offsite_gb}GB used"

        # Warn if below KEEP_MIN (e.g. fresh setup or after a prune issue)
        if [[ "$offsite_count" =~ ^[0-9]+$ && $offsite_count -lt $keep_min ]]; then
            _warn "Only ${offsite_count} offsite backup(s) — below RCLONE_KEEP_MIN=${keep_min}"
        fi

        # Warn if over storage cap
        if [[ $max_gb -gt 0 && "$offsite_gb" =~ ^[0-9] ]]; then
            if python3 -c "import sys; sys.exit(0 if float('$offsite_gb') > float('$max_gb') else 1)" 2>/dev/null; then
                _warn "Remote usage ${offsite_gb}GB exceeds RCLONE_MAX_STORAGE_GB=${max_gb} — will prune on next backup"
            fi
        fi
    else
        _fail "Remote unreachable: $RCLONE_REMOTE"
    fi
fi

# ---------------------------------------------------------------------------
# Overview: what is backed up, how, why, where, and what is not
# ---------------------------------------------------------------------------
echo ""
echo "--- What Is Backed Up ---"

NEWEST_COMPLETE=""
[[ "$USB_OK" != "true" ]] || NEWEST_COMPLETE=$(newest_complete_backup "$BACKUP_ROOT")

_say "  Proxmox host: backup.sh copies these on every run"
_note "Cluster and node config (/etc/pve), network, hosts, APT sources"
_note "  why: to rebuild this node with the same settings"
_note "Definitions of all VMs and containers"
_note "  why: to recreate each guest with the same hardware and options"
_note "Cron jobs, firewall rules, SSH keys"
_note "  why: so that access and schedules work again after a rebuild"
_note "Package list, disk layout, LVM and ZFS layout"
_note "  why: as a reference for a reinstall. They are not restored automatically"
_note "/usr/local/bin, /root/scripts, and config.sh with the secrets removed"

_say "  Guests with an agent: the agent packs the data inside the guest, the host pulls it over SSH"
if [[ ${#VM_AGENTS[@]} -eq 0 ]]; then
    _note "None configured"
fi
for entry in ${VM_AGENTS[@]+"${VM_AGENTS[@]}"}; do
    read -r label _ <<< "$entry"
    [[ -n "$label" ]] || continue
    _note "[$label] $(_agent_what "${AGENT_TYPE[$label]:-}")"
    agent_why=$(_agent_why "${AGENT_TYPE[$label]:-}")
    [[ -z "$agent_why" ]] || _note "  why: $agent_why"
done

_say "  NOT backed up"
_note "Virtual disks of VMs and containers. PABS saves definitions and application data, not disk images"
_note "A guest without an agent: only its definition is saved, nothing inside it"
if [[ -n "$LATEST" ]]; then
    for entry in ${VM_AGENTS[@]+"${VM_AGENTS[@]}"}; do
        read -r label _ <<< "$entry"
        [[ -n "$label" ]] || continue
        [[ -n "$(ls -A "$LATEST/vm-agents/$label" 2>/dev/null)" ]] \
            || _warn "[$label] has no data in the newest backup ($(basename "$LATEST"))"
    done
    # RUN-SUMMARY.json holds one notice per line between "notices": [ and ].
    if [[ -f "$LATEST/RUN-SUMMARY.json" ]]; then
        while IFS= read -r notice; do
            notice="${notice#"${notice%%[![:space:]]*}"}"
            notice="${notice%,}"
            notice="${notice#\"}"; notice="${notice%\"}"
            notice="${notice//\\\"/\"}"
            notice="${notice//\\\\/\\}"
            [[ -z "$notice" ]] || _warn "Last run: $notice"
        done < <(sed -n '/"notices": \[/,/^  \]/{/"notices": \[/d;/^  \]/d;p}' "$LATEST/RUN-SUMMARY.json")
    fi
fi

_say "  Where the copies are"
if [[ -n "$NEWEST_COMPLETE" ]]; then
    _ok "USB drive: newest complete backup $(basename "$NEWEST_COMPLETE")"
else
    _fail "USB drive: no complete backup exists"
fi
if [[ -z "${RCLONE_REMOTE:-}" ]]; then
    _warn "Offsite: not configured. A fire or theft that takes the USB drive takes every copy"
elif [[ -s "$BACKUP_ROOT/.offsite-last-complete" ]]; then
    offsite_name=$(< "$BACKUP_ROOT/.offsite-last-complete")
    _ok "Offsite ($RCLONE_REMOTE): newest complete copy ${offsite_name%%.*}"
else
    _fail "Offsite ($RCLONE_REMOTE): no complete copy is recorded"
fi

# ---------------------------------------------------------------------------
# Lock
# ---------------------------------------------------------------------------
echo ""
echo "--- Lock ---"
if lock_is_held "$LOCK_FILE"; then
    _warn "A backup is running (lock held: $LOCK_FILE)"
else
    _ok "No backup running"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
if [[ "$JSON_MODE" == "true" ]]; then
    # Restore real stdout (fd 3) and emit the JSON stream there.
    exec 1>&3 3>&-
    overall_str=OK
    [[ $OVERALL -eq 1 ]] && overall_str=ERROR
    [[ $OVERALL -eq 2 ]] && overall_str=WARNING
    # One JSON object per check, then a summary object — newline-delimited JSON
    # (jsonl), which Prometheus textfile collectors and log shippers parse easily.
    # python3 does the escaping so messages with quotes/unicode are safe.
    ok_n=0; warn_n=0; fail_n=0
    for (( _i=0; _i<${#_RECORDS[@]}; _i++ )); do
        st="${_RECORDS[$_i]%%$'\t'*}"
        case "$st" in ok) : $(( ok_n++ ));; warn) : $(( warn_n++ ));; fail) : $(( fail_n++ ));; esac
    done
    {
        for (( _i=0; _i<${#_RECORDS[@]}; _i++ )); do
            st="${_RECORDS[$_i]%%$'\t'*}"
            msg="${_RECORDS[$_i]#*$'\t'}"
            python3 -c 'import json,sys; print(json.dumps({"type":"check","status":sys.argv[1],"message":sys.argv[2]}))' "$st" "$msg"
        done
        python3 -c 'import json,sys; print(json.dumps({"type":"summary","overall":sys.argv[1],"exit_code":int(sys.argv[2]),"ok":int(sys.argv[3]),"warnings":int(sys.argv[4]),"errors":int(sys.argv[5]),"host":sys.argv[6]}))' \
            "$overall_str" "$OVERALL" "$ok_n" "$warn_n" "$fail_n" "$(hostname)"
    }
else
    echo ""
    case $OVERALL in
        0) echo "  Overall: OK" ;;
        1) echo "  Overall: ERROR" ;;
        2) echo "  Overall: WARNING" ;;
    esac
    echo ""
fi

exit $OVERALL
