#!/bin/bash
# =============================================================================
# PABS VM Agent — runs INSIDE a VM or LXC, called by the Proxmox host over SSH
#
# Usage:
#   agent.sh --bundle-output /tmp/pabs-bundle   # backup mode — prints final path to stdout
#   agent.sh --install                           # first-time setup
#   agent.sh --type                              # print detected type and exit
#
# OUTPUT PROTOCOL (backup mode):
#   The agent writes its bundle to <output_path>.<ext> and prints the full
#   resolved path to stdout on success. The caller (sections.sh on the
#   Proxmox host) captures that line to know exactly what to rsync back.
#
#   Since agent v1.1, stdout may additionally carry notice lines of the form
#     PABS-NOTICE: <message>
#   for anything the host must surface in its run summary and alert — above
#   all: data that exists on this VM but was NOT captured (e.g. skipped
#   Docker volumes). Hosts v3.6+ parse these by prefix; every other stdout
#   line remains a file path. Hosts older than v3.6 treat every line as a
#   path, so update the host BEFORE pushing agents (see docs/MIGRATION.md).
#
#   Two bundle formats are supported:
#     .tar.zst  — staging tree compressed with zstd (docker, generic, minecraft)
#     .tar      — prebuilt file passed through as-is (haos — HA native snapshot)
#
#   Type handlers signal the prebuilt mode by setting AGENT_PREBUILT_FILE to
#   the path of an already-complete file before returning from run_backup().
#   When set, agent.sh bypasses tar+zstd entirely and makes <output_path>.tar
#   a symlink to that file. The host follows the link, and removing the link
#   leaves the file. This avoids double compression of HA snapshots (already
#   compressed internally) and needs no zstd.
#
# Type detection (first match wins, all overridable via /etc/pabs-agent/config):
#   haos    — ha CLI present + /config/configuration.yaml exists
#   docker  — docker CLI present
#   generic — everything else (Pi-hole, AdGuard, Nginx, plain Debian LXC, etc.)
#
# /etc/pabs-agent/config is a sourced bash file. All variables documented in
# each types/*.sh file can be set there. Common keys:
#   PABS_TYPE="docker"       Force a specific type (skip detection)
#   AGENT_LABEL="my-vm"      Human-readable label in restore notes
#   EXTRA_PATHS="/opt/myapp" Extra paths to always include (all types — docker, generic, haos, minecraft)
# =============================================================================

set -Eeuo pipefail

# Bundles hold secrets and lie in a shared temporary directory.
umask 077

# Trap ERR to log the exact line that triggered set -e, making silent
# failures visible in the PABS backup log. The trap fires before exit.
trap 'echo "[pabs-agent] FATAL: exited with code $? at line $LINENO (${BASH_COMMAND})" >&2' ERR

AGENT_VERSION="1.3"
# Config file path resolution:
#   1. Prefer a config file co-located with the agent itself
#      (e.g. /config/.pabs-agent/config on HAOS — survives OS updates because
#       /config/ is the persistent HA host storage, not the add-on container).
#   2. Fall back to /etc/pabs-agent/config for standard Linux VMs where the
#       agent lives in /opt/pabs-agent/ and /etc/ is persistent.
AGENT_ETC_CONFIG="${PABS_AGENT_ETC_CONFIG:-/etc/pabs-agent/config}"
_AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$_AGENT_DIR/config" ]]; then
    AGENT_CONFIG="$_AGENT_DIR/config"
else
    AGENT_CONFIG="$AGENT_ETC_CONFIG"
fi
unset _AGENT_DIR
STAGE_DIR=""
BUNDLE_TMP=""

# -----------------------------------------------------------------------------
# LOGGING  (writes to stderr so stdout stays clean for any future pipe use)
# -----------------------------------------------------------------------------

log()      { echo "[pabs-agent] $*"        >&2; }
log_warn() { echo "[pabs-agent] ⚠  $*"    >&2; }
log_err()  { echo "[pabs-agent] ✗  $*"    >&2; }
die()      { echo "[pabs-agent] FATAL: $*" >&2; exit 1; }

# -----------------------------------------------------------------------------
# CLEANUP
# -----------------------------------------------------------------------------

_cleanup() {
    # The host may be gone and the pipe closed: no write may end this half way.
    trap '' PIPE
    trap - ERR
    set +e
    # A type handler defines this to undo what it changed on the system.
    if declare -F handler_cleanup >/dev/null; then handler_cleanup; fi
    if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then rm -rf "$STAGE_DIR"; fi
    if [[ -n "$BUNDLE_TMP" ]]; then rm -rf "$BUNDLE_TMP"; fi
}
trap _cleanup EXIT
# Without these a signal ends bash and the EXIT trap may not run.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
trap 'exit 143' TERM

# Bundles and staging folders of runs that were killed before their cleanup.
# find removes a link itself, never what it points to.
remove_stale_leftovers() {
    local dir
    for dir in ${PABS_LEFTOVER_DIRS:-/tmp /var/tmp} "$@"; do
        [[ -d "$dir" ]] || continue
        find "$dir/" -maxdepth 1 \( -name 'pabs-bundle-*' -o -name 'pabs-agent-??????' \) \
            -mmin +1440 -exec rm -rf {} \; 2>/dev/null || true
    done
}

# -----------------------------------------------------------------------------
# STAGING HELPERS  (used by all type handlers)
# -----------------------------------------------------------------------------

# Outcome of the last copy into the staging tree: ok, partial, failed or missing.
STAGE_RESULT=""

# Turns the exit status of a copy into STAGE_RESULT. rsync uses 24 for files
# that vanished during the copy, which a live system does all the time.
stage_result() {
    local rc="$1" label="$2"
    case "$rc" in
        0)  STAGE_RESULT=ok
            log "  ✓ $label" ;;
        24) STAGE_RESULT=partial
            log_warn "  files vanished during the copy: $label" ;;
        *)  STAGE_RESULT=failed
            log_err "copy failed (exit $rc): $label"
            notify_host "FAILED: copy of $label (exit $rc)" ;;
    esac
}

# The HAOS SSH add-on has no rsync, so tar stands in for it.
_copy_to_stage() {
    local src="$1" base=/
    if command -v rsync &>/dev/null; then
        rsync -a --relative "$src" "$STAGE_DIR/"
        return
    fi
    [[ "$src" == /* ]] || base=.
    # Parent directories that tar creates on the way get the umask, and a restore
    # may copy them back onto the system.
    tar -C "$base" -cf - "${src#/}" | ( umask 022; tar -C "$STAGE_DIR" -xf - )
}

# Copy a path into the staging tree, preserving its absolute path.
# Always returns 0: a failure reaches the host as a notice.
stage_path() {
    local src="$1"
    local label="${2:-$src}"
    local rc=0
    if [[ -e "$src" ]]; then
        _copy_to_stage "$src" || rc=$?
        stage_result "$rc" "$label"
    else
        STAGE_RESULT=missing
        log_warn "  not found, skipped: $label"
    fi
}

# Stage one EXTRA_PATHS entry. The user asked for it, so a missing one is said.
stage_extra_path() {
    stage_path "$1" "extra path: $1"
    if [[ "$STAGE_RESULT" == "missing" ]]; then
        notify_host "EXTRA_PATHS entry not found, NOT backed up: $1"
    fi
}

# Write a command's stdout to a relative path inside the staging tree.
stage_cmd() {
    local dest_rel="$1"
    local label="$2"
    shift 2
    local dest="$STAGE_DIR/$dest_rel"
    mkdir -p "$(dirname "$dest")"
    if "$@" > "$dest" 2>/dev/null; then
        log "  ✓ $label"
    else
        log_warn "  command failed or partial: $label"
    fi
}

# Write a string directly into a file in the staging tree.
stage_write() {
    local dest_rel="$1"
    local content="$2"
    local dest="$STAGE_DIR/$dest_rel"
    mkdir -p "$(dirname "$dest")"
    printf '%s\n' "$content" > "$dest"
}

# -----------------------------------------------------------------------------
# HOST NOTICES  (protocol extension, agent v1.1 / PABS host v3.6+)
#
# Type handlers call notify_host "<message>" for anything the Proxmox host
# should surface in its final run summary and alert — above all: data that
# exists on this VM but was NOT captured. Messages are queued and emitted on
# stdout after the bundle path lines as:  PABS-NOTICE: <message>
# -----------------------------------------------------------------------------

_HOST_NOTICES=()
notify_host() {
    local msg="$*"
    _HOST_NOTICES+=("${msg//$'\n'/ }")   # the protocol is line-based — flatten newlines
}

# -----------------------------------------------------------------------------
# CONFIG
# -----------------------------------------------------------------------------

load_config() {
    if [[ -f "$AGENT_CONFIG" ]]; then
        # shellcheck source=/dev/null
        source "$AGENT_CONFIG"
        log "Loaded config from $AGENT_CONFIG"
    fi
}

# -----------------------------------------------------------------------------
# TYPE DETECTION
# -----------------------------------------------------------------------------

detect_type() {
    # Explicit override always wins
    if [[ -n "${PABS_TYPE:-}" ]]; then
        echo "$PABS_TYPE"
        return
    fi

    # HAOS: ha CLI + the canonical config file
    if command -v ha &>/dev/null && [[ -f "/config/configuration.yaml" ]]; then
        echo "haos"
        return
    fi

    # Docker host: docker CLI present
    if command -v docker &>/dev/null; then
        echo "docker"
        return
    fi

    # Minecraft: minecraft-server-setup's default install creates
    # /home/minecraft/minecraft-server — check for that or any configured base.
    local mc_base="${MINECRAFT_BASE:-/home/minecraft/minecraft-server/backups}"
    local mc_server_root
    mc_server_root="$(dirname "$mc_base")"
    if [[ -d "$mc_base" ]] \
    || [[ -d "$mc_server_root" && -f "$mc_server_root/server.properties" ]]; then
        echo "minecraft"
        return
    fi
    # Also detect by the minecraft system user existing with the expected home
    if id minecraft &>/dev/null && [[ -d "/home/minecraft" ]]; then
        echo "minecraft"
        return
    fi

    echo "generic"
}

# -----------------------------------------------------------------------------
# TYPE HANDLER LOADER
# -----------------------------------------------------------------------------

load_type_handler() {
    local type="$1"
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local handler="$script_dir/types/${type}.sh"
    [[ -f "$handler" ]] || die "No handler for type '$type' at $handler"
    # shellcheck source=/dev/null
    source "$handler"
}

# -----------------------------------------------------------------------------
# SIDECAR  (what travels next to a prebuilt bundle)
# -----------------------------------------------------------------------------

# make_bundle_tmp FINAL: sets BUNDLE_TMP to a new private folder next to FINAL.
# The bundle lands in a folder other users can write to, so a file that is
# still being written sits in a folder only root can enter, not at a path
# others can predict.
make_bundle_tmp() {
    BUNDLE_TMP=$(mktemp -d "${1%/*}/pabs-agent-XXXXXX")
}

# publish_bundle FINAL: moves the finished file out of BUNDLE_TMP to FINAL.
publish_bundle() {
    # A folder at the final path would take the file into it.
    [[ ! -d "$1" ]] || return 1
    mv -T "$BUNDLE_TMP/out" "$1" || return 1
    rmdir "$BUNDLE_TMP"
    BUNDLE_TMP=""
}

# Compresses the staging tree into $1, in the format its extension names.
write_sidecar() {
    make_bundle_tmp "$1" || return 1
    if [[ "$1" == *.zst ]]; then
        tar -C "$STAGE_DIR" -cf - . | zstd -q -T0 > "$BUNDLE_TMP/out" || return 1
    else
        tar -C "$STAGE_DIR" -czf "$BUNDLE_TMP/out" . || return 1
    fi
    publish_bundle "$1"
}

# -----------------------------------------------------------------------------
# INSTALL MODE
# -----------------------------------------------------------------------------

do_install() {
    # ERR trap fires on any non-zero subcommand exit under set -E. During
    # install, several benign commands (e.g. grep, test) may return non-zero.
    # Clear the trap for the duration of this function to avoid false fatals.
    trap - ERR

    local detected
    detected=$(detect_type)

    # A new config goes next to the agent script itself.
    # AGENT_CONFIG was resolved at startup by checking if the file existed —
    # but at install time it doesn't exist yet, so that check fell back to
    # /etc/pabs-agent/config. We bypass that here and derive the path directly
    # from the script's own location, which is the correct persistent path on
    # all platforms (e.g. /config/.pabs-agent/config on HAOS).
    local install_config
    install_config="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config"

    # A template next to the agent would shadow a config under /etc.
    local existing
    for existing in "$install_config" "$AGENT_ETC_CONFIG"; do
        if [[ -f "$existing" ]]; then
            log "Keeping the existing config: $existing"
            log "Install complete."
            return 0
        fi
    done

    log "Installing PABS agent — detected type: $detected"
    mkdir -p "$(dirname "$install_config")"

    cat > "$install_config" << EOF
# PABS Agent Configuration — $(hostname)
# Generated by agent.sh --install on $(date '+%Y-%m-%d')
#
# All settings are optional. Uncomment and edit what you need.
# The agent works out of the box for most setups without any changes here.
# Full list of options: see the types/*.sh file for your VM type.
# ============================================================

# --- Type override ---
# Force a specific type instead of auto-detecting.
# Options: haos | docker | generic
# PABS_TYPE="$detected"

# --- Human-readable label (shown in restore notes) ---
# AGENT_LABEL="$(hostname)"

# --- Extra paths to always include (all types) ---
# Space-separated list of additional files or directories to back up.
# EXTRA_PATHS="/opt/myapp/config /var/lib/myservice"

# --- Where the bundle is built ---
# Default: /tmp, or /var/tmp when /tmp is held in RAM (tmpfs).
# Needs room for the staged files plus the compressed bundle.
# AGENT_STAGE_BASE="/var/tmp"

EOF

    # Append type-specific comments
    case "$detected" in
        docker)
            cat >> "$install_config" << 'EOF'
# --- Docker options ---
# Root directory where your compose projects live.
# Set this if all your stacks are under one directory.
# DOCKER_COMPOSE_DIR="/opt"

# Directories to search for compose files when no manager is detected.
# DOCKER_SEARCH_PATHS="/opt /srv /home /root"

# How deep to recurse when searching (2 = appname/docker-compose.yml)
# DOCKER_SEARCH_DEPTH=3

# Docker manager override. Options: auto | none | dockge | portainer
# DOCKER_MANAGER="auto"

# Dockge paths (if using Dockge)
# DOCKGE_STACKS_DIR="/opt/stacks"
# DOCKGE_DATA_DIR="/opt/dockge"

# Portainer API (if using Portainer and want stack export)
# PORTAINER_URL="http://localhost:9000"
# PORTAINER_TOKEN="ptr_..."

# --- Volume capture (default: ALL named volumes are backed up) ---
# Named volumes to skip (explicit opt-out; every skip is reported loudly)
# DOCKER_EXCLUDE_VOLUMES="jellyfin_cache,plex_transcode"

# Named volumes to ALWAYS include (beats the exclude list and the size cap)
# DOCKER_INCLUDE_VOLUMES="portainer_data,traefik_certs"

# Skip volumes larger than this many MB (0 = no cap, the default)
# DOCKER_VOLUME_MAX_SIZE_MB=0

# Stop the containers using a volume while it is copied, restart them after.
# Guarantees consistent database copies at the cost of brief downtime.
# Off by default: hot copies are taken instead and marked in restore-notes.txt.
# DOCKER_QUIESCE_STACKS="false"
# DOCKER_QUIESCE_STOP_TIMEOUT=30

# Set to "true" to skip all volume backups
# DOCKER_SKIP_VOLUMES="false"
EOF
            ;;
        haos)
            cat >> "$install_config" << 'EOF'
# --- HAOS options ---
# Backup type: "full" (everything) or "partial" (select add-ons/folders)
# HAOS_BACKUP_TYPE="full"

# Prefix for the backup name shown in HA UI
# HAOS_BACKUP_NAME="pabs-auto"

# Encrypt the snapshot with a password (leave empty for no encryption)
# HAOS_BACKUP_PASSWORD=""

# How many pabs-* backups to keep on the HA host, oldest by date removed first.
# The one of the current run always stays.
# HAOS_KEEP_ON_HOST=1

# Max seconds to wait for HA to finish creating the snapshot
# HAOS_WAIT_SECONDS=300

# Partial backup options (only used when HAOS_BACKUP_TYPE="partial")
# HAOS_PARTIAL_ADDONS="core_mosquitto,core_mariadb"
# HAOS_PARTIAL_FOLDERS="homeassistant,ssl"
EOF
            ;;
        minecraft)
            cat >> "$install_config" << 'EOF'
# --- Minecraft options ---
# Parent directory containing per-instance backup folders.
# Matches minecraft-server-setup's default layout — only change if you
# set a custom TARGET_DIR_NAME or BACKUPS_PATH in variables.json.
# MINECRAFT_BASE="/home/minecraft/minecraft-server/backups"

# Root of the server install — used to capture server.properties, mods, etc.
# MINECRAFT_SERVER_BASE="/home/minecraft/minecraft-server"

# How many weekly archives to include per instance
# MC_KEEP_WEEKLY=4

# How many daily archives to include per instance (0 = skip daily entirely)
# MC_KEEP_DAILY=0

# Only include archives older than this many minutes (age-gate against
# in-progress compression). Should be >= your worlds' compression time.
# MC_MIN_AGE_MINUTES=5

# Include the mods/ directory from each server instance
# MC_INCLUDE_MODS="true"
EOF
            ;;
        generic)
            cat >> "$install_config" << 'EOF'
# --- Generic / LXC options ---
# Toggle individual backup sections
# GENERIC_INCLUDE_ETC="true"
# GENERIC_INCLUDE_CRON="true"
# GENERIC_INCLUDE_SCRIPTS="true"
# GENERIC_INCLUDE_PACKAGES="true"

# Paths to exclude from the /etc backup (rsync --exclude syntax)
# GENERIC_EXCLUDE_PATHS="/etc/ssl/private /etc/shadow"
EOF
            ;;
    esac

    chmod 600 "$install_config"
    log "Config written to $install_config (mode 600)"
    log ""
    log "Next step: add this VM to VM_AGENTS in PABS config.sh on the Proxmox host."
    log "Install complete."
}

# -----------------------------------------------------------------------------
# MAIN
# -----------------------------------------------------------------------------

main() {
    local output_path=""
    local mode="backup"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --bundle-output) output_path="$2"; shift 2 ;;
            --install)       mode="install";   shift   ;;
            --type)          mode="type";      shift   ;;
            *) die "Unknown argument: $1" ;;
        esac
    done

    if [[ "$mode" == "install" ]]; then
        do_install
        exit 0
    fi

    load_config

    local vm_type
    vm_type=$(detect_type)

    if [[ "$mode" == "type" ]]; then
        trap - ERR
        echo "$vm_type"
        exit 0
    fi

    # --- Backup mode ---
    [[ -n "$output_path" ]] || die "--bundle-output is required"
    [[ $EUID -eq 0 ]] || die "Run as root"

    log "PABS Agent v${AGENT_VERSION} | type: $vm_type | host: $(hostname)"

    # A /tmp held in RAM is too small for large bundles, so those go to disk.
    # AGENT_STAGE_BASE in the agent config overrides the choice.
    local stage_base="${AGENT_STAGE_BASE:-}"
    if [[ -z "$stage_base" ]]; then
        stage_base=/tmp
        if [[ "$(findmnt -no FSTYPE /tmp 2>/dev/null || true)" == "tmpfs" && -d /var/tmp ]]; then
            stage_base=/var/tmp
        fi
    fi
    if [[ "$stage_base" != "/tmp" ]]; then
        output_path="$stage_base/$(basename "$output_path")"
    fi
    remove_stale_leftovers "$stage_base"
    STAGE_DIR=$(mktemp -d "$stage_base/pabs-agent-XXXXXX")

    load_type_handler "$vm_type"
    run_backup   # defined by the loaded handler

    # Write agent metadata (always, regardless of type)
    stage_write "agent-meta.txt" \
"PABS Agent v${AGENT_VERSION}
Type:     $vm_type
Label:    ${AGENT_LABEL:-$(hostname)}
Host:     $(hostname)
Date:     $(date '+%Y-%m-%d %H:%M:%S')
Kernel:   $(uname -r)
"

    # Bundle output — two paths depending on whether the handler produced a
    # prebuilt file or a staging directory that needs compression.
    local final_path
    if [[ -n "${AGENT_PREBUILT_FILE:-}" ]]; then
        # Handler set AGENT_PREBUILT_FILE — it already produced a complete,
        # self-contained backup file (e.g. the HAOS native .tar snapshot).
        # It stays where it is: the output path only links to it, so a failed
        # pull or the cleanup after a good one cannot destroy it.
        [[ -f "$AGENT_PREBUILT_FILE" ]]             || die "AGENT_PREBUILT_FILE set but file not found: $AGENT_PREBUILT_FILE"
        local ext="${AGENT_PREBUILT_FILE##*.}"
        final_path="${output_path}.${ext}"
        ln -sfn "$AGENT_PREBUILT_FILE" "$final_path"
        log "Bundle ready (prebuilt ${ext}): $final_path"

        # The staging dir holds the metadata and any EXTRA_PATHS. It travels as
        # a sidecar next to the prebuilt file. Without zstd (HAOS SSH add-on) a
        # sidecar is written only when it carries data.
        local meta_path=""
        if command -v zstd &>/dev/null; then
            meta_path="${output_path}.meta.tar.zst"
        elif [[ -n "${AGENT_SIDECAR_REQUIRED:-}" ]]; then
            meta_path="${output_path}.meta.tar.gz"
        else
            log_warn "zstd not available: skipping metadata sidecar (non-fatal)"
        fi
        if [[ -n "$meta_path" ]] && ! write_sidecar "$meta_path"; then
            log_warn "Meta sidecar failed: $meta_path"
            if [[ -n "${AGENT_SIDECAR_REQUIRED:-}" ]]; then
                notify_host "FAILED: the archive holding EXTRA_PATHS was not written"
            fi
            meta_path=""
        fi
    else
        # Handler populated $STAGE_DIR. A handler whose data is compressed
        # already sets AGENT_BUNDLE_PLAIN_TAR, and the bundle is a plain tar.
        if [[ -n "${AGENT_BUNDLE_PLAIN_TAR:-}" ]]; then
            final_path="${output_path}.tar"
            log "Writing bundle (not compressed again)..."
            make_bundle_tmp "$final_path"
            tar -C "$STAGE_DIR" -cf "$BUNDLE_TMP/out" .
        else
            final_path="${output_path}.tar.zst"
            log "Compressing bundle..."
            make_bundle_tmp "$final_path"
            tar -C "$STAGE_DIR" -cf - . | zstd -q -T0 > "$BUNDLE_TMP/out"
        fi
        publish_bundle "$final_path"
        log "Bundle written: $final_path"
        meta_path=""
    fi

    local size_kb
    size_kb=$(du -skL "$final_path" | cut -f1)
    log "Size: ${size_kb}KB"

    # Emit paths to stdout — one per line, sections.sh pulls everything listed.
    # The prebuilt file is always first; the meta sidecar is second (if present).
    echo "$final_path"
    if [[ -n "${meta_path:-}" ]]; then echo "$meta_path"; fi

    # Notices last. The host parses by prefix so order is irrelevant, but
    # keeping paths first preserves readability of raw agent output.
    local _n
    for _n in ${_HOST_NOTICES[@]+"${_HOST_NOTICES[@]}"}; do
        echo "PABS-NOTICE: $_n"
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
