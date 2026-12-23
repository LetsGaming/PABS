# Changelog

All notable changes to this project are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Steps to update between versions are in [docs/MIGRATION.md](https://github.com/LetsGaming/PABS/blob/main/docs/MIGRATION.md).

## [4.0.0] - 2026-12-23

Existing `config.sh` and agent configs load unchanged. Nothing changes offsite until you choose the new engine.

### Added

- restic offsite engine (`OFFSITE_ENGINE="restic"`). A run uploads only the data that changed, and older offsite data is removed only after the new upload is checked. The default stays `archive` for an existing config. The wizard proposes `restic` for a new setup.
- Missed-run alert: `pabs-status.sh --alert-if-stale` alerts when no complete backup newer than `BACKUP_MAX_AGE_DAYS` exists on the USB drive or offsite. The wizard schedules it daily, and `setup.sh --update` adds it on a host that already has a backup schedule.
- Offsite restore check: `backup.sh --verify-offsite` restores the offsite copy to scratch space and compares every file with its checksum (restic engine). The wizard schedules it monthly.
- `pabs-status.sh` says what is backed up, how, why, where the copies are, and what is not backed up.
- The log ends with the seconds each phase took, and each backup holds `RUN-SUMMARY.json`.
- Minecraft agent 1.3: `MC_ARCHIVES_RSYNCABLE=true` writes a plain `.tar` bundle for archives made with `zstd --rsyncable`.
- The wizard verifies the first backup right after it ran.

### Fixed

- A corrupt backup that could not be renamed to `<date>.bad` kept its normal name and counted as the newest backup. It is now marked `INCOMPLETE` and an alert is sent.
- A killed run left its staged tree in `LOCAL_STAGE_BASE`. The next run removes it.
- The agent wrote its unfinished bundle at a predictable path in `/tmp`. It now builds it in a private folder.
- `setup.sh --update` no longer prints a "command not found" message when the update step runs under an older `setup.sh`.

### Notes

- With the restic engine the remote needs room for the stored data plus what changed since the last run. A remote that is only slightly larger than one backup does not have that room reliably. See "A remote that is too small" in `docs/offsite.md`.

## [3.7.1] - 2026-12-03

### Added

- Optional setting `RCLONE_REPLACE_WHEN_FULL` (default `false`) for an offsite remote that cannot hold two archives. With `true`, there is no offsite copy while the upload runs or after a failed upload.

## [3.7.0] - 2026-12-03

### Changed

- Fixes for the findings of a full code audit. Existing `config.sh` and agent configs load unchanged.
- Backup, agent, offsite, restore and alert behavior changed. Read the migration guide before you update, and update the host before the agents.
