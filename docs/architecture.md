# Architecture

Explains PABS internals: the data flow through a backup run, how integrity is guaranteed, and the reasoning behind key design decisions.

---

## Data flow

A complete backup run moves data through three locations:

```
1. Proxmox SSD (staging)              2. USB stick                    3. Offsite remote
/var/tmp/pabs-stage/                   /mnt/backup-usb/                gdrive:proxmox-backup/
└── .tmp-2026-06-01_03-00-00/         └── proxmox-backup/             └── 2026-06-01_03-00-00.tar.zst[.gpg]
    ├── etc/                               ├── 2026-06-01_03-00-00/       (one archive per backup)
    ├── etc-pve.tar                        │   ├── etc/
    ├── vm-ct-definitions/                 │   ├── etc-pve.tar
    ├── system-state/                      │   ├── vm-ct-definitions/
    ├── vm-agents/                         │   ├── system-state/
    │   └── my-vm/                         │   ├── vm-agents/
    │       └── bundle.tar.zst             │   ├── MANIFEST.sha256
    ├── config.sh (secrets redacted)       │   ├── proxmox-restore.sh
    ├── backup.sh                          │   ├── README.txt
    └── MANIFEST.sha256                    │   └── DISASTER-RECOVERY.md
                                           └── backup.log
```

The staging directory always has a `.tmp-` prefix while in progress. The USB directory never gets its final name until the rename succeeds.

---

## Backup run sequence

```
backup.sh
│
├── umask 077, source src/lib/env.sh, config.sh, then the libs
│
├── check_root                 must run as root
├── check_dependencies         blkid, findmnt, lsblk, mountpoint, rsync, tar, sha256sum, flock
├── check_usb_mounted          mounted drive is TARGET_UUID, write test
├── validate_config            every config value checked once, up front
├── mkdir BACKUP_ROOT + LOCAL_STAGE_BASE
├── check_stage_base_owner     the staging base must belong to root
├── restrict_backup_root       chmod 700 BACKUP_ROOT
├── acquire_lock               flock on LOCK_FILE; a second run is rejected with an alert
├── remove_interrupted_transfers   leftover <date>.tmp directories
├── remove_staging_leftovers   staged trees and scratch folders of a killed run
├── check_local_stage_space    estimate + 20% margin; stops if too low
├── check_usb_space            same estimate; warns only
├── usb_health_quick_probe     ro-remount, dmesg, ext superblock; warns, never aborts
├── mkdir STAGE_DIR
│
├── SECTION 1: section_proxmox_configs      /etc/pve tar, network, hosts, APT sources
├── SECTION 2: section_vm_ct_definitions    qm config + pct config exports; raw configs
├── SECTION 3: section_cron_jobs
├── SECTION 4: section_firewall
├── SECTION 5: section_ssh_keys
├── SECTION 6: section_system_state
├── SECTION 7: section_custom_scripts       scripts, config.sh (secrets redacted), backup.sh
├── SECTION 8: section_vm_agents            run each agent over SSH, pull its bundle
│
├── mark_incomplete            if any step logged an error
├── generate_and_verify_manifest   SHA256 of every staged file, re-verified on local SSD
├── ensure_usb_space           real staged size; purges .bad, then the oldest backup
├── rsync STAGE_DIR to <date>.tmp, then mv to <date>
├── generate_restore_script, generate_readme, generate_dr_playbook
├── extend_manifest_on_usb
├── verify_manifest_on_usb     on failure: rename to <date>.bad, no upload, no rotation, exit 1
├── offsite_sync               if configured; archive or restic engine
├── rotate_old_backups
│
├── release_lock
├── phase_table, write_run_summary   seconds per phase, to the log and RUN-SUMMARY.json
└── dispatch_alert             SUCCESS, or the error count (exit 1)
```

`RUN-SUMMARY.json` in the backup directory holds the result, the warning and error counts, and the seconds each phase took: `sections`, `agents`, `manifest`, `usb_transfer`, `usb_verify`, `offsite`, `rotation`. It is written after the manifest, so the manifest does not list it.

`--dry-run` writes nothing and sends nothing. It runs the checks, logs what each section would do, and connects to every agent host over SSH.

On an unexpected error, the `ERR EXIT` trap calls `_on_exit`, which removes `STAGE_DIR`, releases the lock, and sends a failure alert.

---

## Integrity guarantees

### Pre-commit manifest verification

After all sections complete on local SSD, `generate_and_verify_manifest` walks the staging directory, writes `MANIFEST.sha256` with the SHA256 of every file, and immediately re-reads and verifies all checksums.

This catches: filesystem corruption on the local SSD, files truncated during staging, and rsync transfers from agent VMs that produced a truncated bundle. If verification fails, the backup aborts before anything reaches USB.

### Atomic commit to USB

Data is written to `<FINAL_DIR>.tmp/` and renamed to `<FINAL_DIR>/` only after the full rsync completes:

- The USB never contains a directory that looks complete but is not.
- A power loss mid-transfer leaves a `.tmp/` directory, not a corrupt complete backup.
- Only date-named directories count as backups. `<date>.tmp` and `<date>.bad` are ignored, and the next run removes `.tmp` leftovers.

The trap is detached during the rename window so the cleanup handler does not delete the staging directory while the rename is in flight. `sync` is called before and after the rename to flush the kernel write-behind cache.

rsync uses `--whole-file` (no delta algorithm) because this is a local copy. `--inplace` is deliberately not used — it writes in-place and leaves a partial file indistinguishable from a complete one after power loss.

### Post-transfer manifest verification

After the rename, `verify_manifest_on_usb` drops each file from the page cache and verifies all checksums on the USB. A failure sets the backup aside as `<date>.bad` (only the latest one is kept), skips the upload and the rotation, and ends the run with status 1.

### UUID targeting

`check_usb_mounted` reads the UUIDs of the device mounted at `USB_MOUNT` and of what it sits on (`lsblk -s`), and stops unless one of them is `TARGET_UUID`.

---

## Space checks

Before staging, `_estimate_backup_kb` sums the paths that will be backed up and adds 512 MB per configured agent, with a 20% margin. A local staging shortfall stops the run. A USB shortfall only warns, because it rests on an estimate.

After staging, `ensure_usb_space` compares the real staged size (plus 20%) with the free space. It removes `.bad` backups first, then the oldest backup, but never the last remaining one or the newest complete one.

---

## Lock file

`LOCK_FILE` at `$LOCAL_STAGE_BASE/.backup.lock` prevents concurrent runs. `backup.sh` takes it with `flock -n`. A second run does not start: it logs this, sends a `SKIPPED` alert and exits with status 1. `--dry-run` takes no lock.

The file stays on disk after every run. Do not delete it. The lock belongs to the running process, and the kernel releases it when that process ends, also after `SIGKILL` or a power loss. A leftover file therefore blocks nothing. Deleting the file while a backup runs would let a second run start next to it.

`pabs-status.sh` tests the lock itself with `flock -n` and warns only while a backup holds it.

---

## Section 6 — system state detail

`section_system_state` captures a snapshot of the host's storage and package configuration. This data is reference material for rebuilding after total loss — it is not directly restored by `proxmox-restore.sh` (except for LVM configs).

| File | Command | Use |
| :--- | :------ | :-- |
| `system-state/dpkg-selections.txt` | `dpkg --get-selections` | Restore exact package set: `dpkg --set-selections < ... && apt-get dselect-upgrade` |
| `system-state/apt-holds.txt` | `apt-mark showhold` | Held packages reference |
| `system-state/apt-manual.txt` | `apt-mark showmanual` | Manually-installed packages reference |
| `system-state/proxmox-version.txt` | `pveversion --verbose` | Target version for reinstall |
| `system-state/kernel-version.txt` | `uname -r` | Kernel version reference |
| `system-state/disk-layout-lsblk.txt` | `lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,UUID` | Disk layout reference |
| `system-state/disk-layout-fdisk.txt` | `fdisk -l` | Partition table reference |
| `etc/fstab` | — | Mount configuration |
| `system-state/zfs-*/` | `zpool status/list`, `zfs list -t all`, per-pool `zpool get all` | ZFS reference (only if `BACKUP_ZFS=true`) |
| `system-state/lvm-pvs/vgs/lvs.txt` | `pvs/vgs/lvs` | LVM reference |
| `system-state/lvm-vg-<name>.cfg` | `vgcfgbackup` | Restorable with `vgcfgrestore -f lvm-vg-<name>.cfg <vg-name>` |

ZFS pool creation requires manual `zpool create` — these files are reference snapshots, not a pool restore mechanism.

---

## VM agent execution flow

```
Proxmox host (lib/sections.sh: section_vm_agents → _run_agent)
│
│  SSH connection
│  ssh -i $key $user@$ip "$agent_path --bundle-output $remote_bundle"
│
VM (vm-agent/agent.sh)
│
├── source <agent dir>/config, else /etc/pabs-agent/config
├── detect_type                      haos / docker / minecraft / generic
│                                    (first match wins; override with PABS_TYPE)
├── source types/<type>.sh           provides run_backup()
│
├── run_backup()
│   ├── collect into a staging dir (pabs-agent-XXXXXX)
│   ├── collect type-specific files
│   ├── write restore-notes.txt
│   └── tar -I zstd → /tmp/pabs-bundle-<label>-<date>.tar.zst
│
└── print bundle path to stdout
    ↓
Proxmox host (_run_agent continued)
│
├── parse agent stdout: file paths + PABS-NOTICE lines (v3.6 — items the
│   agent reports as NOT backed up; folded into the run summary and alert)
├── accept only bundle names of this run, check size against free space, pull
├── cleanup of the bundle on the remote
├── check staging free space (abort if below VM_AGENT_STAGE_MIN_FREE_KB)
└── log bundle size, continue with next agent

(In-staging bundle pruning was removed in v3.6: STAGE_DIR is created fresh
each run, so there are never cross-run bundles to prune — the old prune could
only ever delete bundles the agent had just produced. Cross-run retention is
handled by rotate_old_backups on the USB side.)
```

The agent builds the bundle in `/tmp/`, or in `/var/tmp/` when `/tmp` is held in RAM (override: `AGENT_STAGE_BASE`). It needs room there for the staged files plus the compressed bundle. The host removes the bundle after the pull. The Home Assistant snapshot is not moved: the agent hands over a link to it, and the host removes only the link. A failed agent is logged, and the backup continues with the next one.

### Parallel agent execution

When `VM_AGENT_MAX_PARALLEL > 1`, agents are launched in the background with `_run_agent &`. A `_wait_one` loop enforces the parallelism cap by blocking until a slot is free before launching the next agent.

Parallel workers append to the same log. Their notices are collected in a file and added to the summary after all workers end.

---

## Secret redaction

`config.sh` is copied into each backup as a restore reference. Secrets are redacted before writing — the original `config.sh` on the host is never modified.

Keys always redacted:

- `DISCORD_WEBHOOK`, `NOTIFY_EMAIL`, `PORTAINER_TOKEN`
- `RCLONE_ENCRYPTION_PASSWORD`, `RCLONE_ENCRYPTION_SALT`

Generic catch-all: any variable whose name contains `Password`, `Passphrase`, `Secret`, `_TOKEN`, `_KEY`, or `WEBHOOK` (case-insensitive for `Password`/`Passphrase`/`Secret`). The value is replaced with `"<REDACTED>"`.

Redaction uses `sed` and writes a redacted copy into the staging directory.

---

## Offsite engines

`offsite_sync` (lib/offsite.sh) runs the engine that `OFFSITE_ENGINE` names.

The **restic** engine (lib/offsite_restic.sh) uploads the staged tree, which therefore stays in `LOCAL_STAGE_BASE` until the offsite step is over. `offsite_build_tree` unpacks each `.tar.zst` agent bundle, copies in the files that were generated on the USB, and writes `OFFSITE-MANIFEST.sha256`. A bundle comes from a guest and is not trusted: it is unpacked in a scratch folder, its size and its number of files are measured against the free staging space first, and an inner archive is moved in only where nothing sits at its place. A bundle that fails any of this goes offsite as the packed file.

The order is: check the room, upload, `restic check`, record the snapshot, then `restic forget --prune`. Nothing is removed before the new snapshot passed the check, with one exception that the user has to switch on, `OFFSITE_RESET_WHEN_FULL`.

`backup.sh --verify-offsite` restores the newest complete snapshot into `LOCAL_STAGE_BASE` and checks it against `OFFSITE-MANIFEST.sha256`.

The **archive** engine is described next.

## Offsite encryption

Each backup is uploaded as one archive: `<DATE>.tar.zst`, or `<DATE>.tar.zst.gpg` when encryption is on. `lib/offsite.sh` streams `tar`, `zstd` and `gpg` into one file under `LOCAL_STAGE_BASE` (or `OFFSITE_TMP_DIR`), never in `/tmp`, after a free space check.

Two encryption methods use GPG:

- **`symmetric`** (default): AES-256 with `RCLONE_ENCRYPTION_PASSWORD`, passed to `gpg` on a separate file descriptor.
- **`gpg-key`**: public-key encryption to `RCLONE_ENCRYPTION_RECIPIENT`. The private key never lives on the host.

If encryption is configured but cannot happen (`gpg` missing, no passphrase for the method, or `gpg` fails), nothing is uploaded and the run reports an error.

Decrypt and extract:

```bash
gpg -d <DATE>.tar.zst.gpg | tar --use-compress-program=zstd -xf -
```

---

## Rotation logic

### USB rotation

Lists the date-named directories under `BACKUP_ROOT`, oldest first, and removes those beyond `KEEP_BACKUPS`. The newest complete backup always stays, so up to `KEEP_BACKUPS + 1` can remain. Rotation runs after the offsite sync.

### Offsite rotation

Runs after each successful upload in two passes:

1. **Count pass** — marks oldest backups for deletion if count > `RCLONE_KEEP_MAX`.
2. **Storage pass** — iterates oldest-first, estimating remaining usage locally, until usage drops below `RCLONE_MAX_STORAGE_GB`.

The new upload and the last complete upload are never marked. `RCLONE_KEEP_MIN` is then applied as a safety gate: the newest marked archives are taken off the delete list until at least that many survive. If the cap still cannot be met, PABS sends an alert. Deletions use `rclone deletefile`, and a failed deletion is not fatal. Sizes come from `rclone lsf` and count only PABS archives.

---

## Alert flow

`dispatch_alert` (lib/core.sh) sends to every configured channel:

- **Discord** (`DISCORD_WEBHOOK`): JSON serialised with Python, cut to 2000 characters, mentions disabled, URL passed to `curl` on stdin. A rejected request is logged. Delivery never fails the backup.
- **Email** (`NOTIFY_EMAIL`): failures and warnings, and a success only when it has notices.

---

## Staging size estimates

Typical full backup with four VM agents:

| Component | Typical size |
| :-------- | :----------- |
| Proxmox `/etc/pve/` tar | 1–5 MB |
| Network + system state | < 1 MB |
| VM/CT config exports | < 1 MB |
| Docker agent bundle | 1–20 MB (compose files + small volumes) |
| HAOS agent bundle | 200 MB – 2 GB (full HA snapshot) |
| Minecraft agent bundle | 50–500 MB (weekly archive) |
| Generic agent bundle | 1–50 MB (`/etc/` + packages) |

Total typical range: **300 MB – 3 GB**. The space estimator uses 512 MB per configured agent as a conservative heuristic with a 20% margin on top.

---

## `pabs-status.sh` flow

`pabs-status.sh` is independent of the backup run. It holds no lock and writes no backup data. It does create `LOCAL_STAGE_BASE` when that is missing.

```
pabs-status.sh
│
├── source config.sh
├── source lib/backups.sh, ssh.sh, offsite.sh, usb_health.sh, host_health.sh
│
├── Environment check        (running as root?)
├── USB / storage            (mounted, free space, backup count)
│
├── usb_health_check()       [lib/usb_health.sh]
│   ├── _usb_check_ro_remount    /proc/mounts: force-remounted read-only?
│   ├── _usb_check_dmesg         dmesg: I/O errors for this device?
│   ├── _usb_check_ext_superblock dumpe2fs: filesystem error counter (ext only)
│   └── _usb_check_smart         smartctl -H -d sat: overall health (if available)
│
├── Most recent backup       (date, size, manifest integrity re-verification)
├── Local stage space        (staging filesystem free GB)
├── VM agent connectivity    (SSH reachable for each VM_AGENTS entry)
├── Offsite sync             (remote reachable, backup count, GB used, retention)
└── Lock                     (warns only while a backup holds the lock)
```

Exit codes: `0` = OK, `1` = error, `2` = warning.

---

## Setup wizard flow

`setup.sh` is an orchestrator that sources step modules. Writes to `config.sh` exclusively through `setup/config_editor.sh`. Never modifies library or agent code.

The `--step NAME` flag causes each step function to return immediately unless its name matches, allowing entry at any point without re-running earlier steps.

See [docs/setup-wizard.md](setup-wizard.md) for the full guide.
