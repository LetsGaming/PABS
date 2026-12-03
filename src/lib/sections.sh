#!/bin/bash
# =============================================================================
# lib/sections.sh — Backup section functions (1/8 through 8/8)
#
# Each section_*() function stages one logical group of data into STAGE_DIR.
# Helpers backup_path() and backup_cmd_output() are defined here too since
# they're only used by the section functions.
# =============================================================================

# -----------------------------------------------------------------------------
# HELPERS
# -----------------------------------------------------------------------------

# Copy a filesystem path into the local staging tree, preserving its absolute
# path via rsync's --relative flag.
backup_path() {
    local src="$1"
    local label="$2"

    if [[ -e "$src" ]]; then
        if rsync -a --relative "$src" "$STAGE_DIR/" 2>>"$LOG"; then
            log "  ✓ $label"
        else
            log_err "rsync failed: $src — $label"
        fi
    else
        log_warn "Not found, skipped: $src — $label"
    fi
}

# Run a command and write its stdout to a relative path inside the staging tree.
# Usage: backup_cmd_output "relative/dest.txt" "Label" command [args...]
backup_cmd_output() {
    local dest_relative="$1"
    local label="$2"
    shift 2

    local dest="$STAGE_DIR/$dest_relative"
    mkdir -p "$(dirname "$dest")"

    if "$@" > "$dest" 2>>"$LOG"; then
        log "  ✓ $label"
    else
        log_warn "$label — command failed or partially failed"
    fi
}

# -----------------------------------------------------------------------------
# SECTION 1: Proxmox core configs
# -----------------------------------------------------------------------------

section_proxmox_configs() {
    log "[1/8] Proxmox core configs"

    # /etc/pve is a pmxcfs FUSE filesystem backed by SQLite.
    # tar reads the directory tree in one uninterrupted pass, avoiding the
    # edge-case lockups that rsync can trigger against a live pmxcfs mount.
    # --warning=no-file-ignored suppresses non-fatal noise from FUSE sockets
    # and named pipes that tar cannot serialize and skips automatically.
    # We do NOT suppress --warning=no-file-changed because a file changing
    # while being read is a genuine data integrity signal worth logging.
    local pve_tar="$STAGE_DIR/etc-pve.tar"
    if tar --warning=no-file-ignored -C / -cf "$pve_tar" etc/pve 2>>"$LOG"; then
        log "  ✓ /etc/pve (tar snapshot)"
    else
        log_err "/etc/pve tar failed"
    fi

    backup_path "/etc/network/interfaces"   "Network interfaces"
    backup_path "/etc/network/interfaces.d" "Network interfaces.d"
    backup_path "/etc/hosts"                "Hosts file"
    backup_path "/etc/hostname"             "Hostname"
    backup_path "/etc/resolv.conf"          "DNS resolver config"
    # /etc/apt/sources.list is absent on Debian 12+ (everything is in sources.list.d)
    [[ -e /etc/apt/sources.list ]] && backup_path "/etc/apt/sources.list" "APT sources.list"
    backup_path "/etc/apt/sources.list.d"   "APT sources.list.d"
}

# -----------------------------------------------------------------------------
# SECTION 2: VM and container definitions
# -----------------------------------------------------------------------------

section_vm_ct_definitions() {
    log "[2/8] VM and container definitions"

    local vm_dest="$STAGE_DIR/vm-ct-definitions"
    mkdir -p "$vm_dest/vms" "$vm_dest/containers"

    # Export individual configs via qm/pct for human-readable restore reference.
    # Raw config files from pmxcfs are also copied as a secondary source.
    #
    # qm and pct are always present on a Proxmox host. If they are not on PATH
    # the loops below read nothing and the section reports "VMs: 0 CTs: 0" —
    # a backup that looks fine and contains none of the definitions it exists
    # to preserve. Absence is treated as an error, not a skip.
    local vm_count=0
    if have_command qm "per-VM config exports (qm config) NOT backed up"; then
        local vm_list
        if ! vm_list=$(qm list 2>>"${LOG:-/dev/null}"); then
            log_err "VM definitions NOT exported: qm list failed"
            RUN_NOTICES+=("VM config exports NOT backed up: qm list failed")
        fi
        while IFS= read -r vmid; do
            [[ -z "$vmid" ]] && continue
            if qm config "$vmid" > "$vm_dest/vms/vm-${vmid}.conf" 2>>"$LOG"; then
                log "  ✓ VM $vmid"
                : $(( vm_count++ ))
            else
                log_warn "Could not export config for VM $vmid"
            fi
        done < <(awk 'NR>1{print $1}' <<< "$vm_list")
    else
        log_err "VM definitions NOT exported — qm unavailable"
        RUN_NOTICES+=("VM config exports NOT backed up — qm not found in PATH")
    fi

    local ct_count=0
    if have_command pct "per-CT config exports (pct config) NOT backed up"; then
        local ct_list
        if ! ct_list=$(pct list 2>>"${LOG:-/dev/null}"); then
            log_err "CT definitions NOT exported: pct list failed"
            RUN_NOTICES+=("CT config exports NOT backed up: pct list failed")
        fi
        while IFS= read -r ctid; do
            [[ -z "$ctid" ]] && continue
            if pct config "$ctid" > "$vm_dest/containers/ct-${ctid}.conf" 2>>"$LOG"; then
                log "  ✓ CT $ctid"
                : $(( ct_count++ ))
            else
                log_warn "Could not export config for CT $ctid"
            fi
        done < <(awk 'NR>1{print $1}' <<< "$ct_list")
    else
        log_err "CT definitions NOT exported — pct unavailable"
        RUN_NOTICES+=("CT config exports NOT backed up — pct not found in PATH")
    fi

    log "  VMs: $vm_count  CTs: $ct_count"

    # Both are links into nodes/<hostname>/. The trailing slash makes rsync copy
    # the content instead of the link.
    backup_path "/etc/pve/qemu-server/" "Raw VM qemu-server configs"
    backup_path "/etc/pve/lxc/"         "Raw CT lxc configs"
}

# -----------------------------------------------------------------------------
# SECTION 3: Cron jobs
# -----------------------------------------------------------------------------

section_cron_jobs() {
    log "[3/8] Cron jobs"
    backup_path "/etc/crontab"              "System crontab"
    backup_path "/etc/cron.d"              "Cron.d jobs"
    backup_path "/etc/cron.daily"          "Daily cron jobs"
    backup_path "/etc/cron.weekly"         "Weekly cron jobs"
    backup_path "/var/spool/cron/crontabs" "User crontabs"
}

# -----------------------------------------------------------------------------
# SECTION 4: Firewall rules
# -----------------------------------------------------------------------------

section_firewall() {
    log "[4/8] Firewall rules"
    backup_path "/etc/nftables.conf" "nftables rules"
    # /etc/iptables is absent on systems using nftables — skip silently
    [[ -e /etc/iptables ]] && backup_path "/etc/iptables" "iptables rules"
    backup_path "/etc/pve/firewall"  "Proxmox firewall rules"
}

# -----------------------------------------------------------------------------
# SECTION 5: SSH keys and daemon config
# -----------------------------------------------------------------------------

section_ssh_keys() {
    log "[5/8] SSH keys and daemon config"
    backup_path "/etc/ssh/sshd_config"   "SSH daemon config"
    backup_path "/etc/ssh/sshd_config.d" "SSH daemon config.d"
    backup_path "/root/.ssh"             "Root SSH keys / authorized_keys"
}

# -----------------------------------------------------------------------------
# SECTION 6: System state snapshot
# -----------------------------------------------------------------------------

section_system_state() {
    log "[6/8] System state snapshot"
    local s="system-state"
    mkdir -p "$STAGE_DIR/$s"

    # Package state — lets you reproduce the exact package set:
    #   dpkg --set-selections < dpkg-selections.txt && apt-get dselect-upgrade
    backup_cmd_output "$s/dpkg-selections.txt"   "Installed packages"          dpkg --get-selections
    backup_cmd_output "$s/apt-holds.txt"         "APT held packages"           apt-mark showhold
    backup_cmd_output "$s/apt-manual.txt"        "Manually installed packages" apt-mark showmanual

    backup_cmd_output "$s/proxmox-version.txt"   "Proxmox version"             pveversion --verbose
    backup_cmd_output "$s/kernel-version.txt"    "Kernel version"              uname -r
    backup_cmd_output "$s/disk-layout-lsblk.txt" "Disk layout (lsblk)" \
        lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,UUID
    backup_cmd_output "$s/disk-layout-fdisk.txt" "Disk layout (fdisk -l)"     fdisk -l

    backup_path "/etc/fstab" "fstab"

    # BACKUP_ZFS=true is an explicit request for the pool layout, so a missing
    # zpool binary is a failed expectation rather than an absent feature.
    if [[ "$BACKUP_ZFS" == "true" ]] && ! have_command zpool "ZFS pool layout NOT backed up"; then
        log_err "ZFS pool layout NOT exported — zpool unavailable"
        RUN_NOTICES+=("ZFS pool layout NOT backed up — zpool not found in PATH")
    elif [[ "$BACKUP_ZFS" == "true" ]]; then
        backup_cmd_output "$s/zfs-pool-status.txt"       "ZFS pool status"               zpool status
        backup_cmd_output "$s/zfs-pool-status-by-id.txt" "ZFS pool status (by-id paths)" zpool status -P
        backup_cmd_output "$s/zfs-pool-list.txt"         "ZFS pool list"                 zpool list -v
        backup_cmd_output "$s/zfs-dataset-list.txt"      "ZFS dataset list"              zfs list -t all

        local zfs_dir="$STAGE_DIR/$s/zfs-configs"
        mkdir -p "$zfs_dir"
        while IFS= read -r pool; do
            [[ -z "$pool" ]] && continue
            zpool get all "$pool" > "$zfs_dir/${pool}-properties.txt" 2>>"$LOG" \
                && log "  ✓ ZFS pool properties: $pool" \
                || log_warn "ZFS pool property export failed: $pool"
        done < <(zpool list -H -o name 2>/dev/null)
    fi

    # LVM — export human-readable summaries and a machine-readable vgcfgbackup
    # that can be restored with: vgcfgrestore -f lvm-vg-<name>.cfg <vg-name>
    # Unlike qm/pct/zpool, lvm2 is genuinely optional — a ZFS-only host has no
    # LVM to export. Absence is stated in the log but is not a notice.
    if ! command -v vgs &>/dev/null; then
        log "  LVM layout skipped — lvm2 tools not installed"
    elif vgs &>/dev/null; then
        backup_cmd_output "$s/lvm-pvs.txt" "LVM physical volumes" bash -c 'exec 9>&-; pvs --units b --nosuffix'
        backup_cmd_output "$s/lvm-vgs.txt" "LVM volume groups"    bash -c 'exec 9>&-; vgs --units b --nosuffix'
        backup_cmd_output "$s/lvm-lvs.txt" "LVM logical volumes"  bash -c 'exec 9>&-; lvs --units b --nosuffix'
        ( exec 9>&-; vgcfgbackup -f "$STAGE_DIR/$s/lvm-vg-%s.cfg" ) 2>>"$LOG" \
            && log "  ✓ LVM VG configs (restorable with vgcfgrestore)" \
            || log_warn "LVM vgcfgbackup failed (non-fatal)"
    fi
}

# -----------------------------------------------------------------------------
# SECTION 7: Custom scripts
# -----------------------------------------------------------------------------

section_custom_scripts() {
    log "[7/8] Custom scripts"
    backup_path "/usr/local/bin" "Custom scripts in /usr/local/bin"
    # /root/scripts is optional — skip silently if not present
    [[ -e /root/scripts ]] && backup_path "/root/scripts" "Root scripts folder"

    # back up the backup script itself so it travels with the backup
    # BASH_SOURCE[0] is src/lib/sections.sh — strip /src/lib/* to reach project root
    local pabs_root
    pabs_root="$(realpath "${BASH_SOURCE[0]%/src/lib/*}")"
    backup_path "$pabs_root/backup.sh" "backup.sh"

    # config.sh is backed up with secrets redacted — the restored copy is useful
    # for reference (paths, SSH opts, flags) but must not expose credentials if
    # the USB medium is lost or shared.  The original on the host is not modified.
    local config_src="$pabs_root/config.sh"
    local config_dest="$STAGE_DIR/config.sh"

    if [[ -f "$config_src" ]]; then
        # Redact secrets before the copy lands on USB. The USB medium may be
        # lost or shared, so credentials must not travel with it.
        #
        # Covers double-quoted, single-quoted, and unquoted assignments. The
        # value-bearing patterns each handle all three quote styles; the
        # keyword-based catch-all matches any KEY whose name looks sensitive
        # (PASSWORD / SECRET / _TOKEN / _KEY / WEBHOOK / PASSPHRASE).
        sed -E \
            -e 's#^([[:space:]]*(DISCORD_WEBHOOK|NOTIFY_EMAIL|PORTAINER_TOKEN|RCLONE_ENCRYPTION_PASSWORD|RCLONE_ENCRYPTION_SALT)[[:space:]]*=).*#\1"<REDACTED>"#' \
            -e 's#^([[:space:]]*[A-Za-z_][A-Za-z0-9_]*([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Aa][Ss][Ss][Pp][Hh][Rr][Aa][Ss][Ee]|[Ss][Ee][Cc][Rr][Ee][Tt]|_TOKEN|_KEY|WEBHOOK)[A-Za-z0-9_]*[[:space:]]*=).*#\1"<REDACTED>"#' \
            "$config_src" > "$config_dest"
        chmod 600 "$config_dest"
        log "  ✓ config.sh (secrets redacted)"
    else
        log_warn "config.sh not found at $config_src — skipping"
    fi
}

# --dry-run only: each agent host has to answer. Nothing runs there, and the
# leading options keep ssh from adding to known_hosts.
check_agent_reachability() {
    local entry label vm_host ssh_user
    for entry in ${VM_AGENTS[@]+"${VM_AGENTS[@]}"}; do
        read -r label vm_host ssh_user _ <<< "$entry"
        vm_ssh_opts "$label"
        if ssh -o StrictHostKeyChecking=yes -o UpdateHostKeys=no "${VM_SSH_OPTS[@]}" \
                "$ssh_user@$vm_host" exit </dev/null 2>/dev/null; then
            log "  ✓  [$label] reachable"
        else
            log_err "  [$label] Cannot connect to $vm_host"
        fi
    done
}

# -----------------------------------------------------------------------------
# SECTION 8: VM / LXC agent backups
# -----------------------------------------------------------------------------

# _is_bundle_path PATH NAME: PATH is absolute, its file name is NAME plus an
# extension, and it holds nothing that a remote shell or rsync would expand.
_is_bundle_path() {
    local name="${1##*/}"
    case "$1" in
        *\'*|*\**|*\?*|*\[*|*\\*|*/../*) return 1 ;;
        /*) ;;
        *) return 1 ;;
    esac
    [[ "$name" == "$2".* && "$name" =~ ^[A-Za-z0-9._-]+$ ]]
}

# _pull_bundle REMOTE_FILE LOCAL_DIR
# Uses label, vm_host, ssh_user, ssh_opts and remote_has_rsync of the caller.
# No more than the free space of LOCAL_DIR is accepted, and the result has to be
# a regular file owned by this user with mode 600. A link on the guest is
# followed, because the HAOS agent reports a link to the snapshot.
_pull_bundle() {
    local remote_file="$1" local_dir="$2"
    local name="${1##*/}"
    local dest="$2/${1##*/}"
    local pull_timeout="${VM_AGENT_PULL_TIMEOUT:-14400}"
    local free_kb limit want got

    free_kb=$(df -Pk "$local_dir" 2>/dev/null | awk 'NR==2{print $4}') || free_kb=""
    [[ "$free_kb" =~ ^[0-9]+$ ]] || free_kb=0
    limit=$(( free_kb * 1024 ))

    want=$(ssh "${ssh_opts[@]}" "$ssh_user@$vm_host" "wc -c < '$remote_file'" 2>>"$LOG" \
        | tr -d '[:space:]') || want=""
    if [[ ! "$want" =~ ^[0-9]+$ ]]; then
        log "  ✗  [$label] Cannot read the size of $name"
        return 1
    fi
    if (( want > limit )); then
        log "  ✗  [$label] $name ($(( want / 1048576 ))MB) does not fit in the free staging space ($(( free_kb / 1024 ))MB)"
        return 1
    fi

    if $remote_has_rsync; then
        # The guest states the size, so the file size limit of the process is
        # what really stops a transfer that goes past it.
        (
            ulimit -f "$(( free_kb + 1 ))" 2>/dev/null || true
            timeout "$pull_timeout" rsync -tL -s --chmod=F600 --timeout=600 --max-size="$limit" \
                -e "ssh ${ssh_opts[*]@Q}" "$ssh_user@$vm_host:$remote_file" "$local_dir/"
        ) 2>>"$LOG" && [[ -f "$dest" && ! -L "$dest" ]] && return 0
    elif timeout "$pull_timeout" ssh "${ssh_opts[@]}" "$ssh_user@$vm_host" "cat '$remote_file'" \
                2>>"$LOG" | head -c "$(( want + 1 ))" > "$dest" \
            && got=$(wc -c < "$dest" | tr -d '[:space:]') \
            && [[ "$got" == "$want" ]]; then
        chmod 600 "$dest"
        log "  ✓  [$label] pulled $name via ssh (no rsync on remote)"
        return 0
    fi

    log "  ✗  [$label] Pull failed or incomplete: $name"
    rm -f "$dest"
    return 1
}

section_vm_agents() {
    log "[8/8] VM agent backups"

    if [[ ${#VM_AGENTS[@]} -eq 0 ]]; then
        log "  No VM_AGENTS configured — skipping"
        return
    fi

    local total_ok=0 total_fail=0 total_skip=0
    local max_parallel="${VM_AGENT_MAX_PARALLEL:-1}"
    local pids=()

    # Agent notices ("X was NOT backed up") are aggregated through a temp
    # file because parallel workers run in subshells. The file lives OUTSIDE
    # STAGE_DIR so it can never land in the backup or its manifest.
    # backup.sh folds RUN_NOTICES into the final summary and the alert.
    AGENT_NOTICES_FILE="$LOCAL_STAGE_BASE/.pabs-agent-notices-$DATE"
    : > "$AGENT_NOTICES_FILE"

    _run_agent() {
        local entry="$1"
        local label vm_host ssh_user agent_path
        read -r label vm_host ssh_user agent_path <<< "$entry"

        if [[ -z "$label" || -z "$vm_host" || -z "$ssh_user" || -z "$agent_path" ]]; then
            log "  ⚠  Skipping malformed VM_AGENTS entry: '$entry'"
            return 2
        fi

        # Label is used to build remote /tmp paths and the local subfolder name.
        # Restrict it to a safe charset so it can never inject shell globs,
        # spaces, or path separators into the remote rm / rsync commands below.
        if [[ ! "$label" =~ ^[A-Za-z0-9._-]+$ ]]; then
            log "  ⚠  Skipping VM_AGENTS entry with unsafe label '$label' (allowed: A-Z a-z 0-9 . _ -)"
            return 2
        fi

        log "  [$label] $ssh_user@$vm_host"

        vm_ssh_opts "$label"
        local ssh_opts=("${VM_SSH_OPTS[@]}")

        if ! ssh "${ssh_opts[@]}" "$ssh_user@$vm_host" exit 2>/dev/null; then
            log "  ✗  [$label] Cannot connect to $vm_host — skipping"
            return 1
        fi

        # The agent outputs the path(s) it wrote to stdout — one per line.
        # stderr is the human-readable log, redirected to $LOG as before.
        # We pass a path prefix (no extension); the agent appends the right ext.
        local remote_prefix="/tmp/pabs-bundle-${label}-${DATE}"
        local local_dest="$STAGE_DIR/vm-agents/$label"
        mkdir -p "$local_dest"
        # The agent builds in /tmp, or in /var/tmp when /tmp is held in RAM.
        # find, because zsh (HAOS) rejects a glob without a match.
        local remote_cleanup="find /tmp /var/tmp -maxdepth 1 -name '${remote_prefix##*/}.*' -exec rm -f -- {} \;"

        local agent_timeout="${VM_AGENT_TIMEOUT:-600}"
        # Killing the local ssh leaves the agent running, so the guest gets the
        # limit too. The host waits longer, so that the guest limit fires first
        # and the agent can clean up.
        local agent_cmd="bash '$agent_path' --bundle-output '$remote_prefix'"
        local host_timeout=0
        if [[ $agent_timeout -gt 0 ]]; then
            host_timeout=$(( agent_timeout + 90 ))
            agent_cmd="if timeout -k 1 1 true >/dev/null 2>&1; then exec timeout -k 30 $agent_timeout $agent_cmd; else exec $agent_cmd; fi"
        fi

        local agent_stdout
        agent_stdout=$(
            timeout "$host_timeout" ssh "${ssh_opts[@]}" "$ssh_user@$vm_host" \
                "$agent_cmd" 2>>"$LOG"
        ) || {
            local ssh_rc=$?
            [[ $ssh_rc -eq 124 || $ssh_rc -eq 137 ]]                 && log "  ✗  [$label] Agent timed out after ${agent_timeout}s on $vm_host"                 || log "  ✗  [$label] Agent failed on $vm_host (exit ${ssh_rc})"
            # Log any stdout the agent produced before dying — helps diagnose failures
            if [[ -n "$agent_stdout" ]]; then
                log "  [$label] Agent stdout before failure: $agent_stdout"
            fi
            # Best-effort cleanup of any partial files matching the prefix
            ssh "${ssh_opts[@]}" "$ssh_user@$vm_host" "$remote_cleanup" 2>/dev/null || true
            return 1
        }

        # Parse the output. Since agent v1.1 stdout carries two line types:
        #   PABS-NOTICE: <msg>  — something the run summary/alert must surface
        #                         (above all: data that was NOT backed up)
        #   anything else       — a file path to pull
        local -a remote_files=()
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            if [[ "$line" == "PABS-NOTICE: "* ]]; then
                local notice="${line#PABS-NOTICE: }"
                log_warn "  [$label] $notice"
                # Collected in a file, not a shell array: parallel workers run
                # in subshells, and array writes would never reach the parent.
                if [[ -n "${AGENT_NOTICES_FILE:-}" ]]; then
                    printf '[%s] %s\n' "$label" "$notice" >> "$AGENT_NOTICES_FILE"
                fi
            else
                remote_files+=("$line")
            fi
        done <<< "$agent_stdout"

        if [[ ${#remote_files[@]} -eq 0 ]]; then
            log "  ✗  [$label] Agent produced no output paths"
            return 1
        fi

        # The guest chooses these names and root acts on them, so only bundle
        # names of this run are pulled or removed.
        local pull_ok=true
        local -a accepted=()
        for remote_file in "${remote_files[@]}"; do
            if _is_bundle_path "$remote_file" "${remote_prefix##*/}"; then
                accepted+=("$remote_file")
            else
                log "  ✗  [$label] Rejected unexpected agent output: $(printf '%q' "${remote_file:0:200}")"
                pull_ok=false
            fi
        done

        # HAOS (Alpine SSH add-on) has no rsync. Without a fallback its bundle
        # is never pulled. Stream it over ssh instead and compare byte counts.
        local remote_has_rsync=false
        ssh "${ssh_opts[@]}" "$ssh_user@$vm_host" "command -v rsync >/dev/null 2>&1" 2>/dev/null \
            && remote_has_rsync=true

        for remote_file in ${accepted[@]+"${accepted[@]}"}; do
            if ! _pull_bundle "$remote_file" "$local_dest"; then
                pull_ok=false
            fi
        done

        # Always clean up remote files, even on partial failure
        ssh "${ssh_opts[@]}" "$ssh_user@$vm_host" "$remote_cleanup" 2>/dev/null || true
        for remote_file in ${accepted[@]+"${accepted[@]}"}; do
            ssh "${ssh_opts[@]}" "$ssh_user@$vm_host" "rm -f -- '$remote_file'" 2>/dev/null || true
        done

        $pull_ok || return 1

        local total_kb
        total_kb=$(du -sk "$local_dest" 2>/dev/null | cut -f1)
        log "  ✓  [$label] pulled ${#remote_files[@]} file(s) (${total_kb}KB total)"

        # Space check after pull
        local avail_kb
        avail_kb=$(df -k "$LOCAL_STAGE_BASE" | awk 'NR==2{print $4}')
        if [[ $avail_kb -lt "${VM_AGENT_STAGE_MIN_FREE_KB:-524288}" ]]; then
            log "  ✗  [$label] Stage critically low (${avail_kb}KB free) — aborting agent section"
            return 3
        fi

        # NOTE: no in-staging bundle pruning here (removed in 3.6, audit
        # BUG-06). STAGE_DIR is created fresh every run, so there are never
        # cross-run "old" bundles to prune — the old prune block could only
        # ever delete bundles the agent had JUST produced in this run.
        # Cross-run retention is handled by rotate_old_backups on the USB
        # side: each dated backup is a full, independent snapshot.

        return 0
    }

    _wait_one() {
        local pid=$1 rc
        wait "$pid" && rc=0 || rc=$?
        case $rc in
            0) : $(( total_ok++ ))   ;;
            2) : $(( total_skip++ )) ;;
            3) : $(( total_fail++ )); return 3 ;;  # abort: stage full
            *) : $(( total_fail++ )) ;;
        esac
        return 0
    }

    local abort=false
    for entry in "${VM_AGENTS[@]}"; do
        $abort && break

        if [[ $max_parallel -le 1 ]]; then
            _run_agent "$entry" && : $(( total_ok++ )) || {
                local rc=$?
                case $rc in
                    2) : $(( total_skip++ )) ;;
                    3) : $(( total_fail++ )); abort=true ;;
                    *) : $(( total_fail++ )) ;;
                esac
            }
        else
            _run_agent "$entry" &
            pids+=($!)
            if [[ ${#pids[@]} -ge $max_parallel ]]; then
                _wait_one "${pids[0]}" || abort=true
                pids=("${pids[@]:1}")
            fi
        fi
    done

    for pid in "${pids[@]}"; do
        _wait_one "$pid" || abort=true
    done

    if [[ -s "$AGENT_NOTICES_FILE" ]]; then
        # Append at the current end of the array: earlier sections can raise
        # notices too, and a plain mapfile assignment would discard them.
        local agent_notice_count
        agent_notice_count=$(wc -l < "$AGENT_NOTICES_FILE")
        mapfile -t -O "${#RUN_NOTICES[@]}" RUN_NOTICES < "$AGENT_NOTICES_FILE"
        log_warn "$agent_notice_count agent notice(s) collected — items NOT backed up or needing attention (repeated in the final summary)"

        # Counted here, not in the workers: parallel ones run in subshells.
        local failed_captures
        failed_captures=$(grep -c '^\[[^]]*\] FAILED: ' "$AGENT_NOTICES_FILE") || true
        if [[ $failed_captures -gt 0 ]]; then
            log_err "$failed_captures capture(s) FAILED on the VM agents: this backup is incomplete"
        fi
    fi
    rm -f "$AGENT_NOTICES_FILE"

    log "  VM agents: $total_ok OK, $total_fail failed, $total_skip skipped"
    if [[ $total_fail -gt 0 ]]; then log_err "$total_fail VM agent(s) failed"; fi
    return 0
}