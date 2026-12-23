# Configuration reference

`config.sh` is the only file you edit. All variables are documented here with type, default, and examples. The setup wizard writes most of these interactively — edit `config.sh` directly to fine-tune anything it does not cover.

> **Security note:** `config.sh` may contain webhook URLs, API tokens, and encryption passphrases. Restrict access after setup:
> ```bash
> chmod 600 /opt/pabs/config.sh
> ```
> Secrets are automatically redacted from the `config.sh` copy written into each backup. See [Secret redaction](#secret-redaction) for the full list.

---

## USB target

### `USB_MOUNT`

**Type:** path | **Default:** `"/mnt/backup-usb"`

Mount point of the USB stick. PABS refuses to run if nothing is mounted here.

```bash
USB_MOUNT="/mnt/backup-usb"
```

### `TARGET_UUID`

**Type:** string | **Default:** `""` (disabled)

UUID of the USB partition. When set, PABS compares it with the drive that is mounted at `USB_MOUNT` and stops on a mismatch. The UUID of the filesystem or of the LUKS container under it both count. For a new stick, set the new UUID here.

```bash
blkid /dev/sdX1    # get the UUID
```

```bash
TARGET_UUID=""                                       # disabled — any drive at USB_MOUNT is used
TARGET_UUID="a1b2c3d4-e5f6-7890-abcd-ef1234567890"  # recommended
```

### `KEEP_BACKUPS`

**Type:** positive integer | **Default:** `4`

How many backups to keep on USB. Rotation runs after the new backup is committed and verified. It never removes the newest complete backup, so up to `KEEP_BACKUPS + 1` can remain. A backup is complete when its run recorded no error and it holds data for every agent in `VM_AGENTS`. A run with errors writes an `INCOMPLETE` file into its backup.

```bash
KEEP_BACKUPS=4    # ~1 month at weekly cadence
KEEP_BACKUPS=8    # ~2 months
```

### `BACKUP_MAX_AGE_DAYS`

**Type:** positive integer | **Default:** `8`

`pabs-status.sh --alert-if-stale` sends an alert when the newest complete backup on the USB drive is older than this many days. With `RCLONE_REMOTE` set, the same limit applies to the newest complete offsite copy. It also alerts when the drive is not mounted or no complete backup exists. Set the value to the days between two scheduled runs plus one. The setup wizard does that and schedules the check daily.

```bash
BACKUP_MAX_AGE_DAYS=8    # weekly backups
BACKUP_MAX_AGE_DAYS=2    # daily backups
```

### Filesystem requirement

PABS requires the USB partition to be formatted as **ext4**. exFAT, FAT32, and NTFS are not supported — rsync cannot create symlinks or set Unix permissions on those filesystems, so the transfer fails.

The setup wizard offers to format the drive. To format manually:

```bash
umount /dev/sdX1
mkfs.ext4 -L PABS-BACKUP -m 0 /dev/sdX1
tune2fs -c 0 -i 0 /dev/sdX1
```

See [USB filesystem requirements](usb-health.md#filesystem-requirements) for the full comparison.

---

## Local staging

All backup data is assembled on the Proxmox host's local disk first. The USB drive receives a single sequential write at the end. The staging directory must have enough free space to hold one complete backup.

### `LOCAL_STAGE_BASE`

**Type:** path | **Default:** `"/var/tmp/pabs-stage"`

Base directory for the temporary staging area. On Proxmox installs with a small root partition (common with LVM-thin or ZFS), point this at a larger volume:

```bash
LOCAL_STAGE_BASE="/var/tmp/pabs-stage"           # default — root LVM
LOCAL_STAGE_BASE="/rpool/data/pabs-stage"        # ZFS pool
LOCAL_STAGE_BASE="/mnt/pve/mystore/pabs-stage"   # Proxmox directory storage
```

The directory (and, for a symlink, its target) must be owned by root. PABS stops otherwise. PABS writes all files with `umask 077` and sets `BACKUP_ROOT` to mode 700.

Typical staging size: 300 MB – 3 GB depending on the number and type of VM agents. See [staging size estimates](architecture.md#staging-size-estimates).

### `LOCAL_STAGE_WARN_GB`

**Type:** integer (GB) | **Default:** `5`

PABS warns at startup if the staging filesystem is the same device as `/` and has less than this many GB free. Non-fatal — the backup continues, but you should address it before the next run.

```bash
LOCAL_STAGE_WARN_GB=5
```

---

## VM / LXC agent backups

### `VM_AGENTS`

**Type:** array | **Default:** `()` (empty)

Each entry is a space-separated string with four fields:

```
"label  ip-or-hostname  ssh-user  agent-path"
```

| Field | Description |
| :---- | :---------- |
| `label` | Unique short name. Used as the backup subfolder name and in log output. Lowercase with dashes. |
| `ip-or-hostname` | Address reachable from the Proxmox host. |
| `ssh-user` | SSH user on the VM. Must be root (uid 0). The agent refuses to run otherwise. |
| `agent-path` | Full path to `agent.sh` on the remote VM. Default install path: `/opt/pabs-agent/agent.sh`. |

```bash
VM_AGENTS=(
    "docker-vm    192.168.1.10   root      /opt/pabs-agent/agent.sh"
    "haos         192.168.1.20   root      /opt/pabs-agent/agent.sh"
    "pihole-lxc   192.168.1.30   root      /opt/pabs-agent/agent.sh"
    "mc-server    192.168.1.40   root      /opt/pabs-agent/agent.sh"
)

VM_AGENTS=()   # skip all VM agent backups
```

### `VM_SSH_KEY`

**Type:** path | **Default:** `""` (use host default key)

Shared SSH private key for all VM agent connections. A dedicated key is recommended so rotating the host's default key does not break agent backups.

Before setting this, the corresponding public key must be deployed to every VM that PABS will back up. PABS cannot do this for you — it needs SSH access to deploy itself in the first place.

```bash
# 1. Generate the key on the Proxmox host
ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519_pabs_agent -N ""

# 2. Copy the public key to each VM (repeat for every VM)
ssh-copy-id -i /root/.ssh/id_ed25519_pabs_agent.pub root@<vm-ip>

# 3. Verify access
ssh -i /root/.ssh/id_ed25519_pabs_agent root@<vm-ip> "echo OK"

# 4. Set in config.sh
VM_SSH_KEY="/root/.ssh/id_ed25519_pabs_agent"
```

If you skip the dedicated key, PABS uses the host's default key (`~/.ssh/id_*`). This works but is not recommended for long-term use.

### Per-VM SSH key override

Format: `VM_SSH_KEY_<label>` with dashes replaced by underscores. Takes precedence over `VM_SSH_KEY` for that VM:

```bash
VM_SSH_KEY_docker_vm="/root/.ssh/id_ed25519_dockervm"
VM_SSH_KEY_pihole_lxc="/root/.ssh/id_ed25519_pihole"
```

### Per-VM SSH port

Format: `VM_SSH_PORT_<label>`, with every character outside `A-Z a-z 0-9 _` replaced by an underscore. Set it when a VM does not listen on port 22. `install-agent.sh --port` writes it. It applies to backup, status and update runs, and beats a port in `VM_AGENT_SSH_OPTS`:

```bash
VM_SSH_PORT_haos=22222
```

### `VM_AGENT_KEEP_BUNDLES` *(removed in v3.6)*

This option no longer exists. Each dated backup is a full, independent snapshot containing exactly one bundle per VM, so there was never anything to prune inside a run — the old prune could only ever delete bundles an agent had just produced. Cross-run retention is handled by `KEEP_BACKUPS`. A leftover `VM_AGENT_KEEP_BUNDLES` value in an existing `config.sh` is harmless and simply ignored.

### `VM_AGENT_MAX_PARALLEL`

**Type:** integer | **Default:** `1` (sequential)

Maximum number of VM agents to run simultaneously.

```bash
VM_AGENT_MAX_PARALLEL=1    # sequential (default)
VM_AGENT_MAX_PARALLEL=3    # up to 3 agents at once
```

### `VM_AGENT_TIMEOUT`

**Type:** integer (seconds) | **Default:** `600`

Time limit for one agent run. The guest enforces it with `timeout` when that command exists there. The host waits 90 seconds longer and then ends the connection. `0` disables the limit.

### `VM_AGENT_PULL_TIMEOUT`

**Type:** integer (seconds) | **Default:** `14400` (4 hours)

Time limit for pulling one agent file to the host. A pull with `rsync` also ends when no data moves for 600 seconds. Raise this for very large bundles on a slow link. A `config.sh` without this key uses the default.

```bash
VM_AGENT_PULL_TIMEOUT=14400
```

The host pulls only files whose name matches the bundle of the current run, and only if they fit into the free staging space.

### `VM_AGENT_STAGE_MIN_FREE_KB`

**Type:** integer (KB) | **Default:** `524288` (512 MB)

Minimum free space on local staging after each agent bundle is pulled. If breached, the agent section aborts immediately.

```bash
VM_AGENT_STAGE_MIN_FREE_KB=524288    # 512 MB
VM_AGENT_STAGE_MIN_FREE_KB=1048576   # 1 GB
```

### `VM_AGENT_SSH_OPTS`

**Type:** array | **Default:** (see below)

SSH options applied to every VM agent connection (backup, status and agent update runs).

```bash
VM_AGENT_SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15
                   -o ServerAliveInterval=30
                   -o ServerAliveCountMax=5
                   -o StrictHostKeyChecking=yes
                   -o UserKnownHostsFile=/root/.ssh/pabs_known_hosts)
```

Use `-o` options where you can. Set a port per VM with `VM_SSH_PORT_<label>`. `update-agents.sh` falls back to `scp` on a guest without `rsync`, and `scp` reads `-p` differently from `ssh`, so PABS passes a `-p PORT` from this array to `scp` as `-o Port=PORT`.

`StrictHostKeyChecking=yes` requires host keys to be pre-registered via `install-agent.sh`. Do not change to `accept-new` in production — it removes MITM protection on the backup channel.

---

## Notifications

### `DISCORD_WEBHOOK`

**Type:** string | **Default:** `""` (disabled)

Discord webhook URL. Alerts fire on: backup success and failure, errors, a purge for space, a drive health warning, a failed verification, a skipped or failed offsite upload, an offsite storage cap that cannot be met, and a run that was rejected because another one is active.

Create a webhook at **Server Settings → Integrations → Webhooks**.

```bash
DISCORD_WEBHOOK="https://discord.com/api/webhooks/..."
```

Payloads are JSON-serialised with Python, cut to 2000 characters, and sent with mentions disabled. The URL is passed to `curl` on stdin. A rejected request (HTTP error) is written to the log.

### `NOTIFY_EMAIL`

**Type:** string | **Default:** `""` (disabled)

Email address for alerts. Requires a working MTA. PABS mails failure and warning alerts, and a success only when it has notices (items that were not backed up).

```bash
apt install mailutils    # plus postfix or nullmailer

NOTIFY_EMAIL="admin@example.com"
```

---

## Optional features

### `BACKUP_ZFS`

**Type:** `"true"` | `"false"` | **Default:** `"true"`

Exports ZFS pool and dataset layout into `system-state/`. Enabled by default because ZFS is the standard Proxmox storage backend since PVE 6.x. Captures `zpool status`, `zpool list -v`, `zfs list -t all`, and per-pool property exports (reference only — ZFS pool creation requires manual `zpool create`).

```bash
BACKUP_ZFS="true"
BACKUP_ZFS="false"   # non-ZFS setups only
```

---

## Offsite sync

The offsite sync runs after the backup is verified on USB. A failure leaves the USB backup intact and counts as an error of the run.

### `RCLONE_REMOTE`

**Type:** string | **Default:** `""` (disabled)

rclone remote name and path. Configure the base remote with `rclone config`. PABS encrypts each archive with GPG before upload (see below).

```bash
RCLONE_REMOTE=""                               # disabled
RCLONE_REMOTE="gdrive:proxmox-backup"          # Google Drive (15 GB free)
RCLONE_REMOTE="onedrive:proxmox-backup"        # OneDrive (5 GB free)
RCLONE_REMOTE="backblaze:bucket/proxmox"       # Backblaze B2
RCLONE_REMOTE="hetzner-sftp:backup/proxmox"   # Hetzner Storage Box
```

### `RCLONE_EXTRA_OPTS`

**Type:** string | **Default:** `"--bwlimit 5M"`

Extra flags passed to the `rclone copyto` upload. Word-split by the shell before use — do not include glob characters (e.g. `--filter='*.bak'`), as they undergo filename expansion.

```bash
RCLONE_EXTRA_OPTS="--bwlimit 5M"               # cap upload at 5 MB/s
RCLONE_EXTRA_OPTS="--bwlimit 2M --transfers 1"
RCLONE_EXTRA_OPTS=""                            # no limits
```

### `OFFSITE_TMP_DIR`

**Type:** path | **Default:** empty (uses `LOCAL_STAGE_BASE`)

Where the offsite archive is written before upload. PABS streams the backup into one file there and skips the upload with an error when the free space is smaller than the backup. Deliberately **not** `/tmp`: on many Proxmox installs `/tmp` is tmpfs (RAM-backed), and an agent-heavy archive could consume gigabytes of RAM or fail outright. Set this only if you want the scratch space on a different disk-backed path than the staging area.

```bash
OFFSITE_TMP_DIR=""                          # default: build under LOCAL_STAGE_BASE
OFFSITE_TMP_DIR="/mnt/pve/mystore/scratch"  # dedicated scratch volume
```

### `RCLONE_KEEP_MIN`

**Type:** positive integer | **Default:** `1`

Minimum number of offsite backups to always retain. PABS never prunes below this count regardless of `RCLONE_KEEP_MAX` or `RCLONE_MAX_STORAGE_GB`. It also never prunes the new upload or the last upload of a complete backup (recorded in `BACKUP_ROOT/.offsite-last-complete`).

```bash
RCLONE_KEEP_MIN=1
RCLONE_KEEP_MIN=2
```

### `RCLONE_KEEP_MAX`

**Type:** integer | **Default:** `4`

Maximum number of offsite backups to keep. Oldest are pruned after a new upload exceeds this count. Set to `0` to disable count-based pruning.

```bash
RCLONE_KEEP_MAX=4
RCLONE_KEEP_MAX=0    # no count limit — rely on RCLONE_MAX_STORAGE_GB only
```

### `RCLONE_MAX_STORAGE_GB`

**Type:** integer (GB) | **Default:** `0` (unlimited)

Cap on the remote storage used by PABS archives. Other files under the remote path do not count. Oldest archives are pruned first. If the protected archives (see `RCLONE_KEEP_MIN`) exceed the cap, they stay and PABS sends an alert. Pruning runs after the upload, so the remote needs room for the old archives plus the new one.

```bash
RCLONE_MAX_STORAGE_GB=0     # unlimited (default)
RCLONE_MAX_STORAGE_GB=4     # fit within OneDrive's 5 GB free tier
RCLONE_MAX_STORAGE_GB=14    # fit within Google Drive's 15 GB free tier
```

### `RCLONE_REPLACE_WHEN_FULL`

**Type:** `true` or `false` | **Default:** `false`

For a remote that cannot hold two archives. Without it, every upload after the first fails there. With `true`, PABS removes the last archive before the upload when all of these are true: `RCLONE_MAX_STORAGE_GB` is above 0, the new backup is complete, the new archive fits under the cap on its own, and nothing else makes enough room. This overrides `RCLONE_KEEP_MIN`.

**Risk:** there is no offsite copy while the upload runs, or after a failed upload. PABS sends an alert before it removes the archive. The USB backups are not affected.

### `OFFSITE_ENGINE`

**Type:** `archive` or `restic` | **Default:** `archive`

How the backup goes offsite. `archive` uploads one full archive per run. `restic` keeps a restic repository in `<RCLONE_REMOTE>/restic` and uploads only the data that changed. `restic` needs the `restic` package and `RCLONE_ENCRYPTION_PASSWORD`, and it does not work with `RCLONE_ENCRYPTION_METHOD="gpg-key"`. See [offsite sync](offsite.md#two-engines).

With `restic`, `RCLONE_KEEP_MAX` is the number of backups to keep offsite. `RCLONE_KEEP_MIN`, `RCLONE_MAX_STORAGE_GB`, `RCLONE_REPLACE_WHEN_FULL` and `OFFSITE_TMP_DIR` apply to `archive` only.

### `OFFSITE_RESET_WHEN_FULL`

**Type:** `true` or `false` | **Default:** `false`

restic engine only, for a remote that is too small for the stored data plus what changed. With `false`, an upload that does not fit is not made: PABS sends an alert and the earlier offsite copy stays. With `true`, PABS removes the repository before the upload when all of these are true: the new backup is complete, removing older snapshots did not make enough room, and the measured size of the new backup fits on the emptied remote.

**Risk:** there is no offsite copy while the upload runs, or after a failed upload. PABS sends an alert before it removes the repository. The USB backups are not affected.

### `OFFSITE_CHECK_DATA_PERCENT`

**Type:** integer from 0 to 100 | **Default:** `2`

restic engine only. After each upload, PABS downloads this share of the data in the repository and compares it with its checksums. `0` checks the structure of the repository only. `backup.sh --verify-offsite` checks all of it.

### `RCLONE_ENCRYPTION_PASSWORD`

**Type:** string | **Default:** `""` (disabled)

Passphrase for offsite encryption. When set, each archive is encrypted with GPG (AES-256, symmetric) before upload. The provider sees only an opaque `.tar.zst.gpg` file.

Store this passphrase in a password manager, separately from the USB stick. It is required to decrypt the offsite data and is automatically redacted from the `config.sh` copy written to USB.

```bash
RCLONE_ENCRYPTION_PASSWORD=""                    # disabled
RCLONE_ENCRYPTION_PASSWORD="a strong passphrase"
```

Write secrets in single quotes. In double quotes the shell changes `$` and backticks, and PABS warns about that.

### `RCLONE_ENCRYPTION_METHOD`

**Type:** `"symmetric"` | `"gpg-key"` | **Default:** `""` (means `symmetric`)

If encryption is configured but cannot happen (`gpg` is missing, or the method is set and there is no passphrase), PABS uploads nothing and reports an error. `symmetric` uses `RCLONE_ENCRYPTION_PASSWORD`. `gpg-key` encrypts to a recipient public key, so the private key never lives on this host. It needs `RCLONE_ENCRYPTION_RECIPIENT` and the recipient public key in root's keyring (`gpg --import recipient.asc`).

### `RCLONE_ENCRYPTION_RECIPIENT`

**Type:** string | **Default:** `""`

Key id, fingerprint or email of the recipient. Used only when `RCLONE_ENCRYPTION_METHOD="gpg-key"`.

```bash
RCLONE_ENCRYPTION_METHOD="gpg-key"
RCLONE_ENCRYPTION_RECIPIENT="backups@example.com"
```

### Free-tier configuration examples

**Google Drive (15 GB free)**

```bash
RCLONE_REMOTE="gdrive:proxmox-backup"
RCLONE_KEEP_MIN=1
RCLONE_KEEP_MAX=4
RCLONE_MAX_STORAGE_GB=14
RCLONE_ENCRYPTION_PASSWORD="your passphrase"
```

**OneDrive (5 GB free)**

```bash
RCLONE_REMOTE="onedrive:proxmox-backup"
RCLONE_KEEP_MIN=1
RCLONE_KEEP_MAX=2
RCLONE_MAX_STORAGE_GB=4
RCLONE_ENCRYPTION_PASSWORD="your passphrase"
```

---

## Secret redaction

`config.sh` is copied into every backup for restore reference. The following values are replaced with `"<REDACTED>"` before writing to USB. The original `config.sh` on the host is never modified.

Keys always redacted:

- `DISCORD_WEBHOOK`
- `NOTIFY_EMAIL`
- `PORTAINER_TOKEN`
- `RCLONE_ENCRYPTION_PASSWORD`
- `RCLONE_ENCRYPTION_SALT`

Generic catch-all: any variable name containing `Password`, `Passphrase`, `Secret`, `_TOKEN`, `_KEY`, or `WEBHOOK` (case-insensitive for `Password`/`Passphrase`/`Secret`).

---

## Internal variables

Derived automatically. Marked `readonly` after sourcing. Do not edit.

| Variable | Value |
| :------- | :---- |
| `SCRIPT_VERSION` | Current PABS version string (from `PABS_VERSION` in `src/lib/env.sh`) |
| `DATE` | Timestamp for this run (`YYYY-MM-DD_HH-MM-SS`) |
| `BACKUP_ROOT` | `$USB_MOUNT/proxmox-backup/` |
| `STAGE_DIR` | `$LOCAL_STAGE_BASE/.tmp-$DATE/` |
| `FINAL_DIR` | `$BACKUP_ROOT/$DATE/` |
| `LOG` | `$BACKUP_ROOT/backup.log` |
| `LOCK_FILE` | `$LOCAL_STAGE_BASE/.backup.lock` |
| `WARNINGS` | Warning counter (initialised to 0) |
| `ERRORS` | Error counter (initialised to 0) |
