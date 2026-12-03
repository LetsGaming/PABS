#!/bin/bash
# =============================================================================
# install-agent.sh — Deploy the PABS agent to a VM or LXC over SSH
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=src/lib/env.sh
source "$SCRIPT_DIR/src/lib/env.sh"
normalize_path

AGENT_SOURCE="$SCRIPT_DIR/src/vm-agent"
REMOTE_DIR=""          # resolved after argument parsing; see below
SSH_KEY=""
SSH_PORT=""
PABS_KNOWN_HOSTS="${PABS_KNOWN_HOSTS:-/root/.ssh/pabs_known_hosts}"

# StrictHostKeyChecking=accept-new is trust-on-first-use (TOFU): the first
# connection to each host is accepted and its key pinned into the dedicated
# PABS_KNOWN_HOSTS file; any later key change is refused. The one-time window
# on the very first connect is an accepted tradeoff for a deploy tool on a
# trusted LAN (audit SEC-03). To close it entirely, pre-pin the key before
# running this script:
#   ssh-keyscan -H <vm-ip> >> /root/.ssh/pabs_known_hosts
SSH_OPTS=(
    -o BatchMode=yes
    -o ConnectTimeout=10
    -o StrictHostKeyChecking=accept-new
    -o UserKnownHostsFile="$PABS_KNOWN_HOSTS"
)

declare -a SET_VARS=()
LABEL=""

usage() {
    echo "Usage: $0 <user@host> [--label NAME] [--dir /remote/path] [--key /path/to/key] [--port PORT] [--set KEY=VALUE ...] [--set-stdin]"
    echo "  --label NAME   Short identifier used as the VM_AGENTS entry label and backup folder name."
    echo "                 Defaults to an auto-derived name from the hostname."
    echo "  --port PORT    SSH port on the remote host (default: 22). Use 22222 for HAOS SSH add-on."
    echo "  --set-stdin    Read KEY=VALUE lines from stdin. Keeps secrets out of the process list."
    exit 1
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

[[ $# -lt 1 ]] && usage

TARGET="$1"
shift

while [[ $# -gt 0 ]]; do
    case "$1" in
        --label)
            LABEL="$2"
            shift 2
            ;;
        --dir)
            REMOTE_DIR="$2"
            shift 2
            ;;
        --key)
            SSH_KEY="$2"
            shift 2
            ;;
        --port)
            SSH_PORT="$2"
            shift 2
            ;;
        --set)
            [[ "$2" == *=* ]] || {
                echo "--set requires KEY=VALUE format"
                exit 1
            }

            SET_VARS+=("$2")
            shift 2
            ;;
        --set-stdin)
            # Read everything now: the ssh calls below use stdin too.
            while IFS= read -r kv; do
                [[ -n "$kv" ]] || continue
                [[ "$kv" == *=* ]] || {
                    echo "--set-stdin requires KEY=VALUE lines"
                    exit 1
                }
                SET_VARS+=("$kv")
            done
            shift
            ;;
        *)
            echo "Unknown argument: $1"
            usage
            ;;
    esac
done

if [[ -n "$SSH_KEY" ]]; then
    [[ -f "$SSH_KEY" ]] || {
        echo "SSH key not found: $SSH_KEY"
        exit 1
    }

    SSH_OPTS+=(-i "$SSH_KEY")
fi

if [[ -n "$SSH_PORT" ]]; then
    [[ "$SSH_PORT" =~ ^[1-9][0-9]*$ ]] || {
        echo "--port needs a port number"
        exit 1
    }
    SSH_OPTS+=(-p "$SSH_PORT")
fi

# Config read and write helpers, shared with the setup wizard.
CONFIG="$SCRIPT_DIR/config.sh"
# shellcheck source=src/setup/config_editor.sh
source "$SCRIPT_DIR/src/setup/config_editor.sh"

if [[ -n "$LABEL" && ! "$LABEL" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Invalid --label (allowed: A-Z a-z 0-9 . _ -)"
    exit 1
fi

# Derive host and user parts early — used throughout the rest of the script
HOST_PART="${TARGET##*@}"
SSH_USER="${TARGET%%@*}"

# Resolve REMOTE_DIR now that SET_VARS and SSH_PORT are known.
# HAOS agents must live under /config/ — the only path that survives HAOS
# OS updates. /opt/, /etc/, and everything else in the add-on container is
# wiped on update. /config/ is mounted from the persistent HA host storage.
#
# We detect HAOS by either:
#   (a) the caller passed --set PABS_TYPE=haos, or
#   (b) the caller passed --port 22222 (the SSH add-on default) without an
#       explicit --dir override — port 22222 is only used by the HAOS SSH
#       add-on; no other supported VM type uses it.
if [[ -z "$REMOTE_DIR" ]]; then
    _is_haos=false
    for _sv in "${SET_VARS[@]:-}"; do
        [[ "$_sv" == "PABS_TYPE=haos" ]] && _is_haos=true && break
    done
    [[ "$SSH_PORT" == "22222" ]] && _is_haos=true
    if $_is_haos; then
        REMOTE_DIR="/config/.pabs-agent"
    else
        REMOTE_DIR="/opt/pabs-agent"
    fi
    unset _is_haos _sv
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log() {
    echo "[install-agent] $*"
}

rrun() {
    ssh "${SSH_OPTS[@]}" "$TARGET" "$@"
}

# ---------------------------------------------------------------------------
# Verify agent source exists
# ---------------------------------------------------------------------------

[[ -f "$AGENT_SOURCE/agent.sh" ]] || {
    echo "vm-agent/agent.sh not found at $AGENT_SOURCE"
    exit 1
}

# ssh (accept-new) stores the key of a new host here on the first connection.
# A key already pinned is never replaced.
mkdir -p "$(dirname "$PABS_KNOWN_HOSTS")"
touch "$PABS_KNOWN_HOSTS"
chmod 600 "$PABS_KNOWN_HOSTS"

log "Target:       $TARGET"
log "Remote dir:   $REMOTE_DIR"

# KEY=VALUE as it may be shown.
masked() {
    if _cfg_is_secret "${1%%=*}"; then
        printf '%s=***' "${1%%=*}"
    else
        printf '%s' "$1"
    fi
}

if [[ ${#SET_VARS[@]} -gt 0 ]]; then
    log "Config overrides:"
    for kv in "${SET_VARS[@]}"; do
        log "  $(masked "$kv")"
    done
fi

log ""

# ---------------------------------------------------------------------------
# Check remote dependencies
# ---------------------------------------------------------------------------

log "Checking remote dependencies..."

# For each required tool: check if present, try apt-get install if missing,
# warn (but do not abort) on systems without apt-get (e.g. HAOS, Alpine, Arch).
_check_dep() {
    local tool="$1"
    local pkg="${2:-$1}"
    # Pass the script via stdin to avoid quoting and newline-escaping issues
    # with passing multi-line scripts as a single SSH argument.
    # shellcheck disable=SC2087  # intentional: $tool/$pkg expand client-side before send
    ssh "${SSH_OPTS[@]}" "$TARGET" "bash -s" << SSHEOF
        if command -v ${tool} >/dev/null 2>&1; then
            exit 0
        fi
        if command -v apt-get >/dev/null 2>&1; then
            echo '[install-agent] Installing ${pkg} via apt-get...'
            apt-get install -y ${pkg} 2>&1 | sed 's/^/  /'
            exit \$?
        fi
        if command -v apk >/dev/null 2>&1; then
            echo '[install-agent] Installing ${pkg} via apk...'
            apk add --no-cache ${pkg} 2>&1 | sed 's/^/  /'
            exit \$?
        fi
        echo '[install-agent] WARNING: ${tool} not found and no apt-get/apk available.'
        echo '[install-agent] Install ${tool} manually on the remote system, then re-run install-agent.sh.'
        exit 0
SSHEOF
}

_check_dep rsync
_check_dep zstd
_check_dep python3

# ---------------------------------------------------------------------------
# Copy agent files
# ---------------------------------------------------------------------------

log "Copying agent files to $TARGET:$REMOTE_DIR ..."

rrun "mkdir -p $REMOTE_DIR/types"

# Prefer rsync (faster, handles updates cleanly). Fall back to scp -r on systems
# where rsync is not installed (e.g. HAOS SSH add-on, Alpine-based containers).
REMOTE_HAS_RSYNC=false
rrun "command -v rsync >/dev/null 2>&1" && REMOTE_HAS_RSYNC=true || true

set +e

if $REMOTE_HAS_RSYNC; then
    COPY_OUTPUT="$(
        rsync -a --exclude=/config \
            -e "ssh ${SSH_OPTS[*]@Q}" \
            "$AGENT_SOURCE/" \
            "$TARGET:$REMOTE_DIR/" 2>&1
    )"
    COPY_RC=$?
else
    log "rsync not available on remote — falling back to scp"
    # Build scp options from scratch — do not mangle SSH_OPTS whose elements
    # already contain the leading "-o" flag, as scp uses a different option syntax.
    SCP_OPTS=(
        -o BatchMode=yes
        -o ConnectTimeout=10
        -o StrictHostKeyChecking=accept-new
        -o "UserKnownHostsFile=$PABS_KNOWN_HOSTS"
    )
    [[ -n "$SSH_KEY"  ]] && SCP_OPTS+=(-i "$SSH_KEY")
    [[ -n "$SSH_PORT" ]] && SCP_OPTS+=(-P "$SSH_PORT")   # scp uses -P (capital), not -p
    COPY_OUTPUT="$(
        scp -q -r "${SCP_OPTS[@]}" "$AGENT_SOURCE/." "$TARGET:$REMOTE_DIR/" 2>&1
    )"
    COPY_RC=$?
fi

set -e

if [[ $COPY_RC -ne 0 ]]; then
    echo "$COPY_OUTPUT"
    log "ERROR: agent file copy failed (tried $(${REMOTE_HAS_RSYNC} && echo rsync || echo scp))"
    exit $COPY_RC
fi

rrun "chmod +x \"$REMOTE_DIR/agent.sh\""
rrun "chmod 644 \"$REMOTE_DIR\"/types/*.sh"

# ---------------------------------------------------------------------------
# Run remote installer
# ---------------------------------------------------------------------------

log "Running agent --install on $TARGET ..."

set +e

INSTALL_OUTPUT="$(
    rrun "$REMOTE_DIR/agent.sh --install" 2>&1
)"
INSTALL_RC=$?

set -e

echo "$INSTALL_OUTPUT"

if [[ $INSTALL_RC -ne 0 ]]; then
    if grep -q "Install complete" <<< "$INSTALL_OUTPUT"; then
        : # agent exited non-zero but completed successfully (common on Alpine/HAOS
          # where set -euo pipefail catches a sub-command in do_install)
    else
        log "ERROR: remote install failed (exit $INSTALL_RC)"
        exit $INSTALL_RC
    fi
fi

# ---------------------------------------------------------------------------
# Apply config overrides
# ---------------------------------------------------------------------------

if [[ ${#SET_VARS[@]} -gt 0 ]]; then
    log "Applying config overrides ..."

    for kv in "${SET_VARS[@]}"; do
        local_key="${kv%%=*}"
        local_val="${kv#*=}"

        log "  $(masked "$kv")"

        # The whole script, values included, goes over stdin, so no value shows
        # up in a process list. Needs only bash on the target (HAOS, Alpine).
        if ! {
            declare -f _cfg_quote _cfg_read _cfg_print_lines _cfg_write
            printf 'agent_dir=%q key=%q value=%q\n' "$REMOTE_DIR" "$local_key" "$local_val"
            cat << 'REMOTE'
# The file the agent reads: next to it, else under /etc (see agent.sh).
file="$agent_dir/config"
etc_file="${PABS_AGENT_ETC_CONFIG:-/etc/pabs-agent/config}"
if [[ ! -f "$file" && -f "$etc_file" ]]; then file="$etc_file"; fi
_cfg_write "$file" "$key" "$(_cfg_quote "$value")" "$value" && chmod 600 "$file"
REMOTE
        } | ssh "${SSH_OPTS[@]}" "$TARGET" "bash -s"; then
            log "ERROR: could not set $local_key on $TARGET. Its config is unchanged for this key."
            exit 1
        fi
    done

    log "✓ Config overrides applied"
fi

# ---------------------------------------------------------------------------
# Detect VM type
# ---------------------------------------------------------------------------

log ""
log "Detecting VM type..."

DETECTED_TYPE="$(
    rrun "$REMOTE_DIR/agent.sh --type" 2>/dev/null | tail -1 || echo "unknown"
)"

log "Detected type: $DETECTED_TYPE"

# ---------------------------------------------------------------------------
# Register VM in config.sh
# ---------------------------------------------------------------------------

CONFIG_FILE="$SCRIPT_DIR/config.sh"

if [[ ! -f "$CONFIG_FILE" ]]; then
    log "ERROR: config.sh not found at $CONFIG_FILE"
    log "Run the setup wizard first: bash $SCRIPT_DIR/setup.sh"
    exit 1
fi

# Derive label: use --label if provided, otherwise sanitise the hostname part
# of TARGET (strip user@, replace dots and underscores with dashes, lowercase)
if [[ -z "$LABEL" ]]; then
    LABEL="$(echo "$HOST_PART" | sed 's/:[0-9]*$//' | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g; s/^-*//; s/-*$//')"
fi

log ""
log "Registering VM agent in config.sh ..."
log "  Label:  $LABEL"
log "  Host:   $HOST_PART"
log "  User:   $SSH_USER"

ENTRY="${LABEL}  ${HOST_PART}  ${SSH_USER}  ${REMOTE_DIR}/agent.sh"

# One entry per host and per label. Compared with the sourced array, so any
# spacing or quoting counts.
REGISTERED_LABEL=""
LABEL_HOST=""
while read -r entry_label entry_host _; do
    if [[ "$entry_host" == "$HOST_PART" ]]; then
        REGISTERED_LABEL="$entry_label"
        break
    fi
    [[ "$entry_label" != "$LABEL" ]] || LABEL_HOST="$entry_host"
done < <(_cfg_vm_agents)

if [[ -n "$REGISTERED_LABEL" ]]; then
    log "  ✓ $HOST_PART is already in VM_AGENTS as \"$REGISTERED_LABEL\" — entry left unchanged"
    LABEL="$REGISTERED_LABEL"
elif [[ -n "$LABEL_HOST" ]]; then
    log "ERROR: label \"$LABEL\" already belongs to $LABEL_HOST. The agent is deployed but NOT registered."
    log "Run again with --label <other name>."
    exit 1
else
    if ! _cfg_append_vm_agent "$ENTRY"; then
        log "ERROR: could not add the entry to VM_AGENTS in $CONFIG. Add it by hand: \"$ENTRY\""
        exit 1
    fi
    log "  ✓ Added to VM_AGENTS: $ENTRY"
fi

# Backup, status and update runs read the port from here. 22 is only written to
# replace a port stored earlier.
if [[ -n "$SSH_PORT" ]]; then
    PORT_KEY="VM_SSH_PORT_${LABEL//[^A-Za-z0-9_]/_}"
    if [[ "$SSH_PORT" != "22" || -n "$(_cfg_get "$PORT_KEY")" ]]; then
        if ! _cfg_set_raw "$PORT_KEY" "$SSH_PORT"; then
            log "ERROR: could not store the SSH port. Add $PORT_KEY=$SSH_PORT to $CONFIG by hand."
            exit 1
        fi
        log "  ✓ Stored $PORT_KEY=$SSH_PORT"
    fi
fi

log ""
log "============================================================"
log "Agent deployed and registered"
log "  Label:  $LABEL"
log "  Host:   $HOST_PART"
log "  Type:   $DETECTED_TYPE"
log "============================================================"
log ""
log "VM_AGENTS entry written to config.sh."
log "Run 'bash backup.sh --dry-run' to verify the agent is reachable."