#!/usr/bin/env bats
# =============================================================================
# tests/pabs.bats — PABS automated test suite
#
# Requires: bats-core  (https://github.com/bats-core/bats-core)
#   Install: git clone https://github.com/bats-core/bats-core /opt/bats
#            /opt/bats/install.sh /usr/local
#
# Run:
#   bats tests/pabs.bats
#   bats tests/pabs.bats --tap           # TAP output for CI
#   bats tests/pabs.bats --filter rotate # run only rotation tests
# =============================================================================

load helpers

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Source only the function under test with a minimal stub environment.
# This isolates each function without requiring real USB, SSH, or Proxmox.
_source_manifest() {
    # Minimal stubs required by manifest.sh
    BACKUP_ROOT="$BATS_TEST_TMPDIR/usb/proxmox-backup"
    LOG="$BATS_TEST_TMPDIR/backup.log"
    KEEP_BACKUPS=3
    WARNINGS=0; ERRORS=0
    log()      { echo "[LOG] $*" >> "$LOG"; }
    log_warn() { echo "[WARN] $*" >> "$LOG"; : $(( WARNINGS++ )); }
    log_err()  { echo "[ERR] $*"  >> "$LOG"; : $(( ERRORS++ )); }
    # shellcheck source=../src/lib/backups.sh
    source "$PABS_DIR/src/lib/backups.sh"
    # shellcheck source=../src/helpers/manifest.sh
    source "$PABS_DIR/src/helpers/manifest.sh"
}

_source_core() {
    BACKUP_ROOT="$BATS_TEST_TMPDIR/usb/proxmox-backup"
    LOCAL_STAGE_BASE="$BATS_TEST_TMPDIR/stage"
    LOG="$BATS_TEST_TMPDIR/backup.log"
    LOCK_FILE="$LOCAL_STAGE_BASE/.backup.lock"
    SCRIPT_VERSION="test"
    DISCORD_WEBHOOK=""
    NOTIFY_EMAIL=""
    WARNINGS=0; ERRORS=0
    # shellcheck source=../src/lib/core.sh
    source "$PABS_DIR/src/lib/core.sh"
}

# Create N fake completed backup directories under BACKUP_ROOT
_make_backups() {
    local n="$1"
    mkdir -p "$BACKUP_ROOT"
    for i in $(seq 1 "$n"); do
        local name
        printf -v name "2025-01-%02d_03-00-00" "$i"
        mkdir -p "$BACKUP_ROOT/$name"
        echo "fake" > "$BACKUP_ROOT/$name/MANIFEST.sha256"
    done
}

# ---------------------------------------------------------------------------
# rotate_old_backups — normal operation
# ---------------------------------------------------------------------------

@test "rotate_old_backups: removes excess, keeps KEEP_BACKUPS newest" {
    _source_manifest
    _make_backups 5
    KEEP_BACKUPS=3

    rotate_old_backups

    local remaining
    remaining=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | wc -l)
    [ "$remaining" -eq 3 ]
}

@test "rotate_old_backups: removes oldest first" {
    _source_manifest
    _make_backups 5
    KEEP_BACKUPS=2

    rotate_old_backups

    # Oldest two (day-01, day-02) should be gone; day-04 and day-05 remain
    [ ! -d "$BACKUP_ROOT/2025-01-01_03-00-00" ]
    [ ! -d "$BACKUP_ROOT/2025-01-02_03-00-00" ]
    [ ! -d "$BACKUP_ROOT/2025-01-03_03-00-00" ]
    [   -d "$BACKUP_ROOT/2025-01-04_03-00-00" ]
    [   -d "$BACKUP_ROOT/2025-01-05_03-00-00" ]
}

@test "rotate_old_backups: does nothing when count <= KEEP_BACKUPS" {
    _source_manifest
    _make_backups 2
    KEEP_BACKUPS=3

    rotate_old_backups

    local remaining
    remaining=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | wc -l)
    [ "$remaining" -eq 2 ]
}

@test "rotate_old_backups: nothing to rotate produces no error" {
    _source_manifest
    mkdir -p "$BACKUP_ROOT"
    KEEP_BACKUPS=3

    run rotate_old_backups
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# rotate_old_backups — KEEP_BACKUPS guard (M10)
# ---------------------------------------------------------------------------

@test "rotate_old_backups: KEEP_BACKUPS=0 skips rotation and warns" {
    _source_manifest
    _make_backups 3
    KEEP_BACKUPS=0

    rotate_old_backups

    # All 3 backups must still exist
    local remaining
    remaining=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | wc -l)
    [ "$remaining" -eq 3 ]
    [ "$WARNINGS" -ge 1 ]
}

@test "rotate_old_backups: KEEP_BACKUPS=abc skips rotation and warns" {
    _source_manifest
    _make_backups 3
    KEEP_BACKUPS="abc"

    rotate_old_backups

    local remaining
    remaining=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | wc -l)
    [ "$remaining" -eq 3 ]
    [ "$WARNINGS" -ge 1 ]
}

@test "rotate_old_backups: KEEP_BACKUPS=-1 skips rotation and warns" {
    _source_manifest
    _make_backups 3
    KEEP_BACKUPS="-1"

    rotate_old_backups

    local remaining
    remaining=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | wc -l)
    [ "$remaining" -eq 3 ]
    [ "$WARNINGS" -ge 1 ]
}

# ---------------------------------------------------------------------------
# Manifest generation and verification
# ---------------------------------------------------------------------------

@test "generate_and_verify_manifest: creates MANIFEST.sha256 with correct checksums" {
    _source_manifest
    STAGE_DIR="$BATS_TEST_TMPDIR/stage"
    mkdir -p "$STAGE_DIR"
    echo "hello" > "$STAGE_DIR/file_a.txt"
    echo "world" > "$STAGE_DIR/file_b.txt"

    generate_and_verify_manifest

    [ -f "$STAGE_DIR/MANIFEST.sha256" ]
    ( cd "$STAGE_DIR" && sha256sum --check MANIFEST.sha256 )
}

@test "generate_and_verify_manifest: does not include MANIFEST.sha256 itself in manifest" {
    _source_manifest
    STAGE_DIR="$BATS_TEST_TMPDIR/stage"
    mkdir -p "$STAGE_DIR"
    echo "data" > "$STAGE_DIR/config.txt"

    generate_and_verify_manifest

    # MANIFEST.sha256 must not reference itself (circular checksum)
    run grep "MANIFEST.sha256" "$STAGE_DIR/MANIFEST.sha256"
    [ "$status" -ne 0 ]
}

@test "generate_and_verify_manifest: handles filenames with spaces" {
    _source_manifest
    STAGE_DIR="$BATS_TEST_TMPDIR/stage"
    mkdir -p "$STAGE_DIR"
    echo "content" > "$STAGE_DIR/file with spaces.txt"

    run generate_and_verify_manifest
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# log_err / log_warn — counter safety under set -e (4.11)
# ---------------------------------------------------------------------------

@test "log_err: counter increments without aborting under set -e" {
    _source_core
    ERRORS=0

    # This must not exit the test process even with set -e active
    log_err "test error 1"
    log_err "test error 2"

    [ "$ERRORS" -eq 2 ]
}

@test "log_warn: counter increments correctly" {
    _source_core
    WARNINGS=0

    log_warn "test warning 1"
    log_warn "test warning 2"
    log_warn "test warning 3"

    [ "$WARNINGS" -eq 3 ]
}

@test "log_err: ERRORS starts at 0 and increments from there" {
    _source_core
    ERRORS=0

    log_err "first"
    [ "$ERRORS" -eq 1 ]
    log_err "second"
    [ "$ERRORS" -eq 2 ]
}

# ---------------------------------------------------------------------------
# Config validation (src/lib/validate.sh) — added in 3.5
# ---------------------------------------------------------------------------

_source_validate() {
    USB_MOUNT="/mnt/x"; LOCAL_STAGE_BASE="/var/tmp/x"; BACKUP_ROOT="/mnt/x/p"
    KEEP_BACKUPS=4; BACKUP_ZFS="true"
    RCLONE_KEEP_MIN=1; RCLONE_KEEP_MAX=4; RCLONE_MAX_STORAGE_GB=0
    VM_AGENTS=()
    DIED=""
    log()      { :; }
    log_warn() { echo "WARN: $*"; }
    log_err()  { echo "ERR: $*"; }
    die()      { echo "DIE: $*"; exit 1; }
    # shellcheck source=../src/lib/validate.sh
    source "$PABS_DIR/src/lib/validate.sh"
}

@test "validate_config: passes on a clean config" {
    _source_validate
    run validate_config
    [ "$status" -eq 0 ]
}

@test "validate_config: rejects non-integer KEEP_BACKUPS" {
    _source_validate
    KEEP_BACKUPS="abc"
    run validate_config
    [ "$status" -ne 0 ]
    [[ "$output" == *"KEEP_BACKUPS"* ]]
}

@test "validate_config: rejects invalid BACKUP_ZFS" {
    _source_validate
    BACKUP_ZFS="maybe"
    run validate_config
    [ "$status" -ne 0 ]
    [[ "$output" == *"BACKUP_ZFS"* ]]
}

@test "validate_config: rejects unsafe VM_AGENTS label" {
    _source_validate
    VM_AGENTS=("bad;label 1.2.3.4 root /opt/a.sh")
    run validate_config
    [ "$status" -ne 0 ]
}

@test "validate_config: rejects duplicate VM_AGENTS labels" {
    _source_validate
    VM_AGENTS=("vm1 1.2.3.4 root /opt/a.sh" "vm1 1.2.3.5 root /opt/a.sh")
    run validate_config
    [ "$status" -ne 0 ]
    [[ "$output" == *"duplicate"* ]]
}

@test "validate_config: gpg-key method requires a recipient" {
    _source_validate
    RCLONE_ENCRYPTION_METHOD="gpg-key"
    RCLONE_ENCRYPTION_RECIPIENT=""
    run validate_config
    [ "$status" -ne 0 ]
    [[ "$output" == *"RCLONE_ENCRYPTION_RECIPIENT"* ]]
}

# ---------------------------------------------------------------------------
# Manifest — empty-staging total-failure guard (audit BUG-05, added in 3.6)
# ---------------------------------------------------------------------------

@test "generate_and_verify_manifest: empty staging aborts instead of fabricating a manifest" {
    _source_manifest
    die() { echo "DIE: $*"; exit 1; }
    STAGE_DIR="$BATS_TEST_TMPDIR/stage-empty"
    mkdir -p "$STAGE_DIR"

    # Before the xargs -r fix, an empty stage produced a 1-line manifest for
    # stdin ('-'), defeating the "all sections failed" guard.
    run generate_and_verify_manifest
    [ "$status" -ne 0 ]
    [[ "$output" == *"DIE:"* ]]
    [[ "$output" == *"empty"* ]]
}

@test "generate_and_verify_manifest: dirs-only staging also aborts" {
    _source_manifest
    die() { echo "DIE: $*"; exit 1; }
    STAGE_DIR="$BATS_TEST_TMPDIR/stage-dirs"
    mkdir -p "$STAGE_DIR/etc/pve" "$STAGE_DIR/vm-agents"

    run generate_and_verify_manifest
    [ "$status" -ne 0 ]
    [[ "$output" == *"DIE:"* ]]
}

# ---------------------------------------------------------------------------
# Manifest — post-generation extension for generated docs (audit BUG-08)
# ---------------------------------------------------------------------------

@test "extend_manifest_on_usb: generated docs become covered by --verify" {
    _source_manifest
    FINAL_DIR="$BATS_TEST_TMPDIR/usb/2025-01-01_03-00-00"
    mkdir -p "$FINAL_DIR"
    echo "payload" > "$FINAL_DIR/data.txt"
    ( cd "$FINAL_DIR" && sha256sum ./data.txt > MANIFEST.sha256 )

    # Docs are written after the manifest, exactly like backup.sh does it
    echo "#!/bin/bash" > "$FINAL_DIR/proxmox-restore.sh"
    echo "readme"      > "$FINAL_DIR/README.txt"
    echo "# DR"        > "$FINAL_DIR/DISASTER-RECOVERY.md"

    extend_manifest_on_usb "proxmox-restore.sh" "README.txt" "DISASTER-RECOVERY.md"

    grep -q "proxmox-restore.sh"   "$FINAL_DIR/MANIFEST.sha256"
    grep -q "README.txt"           "$FINAL_DIR/MANIFEST.sha256"
    grep -q "DISASTER-RECOVERY.md" "$FINAL_DIR/MANIFEST.sha256"
    ( cd "$FINAL_DIR" && sha256sum --quiet --check MANIFEST.sha256 )

    # ...and corruption of a generated doc is now detectable
    echo "tampered" > "$FINAL_DIR/README.txt"
    run bash -c "cd '$FINAL_DIR' && sha256sum --quiet --check MANIFEST.sha256"
    [ "$status" -ne 0 ]
}

@test "extend_manifest_on_usb: missing doc warns but does not fail the run" {
    _source_manifest
    FINAL_DIR="$BATS_TEST_TMPDIR/usb/2025-01-02_03-00-00"
    mkdir -p "$FINAL_DIR"
    echo "payload" > "$FINAL_DIR/data.txt"
    ( cd "$FINAL_DIR" && sha256sum ./data.txt > MANIFEST.sha256 )

    run extend_manifest_on_usb "does-not-exist.txt"
    [ "$status" -eq 0 ]
    ( cd "$FINAL_DIR" && sha256sum --quiet --check MANIFEST.sha256 )
}

# ---------------------------------------------------------------------------
# Docker agent — volume capture policy (audit BUG-01/BUG-03, agent v1.1)
# ---------------------------------------------------------------------------

# Source the docker type handler with a stubbed agent environment.
# `docker` is stubbed as a failing shell function so tests are deterministic
# regardless of whether a Docker daemon exists on the test machine.
_source_docker() {
    STAGE_DIR="$BATS_TEST_TMPDIR/agent-stage"
    mkdir -p "$STAGE_DIR"
    WARNINGS=0; ERRORS=0
    STAGED=(); NOTICES=()
    log()      { :; }
    log_warn() { : $(( WARNINGS++ )); }
    log_err()  { : $(( ERRORS++ )); }
    notify_host() { NOTICES+=("$*"); }
    stage_path()  { STAGED+=("$1"); }
    stage_cmd()   { :; }
    stage_write() { :; }
    docker()      { return 1; }
    # shellcheck source=../src/vm-agent/types/docker.sh
    source "$PABS_DIR/src/vm-agent/types/docker.sh"
}

@test "docker _volume_decision: default is include (opt-out model)" {
    _source_docker
    run _volume_decision "postgres_data" "4096"
    [[ "$output" == include* ]]
}

@test "docker _volume_decision: DOCKER_EXCLUDE_VOLUMES skips exactly that volume" {
    _source_docker
    DOCKER_EXCLUDE_VOLUMES="jellyfin_cache, plex_transcode"

    run _volume_decision "jellyfin_cache" "900"
    [[ "$output" == skip* ]]
    run _volume_decision "plex_transcode" "900"
    [[ "$output" == skip* ]]
    run _volume_decision "postgres_data" "900"
    [[ "$output" == include* ]]
}

@test "docker _volume_decision: exclude match is exact, not substring/word-boundary" {
    _source_docker
    # grep -qw would have treated '-' as a word boundary and skipped 'my-db' too
    DOCKER_EXCLUDE_VOLUMES="db"
    run _volume_decision "my-db" "10"
    [[ "$output" == include* ]]
    run _volume_decision "db" "10"
    [[ "$output" == skip* ]]
}

@test "docker _volume_decision: DOCKER_INCLUDE_VOLUMES beats exclude list and cap" {
    _source_docker
    DOCKER_INCLUDE_VOLUMES="postgres_data"
    DOCKER_EXCLUDE_VOLUMES="postgres_data"
    DOCKER_VOLUME_MAX_SIZE_MB=1

    run _volume_decision "postgres_data" "50000"
    [[ "$output" == include* ]]
}

@test "docker _volume_decision: size cap skips oversized volumes loudly-reasoned" {
    _source_docker
    DOCKER_VOLUME_MAX_SIZE_MB=100

    run _volume_decision "big_volume" "500"
    [[ "$output" == skip* ]]
    [[ "$output" == *"DOCKER_VOLUME_MAX_SIZE_MB"* ]]

    run _volume_decision "small_volume" "50"
    [[ "$output" == include* ]]
}

@test "docker _volume_decision: unknown size is INCLUDED even with a cap set (BUG-03)" {
    _source_docker
    DOCKER_VOLUME_MAX_SIZE_MB=100

    # Old behavior defaulted unknown size to 999 → silently skipped.
    run _volume_decision "unmeasurable" "unknown"
    [[ "$output" == include* ]]
}

@test "docker _backup_named_volume: size-probe failure still stages the volume (BUG-03)" {
    _source_docker
    DOCKER_VOLUME_MAX_SIZE_MB=1   # cap active — unknown size must bypass it

    local fake_mount="$BATS_TEST_TMPDIR/vol-mnt"
    mkdir -p "$fake_mount"
    echo "data" > "$fake_mount/db.sqlite"

    # docker inspect resolves; du fails → size unknown
    docker() {
        case "$1" in
            volume) [[ "$2" == "inspect" ]] && { echo "$fake_mount"; return 0; }; return 1 ;;
            ps)     return 0 ;;   # no writers
            *)      return 1 ;;
        esac
    }
    du() { return 1; }

    _backup_named_volume "unmeasurable_vol" "auto"

    [ "${#STAGED[@]}" -eq 1 ]
    [ "${STAGED[0]}" = "$fake_mount" ]
    [ "${#_skipped_volumes[@]}" -eq 0 ]
}

@test "docker _backup_named_volume: cap skip is recorded for notes and host notice" {
    _source_docker
    DOCKER_VOLUME_MAX_SIZE_MB=1

    local fake_mount="$BATS_TEST_TMPDIR/vol-big"
    mkdir -p "$fake_mount"
    dd if=/dev/zero of="$fake_mount/blob" bs=1M count=3 status=none

    docker() {
        case "$1" in
            volume) [[ "$2" == "inspect" ]] && { echo "$fake_mount"; return 0; }; return 1 ;;
            *)      return 1 ;;
        esac
    }

    _backup_named_volume "big_vol" "auto"

    [ "${#STAGED[@]}" -eq 0 ]
    [ "${#_skipped_volumes[@]}" -eq 1 ]
    [[ "${_skipped_volumes[0]}" == "big_vol"* ]]
}

@test "docker _backup_volumes: legacy DOCKER_VOLUME_AUTO_THRESHOLD_MB maps to the new size cap" {
    _source_docker
    DOCKER_VOLUME_AUTO_THRESHOLD_MB=25
    DOCKER_VOLUME_MAX_SIZE_MB=0

    _backup_volumes   # docker stub fails → volume sweep is empty, mapping still runs

    [ "$DOCKER_VOLUME_MAX_SIZE_MB" = "25" ]
    [ "$WARNINGS" -ge 1 ]   # deprecation warning fired
}

@test "docker _backup_volumes: DOCKER_SKIP_VOLUMES=true notifies the host" {
    _source_docker
    DOCKER_SKIP_VOLUMES="true"

    _backup_volumes

    [ "${#NOTICES[@]}" -eq 1 ]
    [[ "${NOTICES[0]}" == *"disabled by config"* ]]
}

# ---------------------------------------------------------------------------
# Environment normalization and dependency probes (src/lib/env.sh) — 3.6.1
#
# Regression cover for the cron failure: root's interactive PATH contains
# /usr/sbin, cron's does not, so blkid vanished and check_usb_mounted blamed
# the drive. These tests fail against 3.6.
# ---------------------------------------------------------------------------

_source_env() {
    # shellcheck source=../src/lib/env.sh
    source "$PABS_DIR/src/lib/env.sh"
}

# Build a fake system where blkid lives in an sbin dir and the rest do not,
# mirroring Debian/Proxmox layout. Returns the two dirs via FAKE_SBIN/FAKE_BIN.
_fake_system_dirs() {
    FAKE_SBIN="$BATS_TEST_TMPDIR/usr/sbin"
    FAKE_BIN="$BATS_TEST_TMPDIR/usr/bin"
    mkdir -p "$FAKE_SBIN" "$FAKE_BIN"

    printf '#!/bin/bash\ncase "$1" in\n  -U) [[ "$2" == "%s" ]] && { echo /dev/sde1; exit 0; }; exit 2 ;;\n  -s) echo ext4 ;;\nesac\n' \
        "aaaabbbb-cccc-dddd-eeee-ffff00001111" > "$FAKE_SBIN/blkid"
    printf '#!/bin/bash\necho /dev/sde1\n' > "$FAKE_BIN/findmnt"
    printf '#!/bin/bash\nexit 0\n'         > "$FAKE_BIN/mountpoint"
    printf '#!/bin/bash\necho aaaabbbb-cccc-dddd-eeee-ffff00001111\n' > "$FAKE_BIN/lsblk"
    chmod +x "$FAKE_SBIN/blkid" "$FAKE_BIN/findmnt" "$FAKE_BIN/mountpoint" "$FAKE_BIN/lsblk"
}

_source_preflight() {
    TARGET_UUID="aaaabbbb-cccc-dddd-eeee-ffff00001111"
    USB_MOUNT="$BATS_TEST_TMPDIR/usb"
    mkdir -p "$USB_MOUNT"
    log()      { echo "LOG: $*"; }
    log_warn() { echo "WARN: $*"; }
    die()      { echo "DIE: $*"; exit 1; }
    # shellcheck source=../src/lib/env.sh
    source "$PABS_DIR/src/lib/env.sh"
    # shellcheck source=../src/lib/preflight.sh
    source "$PABS_DIR/src/lib/preflight.sh"
}

@test "normalize_path: puts the sbin directories on PATH under a cron environment" {
    _source_env
    PATH="/usr/bin:/bin"
    normalize_path
    [[ "$PATH" == *"/usr/sbin"* ]]
    [[ "$PATH" == *"/sbin"* ]]
}

@test "normalize_path: keeps caller directories so custom installs survive" {
    _source_env
    PATH="/opt/rclone/bin:/usr/bin:/bin"
    normalize_path
    [[ "$PATH" == *"/opt/rclone/bin"* ]]
}

@test "normalize_path: does not duplicate directories it already provides" {
    _source_env
    PATH="/usr/sbin:/usr/bin:/bin"
    normalize_path
    [ "$(tr ':' '\n' <<< "$PATH" | grep -c '^/usr/sbin$')" -eq 1 ]
}

@test "normalize_path: is idempotent" {
    _source_env
    PATH="/usr/bin:/bin"
    normalize_path
    local first="$PATH"
    normalize_path
    [ "$PATH" = "$first" ]
}

@test "missing_commands: reports every absent command and fails" {
    _source_env
    run missing_commands bash definitely-not-a-real-binary also-not-real
    [ "$status" -ne 0 ]
    [[ "$output" == *"definitely-not-a-real-binary"* ]]
    [[ "$output" == *"also-not-real"* ]]
    [[ "$output" != *"bash"* ]]
}

@test "missing_commands: succeeds silently when everything is present" {
    _source_env
    run missing_commands bash
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "check_usb_mounted: passes when blkid is reachable" {
    _fake_system_dirs
    _source_preflight
    PATH="$FAKE_SBIN:$FAKE_BIN:$PATH"
    run check_usb_mounted
    [ "$status" -eq 0 ]
}

@test "check_usb_mounted: a missing blkid names blkid, not the drive" {
    _fake_system_dirs
    _source_preflight
    # sbin dropped: exactly what cron does to a Proxmox host
    PATH="$FAKE_BIN:/usr/bin:/bin"
    run check_usb_mounted
    [ "$status" -ne 0 ]
    [[ "$output" == *"blkid"* ]]
    [[ "$output" != *"drive not connected"* ]]
}

@test "check_usb_mounted: an absent UUID still reports the drive" {
    _fake_system_dirs
    _source_preflight
    PATH="$FAKE_SBIN:$FAKE_BIN:$PATH"
    TARGET_UUID="00000000-0000-0000-0000-000000000000"
    run check_usb_mounted
    [ "$status" -ne 0 ]
    [[ "$output" == *"drive not connected"* ]]
}

@test "check_dependencies: names all missing tools in one message" {
    _source_preflight
    PABS_REQUIRED_COMMANDS=(bash no-such-tool-one no-such-tool-two)
    run check_dependencies
    [ "$status" -ne 0 ]
    [[ "$output" == *"no-such-tool-one"* ]]
    [[ "$output" == *"no-such-tool-two"* ]]
}

@test "have_command: absence is logged with its consequence" {
    _source_core
    run have_command no-such-tool "VM definitions NOT backed up"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no-such-tool"* ]]
    [[ "$output" == *"VM definitions NOT backed up"* ]]
}

@test "log: falls back to a local file when the USB log target is gone" {
    _source_core
    LOG="$BATS_TEST_TMPDIR/absent-usb/proxmox-backup/backup.log"
    PABS_FALLBACK_LOG="$BATS_TEST_TMPDIR/pabs-local.log"

    run log "FATAL: drive missing"
    [ "$status" -eq 0 ]
    [[ "$output" != *"No such"* ]]
    grep -q "FATAL: drive missing" "$PABS_FALLBACK_LOG"
}

# ---------------------------------------------------------------------------
# Version reporting (src/lib/env.sh + setup/steps/welcome.sh) — 3.6.1
#
# The wizard used to scrape SCRIPT_VERSION out of config.sh, which never
# defined it, so the banner printed an empty version.
# ---------------------------------------------------------------------------

@test "PABS_VERSION: env.sh defines a non-empty version" {
    _source_env
    [ -n "$PABS_VERSION" ]
    [[ "$PABS_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]
}

@test "PABS_VERSION: backup.sh carries no second version literal" {
    run grep -E '^SCRIPT_VERSION="[0-9]' "$PABS_DIR/backup.sh"
    [ "$status" -ne 0 ]
}

@test "welcome banner: prints the real version, not an empty string" {
    _source_env
    BOLD=""; CYAN=""; RESET=""; DIM=""; GREEN=""
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    clear()  { :; }
    _dim()   { echo "$*"; }
    _pause() { :; }
    # shellcheck source=../src/setup/steps/welcome.sh
    source "$PABS_DIR/src/setup/steps/welcome.sh"

    run _step_welcome
    [ "$status" -eq 0 ]
    [[ "$output" == *"Version: $PABS_VERSION"* ]]
    [[ "$output" != *"Version: "$'\n'* ]]
}

# ---------------------------------------------------------------------------
# VM agent: where the bundle is built
# ---------------------------------------------------------------------------

@test "agent: AGENT_STAGE_BASE holds the bundle and no staging folder stays behind" {
    [ "$(id -u)" -eq 0 ] || skip "the agent runs as root"
    command -v zstd >/dev/null || skip "needs zstd"
    base="$BATS_TEST_TMPDIR/stage"
    weekly="$BATS_TEST_TMPDIR/backups/server/archives/weekly"
    mkdir -p "$base" "$weekly"
    echo world > "$weekly/minecraft_backup_test.tar.zst"
    export PABS_AGENT_ETC_CONFIG="$BATS_TEST_TMPDIR/agent-config" PABS_LEFTOVER_DIRS="$base"
    AGENT_STAGE_BASE="$base" PABS_TYPE="minecraft" MINECRAFT_BASE="$BATS_TEST_TMPDIR/backups"         MINECRAFT_SERVER_BASE="$BATS_TEST_TMPDIR/server" MC_MIN_AGE_MINUTES=0         run bash -c "bash '$PABS_DIR/src/vm-agent/agent.sh' --bundle-output /tmp/pabs-bundle-test 2>/dev/null"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$base/pabs-bundle-test.tar.zst" ]
    [ -s "$base/pabs-bundle-test.tar.zst" ]
    [ -z "$(find "$base" -maxdepth 1 \( -name 'pabs-agent-*' -o -name '*.tmp' \))" ]
}

# ---------------------------------------------------------------------------
# VM agent: sourcing for tests
# ---------------------------------------------------------------------------

@test "agent: sourcing agent.sh defines the helpers without running a backup" {
    strict_run "source '$PABS_DIR/src/vm-agent/agent.sh'; declare -F stage_path"
    [ "$status" -eq 0 ]
    [ "$output" = "stage_path" ]
}

# ---------------------------------------------------------------------------
# Which directories count as backups
# ---------------------------------------------------------------------------

@test "rotate_old_backups: leaves directories that are not date-named alone" {
    _source_manifest
    _make_backups 2
    mkdir -p "$BACKUP_ROOT/0-manual-copy" "$BACKUP_ROOT/2025-01-09_03-00-00.tmp"
    KEEP_BACKUPS=1

    rotate_old_backups

    [ -d "$BACKUP_ROOT/0-manual-copy" ]
    [ -d "$BACKUP_ROOT/2025-01-02_03-00-00" ]
    [ ! -d "$BACKUP_ROOT/2025-01-01_03-00-00" ]
}

@test "backup age check: ignores an interrupted transfer and foreign folders" {
    local root="$BATS_TEST_TMPDIR/root"
    mkdir -p "$root/2025-01-01_03-00-00" "$root/2025-02-01_03-00-00.tmp" "$root/zzz-notes"
    strict_run "
        source '$PABS_DIR/src/lib/backups.sh'
        source '$PABS_DIR/src/lib/usb_health.sh'
        _ok() { echo \"\$*\"; }; _warn() { echo \"\$*\"; }; _fail() { echo \"\$*\"; }
        _usb_backup_age_check '$root'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"days ago"* ]]
    [[ "$output" != *".tmp"* ]]
    [[ "$output" != *"zzz-notes"* ]]
}

# ---------------------------------------------------------------------------
# SSH options per agent label
# ---------------------------------------------------------------------------

@test "vm_ssh_opts: a per-label key beats the shared key, dashes and dots map to underscores" {
    strict_run "
        source '$PABS_DIR/src/lib/ssh.sh'
        VM_AGENT_SSH_OPTS=(-o BatchMode=yes); VM_SSH_KEY=/k/shared; VM_SSH_KEY_my_vm_lan=/k/own
        vm_ssh_opts my-vm.lan; echo \"\${VM_SSH_OPTS[*]}\"
        vm_ssh_opts other;     echo \"\${VM_SSH_OPTS[*]}\""
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "-o BatchMode=yes -i /k/own" ]
    [ "${lines[1]}" = "-o BatchMode=yes -i /k/shared" ]
}

@test "section_vm_agents: a label with a dot does not abort the run" {
    mkdir -p "$BATS_TEST_TMPDIR/stage/tree"
    strict_run "
        source '$PABS_DIR/src/lib/backups.sh'
        [ ! -f '$PABS_DIR/src/lib/ssh.sh' ] || source '$PABS_DIR/src/lib/ssh.sh'
        source '$PABS_DIR/src/lib/sections.sh'
        log() { echo \"\$*\"; }; log_warn() { log \"\$*\"; }; log_err() { log \"\$*\"; }
        ssh() { return 255; }
        LOCAL_STAGE_BASE='$BATS_TEST_TMPDIR/stage'; STAGE_DIR=\"\$LOCAL_STAGE_BASE/tree\"
        DATE=d; LOG='$BATS_TEST_TMPDIR/log'; RUN_NOTICES=()
        VM_AGENT_SSH_OPTS=(-o BatchMode=yes); VM_SSH_KEY=''
        VM_AGENTS=('web.lan 192.0.2.1 root /opt/pabs-agent/agent.sh')
        section_vm_agents"
    [ "$status" -eq 0 ]
    [[ "$output" == *"[web.lan] Cannot connect"* ]]
}

# ---------------------------------------------------------------------------
# Offsite encryption mode
# ---------------------------------------------------------------------------

@test "offsite_encryption_mode: gpg-key with a recipient, else passphrase, else none" {
    strict_run "
        source '$PABS_DIR/src/lib/offsite.sh'
        offsite_encryption_mode
        RCLONE_ENCRYPTION_PASSWORD=x; offsite_encryption_mode
        RCLONE_ENCRYPTION_METHOD=gpg-key; offsite_encryption_mode
        RCLONE_ENCRYPTION_RECIPIENT=a@example.com; offsite_encryption_mode"
    [ "$status" -eq 0 ]
    [ "$output" = $'none\nsymmetric\nsymmetric\ngpg-key' ]
}

# ---------------------------------------------------------------------------
# Run lock
# ---------------------------------------------------------------------------

# Prelude for a child shell that sources core.sh with alerts captured.
_core_child() {
    echo "
        LOCAL_STAGE_BASE='$BATS_TEST_TMPDIR/stage'; LOG='$BATS_TEST_TMPDIR/log'
        LOCK_FILE=\"\$LOCAL_STAGE_BASE/.backup.lock\"; WARNINGS=0; ERRORS=0
        source '$PABS_DIR/src/lib/core.sh'
        dispatch_alert() { echo \"ALERT: \$*\"; }"
}

@test "acquire_lock: a rejected run alerts once and keeps the lock file" {
    mkdir -p "$BATS_TEST_TMPDIR/stage"
    echo owner > "$BATS_TEST_TMPDIR/stage/.backup.lock"
    strict_run "$(_core_child)
        flock() { return 1; }
        acquire_lock"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^ALERT:' <<< "$output")" -eq 1 ]
    [[ "$output" == *"ALERT: SKIPPED"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/stage/.backup.lock")" = "owner" ]
}

@test "release_lock: keeps the lock file after the owner finishes" {
    strict_run "$(_core_child)
        flock() { return 0; }
        acquire_lock
        release_lock"
    [ "$status" -eq 0 ]
    [ -f "$BATS_TEST_TMPDIR/stage/.backup.lock" ]
}

@test "release_lock: does nothing in a run that never took the lock" {
    strict_run "$(_core_child)
        flock() { echo FLOCK; }
        release_lock"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "lock_is_held: true only while a process holds the lock, not for a leftover file" {
    command -v flock >/dev/null || skip "needs flock"
    local lock="$BATS_TEST_TMPDIR/lock"
    : > "$lock"
    strict_run "
        source '$PABS_DIR/src/lib/backups.sh'
        if lock_is_held '$lock'; then echo held; else echo free; fi
        exec 7>>'$lock'; flock -n 7
        if lock_is_held '$lock'; then echo held; else echo free; fi"
    [ "$status" -eq 0 ]
    [ "$output" = $'free\nheld' ]
}

@test "pabs-status: a leftover lock file is not reported as a running backup" {
    : > "$BATS_TEST_TMPDIR/lock"
    strict_run "
        source '$PABS_DIR/src/lib/backups.sh'
        flock() { return 0; }
        _ok() { echo \"OK \$*\"; }; _warn() { echo \"WARN \$*\"; }
        LOCK_FILE='$BATS_TEST_TMPDIR/lock'
        eval \"\$(sed -n '/--- Lock ---/,/^# Summary/p' '$PABS_DIR/pabs-status.sh')\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK No backup running"* ]]
    [[ "$output" != *"WARN"* ]]
}

# ---------------------------------------------------------------------------
# Whole backup runs in a sandbox
# ---------------------------------------------------------------------------

@test "backup.sh: removes an interrupted transfer left by an earlier run" {
    make_sandbox
    mkdir -p "$SB_ROOT/2025-01-01_03-00-00.tmp" "$SB_ROOT/notes.tmp"

    run_backup

    [ "$status" -eq 0 ]
    [ ! -e "$SB_ROOT/2025-01-01_03-00-00.tmp" ]
    [ -d "$SB_ROOT/notes.tmp" ]
}

@test "backup.sh: --dry-run never purges a backup, even with a full USB" {
    make_sandbox
    sandbox_backup 2025-01-01_03-00-00
    sandbox_backup 2025-01-02_03-00-00
    export SB_USB_FREE_KB=1

    run_backup --dry-run

    [ "$status" -eq 0 ]
    [ -d "$SB_ROOT/2025-01-01_03-00-00" ]
    [ -d "$SB_ROOT/2025-01-02_03-00-00" ]
}

@test "backup.sh: purges for space only after staging" {
    make_sandbox
    sandbox_backup 2025-01-01_03-00-00
    sandbox_backup 2025-01-02_03-00-00
    export SB_USB_FULL_WHILE=2025-01-01_03-00-00

    run_backup

    [ "$status" -eq 0 ]
    [ ! -d "$SB_ROOT/2025-01-01_03-00-00" ]
    [ -d "$SB_ROOT/2025-01-02_03-00-00" ]
    [[ "$output" == *"Manifest written"*"Auto-purging"* ]]
}

@test "backup.sh: compares the real staged size with the free USB space" {
    make_sandbox
    sandbox_backup 2025-01-01_03-00-00
    sandbox_backup 2025-01-02_03-00-00
    export SB_USB_FREE_KB=900000000 SB_STAGE_KB=950000000

    run_backup

    [ "$status" -ne 0 ]
    [[ "$output" == *"Still not enough USB space"* ]]
    [ -d "$SB_ROOT/2025-01-02_03-00-00" ]
    [ "$(find "$SB_ROOT" -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 1 ]
}

@test "backup.sh: --dry-run writes nothing and sends nothing" {
    make_sandbox
    sandbox_backup 2025-01-01_03-00-00
    rmdir "$SB_STAGE"
    # A failing health signal, which alerts on a real run
    dmesg() { echo "I/O error, dev sdz, sector 1"; }
    export -f dmesg
    local before after
    before=$(find "$SB" -printf '%p %s %T@\n' | sort)

    run_backup --dry-run

    after=$(find "$SB" -printf '%p %s %T@\n' | sort)
    [ "$status" -eq 0 ]
    [ "$before" = "$after" ]
}

@test "check_usb_mounted: --dry-run does not write to the USB" {
    _fake_system_dirs
    _source_preflight
    PATH="$FAKE_SBIN:$FAKE_BIN:$PATH"
    DRY_RUN=true
    touch() { echo "TOUCH $*"; return 1; }

    run check_usb_mounted

    [ "$status" -eq 0 ]
    [[ "$output" != *"TOUCH"* ]]
}

# ---------------------------------------------------------------------------
# Complete and incomplete backups
# ---------------------------------------------------------------------------

@test "rotate_old_backups: keeps the newest backup that has data for every agent" {
    _source_manifest
    VM_AGENTS=("vm1 192.0.2.1 root /a.sh")
    _make_backups 3
    mkdir -p "$BACKUP_ROOT/2025-01-01_03-00-00/vm-agents/vm1" \
             "$BACKUP_ROOT/2025-01-02_03-00-00/vm-agents/vm1"
    echo bundle > "$BACKUP_ROOT/2025-01-01_03-00-00/vm-agents/vm1/b.tar.zst"
    KEEP_BACKUPS=1

    rotate_old_backups

    [ -d "$BACKUP_ROOT/2025-01-01_03-00-00" ]
    [ ! -d "$BACKUP_ROOT/2025-01-02_03-00-00" ]
    [ -d "$BACKUP_ROOT/2025-01-03_03-00-00" ]
}

@test "rotate_old_backups: a backup with an INCOMPLETE marker does not replace a complete one" {
    _source_manifest
    _make_backups 2
    : > "$BACKUP_ROOT/2025-01-02_03-00-00/INCOMPLETE"
    KEEP_BACKUPS=1

    rotate_old_backups

    [ -d "$BACKUP_ROOT/2025-01-01_03-00-00" ]
    [ -d "$BACKUP_ROOT/2025-01-02_03-00-00" ]
}

@test "backup.sh: the space purge skips the newest complete backup" {
    make_sandbox
    sandbox_config 'VM_AGENTS=("vm1 192.0.2.1 root /a.sh")'
    sandbox_backup 2025-01-01_03-00-00 vm1
    sandbox_backup 2025-01-02_03-00-00
    export SB_USB_FULL_WHILE=2025-01-02_03-00-00

    run_backup

    [ "$status" -eq 0 ]
    [ -d "$SB_ROOT/2025-01-01_03-00-00" ]
    [ ! -d "$SB_ROOT/2025-01-02_03-00-00" ]
}

@test "backup.sh: a run with a failed agent commits a backup marked INCOMPLETE" {
    make_sandbox
    sandbox_config 'VM_AGENTS=("vm1 192.0.2.1 root /a.sh")'
    export SB_FAIL_AGENTS=vm1

    run_backup

    [ "$status" -eq 1 ]
    local backup
    backup=$(find "$SB_ROOT" -mindepth 1 -maxdepth 1 -type d)
    [ -f "$backup/INCOMPLETE" ]
    grep -q 'INCOMPLETE' "$backup/MANIFEST.sha256"
}

@test "generate_and_verify_manifest: an INCOMPLETE marker alone is not a backup" {
    _source_manifest
    die() { echo "DIE: $*"; exit 1; }
    STAGE_DIR="$BATS_TEST_TMPDIR/stage-marker"
    mkdir -p "$STAGE_DIR"
    mark_incomplete "all sections failed"

    run generate_and_verify_manifest

    [ "$status" -ne 0 ]
    [[ "$output" == *"DIE:"* ]]
}

# ---------------------------------------------------------------------------
# Offsite pruning
# ---------------------------------------------------------------------------

_source_offsite() {
    stub_logger
    stub_rclone
    BACKUP_ROOT="$BATS_TEST_TMPDIR/usb/proxmox-backup"
    LOG="$BATS_TEST_TMPDIR/offsite.log"
    mkdir -p "$BACKUP_ROOT"
    RCLONE_KEEP_MIN=1; RCLONE_KEEP_MAX=0; RCLONE_MAX_STORAGE_GB=0
    dispatch_alert() { echo "ALERT: $*"; }
    source "$PABS_DIR/src/lib/backups.sh"
    source "$PABS_DIR/src/lib/offsite.sh"
}

@test "_offsite_prune: archives the count rule marks also count towards the storage cap" {
    _source_offsite
    local day
    for day in 01 02 03 04 05 06; do remote_archive "$day"; done
    RCLONE_KEEP_MAX=4
    RCLONE_MAX_STORAGE_GB=4

    _offsite_prune remote:pabs

    [ "$(remote_days)" = "03 04 05 06 " ]
}

@test "_offsite_prune: files that are not PABS archives do not count towards the cap" {
    _source_offsite
    remote_archive 01
    remote_archive 02
    echo 50 > "$REMOTE/holiday-photos.zip"
    RCLONE_MAX_STORAGE_GB=3

    _offsite_prune remote:pabs

    [ "$(remote_days)" = "01 02 " ]
}

@test "_offsite_prune: never removes the new upload or the last complete one, and says so" {
    _source_offsite
    remote_archive 01 2
    remote_archive 02 2
    remote_archive 03 2
    echo "2025-01-01_03-00-00.tar.zst" > "$BACKUP_ROOT/.offsite-last-complete"
    RCLONE_KEEP_MAX=1
    RCLONE_MAX_STORAGE_GB=3

    run _offsite_prune remote:pabs "2025-01-03_03-00-00.tar.zst"

    [ "$status" -eq 0 ]
    [ "$(remote_days)" = "01 03 " ]
    [[ "$output" == *"ALERT: "*"RCLONE_MAX_STORAGE_GB=3"* ]]
}

@test "_offsite_prune: the count limit removes the oldest unprotected archive" {
    _source_offsite
    local day
    for day in 01 02 03 04; do remote_archive "$day"; done
    echo "2025-01-01_03-00-00.tar.zst" > "$BACKUP_ROOT/.offsite-last-complete"
    RCLONE_KEEP_MAX=3

    _offsite_prune remote:pabs "2025-01-04_03-00-00.tar.zst"

    [ "$(remote_days)" = "01 03 04 " ]
}

@test "_offsite_make_room: frees room for the upload and keeps the last complete archive" {
    _source_offsite
    remote_archive 01 2
    remote_archive 02 2
    echo "2025-01-01_03-00-00.tar.zst" > "$BACKUP_ROOT/.offsite-last-complete"
    RCLONE_MAX_STORAGE_GB=4

    _offsite_make_room remote:pabs $(( 2 * 1073741824 ))

    [ "$(remote_days)" = "01 " ]
}

@test "_offsite_make_room: keeps the newest archive while no complete one is recorded" {
    _source_offsite
    remote_archive 01 2
    remote_archive 02 2
    RCLONE_MAX_STORAGE_GB=4

    _offsite_make_room remote:pabs $(( 3 * 1073741824 ))

    [ "$(remote_days)" = "02 " ]
}

@test "_offsite_make_room: removes nothing while the upload fits, or without a cap" {
    _source_offsite
    remote_archive 01 1
    remote_archive 02 1
    RCLONE_MAX_STORAGE_GB=4
    _offsite_make_room remote:pabs 1073741824
    RCLONE_MAX_STORAGE_GB=0
    _offsite_make_room remote:pabs $(( 9 * 1073741824 ))

    [ "$(remote_days)" = "01 02 " ]
}

_replace_case() {
    _source_offsite
    DATE=2025-01-09_03-00-00
    FINAL_DIR="$BACKUP_ROOT/$DATE"
    mkdir -p "$FINAL_DIR"
    VM_AGENTS=()
    remote_archive 01 3
    echo "2025-01-01_03-00-00.tar.zst" > "$BACKUP_ROOT/.offsite-last-complete"
    RCLONE_MAX_STORAGE_GB=4
    RCLONE_REPLACE_WHEN_FULL=true
}

@test "_offsite_make_room: replaces the last complete archive when enabled, and says so" {
    _replace_case

    run _offsite_make_room remote:pabs $(( 3 * 1073741824 ))

    [ "$status" -eq 0 ]
    [ -z "$(ls -A "$REMOTE")" ]
    [ ! -e "$BACKUP_ROOT/.offsite-last-complete" ]
    [[ "$output" == *"ALERT: "*"no complete offsite copy"* ]]
}

@test "_offsite_make_room: an incomplete backup never replaces the last complete archive" {
    _replace_case
    : > "$FINAL_DIR/INCOMPLETE"

    _offsite_make_room remote:pabs $(( 3 * 1073741824 ))

    [ "$(remote_days)" = "01 " ]
}

@test "_offsite_make_room: removes nothing for an archive that cannot fit under the cap" {
    _replace_case

    _offsite_make_room remote:pabs $(( 5 * 1073741824 ))

    [ "$(remote_days)" = "01 " ]
}

@test "_offsite_make_room: keeps the last complete archive unless replacing is enabled" {
    _replace_case
    unset RCLONE_REPLACE_WHEN_FULL

    _offsite_make_room remote:pabs $(( 3 * 1073741824 ))

    [ "$(remote_days)" = "01 " ]
}

@test "validate_config: rejects a replace setting that is not true or false" {
    make_sandbox
    sandbox_config 'RCLONE_REPLACE_WHEN_FULL=yes'

    run_backup

    [ "$status" -ne 0 ]
    [[ "$output" == *"RCLONE_REPLACE_WHEN_FULL must be"* ]]
}

@test "offsite_sync: remembers the upload of a complete backup, not of an incomplete one" {
    _source_offsite
    RCLONE_REMOTE=remote:pabs
    RCLONE_EXTRA_OPTS=""
    LOCAL_STAGE_BASE="$BATS_TEST_TMPDIR/stage"
    tar() { echo x; }
    zstd() { cat; }

    DATE=2025-01-01_03-00-00
    FINAL_DIR="$BACKUP_ROOT/$DATE"
    mkdir -p "$FINAL_DIR"
    offsite_sync
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-01_03-00-00.tar.zst" ]

    DATE=2025-01-02_03-00-00
    FINAL_DIR="$BACKUP_ROOT/$DATE"
    mkdir -p "$FINAL_DIR"
    : > "$FINAL_DIR/INCOMPLETE"
    offsite_sync
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-01_03-00-00.tar.zst" ]
}

# ---------------------------------------------------------------------------
# Failed USB verification
# ---------------------------------------------------------------------------

@test "backup.sh: a failed USB verification sets the backup aside, with no upload and no rotation" {
    make_sandbox
    stub_rclone
    sandbox_config 'KEEP_BACKUPS=1'
    sandbox_config 'RCLONE_REMOTE="remote:pabs"'
    sandbox_backup 2025-01-01_03-00-00
    sandbox_backup 2025-01-02_03-00-00.bad
    export SB_CORRUPT=1

    run_backup

    [ "$status" -eq 1 ]
    [ -d "$SB_ROOT/2025-01-01_03-00-00" ]
    [ ! -e "$SB_ROOT/2025-01-02_03-00-00.bad" ]
    [ "$(find "$SB_ROOT" -mindepth 1 -maxdepth 1 -type d -name '*.bad' | wc -l)" -eq 1 ]
    [ "$(find "$SB_ROOT" -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 2 ]
    [ -z "$(ls -A "$REMOTE")" ]
    grep -q 'verification FAILED' "$SB_ALERTS"
}

@test "verify_manifest_on_usb: drops each file from the page cache before reading it" {
    _source_manifest
    FINAL_DIR="$BATS_TEST_TMPDIR/final"
    mkdir -p "$FINAL_DIR/sub"
    echo a > "$FINAL_DIR/one"
    echo b > "$FINAL_DIR/sub/two words"
    ( cd "$FINAL_DIR" && sha256sum ./one "./sub/two words" > MANIFEST.sha256 )
    local calls="$BATS_TEST_TMPDIR/calls"
    sync()      { echo sync >> "$calls"; }
    dd()        { echo "dd $*" >> "$calls"; }
    sha256sum() { echo check >> "$calls"; command sha256sum "$@"; }

    verify_manifest_on_usb

    [ "$(head -1 "$calls")" = "sync" ]
    [ "$(tail -1 "$calls")" = "check" ]
    grep -qF "dd if=$FINAL_DIR/one iflag=nocache count=0" "$calls"
    grep -qF "dd if=$FINAL_DIR/sub/two words iflag=nocache count=0" "$calls"
    [ "$(grep -c '^dd ' "$calls")" -eq 3 ]
}

# ---------------------------------------------------------------------------
# Which drive is mounted
# ---------------------------------------------------------------------------

@test "check_usb_mounted: rejects a different drive at the mount point" {
    _fake_system_dirs
    _source_preflight
    PATH="$FAKE_SBIN:$FAKE_BIN:$PATH"
    # The target is connected (blkid finds it) but another partition is mounted.
    printf '#!/bin/bash\necho 11111111-2222-3333-4444-555555555555\n' > "$FAKE_BIN/lsblk"

    run check_usb_mounted

    [ "$status" -ne 0 ]
    [[ "$output" == *"is not the TARGET_UUID drive"* ]]
    [[ "$output" == *"blkid -s UUID -o value /dev/sde1"* ]]
}

@test "check_usb_mounted: accepts the UUID of the LUKS container under the mounted filesystem" {
    _fake_system_dirs
    _source_preflight
    PATH="$FAKE_SBIN:$FAKE_BIN:$PATH"
    printf '#!/bin/bash\n[[ "$*" == "-nso UUID /dev/sde1" ]] || exit 1\nprintf "%%s\n" 99999999-0000-0000-0000-000000000000 AAAABBBB-CCCC-DDDD-EEEE-FFFF00001111 ""\n' \
        > "$FAKE_BIN/lsblk"

    run check_usb_mounted

    [ "$status" -eq 0 ]
}

@test "_usb_check_ro_remount: errors=remount-ro on a read-write mount is not read-only" {
    strict_run "
        source '$PABS_DIR/src/lib/usb_health.sh'
        _ok() { echo \"OK \$*\"; }; _fail() { echo \"FAIL \$*\"; }
        findmnt() { echo rw,relatime,errors=remount-ro; }
        _usb_check_ro_remount /nowhere
        findmnt() { echo ro,relatime; }
        _usb_check_ro_remount /nowhere || echo DETECTED"
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" == "OK "* ]]
    [[ "$output" == *"FAIL "*"DETECTED"* ]]
}

@test "offsite_sync: incomplete runs keep the previous archive while no complete upload is recorded" {
    _source_offsite
    RCLONE_REMOTE=remote:pabs
    RCLONE_EXTRA_OPTS=""
    RCLONE_KEEP_MAX=1
    LOCAL_STAGE_BASE="$BATS_TEST_TMPDIR/stage"
    tar() { echo x; }
    zstd() { cat; }
    remote_archive 01

    local day
    for day in 02 03; do
        DATE="2025-01-${day}_03-00-00"
        FINAL_DIR="$BACKUP_ROOT/$DATE"
        mkdir -p "$FINAL_DIR"
        : > "$FINAL_DIR/INCOMPLETE"
        offsite_sync
    done

    [ "$(remote_days)" = "01 03 " ]
}

@test "backup.sh: the space purge removes set-aside backups before any good one" {
    make_sandbox
    sandbox_backup 2025-01-01_03-00-00
    sandbox_backup 2025-01-02_03-00-00
    sandbox_backup 2025-01-03_03-00-00.bad
    export SB_USB_FULL_WHILE=2025-01-03_03-00-00.bad

    run_backup

    [ "$status" -eq 0 ]
    [ ! -e "$SB_ROOT/2025-01-03_03-00-00.bad" ]
    [ -d "$SB_ROOT/2025-01-01_03-00-00" ]
    [ -d "$SB_ROOT/2025-01-02_03-00-00" ]
}

@test "update-agents: the scp fallback passes a -p port as a Port option" {
    local app="$BATS_TEST_TMPDIR/app"
    mkdir -p "$app"
    cp -r "$PABS_DIR/update-agents.sh" "$PABS_DIR/src" "$app/"
    printf '%s\n' 'VM_AGENTS=("vm1 192.0.2.1 root /opt/pabs-agent/agent.sh")' \
        'VM_AGENT_SSH_OPTS=(-p 2222 -o BatchMode=yes)' > "$app/config.sh"
    export CALLS="$BATS_TEST_TMPDIR/calls"
    ssh() { [[ "$*" != *"command -v rsync"* ]]; }
    scp() { echo "$*" >> "$CALLS"; }
    export -f ssh scp

    run bash "$app/update-agents.sh"

    [ "$status" -eq 0 ]
    grep -q -- '-o Port=2222 -o BatchMode=yes' "$CALLS"
    ! grep -qE -- '(^| )-p ' "$CALLS"
}

@test "backup.sh: --dry-run checks that each agent answers over SSH, without running it" {
    make_sandbox
    sandbox_config 'VM_AGENTS=("vm1 192.0.2.1 root /a.sh" "vm2 192.0.2.2 root /a.sh")'
    export CALLS="$BATS_TEST_TMPDIR/ssh-calls"
    ssh() {
        echo "$*" >> "$CALLS"
        [[ "$*" != *192.0.2.2* ]]
    }
    export -f ssh

    run_backup --dry-run

    [ "$status" -eq 1 ]
    [[ "$output" == *"[vm1] reachable"* ]]
    [[ "$output" == *"[vm2] Cannot connect"* ]]
    [ "$(grep -c ' exit$' "$CALLS")" -eq 2 ]
    [ "$(wc -l < "$CALLS")" -eq 2 ]
    grep -q -- '-o StrictHostKeyChecking=yes' "$CALLS"
    [ ! -e "$SB_ROOT" ]
}

# ---------------------------------------------------------------------------
# Agent install and update
# ---------------------------------------------------------------------------

@test "install-agent: keeps the config next to the agent and copies without --delete" {
    make_guest
    echo 'EXTRA_PATHS="/opt/app"' > "$GUEST/config"

    install_agent

    [ "$status" -eq 0 ]
    [ "$(cat "$GUEST/config")" = 'EXTRA_PATHS="/opt/app"' ]
    grep -q '^rsync .*--exclude=/config' "$CALLS"
    ! grep -q -- '--delete' "$CALLS"
}

@test "install-agent: writes no template over an /etc config, and --set edits that file" {
    make_guest
    echo 'EXTRA_PATHS="/opt/app"' > "$PABS_AGENT_ETC_CONFIG"
    chmod 644 "$PABS_AGENT_ETC_CONFIG"

    install_agent --set MC_KEEP_WEEKLY=2

    [ "$status" -eq 0 ]
    [ ! -e "$GUEST/config" ]
    [ "$(config_value "$PABS_AGENT_ETC_CONFIG" EXTRA_PATHS)" = "/opt/app" ]
    [ "$(config_value "$PABS_AGENT_ETC_CONFIG" MC_KEEP_WEEKLY)" = "2" ]
    [[ "$(uname -s)" != Linux ]] || [ "$(stat -c %a "$PABS_AGENT_ETC_CONFIG")" = "600" ]
}

@test "update-agents: keeps the guest config and copies without --delete" {
    make_guest
    cp -r "$PABS_DIR/src/vm-agent/." "$GUEST/"
    echo 'EXTRA_PATHS="/opt/app"' > "$GUEST/config"
    printf '\nVM_AGENTS=("vm1 192.0.2.1 root %s/agent.sh")\n' "$GUEST" >> "$APP/config.sh"

    run bash "$APP/update-agents.sh"
    [ "$status" -eq 0 ]
    run bash "$APP/update-agents.sh" --dry-run
    [ "$status" -eq 0 ]

    [ "$(cat "$GUEST/config")" = 'EXTRA_PATHS="/opt/app"' ]
    [ "$(grep -c '^rsync .*--exclude=/config' "$CALLS")" -eq 2 ]
    ! grep -q -- '--delete' "$CALLS"
}

@test "update-agents: a dry run does not call rsync for a guest without it" {
    make_guest
    cp -r "$PABS_DIR/src/vm-agent/." "$GUEST/"
    printf '
VM_AGENTS=("vm1 192.0.2.1 root %s/agent.sh")
' "$GUEST" >> "$APP/config.sh"
    ssh() { [[ "${*: -1}" != "command -v rsync"* ]]; }
    export -f ssh

    run bash "$APP/update-agents.sh" --dry-run

    [ "$status" -eq 0 ]
    [[ "$output" == *"would copy"*"with scp"* ]]
    ! grep -q '^rsync ' "$CALLS" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Writing config.sh and agent configs
# ---------------------------------------------------------------------------

# The value every writer has to keep byte for byte.
_tricky_value() { printf '%s' "pa\$\$word \$HOME \`id\` \"q\" 'single' a|b&c\\d #x"; }

_source_config_editor() {
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    source "$PABS_DIR/src/setup/config_editor.sh"
}

@test "_cfg_set: a value with shell metacharacters reads back unchanged" {
    _source_config_editor
    local value
    value=$(_tricky_value)

    _cfg_set RCLONE_ENCRYPTION_PASSWORD "$value"

    [ "$(config_value "$CONFIG" RCLONE_ENCRYPTION_PASSWORD)" = "$value" ]
    [ "$(_cfg_get RCLONE_ENCRYPTION_PASSWORD)" = "$value" ]
    [ "$(grep -c '^RCLONE_ENCRYPTION_PASSWORD=' "$CONFIG")" -eq 1 ]
}

@test "_cfg_set: changes only the line of the key it sets" {
    _source_config_editor
    sed -i 's/^RCLONE_ENCRYPTION_PASSWORD=.*/RCLONE_ENCRYPTION_PASSWORD="ab$$cd"/' "$CONFIG"
    cp "$CONFIG" "$CONFIG.orig"

    _cfg_set RCLONE_REMOTE "remote:pabs"
    _cfg_set_raw KEEP_BACKUPS 7

    run diff "$CONFIG.orig" "$CONFIG"
    [ "$(grep -c '^>' <<< "$output")" -eq 2 ]
    grep -qxF 'RCLONE_ENCRYPTION_PASSWORD="ab$$cd"' "$CONFIG"
}

@test "_cfg_set: fails and keeps the file when the value would not read back" {
    _source_config_editor
    printf '\nSPLIT="one\ntwo"\n' >> "$CONFIG"
    cp "$CONFIG" "$CONFIG.orig"

    run _cfg_set SPLIT new

    [ "$status" -ne 0 ]
    cmp "$CONFIG" "$CONFIG.orig"
    [ -z "$(find "$BATS_TEST_TMPDIR" -name 'config.sh.new.*')" ]
}

@test "_cfg_append_vm_agent: fills an empty array, then extends it" {
    _source_config_editor

    _cfg_append_vm_agent "a  192.0.2.1  root  /a.sh"
    _cfg_append_vm_agent "b  192.0.2.2  root  /b.sh"

    [ "$(_cfg_vm_agents)" = $'a  192.0.2.1  root  /a.sh\nb  192.0.2.2  root  /b.sh' ]
}

@test "install-agent: --set stores a value literally and keeps it out of ssh arguments" {
    make_guest
    local value
    value=$(_tricky_value)

    install_agent --set "HAOS_BACKUP_PASSWORD=$value"

    [ "$status" -eq 0 ]
    [ "$(config_value "$GUEST/config" HAOS_BACKUP_PASSWORD)" = "$value" ]
    ! grep -q 'pa\$\$word' "$CALLS"
}

@test "expanding_secrets: names double-quoted secrets the shell changes, never the value" {
    local file="$BATS_TEST_TMPDIR/config.sh"
    printf '%s\n' 'RCLONE_ENCRYPTION_PASSWORD="ab$cd"' 'PORTAINER_TOKEN="ab\$cd"' \
        "HAOS_BACKUP_PASSWORD='ab\$cd'" 'DISCORD_WEBHOOK="https://x" # costs $5' \
        'MY_SECRET="a`b`"' 'VM_SSH_KEY="$HOME/k"' > "$file"
    source "$PABS_DIR/src/lib/validate.sh"

    run expanding_secrets "$file"

    [ "$output" = $'RCLONE_ENCRYPTION_PASSWORD\nMY_SECRET' ]
    run warn_expanding_secrets "$file" echo
    [[ "$output" != *'ab$cd'* ]]
}

# ---------------------------------------------------------------------------
# Agent registration
# ---------------------------------------------------------------------------

# Runs the wizard's "add a VM" dialog with the given answers, against a fake
# installer that records its arguments and stdin.
_wizard_add_vm() {
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    export WIZ_ARGS="$BATS_TEST_TMPDIR/args" WIZ_STDIN="$BATS_TEST_TMPDIR/stdin"
    INSTALL_AGENT="$BATS_TEST_TMPDIR/fake-install.sh"
    printf '%s\n' 'printf "%s\n" "$*" > "$WIZ_ARGS"' \
        '[[ "$*" != *--set-stdin* ]] || cat > "$WIZ_STDIN"' \
        "exit ${WIZ_RC:-0}" > "$INSTALL_AGENT"
    source "$PABS_DIR/src/setup/ui.sh"
    source "$PABS_DIR/src/setup/config_editor.sh"
    source "$PABS_DIR/src/setup/steps/agents.sh"
    AUTO_YES=false
    run _agents_add_one <<< "$(printf '%s\n' "$@")"
}

@test "wizard: passes the label to install-agent and leaves registration to it" {
    _wizard_add_vm 192.0.2.9 root web 5

    [ "$status" -eq 0 ]
    grep -q -- '--label web' "$WIZ_ARGS"
    [ -z "$(_cfg_vm_agents)" ]
}

@test "install-agent: one VM_AGENTS entry per host and per label" {
    make_guest

    install_agent --label web
    [ "$status" -eq 0 ]
    install_agent
    [ "$status" -eq 0 ]
    [[ "$output" == *'already in VM_AGENTS as "web"'* ]]
    run bash "$APP/install-agent.sh" root@192.0.2.2 --dir "$GUEST" --label web
    [ "$status" -ne 0 ]

    [ "$(config_value "$APP/config.sh" VM_AGENTS)" = "web  192.0.2.1  root  $GUEST/agent.sh" ]
    [ "$(grep -c 'agent.sh"$' "$APP/config.sh")" -eq "$(( $(grep -c 'agent.sh"$' "$PABS_DIR/config.template.sh") + 1 ))" ]
}

@test "vm_ssh_opts: a per-label port comes before the shared options" {
    strict_run "
        source '$PABS_DIR/src/lib/ssh.sh'
        VM_AGENT_SSH_OPTS=(-o Port=22); VM_SSH_KEY=''; VM_SSH_PORT_ha_os=22222
        vm_ssh_opts ha-os; echo \"\${VM_SSH_OPTS[*]}\"
        vm_ssh_opts other; echo \"\${VM_SSH_OPTS[*]}\""
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "-o Port=22222 -o Port=22" ]
    [ "${lines[1]}" = "-o Port=22" ]
}

@test "install-agent: --port is stored for backup runs" {
    make_guest

    install_agent --label ha-os --port 22222

    [ "$status" -eq 0 ]
    [ "$(config_value "$APP/config.sh" VM_SSH_PORT_ha_os)" = "22222" ]
}

@test "install-agent: keeps the host key that ssh pinned" {
    make_guest
    mkdir -p "$(dirname "$PABS_KNOWN_HOSTS")"
    echo "192.0.2.1 ssh-ed25519 AAAApinned" > "$PABS_KNOWN_HOSTS"

    install_agent

    [ "$status" -eq 0 ]
    [ "$(cat "$PABS_KNOWN_HOSTS")" = "192.0.2.1 ssh-ed25519 AAAApinned" ]
    ! grep -qE '^ssh-(keygen|keyscan)' "$CALLS"
}

# ---------------------------------------------------------------------------
# Secrets on screen and in process arguments
# ---------------------------------------------------------------------------

@test "install-agent: masks secret --set values in its output" {
    make_guest

    install_agent --set PORTAINER_TOKEN=ptr_verysecret --set PABS_TYPE=docker

    [ "$status" -eq 0 ]
    [[ "$output" != *ptr_verysecret* ]]
    [[ "$output" == *'PORTAINER_TOKEN=***'* ]]
    [[ "$output" == *PABS_TYPE=docker* ]]
}

@test "install-agent: --set-stdin applies values read from stdin" {
    make_guest

    install_agent --set-stdin <<< "PORTAINER_TOKEN=ptr_verysecret"

    [ "$status" -eq 0 ]
    [ "$(config_value "$GUEST/config" PORTAINER_TOKEN)" = "ptr_verysecret" ]
    [[ "$output" != *ptr_verysecret* ]]
}

@test "wizard: hands secrets to install-agent over stdin and never prints them" {
    WIZ_RC=1 _wizard_add_vm 192.0.2.9 root web 1 4 "" ptr_verysecret

    [[ "$output" != *ptr_verysecret* ]]
    [[ "$output" == *'--set PORTAINER_TOKEN=...'* ]]
    ! grep -q ptr_verysecret "$WIZ_ARGS"
    grep -qx 'PORTAINER_TOKEN=ptr_verysecret' "$WIZ_STDIN"
}

# ---------------------------------------------------------------------------
# Wizard steps
# ---------------------------------------------------------------------------

_source_wizard_step() {
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    source "$PABS_DIR/src/setup/ui.sh"
    source "$PABS_DIR/src/setup/config_editor.sh"
    source "$PABS_DIR/src/setup/steps/$1.sh"
    JUMP_STEP=""
    AUTO_YES=true
}

@test "wizard: counts zero agents without a shell error" {
    _source_wizard_step agents

    run _step_agents

    [ "$status" -eq 0 ]
    [[ "$output" != *"syntax error"* ]]
    [[ "$output" != *"already configured"* ]]
}

@test "wizard: the summary counts the configured agents, not the template examples" {
    _source_wizard_step run
    _cfg_append_vm_agent "a  192.0.2.1  root  /a.sh"

    run _print_config_summary

    [[ "$output" == *"VM_AGENTS"*" 1 configured"* ]]
}

@test "update: reports no agents to push without a shell error" {
    _source_wizard_step update
    SCRIPT_DIR="$PABS_DIR"

    run _update_push_agents

    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to push"* ]]
    [[ "$output" != *"syntax error"* ]]
}

@test "wizard: a second LUKS stick gets its own keyfile, mapper and crypttab line" {
    _source_wizard_step usb
    export PABS_LUKS_KEY_DIR="$BATS_TEST_TMPDIR/keys"
    export PABS_CRYPTTAB="$BATS_TEST_TMPDIR/crypttab"
    mkdir -p "$PABS_LUKS_KEY_DIR"
    echo old-key > "$PABS_LUKS_KEY_DIR/luks-PABS-BACKUP.key"
    local old="pabs-PABS-BACKUP UUID=11111111-0000 $PABS_LUKS_KEY_DIR/luks-PABS-BACKUP.key luks,nofail"
    echo "$old" > "$PABS_CRYPTTAB"
    cryptsetup() { if [[ "$1" == luksUUID ]]; then echo 22222222-aaaa; else cat >/dev/null; fi; }
    mkfs.ext4() { echo "mkfs ${*: -1}"; }
    tune2fs() { :; }

    run _usb_luks_format /dev/sdx1 secret PABS-BACKUP < /dev/null

    [ "$status" -eq 0 ]
    [ "$(cat "$PABS_LUKS_KEY_DIR/luks-PABS-BACKUP.key")" = "old-key" ]
    [ -f "$PABS_LUKS_KEY_DIR/luks-22222222-aaaa.key" ]
    [ "$(head -1 "$PABS_CRYPTTAB")" = "$old" ]
    grep -qxF "pabs-backup-22222222 UUID=22222222-aaaa $PABS_LUKS_KEY_DIR/luks-22222222-aaaa.key luks,nofail" "$PABS_CRYPTTAB"
    [[ "$output" == *"mkfs /dev/mapper/pabs-backup-22222222"* ]]
}

# ---------------------------------------------------------------------------
# pabs-status.sh
# ---------------------------------------------------------------------------

@test "pabs-status: a second problem does not end the check before the summary" {
    make_sandbox
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"
    printf '\nhost_health_check() { _warn first; _warn second; }\n' >> "$SB/app/src/lib/host_health.sh"

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *second* ]]
    [[ "$output" == *"Overall: "* ]]
}

@test "host_health_check: a degraded ZFS pool does not end the check" {
    strict_run "
        source '$PABS_DIR/src/lib/host_health.sh'
        _ok() { echo \"OK \$*\"; }; _warn() { echo \"WARN \$*\"; }; _fail() { echo \"FAIL \$*\"; }
        _host_get_root_devices() { echo /dev/sdz; }
        zpool() { case \"\$*\" in *'-o name'*) echo tank ;; *'-o health'*) echo DEGRADED ;; esac; }
        for check in dmesg ro_remount ext_superblock smart_health smart_attrs nvme_health; do
            eval \"_host_check_\$check() { :; }\"
        done
        host_health_check"
    [ "$status" -eq 0 ]
    [[ "$output" == *"FAIL "*"DEGRADED"*"Host drive verdict"* ]]
}

# _step_run with a backup script and a status script that exit as given.
_wizard_run() {
    _source_wizard_step run
    BOLD=""; GREEN=""; RESET=""
    BACKUP_SCRIPT="$BATS_TEST_TMPDIR/backup.sh" STATUS_SCRIPT="$BATS_TEST_TMPDIR/status.sh"
    echo "exit $1" > "$BACKUP_SCRIPT"
    echo "exit $2" > "$STATUS_SCRIPT"
    run _step_run
}

@test "wizard: a failed first backup is not reported as complete" {
    _wizard_run 1 0

    [[ "$output" == *"Backup reported errors"* ]]
    [[ "$output" != *"Backup complete"* ]]
    [[ "$output" != *"Dry run complete"* ]]
    [[ "$output" == *"Health check passed"* ]]
}

@test "wizard: health check status 2 is a warning, status 1 an error" {
    _wizard_run 0 2
    [[ "$output" == *"passed with warnings"* ]]
    [[ "$output" == *"Backup complete"* ]]

    _wizard_run 0 1
    [[ "$output" == *"found errors"* ]]
    [[ "$output" != *"Health check passed"* ]]
}

# ---------------------------------------------------------------------------
# Generic handler
# ---------------------------------------------------------------------------

@test "generic agent: a backup with default settings runs to the end" {
    make_agent
    agent_config 'PABS_TYPE=generic'
    rsync() { mkdir -p "${*: -1}/etc"; }
    export -f rsync

    run_agent

    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$AGENT_BASE/pabs-bundle-vm-d.tar.zst" ]
    grep -q 'Generic backup complete' "$AGENT_LOG"
}

# ---------------------------------------------------------------------------
# Docker, Home Assistant and Minecraft handlers
# ---------------------------------------------------------------------------

# Prelude for a strict shell that sources one agent type handler.
_handler_child() {
    echo "
        log() { echo \"\$*\"; }; log_warn() { echo \"WARN \$*\"; }; log_err() { echo \"ERR \$*\"; }
        die() { echo \"DIE \$*\"; exit 1; }
        notify_host() { echo \"NOTICE \$*\"; }
        stage_path() { echo \"STAGE \$1\"; }
        STAGE_DIR='$BATS_TEST_TMPDIR/stage'
        source '$PABS_DIR/src/vm-agent/types/$1.sh'"
}

@test "docker _backup_portainer: no portainer volume does not abort the backup" {
    strict_run "$(_handler_child docker)
        docker() { [[ \"\$1 \$2\" != 'volume ls' ]] || echo app_data; }
        PORTAINER_TOKEN=''; DOCKER_SEARCH_PATHS='$BATS_TEST_TMPDIR/none'
        _backup_portainer
        echo reached"

    [ "$status" -eq 0 ]
    [[ "$output" == *reached* ]]
}

@test "haos _wait_for_backup: polls again until the snapshot is listed" {
    strict_run "$(_handler_child haos)
        sleep() { :; }
        _ha() {
            if [[ -e '$BATS_TEST_TMPDIR/listed' ]]; then
                echo '{\"slug\":\"abc123\",\"name\":\"x\"}'
            else
                : > '$BATS_TEST_TMPDIR/listed'; echo '{}'
            fi
        }
        _wait_for_backup abc123"

    [ "$status" -eq 0 ]
    [[ "$output" == *"'abc123' ready"* ]]
}

@test "minecraft _find_archives: returns paths with spaces whole" {
    mkdir -p "$BATS_TEST_TMPDIR/my world"
    echo x > "$BATS_TEST_TMPDIR/my world/backup one.tar.zst"

    strict_run "$(_handler_child minecraft)
        MC_MIN_AGE_MINUTES=0
        _find_archives '$BATS_TEST_TMPDIR/my world' 4"

    [ "$status" -eq 0 ]
    [ "$output" = "$BATS_TEST_TMPDIR/my world/backup one.tar.zst" ]
}

# ---------------------------------------------------------------------------
# Failed captures
# ---------------------------------------------------------------------------

# A generic agent that captures nothing but EXTRA_PATHS.
_extra_paths_agent() {
    make_agent
    agent_config 'PABS_TYPE=generic
GENERIC_INCLUDE_ETC=false; GENERIC_INCLUDE_CRON=false
GENERIC_INCLUDE_SCRIPTS=false; GENERIC_INCLUDE_PACKAGES=false'
}

@test "agent stage_path: a failed copy is reported to the host as FAILED" {
    _extra_paths_agent
    echo x > "$BATS_TEST_TMPDIR/data"
    agent_config "EXTRA_PATHS='$BATS_TEST_TMPDIR/data'"
    rsync() { return 23; }
    export -f rsync

    run_agent

    [ "$status" -eq 0 ]
    [[ "$output" == *"PABS-NOTICE: FAILED: "*"$BATS_TEST_TMPDIR/data"* ]]
}

@test "agent stage_path: vanished files only warn, a missing extra path is a notice" {
    _extra_paths_agent
    echo x > "$BATS_TEST_TMPDIR/data"
    agent_config "EXTRA_PATHS='$BATS_TEST_TMPDIR/data $BATS_TEST_TMPDIR/gone'"
    rsync() { return 24; }
    export -f rsync

    run_agent

    [ "$status" -eq 0 ]
    [[ "$output" != *"FAILED"* ]]
    [[ "$output" == *"PABS-NOTICE: "*"$BATS_TEST_TMPDIR/gone"* ]]
}

# Prelude for a strict shell with the real agent helpers and one type handler.
_agent_child() {
    echo "
        export PABS_AGENT_ETC_CONFIG='$BATS_TEST_TMPDIR/none'
        source '$PABS_DIR/src/vm-agent/agent.sh'
        trap - ERR EXIT
        STAGE_DIR='$BATS_TEST_TMPDIR/agent-stage'; mkdir -p \"\$STAGE_DIR\"
        source '$PABS_DIR/src/vm-agent/types/$1.sh'"
}

@test "docker: a failed volume copy is not recorded as backed up" {
    mkdir -p "$BATS_TEST_TMPDIR/vol"
    strict_run "$(_agent_child docker)
        docker() {
            case \"\$1 \$2\" in
                'volume inspect') echo '$BATS_TEST_TMPDIR/vol' ;;
                *) return 0 ;;
            esac
        }
        rsync() { return 23; }
        _backup_named_volume db_data
        echo \"staged=\${#_staged_volumes[@]}\"
        printf '%s\n' \"\${_HOST_NOTICES[@]}\""

    [ "$status" -eq 0 ]
    [[ "$output" == *"staged=0"* ]]
    [[ "$output" == *"FAILED: "*"db_data"* ]]
}

@test "docker _backup_volumes: a failing volume list is reported as FAILED" {
    strict_run "$(_agent_child docker)
        docker() { return 1; }
        _backup_volumes
        printf '%s\n' \"\${_HOST_NOTICES[@]-}\""

    [ "$status" -eq 0 ]
    [[ "$output" == *"FAILED: docker: "* ]]
}

@test "minecraft: a failed archive copy is FAILED and leaves no truncated file" {
    local weekly="$BATS_TEST_TMPDIR/mc/world/archives/weekly"
    mkdir -p "$weekly"
    echo world > "$weekly/a.tar.zst"
    strict_run "$(_agent_child minecraft)
        cp() { echo part > \"\${*: -1}\"; return 1; }
        MINECRAFT_BASE='$BATS_TEST_TMPDIR/mc'; MC_MIN_AGE_MINUTES=0
        run_backup
        printf '%s\n' \"\${_HOST_NOTICES[@]-}\""

    [ "$status" -eq 0 ]
    [[ "$output" == *"FAILED: "*"a.tar.zst"* ]]
    [[ "$output" == *"FAILED: minecraft: no archive"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/agent-stage/minecraft/world/archives/a.tar.zst" ]
}

@test "section_vm_agents: a FAILED agent notice counts as an error, other notices do not" {
    make_agent_link
    remote_bundle pabs-bundle-vm1-d.tar.zst
    echo 'PABS-NOTICE: docker: 1 volume(s) NOT backed up' >> "$AGENT_OUT"

    run_agent_section
    [[ "$output" == *"errors=0"* ]]

    : > "$AGENT_OUT"
    remote_bundle pabs-bundle-vm1-d.tar.zst
    echo 'PABS-NOTICE: FAILED: copy of volume: db (exit 23)' >> "$AGENT_OUT"

    run_agent_section
    [ "$status" -eq 0 ]
    [[ "$output" == *"errors=1"* ]]
}

@test "section_vm_ct_definitions: a failing qm or pct list is an error" {
    strict_run "
        source '$PABS_DIR/src/lib/sections.sh'
        ERRORS=0; RUN_NOTICES=()
        log() { :; }; log_warn() { :; }; log_err() { : \$(( ERRORS++ )); }
        have_command() { return 0; }; backup_path() { :; }
        qm() { return 1; }; pct() { return 1; }
        STAGE_DIR='$BATS_TEST_TMPDIR/stage'
        section_vm_ct_definitions
        echo \"errors=\$ERRORS notices=\${#RUN_NOTICES[@]}\""

    [ "$status" -eq 0 ]
    [ "$output" = "errors=2 notices=2" ]
}

@test "haos agent: EXTRA_PATHS travel in a sidecar, also without rsync and zstd" {
    make_haos_agent
    mkdir -p "$BATS_TEST_TMPDIR/extra"
    echo keep-me > "$BATS_TEST_TMPDIR/extra/notes.yaml"
    agent_config "EXTRA_PATHS='$BATS_TEST_TMPDIR/extra'"
    command() {
        [[ "$1" != -v || ( "$2" != rsync && "$2" != zstd ) ]] || return 1
        builtin command "$@"
    }
    export -f command

    run_agent

    [ "$status" -eq 0 ]
    [ "${lines[1]}" = "$AGENT_BASE/pabs-bundle-vm-d.meta.tar.gz" ]
    tar -tzf "$AGENT_BASE/pabs-bundle-vm-d.meta.tar.gz" | grep -q 'extra/notes.yaml'
    [[ "$output" != *FAILED* ]]
}

@test "haos _prune_old_host_backups: a failing backup list does not abort the agent" {
    strict_run "$(_handler_child haos)
        _ha() { return 1; }
        _prune_old_host_backups abc123
        echo reached"

    [ "$status" -eq 0 ]
    [[ "$output" == *reached* ]]
}

# ---------------------------------------------------------------------------
# Home Assistant snapshot stays on Home Assistant
# ---------------------------------------------------------------------------

@test "haos agent: hands the host a link and leaves the snapshot in place" {
    need_symlinks
    make_haos_agent

    run_agent

    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$AGENT_BASE/pabs-bundle-vm-d.tar" ]
    [ -L "$AGENT_BASE/pabs-bundle-vm-d.tar" ]
    [ -f "$HA_BACKUP/abc123.tar" ]
    [ ! -L "$HA_BACKUP/abc123.tar" ]
}

@test "section_vm_agents: follows a snapshot link and removes only the link" {
    need_symlinks
    make_agent_link
    local mode
    for mode in rsync cat; do
        export GUEST_NO_RSYNC=""
        [[ "$mode" == rsync ]] || export GUEST_NO_RSYNC=1
        echo snapshot > "$BATS_TEST_TMPDIR/abc123.tar"
        ln -sfn "$BATS_TEST_TMPDIR/abc123.tar" "$REMOTE_TMP/pabs-bundle-vm1-d.tar"
        echo "$REMOTE_TMP/pabs-bundle-vm1-d.tar" > "$AGENT_OUT"
        rm -rf "$HOST_STAGE/tree/vm-agents"

        run_agent_section

        [[ "$output" == *"errors=0"* ]]
        local pulled="$HOST_STAGE/tree/vm-agents/vm1/pabs-bundle-vm1-d.tar"
        [ -f "$pulled" ]
        [ ! -L "$pulled" ]
        [ "$(cat "$pulled")" = snapshot ]
        [ ! -e "$REMOTE_TMP/pabs-bundle-vm1-d.tar" ]
        [ "$(cat "$BATS_TEST_TMPDIR/abc123.tar")" = snapshot ]
    done
}

@test "haos _prune_old_host_backups: keeps the new snapshot, also with HAOS_KEEP_ON_HOST=0" {
    local keep expected
    for keep in 0 1 2; do
        strict_run "$(_handler_child haos)
            HAOS_KEEP_ON_HOST=$keep
            _ha() {
                if [[ \"\$2\" == list ]]; then
                    echo '[{\"slug\":\"old2\",\"name\":\"pabs-auto-2\",\"date\":\"2026-02-01T03:00:00+00:00\"},{\"slug\":\"new\",\"name\":\"pabs-auto-3\",\"date\":\"2026-03-01T03:00:00+00:00\"},{\"slug\":\"mine\",\"name\":\"manual\",\"date\":\"2025-01-01T03:00:00+00:00\"},{\"slug\":\"old1\",\"name\":\"pabs-auto-1\",\"date\":\"2026-01-01T03:00:00+00:00\"}]'
                else
                    echo \"\$3\" >> '$BATS_TEST_TMPDIR/removed-$keep'
                fi
            }
            _prune_old_host_backups new"

        [ "$status" -eq 0 ]
        expected=$'old1\nold2'
        [[ $keep -lt 2 ]] || expected=old1
        [ "$(cat "$BATS_TEST_TMPDIR/removed-$keep")" = "$expected" ]
    done
}

# ---------------------------------------------------------------------------
# A host that gives up on an agent
# ---------------------------------------------------------------------------

@test "section_vm_agents: the guest ends the agent before the host timeout does" {
    make_agent_link
    remote_bundle pabs-bundle-vm1-d.tar.zst

    run_agent_section 'VM_AGENT_TIMEOUT=600'

    [ "$status" -eq 0 ]
    grep -qx 'timeout 690' "$CALLS"
    grep -q "exec timeout -k 30 600 bash '/opt/pabs-agent/agent.sh' --bundle-output" "$CALLS"
    grep -q "else exec bash '/opt/pabs-agent/agent.sh' --bundle-output" "$CALLS"
}

# Runs a quiesced volume copy with the real agent cleanup. $1 is the body of the
# rsync stub, the rest is a command prefix for the shell.
_quiesced_copy() {
    local on_copy="$1"
    shift
    mkdir -p "$BATS_TEST_TMPDIR/vol"
    : > "$BATS_TEST_TMPDIR/docker-calls"
    run "$@" bash -c "set -euo pipefail
        export PABS_AGENT_ETC_CONFIG='$BATS_TEST_TMPDIR/none'
        source '$PABS_DIR/src/vm-agent/agent.sh'
        STAGE_DIR='$BATS_TEST_TMPDIR/agent-stage'; mkdir -p \"\$STAGE_DIR\"
        DOCKER_QUIESCE_STACKS=true
        source '$PABS_DIR/src/vm-agent/types/docker.sh'
        docker() {
            case \"\$1\" in
                volume) echo '$BATS_TEST_TMPDIR/vol' ;;
                ps)     echo c1 ;;
                *)      echo \"\$1\" >> '$BATS_TEST_TMPDIR/docker-calls' ;;
            esac
        }
        rsync() { $on_copy; }
        _backup_named_volume db_data"
}

_assert_interrupted_and_restarted() {
    [ "$status" -ne 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/docker-calls")" = $'stop
start' ]
}

@test "docker: an interrupted quiesced copy restarts the containers" {
    _quiesced_copy 'kill -TERM $$'
    _assert_interrupted_and_restarted

    # Some CI runners start jobs with SIGPIPE ignored, and bash cannot undo that.
    local -a deliver=()
    if env --default-signal=PIPE true 2>/dev/null; then
        deliver=(env --default-signal=PIPE)
    elif ! bash -c 'kill -PIPE $$; exit 0'; then
        :
    else
        skip "SIGPIPE cannot be delivered here"
    fi
    _quiesced_copy 'kill -PIPE $$' ${deliver[@]+"${deliver[@]}"}
    _assert_interrupted_and_restarted
}

@test "docker: containers restart when SIGPIPE is ignored and writing the log fails" {
    local broken="$BATS_TEST_TMPDIR/broken-pipe"
    mkfifo "$broken" || skip "needs fifos"

    # From the copy on, stderr is a pipe without a reader, as after a lost
    # SSH connection.
    _quiesced_copy "exec 5<>'$broken' 6>'$broken' 5<&-; exec 2>&6"         bash -c 'trap "" PIPE; exec "$@"' _

    _assert_interrupted_and_restarted
}

@test "agent: removes bundles and staging folders older than a day, never a link target" {
    need_symlinks
    _extra_paths_agent
    echo keep > "$BATS_TEST_TMPDIR/snapshot.tar"
    echo old > "$AGENT_BASE/pabs-bundle-vm-old.tar.zst"
    echo new > "$AGENT_BASE/pabs-bundle-vm-new.tar.zst"
    mkdir "$AGENT_BASE/pabs-agent-Ab12Cd"
    ln -s "$BATS_TEST_TMPDIR/snapshot.tar" "$AGENT_BASE/pabs-bundle-vm-old.tar"
    touch -d '2 days ago' "$AGENT_BASE/pabs-bundle-vm-old.tar.zst" "$AGENT_BASE/pabs-agent-Ab12Cd"
    touch -h -d '2 days ago' "$AGENT_BASE/pabs-bundle-vm-old.tar"

    run_agent

    [ "$status" -eq 0 ]
    [ ! -e "$AGENT_BASE/pabs-bundle-vm-old.tar.zst" ]
    [ ! -e "$AGENT_BASE/pabs-agent-Ab12Cd" ]
    [ ! -L "$AGENT_BASE/pabs-bundle-vm-old.tar" ]
    [ -e "$AGENT_BASE/pabs-bundle-vm-new.tar.zst" ]
    [ "$(cat "$BATS_TEST_TMPDIR/snapshot.tar")" = keep ]
}

@test "section_vm_agents: cleans up in /tmp and /var/tmp, after a failed agent too" {
    make_agent_link
    remote_bundle pabs-bundle-vm1-d.tar.zst
    local rc
    for rc in 0 1; do
        export AGENT_RC=$rc
        : > "$CALLS"

        run_agent_section

        [ "$status" -eq 0 ]
        grep -qF -- "find /tmp /var/tmp -maxdepth 1 -name 'pabs-bundle-vm1-d.*' -exec rm -f" "$CALLS"
    done
}

# ---------------------------------------------------------------------------
# What the host pulls from a guest
# ---------------------------------------------------------------------------

@test "section_vm_agents: pulls only bundle names of this run and removes only those" {
    make_agent_link
    echo secret > "$REMOTE_TMP/shadow"
    echo other > "$REMOTE_TMP/pabs-bundle-vm1-old.tar.zst"
    remote_bundle pabs-bundle-vm1-d.tar.zst
    {
        echo "$REMOTE_TMP/shadow"
        echo "$REMOTE_TMP/pabs-bundle-vm1-old.tar.zst"
        echo "pabs-bundle-vm1-d.relative"
        echo "$REMOTE_TMP/pabs-bundle-vm1-d.x'; touch $BATS_TEST_TMPDIR/injected; '"
    } >> "$AGENT_OUT"

    run_agent_section

    [ "$status" -eq 0 ]
    [[ "$output" == *"errors=1"* ]]
    [ "$(ls "$HOST_STAGE/tree/vm-agents/vm1")" = pabs-bundle-vm1-d.tar.zst ]
    [ -f "$REMOTE_TMP/shadow" ]
    [ -f "$REMOTE_TMP/pabs-bundle-vm1-old.tar.zst" ]
    [ ! -e "$BATS_TEST_TMPDIR/injected" ]
}

@test "section_vm_agents: does not pull a file larger than the free staging space" {
    make_agent_link
    remote_bundle pabs-bundle-vm1-d.tar.zst
    local mode
    for mode in "" 1; do
        export GUEST_NO_RSYNC=$mode
        echo data > "$REMOTE_TMP/pabs-bundle-vm1-d.tar.zst"

        run_agent_section "df() { printf 'head\nfake 1 1 0 99%% /\n'; }
            VM_AGENT_STAGE_MIN_FREE_KB=0"

        [[ "$output" == *"errors=1"* ]]
        [ ! -e "$HOST_STAGE/tree/vm-agents/vm1/pabs-bundle-vm1-d.tar.zst" ]
    done
}

@test "section_vm_agents: pulls without ownership or devices, with size and time limits" {
    make_agent_link
    remote_bundle pabs-bundle-vm1-d.tar.zst

    run_agent_section

    [[ "$output" == *"errors=0"* ]]
    grep -qE '^rsync -tL -s --chmod=F600 --timeout=600 --max-size=[0-9]+ ' "$CALLS"
    grep -qx 'timeout 14400' "$CALLS"
}

@test "section_vm_agents: a pull that leaves no regular file fails" {
    make_agent_link
    remote_bundle pabs-bundle-vm1-d.tar.zst
    rsync() { :; }
    export -f rsync

    run_agent_section

    [ "$status" -eq 0 ]
    [[ "$output" == *"errors=1"* ]]
}

# ---------------------------------------------------------------------------
# Raw VM and CT configs
# ---------------------------------------------------------------------------

@test "section_vm_ct_definitions: copies what the pmxcfs links point to, not the links" {
    strict_run "
        source '$PABS_DIR/src/lib/sections.sh'
        log() { :; }; log_warn() { :; }; log_err() { :; }
        have_command() { return 0; }
        backup_path() { echo \"PATH \$1\"; }
        qm() { :; }; pct() { :; }
        STAGE_DIR='$BATS_TEST_TMPDIR/stage'
        section_vm_ct_definitions"

    [ "$status" -eq 0 ]
    grep -qx 'PATH /etc/pve/qemu-server/' <<< "$output"
    grep -qx 'PATH /etc/pve/lxc/' <<< "$output"
}

# Writes the restore script of a backup in $BACKUP, without its root check.
_make_restore_script() {
    export BACKUP="$BATS_TEST_TMPDIR/backup"
    mkdir -p "$BACKUP/etc"
    hostname > "$BACKUP/etc/hostname"
    stub_logger
    SCRIPT_VERSION=test; FINAL_DIR="$BACKUP"
    source "$PABS_DIR/src/helpers/output.sh"
    generate_restore_script
    sed -i 's/^\[\[ \$EUID -eq 0 \]\] ||.*$/:/' "$BACKUP/proxmox-restore.sh"
}

restore_script() { run bash "$BACKUP/proxmox-restore.sh" "$@"; }

@test "restore script: writes into /etc/pve without ownership, modes or times" {
    _make_restore_script
    mkdir -p "$BACKUP/etc/pve/qemu-server" "$BACKUP/etc/pve/lxc" "$BACKUP/etc/pve/firewall"

    local section
    for section in vms firewall; do
        restore_script --dry-run --section "$section"

        [ "$status" -eq 0 ]
        grep -q 'DRY-RUN] rsync -r .* /etc/pve/' <<< "$output"
        ! grep -q 'DRY-RUN] rsync -a .* /etc/pve/' <<< "$output"
    done
}

@test "restore script: finds plain tar bundles and says how to read the notes" {
    _make_restore_script
    mkdir -p "$BACKUP/vm-agents/ha" "$BACKUP/vm-agents/web"
    : > "$BACKUP/vm-agents/ha/pabs-bundle-ha-d.tar"
    : > "$BACKUP/vm-agents/ha/pabs-bundle-ha-d.meta.tar.zst"
    : > "$BACKUP/vm-agents/web/pabs-bundle-web-d.tar.zst"

    restore_script --section vm-agents

    [ "$status" -eq 0 ]
    [[ "$output" == *"Bundle: "*"/ha/pabs-bundle-ha-d.tar"$'\n'* ]]
    [[ "$output" == *"tar -xOf "*"/ha/pabs-bundle-ha-d.meta.tar.zst\" ./restore-notes.txt"* ]]
    [[ "$output" == *"tar -xOf "*"/web/pabs-bundle-web-d.tar.zst\" ./restore-notes.txt"* ]]
}

@test "restore script: a checksum failure stops the restore unless --force is given" {
    _make_restore_script
    echo data > "$BACKUP/etc/hosts"
    ( cd "$BACKUP" && sha256sum etc/hosts > MANIFEST.sha256 )
    echo damage >> "$BACKUP/etc/hosts"

    restore_script --section vm-agents
    [ "$status" -eq 1 ]
    [[ "$output" != *"VM / LXC agent bundles"* ]]
    [[ "$output" == *"--force"* ]]

    restore_script --section vm-agents --force
    [ "$status" -eq 0 ]
    [[ "$output" == *"VM / LXC agent bundles"* ]]
}

@test "recovery playbook: does not claim that the configs section restores /etc/pve" {
    stub_logger
    SCRIPT_VERSION=test; FINAL_DIR="$BATS_TEST_TMPDIR/backup"; RCLONE_REMOTE=""
    mkdir -p "$FINAL_DIR"
    source "$PABS_DIR/src/helpers/output.sh"

    generate_dr_playbook

    ! grep -q 'configs.*APT sources, /etc/pve$' "$FINAL_DIR/DISASTER-RECOVERY.md"
    grep -q 'etc-pve.tar' "$FINAL_DIR/DISASTER-RECOVERY.md"
}

# ---------------------------------------------------------------------------
# Who may read the backup data
# ---------------------------------------------------------------------------

@test "backup.sh: writes with umask 077 and restricts BACKUP_ROOT, not the stage" {
    make_sandbox
    printf '
section_cron_jobs() { umask > "$SB/umask"; }
' >> "$SB/app/src/lib/sections.sh"
    chmod() { echo "$*" >> "$SB/chmods"; command chmod "$@"; }
    export -f chmod

    run_backup

    [ "$status" -eq 0 ]
    [ "$(cat "$SB/umask")" = "0077" ]
    grep -qxF "700 $SB_ROOT" "$SB/chmods"
    ! grep -qx "[0-7]* $SB_STAGE" "$SB/chmods"
}

@test "backup.sh: refuses a staging base that another user owns" {
    make_sandbox
    stat() {
        if [[ "${*: -1}" == "$SB_STAGE" ]]; then echo 4242; else command stat "$@"; fi
    }
    export -f stat

    run_backup

    [ "$status" -eq 1 ]
    [[ "$output" == *"not owned by root"* ]]
    [ ! -e "$SB_STAGE/.backup.lock" ]
    [ -z "$(ls "$SB_ROOT" | grep -v backup.log)" ]
}

@test "agent: collects and bundles with umask 077" {
    make_agent
    agent_config 'PABS_TYPE=generic'
    rsync() { umask > "$BATS_TEST_TMPDIR/umask"; mkdir -p "${*: -1}/etc"; }
    export -f rsync

    run_agent

    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/umask")" = "0077" ]
}

@test "agent stage_path: the tar fallback does not restrict the parent directories" {
    mkdir -p "$BATS_TEST_TMPDIR/src/dir" "$BATS_TEST_TMPDIR/stage"
    echo x > "$BATS_TEST_TMPDIR/src/dir/file"
    strict_run "
        source '$PABS_DIR/src/vm-agent/agent.sh'
        command() { [[ \"\$1 \$2\" != '-v rsync' ]] || return 1; builtin command \"\$@\"; }
        tar() {
            [[ \" \$* \" != *' -xf '* ]] || umask > '$BATS_TEST_TMPDIR/umask'
            builtin command tar \"\$@\"
        }
        STAGE_DIR='$BATS_TEST_TMPDIR/stage'
        stage_path '$BATS_TEST_TMPDIR/src/dir/file'"

    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/umask")" = "0022" ]
}

# ---------------------------------------------------------------------------
# Offsite encryption that cannot happen
# ---------------------------------------------------------------------------

# One committed backup, ready for offsite_sync.
_offsite_run() {
    _source_offsite
    RCLONE_REMOTE=remote:pabs
    RCLONE_EXTRA_OPTS=""
    LOCAL_STAGE_BASE="$BATS_TEST_TMPDIR/stage"
    DATE=2025-01-01_03-00-00
    FINAL_DIR="$BACKUP_ROOT/$DATE"
    mkdir -p "$FINAL_DIR"
    echo payload > "$FINAL_DIR/data"
}

@test "offsite_sync: method symmetric without a passphrase uploads nothing" {
    _offsite_run
    RCLONE_ENCRYPTION_METHOD=symmetric
    RCLONE_ENCRYPTION_PASSWORD=""

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ -z "$(ls -A "$REMOTE")" ]
    grep -q 'ERR: .*nothing is sent unencrypted' "$BATS_TEST_TMPDIR/out"
    grep -q 'ALERT: .*SKIPPED' "$BATS_TEST_TMPDIR/out"
}

@test "offsite_sync: a passphrase without gpg uploads nothing" {
    _offsite_run
    RCLONE_ENCRYPTION_PASSWORD=secret
    command() { [[ "$1 $2" != "-v gpg" ]] || return 1; builtin command "$@"; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ -z "$(ls -A "$REMOTE")" ]
    grep -q 'ERR: .*gpg is not installed' "$BATS_TEST_TMPDIR/out"
}

# Runs the offsite step up to the encryption questions. $1 and $2 are the two
# passphrase entries.
_wizard_offsite() {
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    source "$PABS_DIR/src/setup/ui.sh"
    source "$PABS_DIR/src/setup/config_editor.sh"
    source "$PABS_DIR/src/setup/steps/offsite.sh"
    JUMP_STEP=""
    AUTO_YES=true
    rclone() { [[ "$1" != listremotes ]] || echo gdrive:; }
    gpg() { :; }
    restic() { :; }
    printf '%s\n' "$1" "$2" > "$BATS_TEST_TMPDIR/entries"
    _ask_secret() {
        head -n 1 "$BATS_TEST_TMPDIR/entries"
        sed -i 1d "$BATS_TEST_TMPDIR/entries"
    }
    # WIZ_ANSWERS: typed answers, one per line. The first is the provider, the
    # second the engine. Questions past the last line take their default.
    run _step_offsite <<< "${WIZ_ANSWERS:-}"
}

@test "wizard: a passphrase mismatch leaves offsite disabled" {
    _wizard_offsite one two

    [[ "$output" == *"do not match"* ]]
    [ -z "$(_cfg_get RCLONE_REMOTE)" ]
}

@test "wizard: saves the remote after the encryption passphrase" {
    _wizard_offsite same same

    [ "$(_cfg_get RCLONE_REMOTE)" = "gdrive:proxmox-backup" ]
    [ "$(_cfg_get RCLONE_ENCRYPTION_PASSWORD)" = "same" ]
}

# ---------------------------------------------------------------------------
# Offsite archive stream
# ---------------------------------------------------------------------------

# offsite_sync with the real gpg and tar. The upload lands in $UPLOADED, and
# $LEFT lists the scratch directory at upload time.
_offsite_encrypted_run() {
    _offsite_run
    export GNUPGHOME="$BATS_TEST_TMPDIR/gpg"
    mkdir "$GNUPGHOME"
    chmod 700 "$GNUPGHOME" 2>/dev/null || true
    UPLOADED="$BATS_TEST_TMPDIR/uploaded"
    LEFT="$BATS_TEST_TMPDIR/left"
    RCLONE_ENCRYPTION_PASSWORD=' p@ss $HOME `id` \n "q" '
    zstd() { cat; }
    rclone() {
        [[ "$1" == copyto ]] || return 0
        cp "$2" "$UPLOADED"
        ls -A "$LOCAL_STAGE_BASE" > "$LEFT"
    }
}

@test "offsite_sync: streams an archive the documented gpg command can read" {
    command -v gpg >/dev/null || skip "needs gpg"
    _offsite_encrypted_run

    offsite_sync 3>&-

    [ "$(cat "$LEFT")" = "pabs-offsite-$DATE.tar.zst.gpg" ]
    echo "$RCLONE_ENCRYPTION_PASSWORD" \
        | gpg --batch --quiet --passphrase-fd 0 -d "$UPLOADED" 3>&- > "$BATS_TEST_TMPDIR/plain.tar"
    tar -tf "$BATS_TEST_TMPDIR/plain.tar" | grep -qx "$DATE/data"
    gpgconf --kill gpg-agent 2>/dev/null || true
}

@test "offsite_sync: gpg gets the same passphrase bytes as before" {
    _offsite_encrypted_run
    gpg() { cat <&3 > "$BATS_TEST_TMPDIR/key"; cat > "${*: -1}"; }

    offsite_sync

    cmp "$BATS_TEST_TMPDIR/key" <(echo "$RCLONE_ENCRYPTION_PASSWORD")
}

@test "offsite_sync: a failing tar uploads nothing" {
    _offsite_run
    zstd() { cat; }
    tar() { return 2; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ -z "$(ls -A "$REMOTE")" ]
    [ -z "$(ls -A "$LOCAL_STAGE_BASE")" ]
    grep -q 'ERR: Offsite: failed to create the archive' "$BATS_TEST_TMPDIR/out"
}

@test "offsite_sync: skips the upload when the archive does not fit" {
    _offsite_run
    zstd() { cat; }
    df() { printf 'h\nfs 1 1 10 1%% /\n'; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ -z "$(ls -A "$REMOTE")" ]
    grep -q 'ERR: Offsite: not enough space' "$BATS_TEST_TMPDIR/out"
}

# ---------------------------------------------------------------------------
# Discord delivery
# ---------------------------------------------------------------------------

# A curl that records its arguments and stdin apart. Call before dispatch_alert.
_record_curl() {
    export CURL_ARGS="$BATS_TEST_TMPDIR/curl-args" CURL_STDIN="$BATS_TEST_TMPDIR/curl-stdin"
    curl() {
        printf '%s
' "$@" > "$CURL_ARGS"
        [[ " $* " != *" --config - "* ]] || cat > "$CURL_STDIN"
        return "${CURL_RC:-0}"
    }
}

@test "dispatch_alert: bounded message without mentions" {
    _source_core
    _record_curl
    python3 --version >/dev/null 2>&1 || python3() { python "$@"; }
    DISCORD_WEBHOOK="https://example.invalid/hook"
    local long
    long=$(printf '@everyone %.0s' {1..400})

    dispatch_alert "$long"

    grep -qx -- '--fail' "$CURL_ARGS"
    python3 -c 'import json,sys
d = json.loads(sys.argv[1])
assert len(d["content"]) <= 2000 and d["content"].endswith("[truncated]")
assert d["allowed_mentions"] == {"parse": []}' "$(grep '^{' "$CURL_ARGS")"
}

@test "dispatch_alert: a rejected webhook is logged" {
    _source_core
    _record_curl
    python3() { echo '{}'; }
    mkdir -p "$BACKUP_ROOT"
    DISCORD_WEBHOOK="https://example.invalid/hook"
    export CURL_RC=22

    dispatch_alert "message"

    grep -q 'Discord webhook delivery failed' "$LOG"
}

@test "dispatch_alert: the webhook URL is not a curl argument" {
    _source_core
    _record_curl
    python3() { echo '{}'; }
    DISCORD_WEBHOOK="https://example.invalid/hook/s3cret"

    dispatch_alert "message"

    ! grep -q s3cret "$CURL_ARGS"
    [ "$(cat "$CURL_STDIN")" = 'url = "https://example.invalid/hook/s3cret"' ]
}

@test "wizard: the webhook test message keeps the URL out of the arguments" {
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    source "$PABS_DIR/src/setup/ui.sh"
    source "$PABS_DIR/src/setup/config_editor.sh"
    source "$PABS_DIR/src/setup/steps/notifications.sh"
    JUMP_STEP=""
    AUTO_YES=false
    export CURL_ARGS="$BATS_TEST_TMPDIR/curl-args" CURL_STDIN="$BATS_TEST_TMPDIR/curl-stdin"
    curl() { printf '%s\n' "$@" > "$CURL_ARGS"; cat > "$CURL_STDIN"; printf 204; }
    command() { [[ "$1" != -v ]] || return 1; builtin command "$@"; }

    run _step_notifications <<< $'y\nhttps://example.invalid/hook/s3cret'

    ! grep -q s3cret "$CURL_ARGS"
    grep -q s3cret "$CURL_STDIN"
    [ "$(_cfg_get DISCORD_WEBHOOK)" = "https://example.invalid/hook/s3cret" ]
}

# ---------------------------------------------------------------------------
# Success mail and the encryption log line
# ---------------------------------------------------------------------------

_mail_sandbox() {
    make_sandbox
    sandbox_config 'NOTIFY_EMAIL="admin@example.invalid"'
    mail() { cat >> "$SB/mail"; }
    export -f mail
}

@test "backup.sh: a clean success goes to Discord only" {
    _mail_sandbox

    run_backup

    [ "$status" -eq 0 ]
    grep -q SUCCESS "$SB_ALERTS"
    [ ! -e "$SB/mail" ]
}

@test "backup.sh: a success with notices is also mailed" {
    _mail_sandbox
    printf '\nsection_cron_jobs() { RUN_NOTICES+=("volume x NOT backed up"); }\n' >> "$SB/app/src/lib/sections.sh"

    run_backup

    [ "$status" -eq 0 ]
    grep -q 'SUCCESS.*volume x NOT backed up' "$SB/mail"
}

@test "offsite_sync: logs the encryption mode" {
    _offsite_run
    zstd() { cat; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    grep -qx 'LOG:   Encryption: none' "$BATS_TEST_TMPDIR/out"
}

# ---------------------------------------------------------------------------
# Home Assistant pruning order
# ---------------------------------------------------------------------------

# Prunes with HAOS_KEEP_ON_HOST=$1 against a list that holds $2, and records
# the removed slugs in $REMOVED.
_haos_prune() {
    REMOVED="$BATS_TEST_TMPDIR/removed"
    : > "$REMOVED"
    printf '%s\n' "$2" > "$BATS_TEST_TMPDIR/list.json"
    strict_run "$(_handler_child haos)
        HAOS_KEEP_ON_HOST=$1
        _ha() {
            if [[ \"\$2\" == list ]]; then cat '$BATS_TEST_TMPDIR/list.json'
            else echo \"\$3\" >> '$REMOVED'; fi
        }
        _prune_old_host_backups cur"
}

# _ha_entry SLUG NAME DATE
_ha_entry() { printf '{"slug":"%s","name":"%s","date":"%s","type":"full"}' "$@"; }

@test "haos _prune_old_host_backups: removes by date, whatever the list order" {
    local list
    list='{"result":"ok","data":{"backups":['
    list+="$(_ha_entry mid pabs-auto-b 2026-11-08T03:00:00+00:00),"
    list+="$(_ha_entry cur pabs-auto-d 2026-12-02T15:28:37.266809+00:00),"
    list+="$(_ha_entry newer pabs-auto-c 2026-11-29T03:00:00.5+00:00),"
    list+="$(_ha_entry other manual-pabs-auto 2020-01-01T00:00:00+00:00),"
    list+="$(_ha_entry oldest pabs-auto-a 2026-11-01T03:00:00.123456+00:00)]}}"

    _haos_prune 2 "$list"

    [ "$status" -eq 0 ]
    [ "$(cat "$REMOVED")" = $'oldest\nmid' ]
}

@test "haos _prune_old_host_backups: never removes the snapshot of this run" {
    _haos_prune 0 "[$(_ha_entry cur pabs-auto-a 2020-01-01T00:00:00+00:00),$(_ha_entry later pabs-auto-b 2026-01-01T00:00:00+00:00)]"

    [ "$status" -eq 0 ]
    [ "$(cat "$REMOVED")" = later ]
}

@test "haos _prune_old_host_backups: an unknown list format prunes nothing and says so" {
    _haos_prune 1 '[{"slug":"a","date":"2026-01-01T00:00:00+00:00","name":"pabs-auto-a"}]'

    [ "$status" -eq 0 ]
    [ ! -s "$REMOVED" ]
    [[ "$output" == *"NOTICE HA snapshots NOT pruned"* ]]
}

@test "docker _backup_portainer: the stack export writes nothing to stdout" {
    python3 --version >/dev/null 2>&1 || python3() { python "$@"; }
    export -f python3 2>/dev/null || true
    strict_run "$(_handler_child docker)
        log() { echo \"\$*\" >&2; }; log_warn() { log \"\$*\"; }; stage_path() { :; }
        docker() { :; }
        curl() { echo '[{\"Name\":\"web\",\"Content\":\"services: {}\"}]'; }
        PORTAINER_TOKEN=token; DOCKER_SEARCH_PATHS='$BATS_TEST_TMPDIR/none'
        mkdir -p \"\$STAGE_DIR\"
        _backup_portainer 2>'$BATS_TEST_TMPDIR/err'"

    [ "$status" -eq 0 ]
    [ -z "$output" ]
    grep -q 'Exported 1 stacks' "$BATS_TEST_TMPDIR/err"
    [ -f "$BATS_TEST_TMPDIR/stage/portainer-stacks/web/docker-compose.yml" ]
}

# ---------------------------------------------------------------------------
# Phase timing and the run summary
# ---------------------------------------------------------------------------

@test "phase timer: lists each phase with its seconds, in order, and the total" {
    strict_run "LOG='$BATS_TEST_TMPDIR/backup.log'; SCRIPT_VERSION=test; WARNINGS=0; ERRORS=0
        source '$PABS_DIR/src/lib/core.sh'
        trap - ERR EXIT
        _phase_now() { echo \"\$CLOCK\"; }
        CLOCK=0;  phase_begin agents
        CLOCK=7;  phase_begin manifest
        CLOCK=10; phase_end
        phase_table"

    [ "$status" -eq 0 ]
    [[ "$output" == *"agents"*"7s"*"manifest"*"3s"*"total"*"10s"* ]]
}

@test "phase timer: phase_end without an open phase records nothing" {
    strict_run "LOG='$BATS_TEST_TMPDIR/backup.log'; SCRIPT_VERSION=test; WARNINGS=0; ERRORS=0
        source '$PABS_DIR/src/lib/core.sh'
        trap - ERR EXIT
        phase_end
        echo \"count=\${#PHASE_NAMES[@]}\""

    [ "$status" -eq 0 ]
    [[ "$output" == *"count=0"* ]]
}

@test "backup.sh: writes RUN-SUMMARY.json with every phase and the result" {
    make_sandbox

    run_backup

    [ "$status" -eq 0 ]
    local summary
    summary=$(echo "$SB_ROOT"/20*/RUN-SUMMARY.json)
    [ -f "$summary" ]
    local phase
    for phase in sections agents manifest usb_transfer usb_verify offsite rotation; do
        grep -q "\"name\": \"$phase\"" "$summary"
    done
    grep -q '"result": "success"' "$summary"
    grep -q '"errors": 0' "$summary"
    grep -q '"total_seconds": [0-9]' "$summary"
    [[ "$output" == *"Phase timing"*"usb_verify"*"total"* ]]
    if command -v python3 >/dev/null 2>&1; then
        command python3 -m json.tool "$summary" >/dev/null
    fi
}

@test "backup.sh: the run summary reports a run with errors" {
    make_sandbox
    sandbox_config 'VM_AGENTS=("web 10.0.0.1 root /opt/agent.sh")'
    export SB_FAIL_AGENTS=web

    run_backup

    [ "$status" -eq 1 ]
    grep -q '"result": "errors"' "$SB_ROOT"/20*/RUN-SUMMARY.json
    grep -q '"errors": [1-9]' "$SB_ROOT"/20*/RUN-SUMMARY.json
}

@test "backup.sh: --verify passes on a backup that holds a run summary" {
    make_sandbox
    run_backup
    [ "$status" -eq 0 ]

    run_backup --verify

    [ "$status" -eq 0 ]
    [[ "$output" == *"Integrity OK"* ]]
}

# ---------------------------------------------------------------------------
# Missed-run alert
# ---------------------------------------------------------------------------

_source_stale() {
    USB_MOUNT="$BATS_TEST_TMPDIR/usb"
    BACKUP_ROOT="$USB_MOUNT/proxmox-backup"
    VM_AGENTS=()
    RCLONE_REMOTE=""
    mkdir -p "$BACKUP_ROOT"
    mountpoint() { return 0; }
    source "$PABS_DIR/src/lib/backups.sh"
}

_days_ago() { date -d "$1 days ago" +%Y-%m-%d_%H-%M-%S; }

@test "stale_backup_problems: a recent complete backup is no problem" {
    _source_stale
    mkdir "$BACKUP_ROOT/$(_days_ago 2)"

    run stale_backup_problems 8

    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "stale_backup_problems: reports a newest complete backup past the limit" {
    _source_stale
    mkdir "$BACKUP_ROOT/$(_days_ago 10)"

    run stale_backup_problems 8

    [[ "$output" == *"10 days old"*"limit is 8"* ]]
}

@test "stale_backup_problems: a recent incomplete backup does not count" {
    _source_stale
    mkdir "$BACKUP_ROOT/$(_days_ago 10)" "$BACKUP_ROOT/$(_days_ago 1)"
    touch "$BACKUP_ROOT/$(_days_ago 1)/INCOMPLETE"

    run stale_backup_problems 8

    [[ "$output" == *"10 days old"* ]]
}

@test "stale_backup_problems: reports that no complete backup exists" {
    _source_stale

    run stale_backup_problems 8

    [[ "$output" == *"No complete backup"* ]]
}

@test "stale_backup_problems: reports a backup drive that is not mounted" {
    _source_stale
    mountpoint() { return 1; }

    run stale_backup_problems 8

    [[ "$output" == *"not mounted"* ]]
}

@test "stale_backup_problems: reports a missing offsite record when a remote is set" {
    _source_stale
    mkdir "$BACKUP_ROOT/$(_days_ago 1)"
    RCLONE_REMOTE="gdrive:x"

    run stale_backup_problems 8

    [[ "$output" == *"No complete offsite copy"* ]]
}

@test "stale_backup_problems: reports an offsite copy past the limit" {
    _source_stale
    mkdir "$BACKUP_ROOT/$(_days_ago 1)"
    RCLONE_REMOTE="gdrive:x"
    echo "$(_days_ago 20).tar.zst.gpg" > "$BACKUP_ROOT/.offsite-last-complete"

    run stale_backup_problems 8

    [[ "$output" == *"offsite copy"*"20 days old"* ]]
}

@test "stale_backup_problems: a recent offsite copy is no problem" {
    _source_stale
    mkdir "$BACKUP_ROOT/$(_days_ago 1)"
    RCLONE_REMOTE="gdrive:x"
    echo "$(_days_ago 1).tar.zst" > "$BACKUP_ROOT/.offsite-last-complete"

    run stale_backup_problems 8

    [ -z "$output" ]
}

@test "pabs-status --alert-if-stale: alerts and exits 1 when the newest backup is too old" {
    make_sandbox
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"
    sandbox_backup "$(_days_ago 10)"

    run bash "$SB/app/pabs-status.sh" --alert-if-stale

    [ "$status" -eq 1 ]
    [[ "$output" == *"10 days old"* ]]
    grep -q "NO RECENT BACKUP" "$SB_ALERTS"
}

@test "pabs-status --alert-if-stale: stays silent and exits 0 with a recent backup" {
    make_sandbox
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"
    sandbox_backup "$(_days_ago 1)"

    run bash "$SB/app/pabs-status.sh" --alert-if-stale

    [ "$status" -eq 0 ]
    [ ! -e "$SB_ALERTS" ]
}

@test "pabs-status --alert-if-stale: uses BACKUP_MAX_AGE_DAYS from the config" {
    make_sandbox
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"
    sandbox_config 'BACKUP_MAX_AGE_DAYS=2'
    sandbox_backup "$(_days_ago 3)"

    run bash "$SB/app/pabs-status.sh" --alert-if-stale

    [ "$status" -eq 1 ]
    [[ "$output" == *"limit is 2"* ]]
}

@test "validate_config: rejects a BACKUP_MAX_AGE_DAYS that is not a positive integer" {
    _source_validate
    BACKUP_MAX_AGE_DAYS=soon

    run validate_config

    [[ "$output" == *"BACKUP_MAX_AGE_DAYS"* ]]
}

# Runs the cron step with the given schedule choice against a fake crontab.
_wizard_cron() {
    _source_wizard_step cron
    BACKUP_SCRIPT=/opt/pabs/backup.sh
    STATUS_SCRIPT=/opt/pabs/pabs-status.sh
    CRONTAB="$BATS_TEST_TMPDIR/crontab"
    : > "$CRONTAB"
    # Reads all of stdin before it writes, as the pipeline also reads the file.
    crontab() {
        if [[ "$1" == -l ]]; then cat "$CRONTAB"; return; fi
        local content
        content=$(cat)
        printf '%s\n' "$content" > "$CRONTAB"
    }
    run _step_cron <<< "$1"
}

@test "wizard: the cron step schedules the daily missed-run check" {
    _wizard_cron 1

    grep -qF "bash /opt/pabs/backup.sh" "$CRONTAB"
    grep -qF "bash /opt/pabs/pabs-status.sh --alert-if-stale" "$CRONTAB"
    [ "$(grep -c pabs-status "$CRONTAB")" -eq 1 ]
}

@test "wizard: the cron step sets the age limit to match the schedule" {
    _wizard_cron 3

    [ "$(_cfg_get BACKUP_MAX_AGE_DAYS)" = "2" ]
}

@test "wizard: a weekly schedule allows eight days" {
    _wizard_cron 1

    [ "$(_cfg_get BACKUP_MAX_AGE_DAYS)" = "8" ]
}

@test "stale_backup_problems: a backup dated in the future is a problem" {
    _source_stale
    mkdir "$BACKUP_ROOT/$(date -d '30 days' +%Y-%m-%d_%H-%M-%S)"

    run stale_backup_problems 8

    [[ "$output" == *"cannot be trusted"* ]]
}

@test "stale_backup_problems: an offsite record without a readable date is a problem" {
    _source_stale
    mkdir "$BACKUP_ROOT/$(_days_ago 1)"
    RCLONE_REMOTE="gdrive:x"
    echo "garbage" > "$BACKUP_ROOT/.offsite-last-complete"

    run stale_backup_problems 8

    [[ "$output" == *"offsite"*"cannot be trusted"* ]]
}

@test "pabs-status --alert-if-stale: a held lock does not silence the alert" {
    make_sandbox
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"
    sandbox_backup "$(_days_ago 10)"
    printf '\nlock_is_held() { return 0; }\n' >> "$SB/app/src/lib/backups.sh"

    run bash "$SB/app/pabs-status.sh" --alert-if-stale

    [ "$status" -eq 1 ]
    grep -q "NO RECENT BACKUP" "$SB_ALERTS"
}

# ---------------------------------------------------------------------------
# restic offsite engine
# ---------------------------------------------------------------------------

# A staged backup with one agent bundle, already committed to the USB, and a
# local folder as the remote. Uses the real restic, rclone, tar and zstd.
_restic_run() {
    command -v restic >/dev/null 2>&1 || skip "restic is not installed"
    command -v rclone >/dev/null 2>&1 || skip "rclone is not installed"
    command -v zstd   >/dev/null 2>&1 || skip "zstd is not installed"
    stub_logger
    dispatch_alert() { echo "ALERT: $*"; }
    BACKUP_ROOT="$BATS_TEST_TMPDIR/usb/proxmox-backup"
    LOCAL_STAGE_BASE="$BATS_TEST_TMPDIR/stage"
    LOG="$BATS_TEST_TMPDIR/offsite.log"
    REMOTE="$BATS_TEST_TMPDIR/remote"
    RCLONE_REMOTE="$REMOTE"
    RCLONE_EXTRA_OPTS=""
    RCLONE_ENCRYPTION_PASSWORD='p@ss $HOME'
    RCLONE_ENCRYPTION_METHOD=""
    RCLONE_KEEP_MAX=1
    OFFSITE_ENGINE=restic
    VM_AGENTS=("web 192.0.2.1 root /agent.sh")
    mkdir -p "$BACKUP_ROOT" "$LOCAL_STAGE_BASE" "$REMOTE"
    source "$PABS_DIR/src/lib/backups.sh"
    source "$PABS_DIR/src/lib/offsite.sh"
    _restic_stage 2025-01-01_03-00-00 first
}

# _restic_stage DATE WORLD: stages and commits a backup whose bundle holds
# WORLD in an inner compressed archive.
_restic_stage() {
    DATE="$1"
    STAGE_DIR="$LOCAL_STAGE_BASE/.tmp-$DATE"
    FINAL_DIR="$BACKUP_ROOT/$DATE"
    local build="$BATS_TEST_TMPDIR/build-$DATE"
    mkdir -p "$STAGE_DIR/vm-agents/web" "$build/inner"
    echo "config $DATE" > "$STAGE_DIR/etc-pve.tar"
    echo "$2" > "$build/inner/world.dat"
    head -c 200000 /dev/zero | tr '\0' 'w' > "$build/inner/region.dat"
    tar -C "$build/inner" -cf - . | zstd -q -o "$build/weekly.tar.zst"
    rm -rf "$build/inner"
    echo notes > "$build/restore-notes.txt"
    tar -C "$build" -cf - . | zstd -q -o "$STAGE_DIR/vm-agents/web/pabs-bundle-web-$DATE.tar.zst"
    ( cd "$STAGE_DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum > MANIFEST.sha256 )
    mkdir -p "$FINAL_DIR"
    cp -a "$STAGE_DIR/." "$FINAL_DIR/"
    echo restore > "$FINAL_DIR/proxmox-restore.sh"
    echo readme > "$FINAL_DIR/README.txt"
    echo playbook > "$FINAL_DIR/DISASTER-RECOVERY.md"
}

_restic_cli() {
    RESTIC_PASSWORD="$RCLONE_ENCRYPTION_PASSWORD" RESTIC_CACHE_DIR="$BATS_TEST_TMPDIR/cache" \
        restic -r "rclone:$REMOTE/restic" "$@" 2>/dev/null
}

_restic_snapshot_count() { _restic_cli snapshots --json | grep -o '"short_id"' | wc -l; }

@test "offsite restic: uploads a snapshot that restores and matches its checksum list" {
    _restic_run

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ "$(_restic_snapshot_count)" -eq 1 ]
    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    ( cd "$BATS_TEST_TMPDIR/restored" && sha256sum --quiet --check OFFSITE-MANIFEST.sha256 )
    [ -f "$BATS_TEST_TMPDIR/restored/proxmox-restore.sh" ]
    [ -f "$BATS_TEST_TMPDIR/restored/MANIFEST.sha256" ]
}

@test "offsite restic: stores a compressed bundle unpacked, inner archives too" {
    _restic_run

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    local unpacked="$BATS_TEST_TMPDIR/restored/vm-agents/web/pabs-bundle-web-$DATE.tar.zst.unpacked"
    [ -f "$unpacked/restore-notes.txt" ]
    [ -f "$unpacked/weekly.tar" ]
    [ "$(tar -xOf "$unpacked/weekly.tar" ./world.dat)" = first ]
}

@test "offsite restic: stores a plain tar bundle as it is" {
    _restic_run
    local bundle="$STAGE_DIR/vm-agents/web/pabs-bundle-web-$DATE.tar"
    rm "$STAGE_DIR/vm-agents/web/"*.tar.zst
    echo snapshot > "$bundle"

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    [ "$(cat "$BATS_TEST_TMPDIR/restored/vm-agents/web/pabs-bundle-web-$DATE.tar")" = snapshot ]
}

@test "offsite restic: records the verified snapshot of a complete backup" {
    _restic_run

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "$DATE.restic" ]
    grep -q "Offsite snapshot verified" "$BATS_TEST_TMPDIR/out"
}

@test "offsite restic: the second run uploads only what changed and keeps one snapshot" {
    _restic_run
    offsite_sync > /dev/null
    local before
    before=$(du -sk "$REMOTE" | cut -f1)
    _restic_stage 2025-01-08_03-00-00 second

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ "$(_restic_snapshot_count)" -eq 1 ]
    local after
    after=$(du -sk "$REMOTE" | cut -f1)
    [ $(( after - before )) -lt 100 ]
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-08_03-00-00.restic" ]
    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    [ "$(tar -xOf "$BATS_TEST_TMPDIR/restored/vm-agents/web/"*.unpacked/weekly.tar ./world.dat)" = second ]
}

@test "offsite restic: an incomplete backup never replaces the last complete snapshot" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    touch "$FINAL_DIR/INCOMPLETE" "$STAGE_DIR/INCOMPLETE"

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ "$(_restic_snapshot_count)" -eq 2 ]
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-01_03-00-00.restic" ]
    _restic_cli snapshots --tag complete --json | grep -q '"short_id"'
}

@test "offsite restic: a failed upload leaves the earlier snapshot and its record" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    restic() {
        if [[ " $* " == *" backup "* && " $* " != *" --dry-run "* ]]; then return 1; fi
        command restic "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f restic

    [ "$(_restic_snapshot_count)" -eq 1 ]
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-01_03-00-00.restic" ]
    grep -q "ALERT: .*FAILED" "$BATS_TEST_TMPDIR/out"
    _restic_cli check >/dev/null
}

@test "offsite restic: a failed check does not record the snapshot and removes nothing" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    restic() {
        if [[ " $* " == *" check "* ]]; then return 1; fi
        command restic "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f restic

    [ "$(_restic_snapshot_count)" -eq 2 ]
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-01_03-00-00.restic" ]
    grep -q "ALERT: .*check" "$BATS_TEST_TMPDIR/out"
}

@test "offsite restic: no room on the remote uploads nothing and keeps the earlier snapshot" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    _offsite_free_bytes() { echo 10; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ "$(_restic_snapshot_count)" -eq 1 ]
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-01_03-00-00.restic" ]
    grep -q "ALERT: .*does not fit" "$BATS_TEST_TMPDIR/out"
}

@test "offsite restic: OFFSITE_RESET_WHEN_FULL replaces the repository and alerts about the gap" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    OFFSITE_RESET_WHEN_FULL=true
    OFFSITE_RESTIC_MARGIN_BYTES=0
    # Full until the repository is gone.
    _offsite_free_bytes() { if [[ -n "$(ls -A "$REMOTE/restic/snapshots" 2>/dev/null)" ]]; then echo 10; else echo 999999999; fi; }
    _offsite_restic_repo_bytes() { echo 999999999; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ "$(_restic_snapshot_count)" -eq 1 ]
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-08_03-00-00.restic" ]
    grep -q "ALERT: .*no offsite copy until" "$BATS_TEST_TMPDIR/out"
}

@test "offsite restic: an incomplete backup never triggers the reset" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    touch "$FINAL_DIR/INCOMPLETE" "$STAGE_DIR/INCOMPLETE"
    OFFSITE_RESET_WHEN_FULL=true
    _offsite_free_bytes() { echo 10; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ "$(_restic_snapshot_count)" -eq 1 ]
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-01_03-00-00.restic" ]
}

@test "offsite restic: removes the old archives only after a verified complete snapshot" {
    _restic_run
    echo old > "$REMOTE/2024-12-25_03-00-00.tar.zst.gpg"
    echo keep > "$REMOTE/holiday-photos.zip"

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ ! -e "$REMOTE/2024-12-25_03-00-00.tar.zst.gpg" ]
    [ -e "$REMOTE/holiday-photos.zip" ]
}

@test "offsite restic: a failed upload keeps the old archives" {
    _restic_run
    echo old > "$REMOTE/2024-12-25_03-00-00.tar.zst.gpg"
    restic() {
        if [[ " $* " == *" backup "* && " $* " != *" --dry-run "* ]]; then return 1; fi
        command restic "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f restic

    [ -e "$REMOTE/2024-12-25_03-00-00.tar.zst.gpg" ]
}

@test "offsite restic: without a passphrase nothing is uploaded" {
    _restic_run
    RCLONE_ENCRYPTION_PASSWORD=""

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ ! -e "$REMOTE/restic" ]
    grep -q "ALERT: .*SKIPPED" "$BATS_TEST_TMPDIR/out"
}

@test "offsite restic: the passphrase never reaches the log or the output" {
    _restic_run

    offsite_sync > "$BATS_TEST_TMPDIR/out" 2>&1

    ! grep -qF 'p@ss' "$BATS_TEST_TMPDIR/out"
    [ ! -f "$LOG" ] || ! grep -qF 'p@ss' "$LOG"
}

@test "offsite restic: a wrong passphrase does not create a new repository" {
    _restic_run
    offsite_sync > /dev/null
    RCLONE_ENCRYPTION_PASSWORD=other
    _restic_stage 2025-01-08_03-00-00 second

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    grep -q "ALERT: .*FAILED" "$BATS_TEST_TMPDIR/out"
    RCLONE_ENCRYPTION_PASSWORD='p@ss $HOME'
    [ "$(_restic_snapshot_count)" -eq 1 ]
}

@test "validate_config: the restic engine needs a passphrase and refuses gpg-key" {
    _source_validate
    OFFSITE_ENGINE=restic
    RCLONE_REMOTE=gdrive:x
    RCLONE_ENCRYPTION_METHOD=gpg-key
    RCLONE_ENCRYPTION_RECIPIENT=me

    run validate_config

    [[ "$output" == *"OFFSITE_ENGINE=restic"* ]]
}

@test "validate_config: rejects an unknown OFFSITE_ENGINE" {
    _source_validate
    OFFSITE_ENGINE=borg

    run validate_config

    [[ "$output" == *"OFFSITE_ENGINE must be"* ]]
}

# A sandbox run with the restic engine and a local folder as the remote.
_sandbox_restic() {
    command -v restic >/dev/null 2>&1 || skip "restic is not installed"
    command -v rclone >/dev/null 2>&1 || skip "rclone is not installed"
    make_sandbox
    sandbox_config 'OFFSITE_ENGINE="restic"'
    sandbox_config "RCLONE_REMOTE=\"$SB/remote\""
    sandbox_config 'RCLONE_ENCRYPTION_PASSWORD="sandbox-pass"'
    mkdir -p "$SB/remote"
}

_sandbox_snapshots() {
    RESTIC_PASSWORD=sandbox-pass RESTIC_CACHE_DIR="$SB/cache" \
        restic -r "rclone:$SB/remote/restic" snapshots --json 2>/dev/null | grep -o '"short_id"' | wc -l
}

@test "backup.sh: a restic run uploads a snapshot and leaves no staged tree behind" {
    _sandbox_restic

    run_backup

    [ "$status" -eq 0 ]
    [ "$(_sandbox_snapshots)" -eq 1 ]
    [ -z "$(find "$SB_STAGE" -maxdepth 1 -name '.tmp-*')" ]
    [[ "$output" == *"Offsite snapshot verified"* ]]
}

@test "backup.sh: a backup that fails the USB check is not uploaded and leaves no staged tree" {
    _sandbox_restic
    export SB_CORRUPT=1

    run_backup

    [ "$status" -eq 1 ]
    [ "$(_sandbox_snapshots)" -eq 0 ]
    [ -z "$(find "$SB_STAGE" -maxdepth 1 -name '.tmp-*')" ]
}

@test "backup.sh: an offsite failure with the restic engine still ends with a committed USB backup" {
    _sandbox_restic
    sandbox_config 'RCLONE_REMOTE="nosuchremote:pabs"'

    run_backup

    [ "$status" -eq 1 ]
    [ -n "$(ls -d "$SB_ROOT"/20*/ 2>/dev/null)" ]
    bash "$SB/app/backup.sh" --verify
    grep -q "FAILED" "$SB_ALERTS"
    [ -z "$(find "$SB_STAGE" -maxdepth 1 -name '.tmp-*')" ]
}

# Runs the Minecraft agent on one weekly archive. Extra environment in $1.
_mc_agent_bundle() {
    [ "$(id -u)" -eq 0 ] || skip "the agent runs as root"
    command -v zstd >/dev/null || skip "needs zstd"
    base="$BATS_TEST_TMPDIR/stage"
    weekly="$BATS_TEST_TMPDIR/backups/server/archives/weekly"
    mkdir -p "$base" "$weekly"
    echo world > "$weekly/minecraft_backup_test.tar.zst"
    export PABS_AGENT_ETC_CONFIG="$BATS_TEST_TMPDIR/agent-config" PABS_LEFTOVER_DIRS="$base"
    run env AGENT_STAGE_BASE="$base" PABS_TYPE="minecraft" MINECRAFT_BASE="$BATS_TEST_TMPDIR/backups" \
        MC_MIN_AGE_MINUTES=0 "$@" \
        bash -c "bash '$PABS_DIR/src/vm-agent/agent.sh' --bundle-output /tmp/pabs-bundle-test 2>/dev/null"
}

@test "agent minecraft: MC_ARCHIVES_RSYNCABLE=true writes a plain tar that holds the archive unchanged" {
    _mc_agent_bundle MC_ARCHIVES_RSYNCABLE=true

    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$base/pabs-bundle-test.tar" ]
    [ "$(tar -xOf "$base/pabs-bundle-test.tar" ./minecraft/server/archives/minecraft_backup_test.tar.zst)" = world ]
    [ -z "$(find "$base" -maxdepth 1 -name '*.tmp')" ]
}

@test "agent minecraft: without the setting the bundle stays a .tar.zst" {
    _mc_agent_bundle

    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$base/pabs-bundle-test.tar.zst" ]
}

# Replaces the staged bundle with one built from the files in $1.
_restic_bundle_from() {
    rm -f "$STAGE_DIR/vm-agents/web/"*.tar.zst
    tar -C "$1" -cf - . | zstd -q -o "$STAGE_DIR/vm-agents/web/pabs-bundle-web-$DATE.tar.zst"
}

@test "offsite restic: an inner archive never writes through a link the guest planted" {
    _restic_run
    local evil="$BATS_TEST_TMPDIR/evil"
    mkdir -p "$evil/inner"
    echo payload > "$evil/inner/f"
    tar -C "$evil/inner" -cf - . | zstd -q -o "$evil/weekly.tar.zst"
    rm -rf "$evil/inner"
    ln -s "$BATS_TEST_TMPDIR/planted" "$evil/weekly.tar"
    _restic_bundle_from "$evil"

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ ! -e "$BATS_TEST_TMPDIR/planted" ]
    [ "$(_restic_snapshot_count)" -eq 1 ]
}

@test "offsite restic: a bundle that cannot be unpacked goes offsite packed, the others unpacked" {
    _restic_run
    mkdir -p "$STAGE_DIR/vm-agents/db"
    echo "not zstd" > "$STAGE_DIR/vm-agents/db/pabs-bundle-db-$DATE.tar.zst"

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    [ "$(cat "$BATS_TEST_TMPDIR/restored/vm-agents/db/pabs-bundle-db-$DATE.tar.zst")" = "not zstd" ]
    [ -d "$BATS_TEST_TMPDIR/restored/vm-agents/web/pabs-bundle-web-$DATE.tar.zst.unpacked" ]
    grep -q "WARN: .*stays packed" "$BATS_TEST_TMPDIR/out"
    ( cd "$BATS_TEST_TMPDIR/restored" && sha256sum --quiet --check OFFSITE-MANIFEST.sha256 )
}

@test "offsite restic: a bundle that unpacks to more than the staging budget goes offsite packed" {
    _restic_run
    _offsite_unpack_budget() { echo 1000; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    [ -f "$BATS_TEST_TMPDIR/restored/vm-agents/web/pabs-bundle-web-$DATE.tar.zst" ]
    [ -z "$(find "$LOCAL_STAGE_BASE" -maxdepth 1 -name '.offsite-unpack*')" ]
}

@test "offsite restic: an inner archive past the budget stays compressed inside the unpacked bundle" {
    _restic_run
    # Room for the outer bundle, not for the 200 KB the inner archive holds.
    _offsite_unpack_budget() { echo 100000; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    local unpacked="$BATS_TEST_TMPDIR/restored/vm-agents/web/pabs-bundle-web-$DATE.tar.zst.unpacked"
    [ -f "$unpacked/weekly.tar.zst" ]
    [ ! -e "$unpacked/weekly.tar" ]
}

@test "offsite restic: when the snapshot list cannot be read, no snapshot is removed" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    restic() {
        if [[ " $* " == *" snapshots "* && " $* " == *"pabs,complete"* ]]; then return 1; fi
        command restic "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f restic

    [ "$(_restic_snapshot_count)" -eq 2 ]
    grep -q "WARN: .*could not remove older snapshots" "$BATS_TEST_TMPDIR/out"
}

@test "offsite restic: the reset does not happen when the new backup cannot fit on the remote at all" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    OFFSITE_RESET_WHEN_FULL=true
    OFFSITE_RESTIC_MARGIN_BYTES=0
    _offsite_free_bytes() { echo 10; }
    _offsite_restic_repo_bytes() { echo 100; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    [ "$(_restic_snapshot_count)" -eq 1 ]
    [ "$(cat "$BACKUP_ROOT/.offsite-last-complete")" = "2025-01-01_03-00-00.restic" ]
    ! grep -q "Removing the offsite repository" "$BATS_TEST_TMPDIR/out"
}

@test "offsite restic: an upload that fails after the reset says that the offsite copy is gone" {
    _restic_run
    offsite_sync > /dev/null
    _restic_stage 2025-01-08_03-00-00 second
    OFFSITE_RESET_WHEN_FULL=true
    OFFSITE_RESTIC_MARGIN_BYTES=0
    _offsite_free_bytes() { if [[ -n "$(ls -A "$REMOTE/restic/snapshots" 2>/dev/null)" ]]; then echo 10; else echo 999999999; fi; }
    _offsite_restic_repo_bytes() { echo 999999999; }
    restic() {
        if [[ " $* " == *" backup "* && " $* " != *" --dry-run "* && "$*" == *"$REMOTE"* ]]; then return 1; fi
        command restic "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f restic

    grep -q "ALERT: .*FAILED.*offsite copy was removed" "$BATS_TEST_TMPDIR/out"
    [ ! -e "$BACKUP_ROOT/.offsite-last-complete" ]
}

@test "agent minecraft: the plain tar is never written through a link at its temporary path" {
    [ "$(id -u)" -eq 0 ] || skip "the agent runs as root"
    mkdir -p "$BATS_TEST_TMPDIR/stage"
    ln -s "$BATS_TEST_TMPDIR/planted" "$BATS_TEST_TMPDIR/stage/pabs-bundle-test.tar.tmp"

    _mc_agent_bundle MC_ARCHIVES_RSYNCABLE=true

    [ ! -e "$BATS_TEST_TMPDIR/planted" ]
}

@test "agent: the compressed bundle is never written through a link at its temporary path" {
    [ "$(id -u)" -eq 0 ] || skip "the agent runs as root"
    mkdir -p "$BATS_TEST_TMPDIR/stage"
    ln -s "$BATS_TEST_TMPDIR/planted" "$BATS_TEST_TMPDIR/stage/pabs-bundle-test.tar.zst.tmp"

    _mc_agent_bundle

    [ ! -e "$BATS_TEST_TMPDIR/planted" ]
}

@test "backup.sh: removes the staging leftovers of a killed run, and nothing else" {
    make_sandbox
    mkdir -p "$SB_STAGE/.tmp-2025-01-01_03-00-00/etc" "$SB_STAGE/.offsite-unpack-2025-01-01_03-00-00" \
             "$SB_STAGE/.restic-probe-2025-01-01_03-00-00" "$SB_STAGE/.restic-cache" "$SB_STAGE/notes"
    touch "$SB_STAGE/.pabs-agent-notices-2025-01-01_03-00-00"

    run_backup

    [ "$status" -eq 0 ]
    [ ! -e "$SB_STAGE/.tmp-2025-01-01_03-00-00" ]
    [ ! -e "$SB_STAGE/.offsite-unpack-2025-01-01_03-00-00" ]
    [ ! -e "$SB_STAGE/.restic-probe-2025-01-01_03-00-00" ]
    [ ! -e "$SB_STAGE/.pabs-agent-notices-2025-01-01_03-00-00" ]
    [ -d "$SB_STAGE/.restic-cache" ]
    [ -d "$SB_STAGE/notes" ]
    [[ "$output" == *"Removing staging leftover"* ]]
}

@test "backup.sh: --dry-run leaves staging leftovers alone" {
    make_sandbox
    mkdir -p "$SB_STAGE/.tmp-2025-01-01_03-00-00"

    run_backup --dry-run

    [ -d "$SB_STAGE/.tmp-2025-01-01_03-00-00" ]
}

@test "offsite restic: a bundle whose files expand past the budget goes offsite packed" {
    _restic_run
    local sparse="$BATS_TEST_TMPDIR/sparse"
    mkdir -p "$sparse"
    truncate -s 50M "$sparse/hole.img"
    rm -f "$STAGE_DIR/vm-agents/web/"*.tar.zst
    tar --sparse -C "$sparse" -cf - . | zstd -q -o "$STAGE_DIR/vm-agents/web/pabs-bundle-web-$DATE.tar.zst"
    _offsite_unpack_budget() { echo 1000000; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    [ -f "$BATS_TEST_TMPDIR/restored/vm-agents/web/pabs-bundle-web-$DATE.tar.zst" ]
    grep -q "WARN: .*stays packed" "$BATS_TEST_TMPDIR/out"
}

@test "agent: a file planted at the old temporary path does not stop the bundle" {
    [ "$(id -u)" -eq 0 ] || skip "the agent runs as root"
    mkdir -p "$BATS_TEST_TMPDIR/stage"
    echo planted > "$BATS_TEST_TMPDIR/stage/pabs-bundle-test.tar.zst.tmp"

    _mc_agent_bundle

    [ "$status" -eq 0 ]
    [ -s "$base/pabs-bundle-test.tar.zst" ]
    [ "$(cat "$BATS_TEST_TMPDIR/stage/pabs-bundle-test.tar.zst.tmp")" = planted ]
    [ -z "$(find "$base" -maxdepth 1 -name 'pabs-agent-*')" ]
}

@test "pabs-status: with the restic engine it reports the snapshots and the last verified upload" {
    _sandbox_restic
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"
    run_backup
    [ "$status" -eq 0 ]

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"Engine: restic"* ]]
    [[ "$output" == *"1 snapshot(s)"* ]]
    [[ "$output" == *"Last verified complete upload: 20"* ]]
    [[ "$output" != *"Retention policy: min="* ]]
}

@test "pabs-status: with the restic engine it reports a config that cannot upload" {
    _sandbox_restic
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"
    sandbox_config 'RCLONE_ENCRYPTION_PASSWORD=""'

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"needs RCLONE_ENCRYPTION_PASSWORD"* ]]
}

@test "pabs-status: with the restic engine it warns when no verified upload is recorded" {
    _sandbox_restic
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"No verified complete upload is recorded"* ]]
    [[ "$output" != *"No such file or directory"* ]]
}

@test "offsite restic: hard links count once per name in the unpack limit" {
    _restic_run
    local links="$BATS_TEST_TMPDIR/links" i
    mkdir -p "$links"
    head -c 300000 /dev/urandom > "$links/data"
    for i in 1 2 3 4 5 6 7 8 9 10; do ln "$links/data" "$links/link$i"; done
    _restic_bundle_from "$links"
    _offsite_unpack_budget() { echo 1000000; }

    offsite_sync > "$BATS_TEST_TMPDIR/out"

    _restic_cli restore latest --target "$BATS_TEST_TMPDIR/restored" >/dev/null
    [ -f "$BATS_TEST_TMPDIR/restored/vm-agents/web/pabs-bundle-web-$DATE.tar.zst" ]
}

@test "offsite restic: a bundle with more entries than the budget covers is not unpacked at all" {
    _restic_run
    local many="$BATS_TEST_TMPDIR/many" i
    mkdir -p "$many"
    for i in $(seq 1 1000); do : > "$many/f$i"; done
    _restic_bundle_from "$many"
    _offsite_unpack_budget() { echo 1000000; }
    tar() {
        [[ " $* " != *" -xf "* ]] || echo extracted >> "$BATS_TEST_TMPDIR/tar-extracts"
        command tar "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f tar

    [ ! -e "$BATS_TEST_TMPDIR/tar-extracts" ]
    grep -q "WARN: .*stays packed" "$BATS_TEST_TMPDIR/out"
}

@test "_offsite_tree_fits: a size that is no number or too long for the shell does not fit" {
    _restic_run
    mkdir -p "$BATS_TEST_TMPDIR/t"
    _OFFSITE_UNPACK_LEFT=1000000

    du() { printf '99999999999999999999\t%s\n' "${*: -1}"; }
    run _offsite_tree_fits "$BATS_TEST_TMPDIR/t"
    [ "$status" -ne 0 ]

    du() { return 1; }
    run _offsite_tree_fits "$BATS_TEST_TMPDIR/t"
    [ "$status" -ne 0 ]
}

@test "agent: a folder planted at the bundle path makes the run fail and gets no file" {
    [ "$(id -u)" -eq 0 ] || skip "the agent runs as root"
    mkdir -p "$BATS_TEST_TMPDIR/stage/pabs-bundle-test.tar.zst"

    _mc_agent_bundle

    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/stage/pabs-bundle-test.tar.zst")" ]
}

@test "wizard: a new offsite setup uses the restic engine" {
    WIZ_ANSWERS=$'1\n1' _wizard_offsite same same

    [ "$(_cfg_get OFFSITE_ENGINE)" = "restic" ]
    [ "$(_cfg_get RCLONE_REMOTE)" = "gdrive:proxmox-backup" ]
    [ "$(_cfg_get RCLONE_ENCRYPTION_PASSWORD)" = "same" ]
}

@test "wizard: the archive engine can still be chosen" {
    WIZ_ANSWERS=$'1\n2' _wizard_offsite same same

    [ "$(_cfg_get OFFSITE_ENGINE)" = "archive" ]
    [ "$(_cfg_get RCLONE_REMOTE)" = "gdrive:proxmox-backup" ]
}

@test "wizard: the restic engine without a passphrase leaves offsite disabled" {
    WIZ_ANSWERS=$'1\n1' _wizard_offsite "" ""

    [ -z "$(_cfg_get RCLONE_REMOTE)" ]
    [ "$(_cfg_get OFFSITE_ENGINE)" = "archive" ]
    [[ "$output" == *"needs a passphrase"* ]]
}

@test "wizard: public-key encryption keeps the archive engine" {
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    printf '\nRCLONE_ENCRYPTION_METHOD="gpg-key"\nRCLONE_ENCRYPTION_RECIPIENT="me@example.org"\n' >> "$CONFIG"
    source "$PABS_DIR/src/setup/ui.sh"
    source "$PABS_DIR/src/setup/config_editor.sh"
    source "$PABS_DIR/src/setup/steps/offsite.sh"
    JUMP_STEP=""; AUTO_YES=true
    rclone() { [[ "$1" != listremotes ]] || echo gdrive:; }
    gpg() { :; }; restic() { :; }
    _ask_secret() { echo unused; }

    run _step_offsite <<< $'1\n1'

    [ "$(_cfg_get OFFSITE_ENGINE)" = "archive" ]
    [ "$(_cfg_get RCLONE_REMOTE)" = "gdrive:proxmox-backup" ]
    [[ "$output" == *"public-key"* ]]
}

@test "wizard: the dependency step lists restic" {
    _source_wizard_step deps
    apt-get() { echo "APT $*"; }

    run _step_deps < /dev/null

    [[ "$output" == *"restic"* ]]
}

@test "offsite restic: folders that a deep path implies count towards the unpack limit" {
    _restic_run
    local deep="$BATS_TEST_TMPDIR/deep" path i
    path="$deep"
    for i in $(seq 1 400); do path+="/d"; done
    mkdir -p "$path"
    : > "$path/f"
    rm -f "$STAGE_DIR/vm-agents/web/"*.tar.zst
    # Only the file is listed, so the 400 folders above it have no entry.
    tar -C "$deep" -cf - "${path#"$deep"/}/f" | zstd -q -o "$STAGE_DIR/vm-agents/web/pabs-bundle-web-$DATE.tar.zst"
    _offsite_unpack_budget() { echo 1000000; }
    tar() {
        [[ " $* " != *" -xf "* ]] || echo extracted >> "$BATS_TEST_TMPDIR/tar-extracts"
        command tar "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f tar

    [ ! -e "$BATS_TEST_TMPDIR/tar-extracts" ]
}

# ---------------------------------------------------------------------------
# Fault injection: a verified backup exists at every point of a run
#
# Each case starts with one good backup on the USB and offsite, runs a second
# backup that fails or is killed at one step, and then checks that a complete
# backup still verifies in both places and that the next run works again.
# ---------------------------------------------------------------------------

# _fault_sandbox: a restic sandbox that already holds one verified backup.
_fault_sandbox() {
    _sandbox_restic
    run_backup
    [ "$status" -eq 0 ] || { echo "the first run failed: $output"; return 1; }
    rm -f "$SB_ALERTS"
    sleep 1.1
}

# _fault_inject STEP KIND
# KIND fail: the step fails without doing its work.
# KIND kill: the step does its work and the run is then killed with SIGKILL.
# STEP is a function of backup.sh, or rsync, or rename (the final rename on
# the USB), or rename-bad (the rename of a corrupt backup to <date>.bad), or
# restic:<subcommand>, or none.
_fault_inject() {
    export SB_FAULT_STEP="$1" SB_FAULT_KIND="$2"
    cat >> "$SB/app/src/helpers/output.sh" <<'INJECT'

_fault_now() { [[ "$SB_FAULT_KIND" != kill ]] || kill -9 $$; return 1; }
case "${SB_FAULT_STEP:-}" in
    ""|none) ;;
    rename-bad)
        mv() {
            [[ "$2" != *.bad ]] || return 1
            command mv "$@"
        }
        ;;
    rename)
        mv() {
            if [[ "$1" == *.tmp && "$2" == "$FINAL_DIR" ]]; then
                [[ "$SB_FAULT_KIND" != kill ]] || command mv "$@"
                _fault_now; return
            fi
            command mv "$@"
        }
        ;;
    restic:*)
        restic() {
            if [[ " $* " == *" ${SB_FAULT_STEP#restic:} "* && " $* " != *" --dry-run "* ]]; then
                [[ "$SB_FAULT_KIND" != kill ]] || command restic "$@"
                _fault_now; return
            fi
            command restic "$@"
        }
        ;;
    *)
        eval "$(declare -f "$SB_FAULT_STEP" | sed "1s/^$SB_FAULT_STEP /_fault_orig /")"
        eval "$SB_FAULT_STEP() {
            [[ \"\$SB_FAULT_KIND\" != kill ]] || _fault_orig \"\$@\"
            _fault_now
        }"
        ;;
esac
INJECT
}

# A complete backup verifies on the USB, and a complete snapshot restores
# from the remote and matches its checksum list.
_assert_backup_exists() {
    local newest
    newest=$(VM_AGENTS=(); source "$PABS_DIR/src/lib/backups.sh"; newest_complete_backup "$SB_ROOT")
    [ -n "$newest" ] || { echo "no complete backup on the USB"; return 1; }
    bash "$SB/app/backup.sh" --verify="$newest" >/dev/null || { echo "USB backup $newest does not verify"; return 1; }

    local id restored="$SB/restored-$RANDOM"
    _fault_restic check >/dev/null || { echo "restic check failed"; return 1; }
    id=$(_fault_restic snapshots --tag pabs,complete --json | grep -o '"short_id":"[0-9a-f]*"' | cut -d'"' -f4 | tail -1)
    [ -n "$id" ] || { echo "no complete offsite snapshot"; return 1; }
    _fault_restic restore "$id" --target "$restored" >/dev/null || { echo "restore failed"; return 1; }
    ( cd "$restored" && sha256sum --quiet --check OFFSITE-MANIFEST.sha256 ) || { echo "restored snapshot does not match"; return 1; }
    rm -rf "$restored"
}

_fault_restic() {
    RESTIC_PASSWORD=sandbox-pass RESTIC_CACHE_DIR="$SB/cache" \
        command restic -r "rclone:$SB/remote/restic" "$@" 2>/dev/null
}

# _fault_case STEP KIND [ENV=VALUE...]
_fault_case() {
    local step="$1" kind="$2" setting
    shift 2
    _fault_sandbox
    for setting in "$@"; do export "${setting?}"; done
    _fault_inject "$step" "$kind"

    run_backup
    echo "faulted run: status $status"
    echo "$output" | tail -15

    # A run that fails without being killed says so.
    if [[ "$kind" == fail && "$status" -ne 0 ]]; then
        [ -s "$SB_ALERTS" ] || { echo "the failed run sent no alert"; return 1; }
    fi
    _assert_backup_exists

    # The next normal run works again and leaves nothing behind.
    for setting in "$@"; do unset "${setting%%=*}"; done
    export SB_FAULT_STEP=""
    sleep 1.1
    run_backup
    echo "next run: status $status"
    echo "$output" | tail -15
    [ "$status" -eq 0 ]
    _assert_backup_exists
    [ -z "$(find "$SB_STAGE" -maxdepth 1 \( -name '.tmp-*' -o -name '.offsite-unpack-*' -o -name '.restic-probe-*' \))" ]
    [ -z "$(find "$SB_ROOT" -maxdepth 1 -name '*.tmp')" ]
}

@test "fault: the agent section fails"            { _fault_case section_vm_agents fail; }
@test "fault: killed after the agent section"     { _fault_case section_vm_agents kill; }
@test "fault: the manifest step fails"            { _fault_case generate_and_verify_manifest fail; }
@test "fault: killed after the manifest step"     { _fault_case generate_and_verify_manifest kill; }
@test "fault: the USB space step fails"           { _fault_case ensure_usb_space fail; }
@test "fault: killed after the USB space step"    { _fault_case ensure_usb_space kill; }
@test "fault: the copy to the USB fails"          { _fault_case rsync fail; }
@test "fault: killed after the copy to the USB"   { _fault_case rsync kill; }
@test "fault: the final rename fails"             { _fault_case rename fail; }
@test "fault: killed after the final rename"      { _fault_case rename kill; }
@test "fault: writing the restore script fails"   { _fault_case generate_restore_script fail; }
@test "fault: killed after the restore script"    { _fault_case generate_restore_script kill; }
@test "fault: writing the recovery playbook fails" { _fault_case generate_dr_playbook fail; }
@test "fault: extending the manifest fails"       { _fault_case extend_manifest_on_usb fail; }
@test "fault: killed after extending the manifest" { _fault_case extend_manifest_on_usb kill; }
@test "fault: the copy on the USB is corrupt"     { _fault_case none fail SB_CORRUPT=1; }
@test "fault: killed after the USB check"         { _fault_case verify_manifest_on_usb kill; }
@test "fault: a corrupt copy cannot be renamed to .bad" { _fault_case rename-bad fail SB_CORRUPT=1; }
@test "fault: killed after a bad backup is set aside" { _fault_case set_aside_bad_backup kill SB_CORRUPT=1; }
@test "fault: preparing the offsite tree fails"   { _fault_case offsite_build_tree fail; }
@test "fault: killed after the offsite tree is ready" { _fault_case offsite_build_tree kill; }
@test "fault: the offsite upload fails"           { _fault_case restic:backup fail; }
@test "fault: killed after the offsite upload"    { _fault_case restic:backup kill; }
@test "fault: the offsite check fails"            { _fault_case restic:check fail; }
@test "fault: killed after the offsite check"     { _fault_case restic:check kill; }
@test "fault: removing older snapshots fails"     { _fault_case restic:forget fail; }
@test "fault: killed after older snapshots are removed" { _fault_case restic:forget kill; }
@test "fault: the rotation on the USB fails"      { _fault_case rotate_old_backups fail; }
@test "fault: killed after the rotation on the USB" { _fault_case rotate_old_backups kill; }
@test "fault: writing the run summary fails"      { _fault_case write_run_summary fail; }
@test "fault: the USB drive is read-only at the copy" { _fault_case rsync fail SB_USB_FREE_KB=1; }

@test "_offsite_inodes_free: keeps a reserve and tells a full inode table from none" {
    _restic_run
    df() { printf 'Filesystem Inodes IUsed IFree IUse%% Mounted\nfake %s 1 %s 1%% /\n' "$INODES_TOTAL" "$INODES_FREE"; }

    INODES_TOTAL=5000000 INODES_FREE=4000000
    run _offsite_inodes_free 1000
    [ "$status" -eq 0 ]

    INODES_TOTAL=5000000 INODES_FREE=10500
    run _offsite_inodes_free 1000
    [ "$status" -ne 0 ]

    INODES_TOTAL=5000000 INODES_FREE=0
    run _offsite_inodes_free 1
    [ "$status" -ne 0 ]

    INODES_TOTAL=0 INODES_FREE=0
    run _offsite_inodes_free 1000
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Offsite restore check
# ---------------------------------------------------------------------------

@test "backup.sh --verify-offsite: restores the newest complete snapshot and confirms it" {
    _sandbox_restic
    run_backup
    [ "$status" -eq 0 ]
    rm -f "$SB_ALERTS"

    run_backup --verify-offsite

    [ "$status" -eq 0 ]
    [[ "$output" == *"Offsite restore check passed"* ]]
    [ ! -e "$SB_ALERTS" ]
    [ -z "$(find "$SB_STAGE" -maxdepth 1 -name '.offsite-verify-*')" ]
    grep -q '^20' "$SB_ROOT/.offsite-last-restore-check"
}

@test "backup.sh --verify-offsite: a damaged repository fails the check and alerts" {
    _sandbox_restic
    run_backup
    [ "$status" -eq 0 ]
    rm -f "$SB_ALERTS"
    local pack
    for pack in $(find "$SB/remote/restic/data" -type f); do
        printf 'damage' | dd of="$pack" bs=1 seek=40 conv=notrunc 2>/dev/null
    done
    rm -rf "$SB_STAGE/.restic-cache"

    run_backup --verify-offsite

    [ "$status" -eq 1 ]
    grep -q "OFFSITE RESTORE CHECK FAILED" "$SB_ALERTS"
    [ -z "$(find "$SB_STAGE" -maxdepth 1 -name '.offsite-verify-*')" ]
    [ ! -e "$SB_ROOT/.offsite-last-restore-check" ]
}

@test "backup.sh --verify-offsite: without a complete snapshot it fails and alerts" {
    _sandbox_restic

    run_backup --verify-offsite

    [ "$status" -eq 1 ]
    grep -q "OFFSITE RESTORE CHECK FAILED" "$SB_ALERTS"
}

@test "backup.sh --verify-offsite: says that it needs the restic engine" {
    make_sandbox

    run_backup --verify-offsite

    [ "$status" -eq 1 ]
    [[ "$output" == *"needs OFFSITE_ENGINE=restic"* ]]
}

@test "offsite restic: each run reads back a share of the uploaded data" {
    _restic_run
    OFFSITE_CHECK_DATA_PERCENT=5
    restic() {
        [[ " $* " != *" check "* ]] || echo "$*" >> "$BATS_TEST_TMPDIR/checks"
        command restic "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f restic

    grep -q -- "--read-data-subset 5%" "$BATS_TEST_TMPDIR/checks"
}

@test "offsite restic: OFFSITE_CHECK_DATA_PERCENT=0 checks the structure only" {
    _restic_run
    OFFSITE_CHECK_DATA_PERCENT=0
    restic() {
        [[ " $* " != *" check "* ]] || echo "$*" >> "$BATS_TEST_TMPDIR/checks"
        command restic "$@"
    }

    offsite_sync > "$BATS_TEST_TMPDIR/out"
    unset -f restic

    ! grep -q -- "--read-data-subset" "$BATS_TEST_TMPDIR/checks"
}

@test "validate_config: rejects an OFFSITE_CHECK_DATA_PERCENT above 100" {
    _source_validate
    OFFSITE_CHECK_DATA_PERCENT=250

    run validate_config

    [[ "$output" == *"OFFSITE_CHECK_DATA_PERCENT"* ]]
}

@test "wizard: the cron step schedules the monthly offsite restore check for the restic engine" {
    _source_wizard_step cron
    _cfg_set OFFSITE_ENGINE restic
    _cfg_set RCLONE_REMOTE gdrive:x
    BACKUP_SCRIPT=/opt/pabs/backup.sh
    STATUS_SCRIPT=/opt/pabs/pabs-status.sh
    CRONTAB="$BATS_TEST_TMPDIR/crontab"
    : > "$CRONTAB"
    crontab() {
        if [[ "$1" == -l ]]; then cat "$CRONTAB"; return; fi
        local content
        content=$(cat)
        printf '%s\n' "$content" > "$CRONTAB"
    }

    run _step_cron <<< "1"

    grep -qF "bash /opt/pabs/backup.sh --verify-offsite" "$CRONTAB"
    [ "$(grep -c "backup.sh" "$CRONTAB")" -eq 2 ]
}

@test "wizard: the cron step adds no restore check for the archive engine" {
    _wizard_cron 1

    ! grep -qF -- "--verify-offsite" "$CRONTAB"
}

@test "recovery playbook: with the restic engine it gives the restic restore commands" {
    stub_logger
    SCRIPT_VERSION=test; FINAL_DIR="$BATS_TEST_TMPDIR/backup"
    RCLONE_REMOTE="gdrive:proxmox-backup"; OFFSITE_ENGINE=restic; RCLONE_ENCRYPTION_PASSWORD=secret-pass
    mkdir -p "$FINAL_DIR"
    source "$PABS_DIR/src/lib/offsite.sh"
    source "$PABS_DIR/src/helpers/output.sh"

    generate_dr_playbook

    local doc="$FINAL_DIR/DISASTER-RECOVERY.md"
    grep -qF 'restic -r "rclone:gdrive:proxmox-backup/restic" restore latest --tag complete' "$doc"
    grep -qF 'sha256sum --quiet --check OFFSITE-MANIFEST.sha256' "$doc"
    grep -qF 'apt install rclone restic' "$doc"
    ! grep -qF 'gpg -d' "$doc"
    ! grep -qF 'secret-pass' "$doc"
}

# ---------------------------------------------------------------------------
# Status overview: what is backed up, how, why, where, and what is not
# ---------------------------------------------------------------------------

@test "backup.sh: the run summary lists what was not backed up, as valid JSON" {
    make_sandbox
    printf '\nsection_cron_jobs() { RUN_NOTICES+=('"'"'volume "x" at C:\\data NOT backed up'"'"'); }\n' >> "$SB/app/src/lib/sections.sh"

    run_backup

    local summary
    summary=$(echo "$SB_ROOT"/20*/RUN-SUMMARY.json)
    grep -q '"notices": \[' "$summary"
    grep -qF 'volume \"x\" at C:\\data NOT backed up' "$summary"
    if command -v python3 >/dev/null 2>&1; then
        [ "$(command python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["notices"][0])' "$summary")" = 'volume "x" at C:\data NOT backed up' ]
    fi
}

# A sandbox with one agent and one finished run. $1 is the type the agent
# reports, empty for an agent that does not answer.
_overview_sandbox() {
    make_sandbox
    cp "$PABS_DIR/pabs-status.sh" "$SB/app/"
    sandbox_config 'VM_AGENTS=("web 10.0.0.1 root /opt/agent.sh")'
    export SB_AGENT_TYPE="$1"
    ssh() {
        [[ -n "$SB_AGENT_TYPE" ]] || return 255
        [[ "$*" != *"--type"* ]] || echo "$SB_AGENT_TYPE"
    }
    export -f ssh
}

@test "pabs-status: the overview says what an agent backs up and why" {
    _overview_sandbox docker
    run_backup

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"What Is Backed Up"* ]]
    [[ "$output" == *"[web] docker: compose files"* ]]
    [[ "$output" == *"why:"* ]]
    [[ "$output" == *"/etc/pve"* ]]
}

@test "pabs-status: the overview names what is not backed up" {
    _overview_sandbox docker
    printf '\nsection_cron_jobs() { RUN_NOTICES+=("volume x NOT backed up"); }\n' >> "$SB/app/src/lib/sections.sh"
    run_backup

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"NOT backed up"*"Virtual disks"* ]]
    [[ "$output" == *"Last run: volume x NOT backed up"* ]]
}

@test "pabs-status: the overview reports an agent without data in the newest backup" {
    _overview_sandbox docker
    export SB_FAIL_AGENTS=web
    run_backup

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"[web] has no data in the newest backup"* ]]
}

@test "pabs-status: the overview says where the copies are" {
    _overview_sandbox docker
    run_backup
    local newest
    newest=$(basename "$(ls -d "$SB_ROOT"/20*/)")

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"Where the copies are"* ]]
    [[ "$output" == *"USB drive: newest complete backup $newest"* ]]
    [[ "$output" == *"Offsite: not configured"* ]]
}

@test "pabs-status: the overview copes with an agent that does not tell its type" {
    _overview_sandbox ""
    run_backup

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"[web] type not known"* ]]
}

@test "pabs-status: the overview says so when no complete backup exists" {
    _overview_sandbox docker

    run bash "$SB/app/pabs-status.sh"

    [[ "$output" == *"USB drive: no complete backup exists"* ]]
}

# ---------------------------------------------------------------------------
# One-time setup: nothing is left for the user to do by hand
# ---------------------------------------------------------------------------

# The run step with a backup script that records how it was called.
# $1: exit status of a backup, $2: exit status of --verify, $3: typed choice.
_wizard_first_run() {
    _source_wizard_step run
    BOLD=""; GREEN=""; RESET=""
    BACKUP_SCRIPT="$BATS_TEST_TMPDIR/backup.sh" STATUS_SCRIPT="$BATS_TEST_TMPDIR/status.sh"
    cat > "$BACKUP_SCRIPT" <<SCRIPT
echo "\$*" >> "$BATS_TEST_TMPDIR/backup-calls"
case "\$*" in *--verify*) exit $2 ;; esac
exit $1
SCRIPT
    echo "exit 0" > "$STATUS_SCRIPT"
    # A typed choice is read only without --yes.
    [[ -z "${3:-}" ]] || AUTO_YES=false
    run _step_run <<< "${3:-}"
}

@test "wizard: the first backup is verified right after it ran" {
    _wizard_first_run 0 0

    grep -qx -- "--verify" "$BATS_TEST_TMPDIR/backup-calls"
    [[ "$output" == *"The first backup is verified"* ]]
}

@test "wizard: a first backup that does not verify is reported as an error" {
    _wizard_first_run 0 1

    [[ "$output" == *"could NOT be verified"* ]]
    [[ "$output" != *"The first backup is verified"* ]]
}

@test "wizard: a failed first backup is not verified" {
    _wizard_first_run 1 0

    ! grep -qx -- "--verify" "$BATS_TEST_TMPDIR/backup-calls"
}

@test "wizard: skipping the first backup says that no backup exists yet" {
    _wizard_first_run 0 0 3

    [[ "$output" == *"No backup exists yet"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/backup-calls" ]
}

@test "update: the step works under an older setup.sh and schedules the missed-run check" {
    command -v python3 >/dev/null 2>&1 || skip "needs python3"
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    # What a setup.sh from before 3.7 loaded before it called _step_update.
    source "$PABS_DIR/src/setup/ui.sh"
    source "$PABS_DIR/src/setup/config_editor.sh"
    source "$PABS_DIR/src/setup/steps/update.sh"
    JUMP_STEP=""; AUTO_YES=true
    BACKUP_SCRIPT=/opt/pabs/backup.sh
    STATUS_SCRIPT=/opt/pabs/pabs-status.sh
    CRONTAB="$BATS_TEST_TMPDIR/crontab"
    echo "0 3 * * 0  bash /opt/pabs/backup.sh >> /var/log/pabs-cron.log 2>&1" > "$CRONTAB"
    crontab() {
        if [[ "$1" == -l ]]; then cat "$CRONTAB"; return; fi
        local content
        content=$(cat)
        printf '%s\n' "$content" > "$CRONTAB"
    }

    run _step_update

    [ "$status" -eq 0 ]
    [[ "$output" != *"command not found"* ]]
    grep -qF "bash /opt/pabs/pabs-status.sh --alert-if-stale" "$CRONTAB"
    grep -qF "0 3 * * 0  bash /opt/pabs/backup.sh" "$CRONTAB"
}

@test "update: no schedule is added on a host that has no backup schedule" {
    command -v python3 >/dev/null 2>&1 || skip "needs python3"
    CONFIG="$BATS_TEST_TMPDIR/config.sh"
    cp "$PABS_DIR/config.template.sh" "$CONFIG"
    source "$PABS_DIR/src/setup/ui.sh"
    source "$PABS_DIR/src/setup/config_editor.sh"
    source "$PABS_DIR/src/setup/steps/update.sh"
    JUMP_STEP=""; AUTO_YES=true
    BACKUP_SCRIPT=/opt/pabs/backup.sh
    STATUS_SCRIPT=/opt/pabs/pabs-status.sh
    CRONTAB="$BATS_TEST_TMPDIR/crontab"
    : > "$CRONTAB"
    crontab() { if [[ "$1" == -l ]]; then cat "$CRONTAB"; else cat > /dev/null; echo changed >> "$BATS_TEST_TMPDIR/crontab-writes"; fi; }

    run _step_update

    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/crontab-writes" ]
}
