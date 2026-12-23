# Shared stubs for the PABS test suite. Loaded with `load helpers`.

PABS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
export PABS_DIR

# The suite also runs as root: nothing may fall through to a system path.
setup() {
    export PABS_FALLBACK_LOG="$BATS_TEST_TMPDIR/pabs-fallback.log"
}

# Logger replacements for tests that source a single lib.
stub_logger() {
    WARNINGS=0; ERRORS=0
    log()      { echo "LOG: $*"; }
    log_warn() { echo "WARN: $*"; : $(( WARNINGS++ )); }
    log_err()  { echo "ERR: $*"; : $(( ERRORS++ )); }
    die()      { echo "DIE: $*"; exit 1; }
}

# Run a snippet in a fresh strict-mode shell, so the code under test can set
# traps and exit without touching the bats shell.
strict_run() {
    run bash -c "set -euo pipefail
$1"
}

# make_sandbox
# Copies backup.sh and src/ into a throwaway tree with a config that points at
# a fake USB and stage. The backup sections write small fixed files, and system
# commands are exported functions, which win over PATH even after
# normalize_path. SB_FAIL_AGENTS names agents that fail, SB_CORRUPT damages the
# copy on the USB.
make_sandbox() {
    export SB="$BATS_TEST_TMPDIR/sb"
    export SB_USB="$SB/usb"
    export SB_ROOT="$SB_USB/proxmox-backup"
    export SB_STAGE="$SB/stage"
    export SB_ALERTS="$SB/alerts"
    export PABS_FALLBACK_LOG="$SB/fallback.log"
    mkdir -p "$SB/app" "$SB_USB" "$SB_STAGE"
    cp -r "$PABS_DIR/backup.sh" "$PABS_DIR/src" "$SB/app/"
    sed -e "s|^USB_MOUNT=.*|USB_MOUNT=\"$SB_USB\"|" \
        -e "s|^LOCAL_STAGE_BASE=.*|LOCAL_STAGE_BASE=\"$SB_STAGE\"|" \
        "$PABS_DIR/config.template.sh" > "$SB/app/config.sh"
    sandbox_config 'DISCORD_WEBHOOK="https://example.invalid/hook"'

    printf '
check_root() { :; }
' >> "$SB/app/src/lib/preflight.sh"
    cat >> "$SB/app/src/lib/sections.sh" <<'STUBS'

section_proxmox_configs()   { echo data > "$STAGE_DIR/etc-pve.tar"; }
section_vm_ct_definitions() { :; }
section_cron_jobs()         { :; }
section_firewall()          { :; }
section_ssh_keys()          { :; }
section_system_state()      { :; }
section_custom_scripts()    { :; }
section_vm_agents() {
    local entry label
    for entry in ${VM_AGENTS[@]+"${VM_AGENTS[@]}"}; do
        read -r label _ <<< "$entry"
        mkdir -p "$STAGE_DIR/vm-agents/$label"
        if [[ " ${SB_FAIL_AGENTS:-} " == *" $label "* ]]; then
            log_err "agent $label failed"
            continue
        fi
        echo bundle > "$STAGE_DIR/vm-agents/$label/bundle.tar.zst"
    done
}
STUBS
    stub_system
}

# Appends one line to the sandbox config.sh.
# config.template.sh ends without a newline.
sandbox_config() { printf '\n%s\n' "$1" >> "$SB/app/config.sh"; }

stub_system() {
    curl()       { printf '%s\n' "$*" >> "$SB_ALERTS"; }
    python3()    { printf '%s\n' "${@: -1}"; }
    flock()      { return 0; }
    mountpoint() { return 0; }
    findmnt() {
        case "$*" in
            *SOURCE*)  echo /dev/sdz1 ;;
            *OPTIONS*) echo rw,relatime ;;
        esac
    }
    blkid() { :; }
    lsblk() { :; }
    dmesg() { :; }
    rsync() {
        local src="${*: -2:1}" dst="${*: -1}"
        mkdir -p "$dst"
        cp -a "$src." "$dst"
        [[ -z "${SB_CORRUPT:-}" ]] || echo damage >> "$dst/etc-pve.tar"
    }
    # SB_USB_FREE_KB fakes the free space on the USB. With SB_USB_FULL_WHILE
    # set, the USB is full for as long as that backup exists.
    df() {
        local free="${SB_USB_FREE_KB:-}"
        if [[ -n "${SB_USB_FULL_WHILE:-}" ]]; then
            free=999999999
            [[ ! -d "$SB_ROOT/$SB_USB_FULL_WHILE" ]] || free=1
        fi
        if [[ -n "$free" && "${*: -1}" == "$SB_USB" ]]; then
            printf 'Filesystem 1K-blocks Used Available Use%% Mounted\nfake 1 1 %s 1%% /\n' "$free"
        else
            command df "$@"
        fi
    }
    # SB_STAGE_KB fakes the size of the staged tree.
    du() {
        if [[ -n "${SB_STAGE_KB:-}" && "$1" == "-sk" && "$2" == "$SB_STAGE/"* ]]; then
            printf '%s\t%s\n' "$SB_STAGE_KB" "$2"
        else
            command du "$@"
        fi
    }
    export -f df du
    export -f curl python3 flock mountpoint findmnt blkid lsblk dmesg rsync
}

run_backup() { run bash "$SB/app/backup.sh" "$@"; }

# sandbox_backup NAME [LABEL...]: a committed backup holding a bundle for each
# label.
sandbox_backup() {
    local dir="$SB_ROOT/$1" label
    shift
    mkdir -p "$dir"
    echo data > "$dir/etc-pve.tar"
    for label in "$@"; do
        mkdir -p "$dir/vm-agents/$label"
        echo bundle > "$dir/vm-agents/$label/bundle.tar.zst"
    done
}

# Fake offsite remote: one file per object under $REMOTE, whose content is its
# size in GB. Defines the rclone calls that listing and pruning use.
stub_rclone() {
    export REMOTE="$BATS_TEST_TMPDIR/remote"
    mkdir -p "$REMOTE"
    python3 --version >/dev/null 2>&1 || python3() { python "$@"; }
    rclone() {
        local f total=0
        case "$1" in
            lsf)
                for f in "$REMOTE"/*; do
                    [[ -e "$f" ]] || continue
                    if [[ "$*" == *--format* ]]; then
                        printf '%s;%s\n' "$(( $(cat "$f") * 1073741824 ))" "${f##*/}"
                    else
                        printf '%s\n' "${f##*/}"
                    fi
                done
                ;;
            size)
                for f in "$REMOTE"/*; do
                    [[ -e "$f" ]] || continue
                    total=$(( total + $(cat "$f") * 1073741824 ))
                done
                echo "{\"count\":0,\"bytes\":$total}"
                ;;
            deletefile) rm -f "$REMOTE/${2##*/}" ;;
            copyto)     echo 1 > "$REMOTE/${3##*/}" ;;
        esac
    }
    export -f rclone
}

# remote_archive DAY [GB]: puts an archive dated 2025-01-DAY on the fake remote.
remote_archive() {
    echo "${2:-1}" > "$REMOTE/2025-01-${1}_03-00-00.tar.zst"
}

remote_days() {
    local f
    for f in "$REMOTE"/*.tar.zst; do
        f="${f##*/}"
        printf '%s ' "${f:8:2}"
    done
}

# make_guest
# A throwaway copy of the host scripts in $APP, and a "guest" that is a local
# folder: ssh runs its command here, rsync copies into $GUEST. Every ssh and
# rsync call is recorded in $CALLS.
make_guest() {
    export APP="$BATS_TEST_TMPDIR/app"
    export GUEST="$BATS_TEST_TMPDIR/guest"
    export CALLS="$BATS_TEST_TMPDIR/calls"
    export PABS_KNOWN_HOSTS="$BATS_TEST_TMPDIR/ssh/known_hosts"
    export PABS_AGENT_ETC_CONFIG="$BATS_TEST_TMPDIR/etc-agent-config"
    mkdir -p "$APP" "$GUEST"
    cp -r "$PABS_DIR/install-agent.sh" "$PABS_DIR/update-agents.sh" "$PABS_DIR/src" "$APP/"
    cp "$PABS_DIR/config.template.sh" "$APP/config.sh"

    ssh() {
        printf 'ssh %s\n' "$*" >> "$CALLS"
        if [[ "${*: -1}" == "bash -s" ]]; then bash -s; else bash -c "${*: -1}"; fi
    }
    rsync() {
        printf 'rsync %s\n' "$*" >> "$CALLS"
        local src="${*: -2:1}" dst="${*: -1}"
        dst="${dst#*:}"
        if [[ "$*" == *--delete* && "$*" != *--exclude=/config* ]]; then rm -f "$dst/config"; fi
        mkdir -p "$dst"
        cp -a "$src." "$dst"
    }
    apt-get() { :; }
    apk() { :; }
    ssh-keygen() { printf 'ssh-keygen %s\n' "$*" >> "$CALLS"; }
    ssh-keyscan() { printf 'ssh-keyscan %s\n' "$*" >> "$CALLS"; }
    export -f ssh rsync apt-get apk ssh-keygen ssh-keyscan
}

install_agent() { run bash "$APP/install-agent.sh" root@192.0.2.1 --dir "$GUEST" "$@"; }

# config_value FILE KEY: what a script that sources FILE sees.
config_value() { bash -c '. "$1" >/dev/null; printf "%s" "${!2-}"' _ "$1" "$2"; }

# make_agent
# A copy of the vm-agent in $AGENT without its root check. It builds bundles in
# $AGENT_BASE and reads the config that agent_config appends to.
make_agent() {
    export AGENT="$BATS_TEST_TMPDIR/agent"
    export AGENT_BASE="$BATS_TEST_TMPDIR/agent-base"
    export AGENT_LOG="$BATS_TEST_TMPDIR/agent.log"
    export PABS_AGENT_ETC_CONFIG="$BATS_TEST_TMPDIR/agent-config"
    export PABS_LEFTOVER_DIRS="$AGENT_BASE"
    mkdir -p "$AGENT" "$AGENT_BASE"
    cp -r "$PABS_DIR/src/vm-agent/." "$AGENT/"
    sed -i 's/\[\[ \$EUID -eq 0 \]\] || die "Run as root"/:/' "$AGENT/agent.sh"
    printf 'AGENT_STAGE_BASE="%s"\n' "$AGENT_BASE" > "$PABS_AGENT_ETC_CONFIG"
    zstd() {
        local out=""
        while [[ $# -gt 0 ]]; do
            [[ "$1" != -o ]] || { out="$2"; shift; }
            shift
        done
        if [[ -n "$out" ]]; then cat > "$out"; else cat; fi
    }
    export -f zstd
}

agent_config() { printf '%s\n' "$1" >> "$PABS_AGENT_ETC_CONFIG"; }

# stdout of the agent lands in $output, its log in $AGENT_LOG.
run_agent() {
    run bash -c 'bash "$AGENT/agent.sh" --bundle-output /tmp/pabs-bundle-vm-d 2>"$AGENT_LOG"'
}

# make_agent_link
# Fake connection for section_vm_agents. The agent call prints $AGENT_OUT, every
# other remote command runs here, with $REMOTE_TMP as the folder of the guest.
# Remote commands are recorded in $CALLS. GUEST_NO_RSYNC hides rsync there.
make_agent_link() {
    export CALLS="$BATS_TEST_TMPDIR/calls"
    export AGENT_OUT="$BATS_TEST_TMPDIR/agent.out"
    export REMOTE_TMP="$BATS_TEST_TMPDIR/remote-tmp"
    export HOST_STAGE="$BATS_TEST_TMPDIR/stage"
    mkdir -p "$REMOTE_TMP" "$HOST_STAGE/tree"
    : > "$AGENT_OUT"; : > "$CALLS"

    ssh() {
        local cmd="${*: -1}"
        printf '%s\n' "$cmd" >> "$CALLS"
        case "$cmd" in
            *--bundle-output*) cat "$AGENT_OUT"; return "${AGENT_RC:-0}" ;;
            exit) ;;
            "command -v rsync"*) [[ -z "${GUEST_NO_RSYNC:-}" ]] ;;
            # The cleanup on the guest searches /tmp and /var/tmp.
            *) bash -c "${cmd//\/tmp \/var\/tmp/$REMOTE_TMP}" ;;
        esac
    }
    rsync() {
        printf 'rsync %s\n' "$*" >> "$CALLS"
        local src="${*: -2:1}" arg follow=-P
        for arg in "$@"; do
            [[ ! "$arg" =~ ^-[A-Za-z]*L ]] || follow=-L
        done
        src="${src#*:}"
        cp "$follow" "$src" "${*: -1}"
    }
    timeout() {
        while [[ "$1" == -* ]]; do shift 2; done
        printf 'timeout %s\n' "$1" >> "$CALLS"
        shift
        "$@"
    }
    export -f ssh rsync timeout
}

# remote_bundle NAME [CONTENT]: a file on the guest that the agent reports.
remote_bundle() {
    echo "${2:-data}" > "$REMOTE_TMP/$1"
    echo "$REMOTE_TMP/$1" >> "$AGENT_OUT"
}

# Real symlinks on Git Bash need this, Linux ignores it.
need_symlinks() {
    export MSYS=winsymlinks:sys
    ln -sfn target "$BATS_TEST_TMPDIR/probe-link"
    [[ -L "$BATS_TEST_TMPDIR/probe-link" ]] || skip "needs symlinks"
}

# Runs section_vm_agents for the one agent "vm1" and prints the error count.
# $1 holds extra shell code to run first.
run_agent_section() {
    strict_run "
        source '$PABS_DIR/src/lib/backups.sh'
        source '$PABS_DIR/src/lib/ssh.sh'
        source '$PABS_DIR/src/lib/sections.sh'
        WARNINGS=0; ERRORS=0
        log()      { echo \"\$*\"; }
        log_warn() { echo \"WARN \$*\"; : \$(( WARNINGS++ )); }
        log_err()  { echo \"ERR \$*\"; : \$(( ERRORS++ )); }
        LOCAL_STAGE_BASE='$HOST_STAGE'; STAGE_DIR='$HOST_STAGE/tree'
        DATE=d; LOG='$BATS_TEST_TMPDIR/log'; RUN_NOTICES=()
        VM_AGENT_SSH_OPTS=(-o BatchMode=yes); VM_SSH_KEY=''
        VM_AGENTS=('vm1 192.0.2.1 root /opt/pabs-agent/agent.sh')
        ${1:-}
        section_vm_agents
        echo \"errors=\$ERRORS\""
}

# make_haos_agent
# make_agent with the HAOS handler and a fake `ha` CLI whose one snapshot,
# abc123, lies in $HA_BACKUP.
make_haos_agent() {
    make_agent
    export HA_BACKUP="$BATS_TEST_TMPDIR/ha-backup"
    mkdir -p "$HA_BACKUP"
    echo snapshot > "$HA_BACKUP/abc123.tar"
    agent_config "PABS_TYPE=haos
HAOS_BACKUP_DIR='$HA_BACKUP'"
    ha() {
        case " $* " in
            *" backup new "*)  echo '{"slug":"abc123"}' ;;
            *" backup list "*) echo '{"slug":"abc123","name":"pabs-auto-x","date":"2026-01-01T03:00:00+00:00"}' ;;
            *)                 echo '{"version":"1"}' ;;
        esac
    }
    export -f ha
}
