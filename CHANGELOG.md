# Changelog

All notable changes to this project are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Steps to update between versions are in [docs/MIGRATION.md](https://github.com/LetsGaming/PABS/blob/main/docs/MIGRATION.md).

## [3.7.1] - 2026-12-03

### Added

- Optional setting `RCLONE_REPLACE_WHEN_FULL` (default `false`) for an offsite remote that cannot hold two archives. With `true`, there is no offsite copy while the upload runs or after a failed upload.

## [3.7.0] - 2026-12-03

### Changed

- Fixes for the findings of a full code audit. Existing `config.sh` and agent configs load unchanged.
- Backup, agent, offsite, restore and alert behavior changed. Read the migration guide before you update, and update the host before the agents.
