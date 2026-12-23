# Offsite sync

PABS implements the 3-2-1 backup rule: 3 copies, 2 different media (local SSD staging + USB stick), 1 offsite (cloud or remote server).

The offsite sync runs after the backup is verified on USB. A failure leaves the USB backup intact. You receive an alert and the run exits with an error.

---

## Prerequisites

```bash
apt install rclone
apt install restic    # for the restic engine
```

---

## Setting up a remote

Run the interactive wizard once to configure your provider:

```bash
rclone config
```

rclone supports 70+ storage backends. Common choices for a homelab:

| Provider | Free tier | Auth type | Notes |
| :------- | :-------- | :-------- | :---- |
| Google Drive | 15 GB | OAuth token | Needs browser for initial auth |
| OneDrive | 5 GB | OAuth token | Needs browser for initial auth |
| Backblaze B2 | 10 GB | API key | No token expiry issues |
| Hetzner Storage Box | — | SFTP | Good EU option; fixed pricing |
| Wasabi | — | S3-compatible | No egress fees |
| Local NAS / second server | — | SFTP or `local` | |

For Google Drive and OneDrive, initial auth requires a browser. On a headless Proxmox server, use `rclone authorize` on a desktop machine and paste the token. See the [rclone remote setup docs](https://rclone.org/remote_setup/) for the full procedure.

Verify the remote after configuration:

```bash
rclone lsd gdrive:
rclone mkdir gdrive:proxmox-backup
rclone lsd gdrive:proxmox-backup
```

---

## Basic configuration

> **Using the wizard?** Run `sudo bash /opt/pabs/setup.sh --step offsite` — it handles provider selection, rclone config verification, retention presets, and encryption in one session. The steps below are for manual configuration.

Minimum required in `config.sh`:

```bash
RCLONE_REMOTE="gdrive:proxmox-backup"
RCLONE_EXTRA_OPTS="--bwlimit 5M"    # optional: cap upload speed
```

---

## Two engines

`OFFSITE_ENGINE` selects how the backup goes offsite.

| | `restic` | `archive` |
| :-- | :-- | :-- |
| What a run uploads | Only the data that changed since the last run | One full archive, every run |
| On the remote | A restic repository in `<RCLONE_REMOTE>/restic` | `<DATE>.tar.zst` or `<DATE>.tar.zst.gpg` |
| Encryption | Always, with `RCLONE_ENCRYPTION_PASSWORD` | Optional: passphrase or public key |
| Removes older data | Only after the new upload is checked | Before the upload, when the remote is too small |
| Reads the upload back | A share on every run, all of it on request | No |
| Extra package | `restic` | `gnupg` for encryption |

The setup wizard proposes `restic`. A config from before version 4.0 stays on `archive` until you change it. Public-key encryption (`RCLONE_ENCRYPTION_METHOD="gpg-key"`) works only with `archive`.

On a reference host with a 3.7 GB Minecraft world, the archive engine uploaded 4.3 GB each week. A measurement with restic on the same two weeks showed about 0.6 GB.

---

## The restic engine

```bash
OFFSITE_ENGINE="restic"
RCLONE_REMOTE="gdrive:proxmox-backup"
RCLONE_ENCRYPTION_PASSWORD="a strong passphrase"
RCLONE_KEEP_MAX=2                  # backups to keep offsite
```

### What a run does

1. It prepares the tree to upload from the staged backup (see below).
2. It works out how much the upload adds, and checks that the remote has that room.
3. It uploads. restic splits files into blocks and sends only the blocks the repository does not hold.
4. It checks the repository, and reads back `OFFSITE_CHECK_DATA_PERCENT` percent of the stored data.
5. It records the snapshot in `BACKUP_ROOT/.offsite-last-complete`, if the backup is complete.
6. Only now it removes snapshots beyond `RCLONE_KEEP_MAX`. The newest complete snapshot always stays.

A failure in steps 1 to 4 sends an alert, and the earlier offsite copy stays as it was.

### What is stored

The tree is the backup as it is on the USB drive, with one change. A `.tar.zst` bundle of a VM agent changes almost completely from run to run, even when little changed inside it, so restic could not skip anything. PABS therefore unpacks each `.tar.zst` bundle into a folder named `<bundle>.tar.zst.unpacked`, and turns each `.tar.zst` archive inside it into a plain `.tar`. A bundle that is a plain `.tar` (Home Assistant, Minecraft with `MC_ARCHIVES_RSYNCABLE=true`) stays as it is.

`OFFSITE-MANIFEST.sha256` lists every file of that tree, so a restore can be checked without the USB drive.

The unpacking needs room in `LOCAL_STAGE_BASE` for the unpacked data. A bundle that does not fit there, or that cannot be unpacked, goes offsite as the packed file. The run logs a warning.

### Minecraft worlds

The Minecraft agent hands over archives that minecraft-server-setup made. By default PABS unpacks them on the host for the offsite copy. If minecraft-server-setup makes its archives with `zstd --rsyncable`, set `MC_ARCHIVES_RSYNCABLE=true` in the agent config on the guest. The archives then go offsite unchanged, and restic still uploads only the changed parts. See [VM agents](vm-agents.md).

### A remote that is too small

If the upload does not fit, PABS first removes snapshots that retention allows it to remove. If it still does not fit, it uploads nothing, sends an alert, and keeps the earlier offsite copy.

`OFFSITE_RESET_WHEN_FULL="true"` changes that for a complete backup. PABS measures the size of the new backup, and when it fits on the emptied remote, it removes the repository, then uploads. **There is no offsite copy while that upload runs, or after it fails.** PABS sends an alert before it removes anything, and the failure alert says that the offsite copy is gone. See [configuration](configuration.md#offsite_reset_when_full).

### Checking that the offsite copy restores

```bash
/opt/pabs/backup.sh --verify-offsite
```

This restores the newest complete snapshot into `LOCAL_STAGE_BASE`, compares every file with `OFFSITE-MANIFEST.sha256`, and removes the restored files. It downloads the whole backup. A failure sends an alert and exits with status 1. The wizard schedules it once a month. `pabs-status.sh` shows the date of the last successful check.

### Restoring by hand

```bash
apt install rclone restic
rclone config                      # the same remote name as on the original host
restic -r "rclone:gdrive:proxmox-backup/restic" snapshots
restic -r "rclone:gdrive:proxmox-backup/restic" restore latest --tag complete --target /mnt/restore
cd /mnt/restore && sha256sum --quiet --check OFFSITE-MANIFEST.sha256
```

restic asks for the passphrase. `DISASTER-RECOVERY.md` in each backup holds these commands with your remote filled in.

### Changing from the archive engine

Set `OFFSITE_ENGINE="restic"` and a passphrase, or run `sudo bash /opt/pabs/setup.sh --step offsite`. The repository is created by the next backup. PABS removes the old `<DATE>.tar.zst[.gpg]` archives from the remote after the first complete snapshot is uploaded and checked, not before. The remote therefore needs room for both for one run. If it does not have that room, either free it by hand first (which leaves no offsite copy until the upload ends), or set `OFFSITE_RESET_WHEN_FULL="true"`.

The passphrase must not change while a repository exists. To change it, use `restic key passwd` on the repository first, then update `config.sh`.

---

## Archive engine: retention

Without limits the remote grows indefinitely. Configure limits to fit within free-tier storage or cap costs.

```bash
RCLONE_KEEP_MIN=1           # never delete below this many offsite copies
RCLONE_KEEP_MAX=4           # prune oldest when count exceeds this
RCLONE_MAX_STORAGE_GB=0     # hard storage cap in GB (0 = unlimited)
```

After each successful upload, PABS lists its archives (`<DATE>.tar.zst[.gpg]`) on the remote. If their count exceeds `RCLONE_KEEP_MAX`, the oldest are marked for deletion. If their total size exceeds `RCLONE_MAX_STORAGE_GB`, more are marked. Other files under the remote path are neither counted nor touched.

These are never pruned, even when that leaves the remote above a limit:

- the archive just uploaded,
- the last archive of a complete backup (name stored in `BACKUP_ROOT/.offsite-last-complete`; while no complete upload is recorded, the newest earlier archive stands in),
- the newest archives up to `RCLONE_KEEP_MIN`.

When the cap cannot be met, PABS sends an alert. Pruning runs after the upload. If the new archive would take the remote above `RCLONE_MAX_STORAGE_GB`, PABS first removes older archives until it fits. It keeps the last complete archive (or the newest one while none is recorded) and never goes below `RCLONE_KEEP_MIN`. Without a cap, the remote needs room for what it holds plus the new archive.

If the remote cannot hold two archives, set `RCLONE_REPLACE_WHEN_FULL="true"` and a cap. PABS then replaces the last archive: it removes it before the upload of a complete backup. There is no offsite copy while that upload runs, or after it fails. See [configuration](configuration.md#rclone_replace_when_full).

**Free-tier sizing:**

```bash
# Google Drive (15 GB free)
RCLONE_KEEP_MIN=1
RCLONE_KEEP_MAX=4
RCLONE_MAX_STORAGE_GB=14

# OneDrive (5 GB free)
RCLONE_KEEP_MIN=1
RCLONE_KEEP_MAX=2
RCLONE_MAX_STORAGE_GB=4
```

---

## Archive engine: upload

PABS streams the backup (`tar`, `zstd`, then `gpg`) into one file under `LOCAL_STAGE_BASE` or `OFFSITE_TMP_DIR`, uploads it with `rclone copyto` and `RCLONE_EXTRA_OPTS`, and deletes it. The free space there must be at least the size of the backup. Otherwise the upload is skipped with an error.

---

## Archive engine: encryption

Without a passphrase or a recipient key, the remote receives the archive in plaintext. Anyone with access to the remote, including the provider, can read it. This includes sensitive content: `.env` files, SSH keys, API tokens.

PABS encrypts each archive with GPG (AES-256) before upload. The provider sees only an opaque `<DATE>.tar.zst.gpg` file. There are two methods.

### Symmetric (default)

Set a passphrase in `config.sh`:

```bash
RCLONE_ENCRYPTION_PASSWORD="a strong passphrase"
```

The same passphrase encrypts and decrypts, so it must be available on or near this host.

### Public key

The private key needed to decrypt never lives on this host. Import the recipient public key into root's keyring, then set:

```bash
gpg --import recipient-public-key.asc

RCLONE_ENCRYPTION_METHOD="gpg-key"
RCLONE_ENCRYPTION_RECIPIENT="backups@example.com"
```

### Keeping the passphrase safe

- Store it in a password manager (Bitwarden, 1Password, KeePass), separately from the USB stick.
- PABS automatically redacts it from the `config.sh` copy written to USB.
- The `DISASTER-RECOVERY.md` generated inside each backup contains the exact decrypt command for your method.

### Verifying encryption is active

```bash
rclone lsf gdrive:proxmox-backup
```

Archive names must end in `.tar.zst.gpg`. Names ending in `.tar.zst` mean the upload was not encrypted.

PABS never falls back to a plaintext upload. If `gpg` is missing, if `RCLONE_ENCRYPTION_METHOD` is set without a passphrase or recipient, or if `gpg` fails, nothing is uploaded and the run reports an error.

### Decrypting

```bash
gpg -d <DATE>.tar.zst.gpg | tar --use-compress-program=zstd -xf -
```

---

## OAuth token refresh (Google Drive / OneDrive)

OAuth tokens can expire if the account password changes, the token has not been used for an extended period, or the provider revokes it for security reasons.

rclone handles token refresh automatically using the refresh token in its config file. If a token does expire, the offsite sync fails and you receive an alert. To re-authenticate:

```bash
rclone config reconnect gdrive:    # or onedrive:
```

This requires a browser. On a headless server, use `rclone authorize` on a desktop machine and paste the result.

The USB backup is always intact during a token failure — offsite sync issues do not affect the local backup.

To avoid token expiry entirely: Backblaze B2, Wasabi, and SFTP-based remotes use API keys and do not have this issue.

---

## What is and is not synced

**Synced (archive engine):** one archive of the final backup directory (`BACKUP_ROOT/<date>/`), uploaded as `<date>.tar.zst` or `<date>.tar.zst.gpg`. It holds all PABS-staged data: Proxmox configs, VM/CT definitions, system state, VM agent bundles, the restore script, the DR playbook, and the SHA256 manifest.

**Not synced:**

- `backup.log` — the persistent log lives one level above per-backup directories.
- Old backup directories after pruning — PABS syncs only the new backup, then prunes old ones from the remote separately.

---

## Monitoring offsite status

```bash
/opt/pabs/pabs-status.sh
```

The offsite section reports for the archive engine: encryption status, retention policy, remote reachability, number of remote backups, total GB used, and warnings if below `RCLONE_KEEP_MIN` or over `RCLONE_MAX_STORAGE_GB`.

For the restic engine it reports: the number of snapshots, the size of the repository, the free space on the remote, the last verified complete upload, and the last full restore check.

`pabs-status.sh --alert-if-stale`, which the wizard schedules daily, sends an alert when the newest complete offsite copy is older than `BACKUP_MAX_AGE_DAYS`.
