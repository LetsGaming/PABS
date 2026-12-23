# MIGRATION: v3.7 to v4.0

Your `config.sh` and agent configs load unchanged, and nothing changes offsite until you choose the new engine.

## Update order: host first, then agents

```bash
bash /opt/pabs/setup.sh --update     # 1. update the host, then optionally push the agents
bash /opt/pabs/update-agents.sh      # 2. push the agents (agent version 1.3)
bash /opt/pabs/setup.sh --step cron  # 3. add the daily missed-run check
```

## New in 4.0

- **restic offsite engine.** `OFFSITE_ENGINE="restic"` uploads only the data that changed, and removes older offsite data only after the new upload is checked. See [offsite sync](offsite.md#two-engines). The default stays `archive` for an existing config.
- **Missed-run alert.** `pabs-status.sh --alert-if-stale` alerts when no complete backup newer than `BACKUP_MAX_AGE_DAYS` exists on the USB drive or offsite. Step 3 above schedules it daily.
- **Offsite restore check.** `backup.sh --verify-offsite` restores the offsite copy to scratch space and compares every file with its checksum (restic engine).
- **Run summary.** Each backup holds `RUN-SUMMARY.json` with the result and the seconds each phase took. The log shows the same table.
- **Minecraft agent.** `MC_ARCHIVES_RSYNCABLE=true` writes a plain `.tar` bundle. See [VM agents](vm-agents.md).

## Behavior changes

- A corrupt backup that cannot be renamed to `<date>.bad` is marked `INCOMPLETE`, and PABS sends an alert.
- A run removes the staged trees and scratch folders that a killed run left in `LOCAL_STAGE_BASE`.
- The agent builds its bundle in a private folder next to the final path, not at a `.tmp` name in `/tmp`.

## Changing to the restic engine

1. `apt install restic`
2. Make sure that the passphrase in `config.sh` is the one you have stored. If it is in double quotes and holds `$` or a backtick, the value in use differs from the text (PABS warns about this at every run). restic will depend on the value in use.
3. Run `sudo bash /opt/pabs/setup.sh --step offsite` and choose restic, or set `OFFSITE_ENGINE="restic"` by hand.
4. Run `sudo bash /opt/pabs/setup.sh --step cron` to add the monthly restore check.
5. Run a backup. The first run uploads everything once.

PABS removes the old `<DATE>.tar.zst[.gpg]` archives after the first complete snapshot is uploaded and checked. The remote needs room for both for that one run. On a remote without that room, read [Changing from the archive engine](offsite.md#changing-from-the-archive-engine) first.

---

# MIGRATION: v3.7.0 to v3.7.1

New optional key `RCLONE_REPLACE_WHEN_FULL` (default `false`) for a remote that cannot hold two archives. See [configuration](configuration.md#rclone_replace_when_full). Nothing changes while it is `false`. The agents did not change.

---

# MIGRATION: v3.6 to v3.7

v3.7 fixes the findings of a full code audit. Your `config.sh` and agent configs load unchanged.

## Update order: host first, then agents

```bash
bash /opt/pabs/setup.sh --update     # 1. update the host, then optionally push the agents
bash /opt/pabs/update-agents.sh      # 2. push the agents, if you did not in step 1
```

Do not run `install-agent.sh` or `update-agents.sh` from a v3.6 checkout: those versions can delete or overwrite the agent config on a guest. A v3.7 host works with v3.6 agents, but agent fixes apply only after the push. A v3.6 agent with `PORTAINER_TOKEN` set fails until you push the new agent.

Before the update:

- Make sure that `LOCAL_STAGE_BASE` is owned by root.
- Make sure that `lsblk` is installed. It is now required.
- Check which config file each agent reads: `config` next to `agent.sh` wins over `/etc/pabs-agent/config`.
- If a secret in `config.sh` is in double quotes and holds `$` or a backtick, the value in use differs from the text. PABS now warns about this. Check which value you have stored, and test that it decrypts an existing archive, before you change the line.

After the update, run `backup.sh --dry-run`, then one real backup.

## Behavior changes

**Backups on USB**

- A drive whose UUID does not match `TARGET_UUID` is now rejected, also when the target drive is plugged in elsewhere.
- Files are written with `umask 077`, and `BACKUP_ROOT` gets mode 700. Files of older backups keep their own mode but sit behind that directory.
- The early space check only warns. The purge happens after staging, with the real size.
- A run with errors marks its backup `INCOMPLETE`. Rotation never removes the newest complete backup, so up to `KEEP_BACKUPS + 1` backups can remain.
- A backup that fails verification on USB is renamed to `<date>.bad`. It is not uploaded and nothing is rotated.
- Only date-named directories count as backups.
- The lock file stays after a run. Do not delete it. A rejected second run sends an alert.
- `--dry-run` writes and sends nothing, connects to every agent host, and exits with status 1 if one does not answer.

**Agents**

- A failed capture is reported as `FAILED:` and counts as an error: the run exits with status 1.
- The generic handler now works with default settings.
- An agent run is limited on the guest by `VM_AGENT_TIMEOUT`. Pulls are limited by the new `VM_AGENT_PULL_TIMEOUT` (default 14400 seconds) and by the free staging space.
- The agent must run as root.
- Home Assistant snapshots now stay on Home Assistant. Older ones are removed by date, according to `HAOS_KEEP_ON_HOST`. With `0`, one snapshot stays until the next run. A metadata archive (`.meta.tar.zst` or `.meta.tar.gz`) travels next to the snapshot, and `EXTRA_PATHS` now work there.
- `install-agent.sh` and `update-agents.sh` keep the guest config. A pinned SSH host key is no longer replaced.
- `install-agent.sh --port` is stored as `VM_SSH_PORT_<label>` and used by all later runs. Re-run it once, or add the line by hand, for a guest that depends on a port.
- `install-agent.sh --set-stdin` passes secrets without showing them in the process list.

**Offsite**

- Configured encryption that cannot happen no longer falls back to a plaintext upload. The upload is skipped and the run reports an error. This includes `RCLONE_ENCRYPTION_METHOD="symmetric"` without a passphrase.
- The archive is streamed into one file after a free space check. Passphrases and the decrypt commands are unchanged.
- If the new archive would exceed `RCLONE_MAX_STORAGE_GB`, older archives are removed before the upload. The last complete one stays.
- The new upload and the last complete upload are never pruned, even when the remote then stays above `RCLONE_MAX_STORAGE_GB`. PABS alerts in that case.

**Restore**

- The restore script stops on a checksum failure. `--force` restores anyway. Backups made with older versions keep their old script.

**Alerts and status**

- A success without notices is no longer sent by email. Discord still gets every success.
- A rejected webhook is now logged.
- `pabs-status.sh` runs all checks even after the first problem.

## Not tested on real hardware

The LUKS setup, first-time SSH host key pinning and the full setup wizard flow are covered by stubbed tests only.

---

# MIGRATION — v3.5 → v3.6

v3.6 implements the findings of the July 2026 code audit. No files moved; the changes are behavioral.

## ⚠ Behavior change: Docker volumes are now backed up by default

Before v3.6 the Docker agent auto-included only named volumes **smaller than 5 MB** (`DOCKER_VOLUME_AUTO_THRESHOLD_MB`). Database and app-data volumes — the irreplaceable part of a Docker VM — were silently excluded while the run still reported SUCCESS.

**Now every named volume is captured by default.** Opt out per volume with `DOCKER_EXCLUDE_VOLUMES`, cap by size with `DOCKER_VOLUME_MAX_SIZE_MB` (0 = no cap), and force-include with `DOCKER_INCLUDE_VOLUMES`. Every skipped volume is reported in the log, in `restore-notes.txt`, in the final run summary, and in the alert.

Two consequences to plan for:

1. **Backups get bigger.** Check that your USB drive and `LOCAL_STAGE_BASE` have room, or exclude large rebuildable volumes (media caches, transcode dirs). The first run after updating shows every volume and its size in the log — a good moment to tune the excludes.
2. **If you explicitly set `DOCKER_VOLUME_AUTO_THRESHOLD_MB`** in an agent config, it keeps working: it is honored as `DOCKER_VOLUME_MAX_SIZE_MB` (identical skip-above-N behavior) with a deprecation warning. Rename it when convenient.

New: `DOCKER_QUIESCE_STACKS=true` stops the containers using a volume during its copy and restarts them after, for consistent database copies. Off by default; hot copies are marked per volume in `restore-notes.txt`.

## ⚠ Update order: host first, then agents

The agent protocol gained `PABS-NOTICE:` lines on stdout (how skipped items reach the host summary and alert). Hosts older than v3.6 treat every stdout line as a file path, so:

```bash
bash /opt/pabs/setup.sh --update     # 1. update the host
bash /opt/pabs/update-agents.sh      # 2. then push the agents
```

A v3.6 host works fine with older agents — there are just no notices yet until the agents are updated.

## Other changes

- **`VM_AGENT_KEEP_BUNDLES` removed.** Each dated backup is a full, independent snapshot with exactly one bundle per VM, so there was never anything to prune inside a run — the old in-staging prune could only ever delete bundles an agent had just produced. A leftover value in `config.sh` is ignored. Cross-run retention remains `KEEP_BACKUPS`.
- **USB health probe before every backup.** `backup.sh` now runs the always-reliable read-only signals (ro-remount, dmesg, ext superblock) before staging and alerts on failure. The backup still proceeds — a failing drive is a reason to attempt it *more* urgently. `pabs-status.sh` remains the full report including SMART.
- **`--verify` now covers the generated docs.** `proxmox-restore.sh`, `README.txt`, and `DISASTER-RECOVERY.md` are appended to `MANIFEST.sha256` after generation, so their corruption is detectable. Backups made before v3.6 keep their old manifests — the docs there remain uncovered.
- **Offsite archive is no longer built in `/tmp`** (tmpfs/RAM on many Proxmox installs). It is assembled under `LOCAL_STAGE_BASE`, overridable with the new `OFFSITE_TMP_DIR`.
- **Hardened guards:** the empty-staging "all sections failed" check can no longer be bypassed (`xargs -r`), and a Docker volume whose size cannot be measured is now always *included* instead of silently skipped.
- **Portainer token** is passed to `curl` via a 0600 config file instead of a `-H` argument, so it no longer appears in the process list.

---

# MIGRATION — v3.4 → v3.5

## What changed

Library code moved from root-level folders into `src/`:

| Before (≤ v3.4) | After (v3.5+) |
|---|---|
| `lib/` | `src/lib/` |
| `helpers/` | `src/helpers/` |
| `setup/` | `src/setup/` |
| `vm-agent/` | `src/vm-agent/` |

The five user-facing scripts in the project root are unchanged:
`backup.sh`, `pabs-status.sh`, `setup.sh`, `install-agent.sh`, `update-agents.sh`

Your `config.sh` is also unchanged — it lives in the root and is never touched by updates.

New file: `src/lib/host_health.sh` — adds Proxmox host drive health monitoring to
`pabs-status.sh` (SMART, NVMe health log, dmesg I/O errors, filesystem error counters).

---

## Updating

### Git install (recommended)

```bash
bash /opt/pabs/setup.sh --update
```

`--update` runs `git pull`, then checks whether any new config keys from
`config.template.sh` are missing from your `config.sh` and appends them with
their defaults. Your existing settings are never overwritten.

### Manual install (zip)

Download the latest release zip, extract it, then copy your existing `config.sh`
into the new directory before replacing the old install:

```bash
unzip pabs-v3.5.zip -d /opt/pabs-new
cp /opt/pabs/config.sh /opt/pabs-new/config.sh
mv /opt/pabs /opt/pabs-old
mv /opt/pabs-new /opt/pabs
```

Your cron job (`0 3 * * 0 /opt/pabs/backup.sh`) continues to work without changes.

---

## Verifying the migration

```bash
bash /opt/pabs/pabs-status.sh
```

You should now see a **Host Drive Health** section in the output, between
the USB health checks and the Local Stage section. If that section appears,
the migration succeeded.