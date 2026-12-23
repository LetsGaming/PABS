#!/bin/bash
# =============================================================================
# PABS Configuration Template
# Copy to config.sh before editing. config.sh is .gitignored — git pulls
# never touch your settings.
# Proxmox Automated Backup System: v3.7
#
# This is the ONLY file you need to edit for a standard setup.
# All other files are library code that should not require changes.
# =============================================================================

# -----------------------------------------------------------------------------
# USB TARGET
# -----------------------------------------------------------------------------

# Mount point of your USB stick
USB_MOUNT="/mnt/backup-usb"

# UUID of the USB partition — get this with: blkid /dev/sdX1
# Leave empty to skip UUID check (less safe — any drive at USB_MOUNT will be used)
TARGET_UUID=""

# How many completed weekly backups to keep before rotating old ones.
# The newest complete backup is never rotated, so one more can remain.
KEEP_BACKUPS=4

# The daily check (pabs-status.sh --alert-if-stale) sends an alert when the
# newest complete backup is older than this many days. Set it to the days
# between two scheduled runs plus one. The setup wizard does that.
BACKUP_MAX_AGE_DAYS=8

# -----------------------------------------------------------------------------
# LOCAL STAGING
# -----------------------------------------------------------------------------
# All backup data is assembled here on the Proxmox host's own disk first.
# The USB drive sees only a single sequential write at the very end.
# This directory needs enough free space to hold one full backup
# (roughly: all configs + VM agent bundles combined).
#
# DEFAULT: /var/tmp/pabs-stage  (survives reboots, lives on root LVM)
# The directory must be owned by root. PABS refuses to run otherwise.
#
# ⚠  On Proxmox nodes with a small root partition (common with LVM-thin or
#    ZFS installs), root may only be 20–30 GB. If your archives are large,
#    point this at a bigger volume instead:
#
#    ZFS install:        LOCAL_STAGE_BASE="/rpool/data/pabs-stage"
#    Directory storage:  LOCAL_STAGE_BASE="/mnt/pve/mystore/pabs-stage"
#
# The script will warn at startup if the staging filesystem is the same
# device as / and has less than LOCAL_STAGE_WARN_GB free.
LOCAL_STAGE_BASE="/var/tmp/pabs-stage"
LOCAL_STAGE_WARN_GB=5

# -----------------------------------------------------------------------------
# VM / LXC AGENT BACKUPS
# -----------------------------------------------------------------------------
# Each entry backs up one VM or LXC using the PABS agent installed on that
# host. The agent auto-detects the VM type and produces a minimal,
# restore-ready bundle:
#
#   docker  — all docker-compose.yml + .env files, Docker daemon config,
#             package list. Works with or without a manager (Dockge, Portainer).
#   haos    — full native HA snapshot (.tar) via the ha CLI — one-click
#             restore via the HA UI or ha backup restore <slug>.
#   generic — /etc (full), cron jobs, scripts, package list. Covers Pi-hole,
#             AdGuard, Nginx, and any plain Debian/Ubuntu LXC or VM.
#
# The agent is deployed once per VM with install-agent.sh, and its behaviour
# is configured via /etc/pabs-agent/config on each VM. See INTEGRATION.md
# for the full setup guide and all available options.
#
# FORMAT:  "label  ip-or-hostname  ssh-user  /path/to/agent.sh"
#
#   label       Short name. Used for the backup subfolder and log output.
#               Must be unique. Use lowercase-with-dashes.
#   ip/host     Address reachable from this Proxmox host.
#   ssh-user    SSH user on the VM. Must be root (or another user with uid 0):
#               the agent refuses to run otherwise.
#   agent-path  Full path to agent.sh on the remote VM.
#               Default install location: /opt/pabs-agent/agent.sh
#
# EXAMPLE:
#   VM_AGENTS=(
#       "docker-vm    192.168.1.10   root    /opt/pabs-agent/agent.sh"
#       "haos         192.168.1.20   root    /opt/pabs-agent/agent.sh"
#       "pihole-lxc   192.168.1.30   root    /opt/pabs-agent/agent.sh"
#       "adguard-lxc  192.168.1.31   root    /opt/pabs-agent/agent.sh"
#   )
#
# Leave empty to skip VM agent backups entirely:
VM_AGENTS=()

# Shared SSH key for all VM agent connections.
# Leave empty to use the Proxmox host's default key (~/.ssh/id_ed25519 etc.)
# Recommended: use a dedicated key so rotating root's default key doesn't
# silently break agent backups.
#   Generate: ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519_pabs_agent -N ""
#   Deploy:   ssh-copy-id -i /root/.ssh/id_ed25519_pabs_agent.pub root@<vm-ip>
VM_SSH_KEY=""

# Per-VM SSH key override — set VM_SSH_KEY_<label> (dashes become underscores).
# Takes precedence over VM_SSH_KEY for that specific VM.
# Example for label "docker-vm":
#   VM_SSH_KEY_docker_vm="/root/.ssh/id_ed25519_dockervm"

# Per-VM SSH port: set VM_SSH_PORT_<label> (same naming) when a VM does not
# listen on 22. install-agent.sh --port writes it. Example for the HAOS add-on:
#   VM_SSH_PORT_haos=22222

# (VM_AGENT_KEEP_BUNDLES was removed in v3.6: each dated backup is a full,
#  independent snapshot containing exactly one bundle per VM, so there was
#  never anything to prune inside a run. Cross-run retention is KEEP_BACKUPS.)

# Maximum number of VM agents to run in parallel (default: 1 = sequential).
# Increase if you have many agents and want to cut total backup time.
# Log lines from parallel workers are written sequentially via the shared log.
VM_AGENT_MAX_PARALLEL=1

# Timeout (seconds) for each agent's remote execution. If an agent hangs —
# e.g. a docker command stalls — PABS will kill the SSH session after this
# many seconds and mark the agent as failed. Default: 600 (10 minutes).
VM_AGENT_TIMEOUT=600

# Time limit (seconds) for pulling one agent file to the host. A pull is also
# ended when no data moves for 600 seconds. Raise this for very large bundles
# on a slow link. Default: 14400 (4 hours).
VM_AGENT_PULL_TIMEOUT=14400

# Minimum free space (KB) required on local stage after each agent bundle pull.
# If breached the agent section aborts immediately. Default: 512 MB.
VM_AGENT_STAGE_MIN_FREE_KB=524288

# SSH options applied to every VM agent connection.
# StrictHostKeyChecking=yes requires host keys to be registered via install-agent.sh.
VM_AGENT_SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 \
                   -o ServerAliveInterval=30 \
                   -o ServerAliveCountMax=5 \
                   -o StrictHostKeyChecking=yes \
                   -o UserKnownHostsFile=/root/.ssh/pabs_known_hosts)

# -----------------------------------------------------------------------------
# NOTIFICATIONS
# -----------------------------------------------------------------------------

# Discord webhook URL. Alerts fire on failures, warnings and success.
# Create one at: Server Settings → Integrations → Webhooks
# Leave empty to disable.
DISCORD_WEBHOOK=""

# Email address for failure and warning alerts, and for a success that has
# notices (leave empty to disable).
# Requires: apt install mailutils + a working MTA (e.g. postfix/nullmailer)
NOTIFY_EMAIL=""

# -----------------------------------------------------------------------------
# OPTIONAL FEATURES
# -----------------------------------------------------------------------------

# Set to "true" to export ZFS pool/dataset layout into system-state/
# Default is "true" because ZFS is the standard Proxmox installer choice since PVE 6.x.
# Set to "false" only on setups that do not use ZFS at all.
BACKUP_ZFS="true"

# Offsite sync via rclone — provides the third copy for 3-2-1 backup compliance.
# Runs after each successful USB commit. A failure leaves the USB backup intact.
#
# Prerequisites:
#   apt install rclone
#   rclone config  — set up a named remote (e.g. "gdrive", "onedrive", "backblaze")
#
# Examples:
#   RCLONE_REMOTE="gdrive:proxmox-backup"        # Google Drive (15 GB free)
#   RCLONE_REMOTE="onedrive:proxmox-backup"      # OneDrive (5 GB free)
#   RCLONE_REMOTE="backblaze:my-bucket/proxmox"  # Backblaze B2
#   RCLONE_REMOTE="hetzner-sftp:backup/proxmox"  # any SFTP/S3-compatible remote
#
# Only the base remote name is configured here. Encryption (if enabled) is
# handled separately by PABS using GPG — no extra rclone config steps needed.
#
# Leave empty to disable offsite sync entirely.
RCLONE_REMOTE=""

# How the backup goes offsite.
#   "archive"  One archive per backup, <DATE>.tar.zst or <DATE>.tar.zst.gpg.
#              Every run uploads everything.
#   "restic"   A restic repository in <RCLONE_REMOTE>/restic. A run uploads only
#              the data that changed, and older data is removed only after the
#              new upload is verified. Needs: apt install restic, and
#              RCLONE_ENCRYPTION_PASSWORD (restic always encrypts). It does not
#              work with RCLONE_ENCRYPTION_METHOD="gpg-key".
OFFSITE_ENGINE="archive"

# restic engine only, for a remote too small for the old data plus the change.
# When "true", and the upload of a complete backup does not fit, PABS removes
# the offsite repository BEFORE the upload. There is then no offsite copy while
# the upload runs, or after it fails. When "false", such a run uploads nothing,
# sends an alert, and the earlier offsite copy stays.
OFFSITE_RESET_WHEN_FULL="false"

# restic engine only. After each upload PABS downloads this share of the data
# in the repository, in percent, and compares it with its checksums. 0 checks
# the structure only. The full check is: backup.sh --verify-offsite
OFFSITE_CHECK_DATA_PERCENT=2

# Extra rclone flags — bandwidth limit, parallel transfers, etc.
# "--bwlimit 5M" caps upload at 5 MB/s to avoid saturating the uplink.
RCLONE_EXTRA_OPTS="--bwlimit 5M"

# Where the offsite archive is assembled before upload.
# Default: LOCAL_STAGE_BASE (leave empty). Deliberately NOT /tmp — on many
# Proxmox installs /tmp is tmpfs (RAM-backed), and an agent-heavy archive
# could consume gigabytes of RAM. Point this at any disk-backed path with
# room for one compressed backup if you want it elsewhere.
OFFSITE_TMP_DIR=""

# -----------------------------------------------------------------------------
# OFFSITE RETENTION
# -----------------------------------------------------------------------------
# Controls how many backups to keep on the offsite remote and how much storage
# to consume. Useful for fitting within free-tier limits (OneDrive 5 GB,
# Google Drive 15 GB) while guaranteeing a minimum number of restore points.
#
# The new upload and the last upload of a complete backup are never pruned, even
# when the remote then stays above a limit. An alert reports that.
#
# RCLONE_KEEP_MIN  — Never delete below this many offsite backups, even if
#                    RCLONE_KEEP_MAX or RCLONE_MAX_STORAGE_GB would require it.
#                    Set to 1 to always keep at least one offsite copy.
#
# RCLONE_KEEP_MAX  — Prune oldest offsite backups once this count is exceeded.
#                    Set to 0 to disable count-based pruning (rely on storage cap only).
#
# RCLONE_MAX_STORAGE_GB — Hard cap on total remote storage used by PABS (in GB).
#                         Oldest backups are pruned to stay under this limit,
#                         but never below RCLONE_KEEP_MIN.
#                         Set to 0 to disable storage-based pruning.
#
# Example — free-tier OneDrive (5 GB), always keep at least 1 backup:
#   RCLONE_KEEP_MIN=1
#   RCLONE_KEEP_MAX=2
#   RCLONE_MAX_STORAGE_GB=4   # leave 1 GB headroom on the 5 GB free tier
#
# Example — paid remote, keep up to a month of weeklies:
#   RCLONE_KEEP_MIN=2
#   RCLONE_KEEP_MAX=8
#   RCLONE_MAX_STORAGE_GB=0   # no storage cap
RCLONE_KEEP_MIN=1
RCLONE_KEEP_MAX=4
RCLONE_MAX_STORAGE_GB=0

# For a remote that cannot hold two archives. When "true", and the new archive
# of a complete backup only fits under RCLONE_MAX_STORAGE_GB after the last
# archive is removed, PABS removes it BEFORE the upload. There is then no
# offsite copy while the upload runs, or after it fails. Needs a cap above 0.
RCLONE_REPLACE_WHEN_FULL="false"

# -----------------------------------------------------------------------------
# OFFSITE ENCRYPTION
# -----------------------------------------------------------------------------
# When RCLONE_ENCRYPTION_PASSWORD is set, each backup archive is encrypted
# with GPG (AES-256 symmetric) before upload. The cloud provider sees only an
# opaque .tar.zst.gpg blob.
#
# Requires: apt install gnupg
#
# To decrypt and extract a backup manually:
#   gpg -d <DATE>.tar.zst.gpg | tar --use-compress-program=zstd -xf -
#
# If encryption is configured but cannot happen (no gpg, or a method without a
# passphrase), nothing is uploaded and the run reports an error.
#
# RCLONE_ENCRYPTION_PASSWORD — Passphrase. Leave empty to disable encryption.
#                              Required to restore: store this passphrase safely
#                              (e.g. in a password manager), separately from the
#                              USB backup itself.
#
# ⚠  This value is automatically REDACTED in the config.sh copy written to
#    USB, so it does not travel with the local backup.
RCLONE_ENCRYPTION_PASSWORD=""

# RCLONE_ENCRYPTION_METHOD — How to encrypt the offsite archive:
#
#   "symmetric"  (default) — AES-256 with RCLONE_ENCRYPTION_PASSWORD above.
#                            Simple. The passphrase encrypts AND decrypts, so it
#                            must be available on/near this host.
#
#   "gpg-key"              — Public-key (asymmetric) encryption to a recipient's
#                            GPG public key. The PRIVATE key needed to decrypt
#                            never lives on this host — stronger protection if
#                            the host is compromised or the USB is lost.
#                            Requires RCLONE_ENCRYPTION_RECIPIENT below, and the
#                            recipient's PUBLIC key imported into root's keyring:
#                              gpg --import recipient-public-key.asc
#
# Leave empty to use "symmetric".
RCLONE_ENCRYPTION_METHOD=""

# RCLONE_ENCRYPTION_RECIPIENT — Only used when RCLONE_ENCRYPTION_METHOD="gpg-key".
# The key id, fingerprint, or email of the recipient public key to encrypt to.
#   Example: RCLONE_ENCRYPTION_RECIPIENT="backups@example.com"
RCLONE_ENCRYPTION_RECIPIENT=""

# =============================================================================
# INTERNAL VARS — do not edit below this line
# =============================================================================




BACKUP_ROOT="$USB_MOUNT/proxmox-backup"



# Persistent log lives outside per-backup dirs so it survives rotation
LOG="$BACKUP_ROOT/backup.log"
LOCK_FILE="$LOCAL_STAGE_BASE/.backup.lock"

WARNINGS=0
ERRORS=0

# Immutable after sourcing — guard against accidental re-assignment in scripts
# sourced later (custom scripts, type handlers).
readonly USB_MOUNT BACKUP_ROOT LOCAL_STAGE_BASE LOG LOCK_FILE