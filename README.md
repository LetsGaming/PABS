```
  ██████╗  █████╗ ██████╗ ███████╗
  ██╔══██╗██╔══██╗██╔══██╗██╔════╝
  ██████╔╝███████║██████╔╝███████╗
  ██╔═══╝ ██╔══██║██╔══██╗╚════██║
  ██║     ██║  ██║██████╔╝███████║
  ╚═╝     ╚═╝  ╚═╝╚═════╝ ╚══════╝
  Proxmox Automated Backup System
```

# PABS — Proxmox Automated Backup System

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Proxmox%20VE-7.x%20%E2%80%93%209.x-e57000.svg)](https://www.proxmox.com/)
[![Shell](https://img.shields.io/badge/Shell-Bash%205%2B-4EAA25.svg)](backup.sh)
[![Tests](https://img.shields.io/badge/Tests-BATS-brightgreen.svg)](tests/pabs.bats)

Backs up a Proxmox node to a USB stick: configs, VM/CT definitions, SSH keys, firewall rules, package state, and per-VM application bundles. Optionally syncs offsite with AES-256 encryption.

Power-loss safe. Atomic commit. One config file. Self-contained restore script in every backup.

---

## Requirements

- Proxmox VE 7.x – 9.x
- Root access
- On the host: `blkid`, `findmnt`, `lsblk`, `mountpoint`, `rsync`, `tar`, `sha256sum`, `flock`. `zstd` and `rclone` for offsite sync, plus `restic` for the restic offsite engine or `gpg` to encrypt offsite archives
- On each guest with an agent: SSH access as root
- A USB stick formatted as ext4 (the setup wizard can format it)
- Internet access during initial setup only

---

## Installation

```bash
git clone https://github.com/LetsGaming/PABS.git /opt/pabs
chmod +x /opt/pabs/*.sh
sudo bash /opt/pabs/setup.sh
```

The wizard handles dependencies, USB config, VM agents, offsite sync, and the cron schedule. Safe to re-run at any time.

After setup, lock down the config file:

```bash
chmod 600 /opt/pabs/config.sh
```

**Updating PABS** — your `config.sh` is preserved automatically:

```bash
sudo bash /opt/pabs/setup.sh --update
```

---

## Restore

Every backup is self-contained. `proxmox-restore.sh` and `DISASTER-RECOVERY.md` are written into each backup folder at backup time — this repository is not needed at restore time.

```bash
cd /mnt/backup-usb/proxmox-backup/2026-05-25_03-00-00/
./proxmox-restore.sh
```

Use `--dry-run` to preview without writing, or `--section ssh` to target a single section. The script stops if a checksum does not match. `--force` restores anyway.

→ [Full restore guide](docs/restore.md)

---

## How it works

All data stages on the host SSD first, is SHA256-verified, then goes to USB under a temporary name and is renamed. A second verification runs on USB after the transfer. An interrupted transfer never appears as a complete backup.

| Guarantee | Detail |
| :-------- | :----- |
| Staged write | USB receives one sequential write — no partial-file corruption |
| UUID targeting | Refuses to write if the drive mounted at `USB_MOUNT` is not `TARGET_UUID` (when set) |
| Atomic commit | Written to `<date>.tmp/` then renamed. A power loss leaves a `.tmp/`, which the next run removes |
| Dual verification | SHA256 manifest checked on SSD before transfer, re-checked on USB after. A backup that fails on USB is set aside as `<date>.bad` |
| Space recovery | If the staged backup does not fit, removes `.bad` backups, then the oldest backup. Never the last one or the newest complete one |
| Rotation | Keeps `KEEP_BACKUPS` backups, plus the newest complete one if it is older than those |
| Offsite sync | Two engines. `restic` uploads only changed data, always encrypted, and removes older data only after the new upload is checked. `archive` uploads one full archive, with AES-256 via GPG (passphrase or public key). A failure leaves the USB backup intact. Never uploads in the clear when encryption is configured |

---

## What gets backed up

**Proxmox host (always):** `/etc/pve/`, network interfaces, SSH keys, firewall rules, cron jobs, APT sources, ZFS/LVM layout, package selections, `/usr/local/bin/`, `/root/scripts/`.

**Per-VM agent bundles (optional):**

| Type | What is collected |
| :--- | :---------------- |
| `docker` | All `docker-compose.yml` + `.env` files, **all named volumes** (opt-out via exclude list / size cap), daemon config |
| `haos` | Full native HA snapshot via the `ha` CLI, restorable in the HA UI. The snapshot also stays on Home Assistant. `EXTRA_PATHS` travel next to it |
| `minecraft` | Weekly (optionally daily) `.tar.zst` archives from minecraft-server-setup, plus `EXTRA_PATHS` |
| `generic` | `/etc/` (full), cron jobs, `/usr/local/bin/`, `/root/scripts/`, package list |

VM disk images are not backed up. Agent bundles contain application state. Rebuild path: fresh OS, `install-agent.sh`, restore the bundle.

→ [VM agents guide](docs/vm-agents.md) · [Offsite sync guide](docs/offsite.md)

---

## Health check

```bash
/opt/pabs/pabs-status.sh
```

Reports USB mount state, drive health (kernel I/O errors, filesystem error counters, SMART), latest backup integrity, VM agent reachability, and offsite status.

A backup that does not run sends no failure alert. The setup wizard therefore schedules `pabs-status.sh --alert-if-stale` once a day. It alerts when no recent complete backup exists, on the USB drive or offsite.

Exit codes: `0` OK · `1` error · `2` warning.

Add `--json` for machine-readable output (newline-delimited JSON, one object per check plus a summary) — suitable for a Prometheus textfile collector or log shipper.

To re-verify a backup's integrity on demand (catching bit-rot between runs):

```bash
/opt/pabs/backup.sh --verify              # latest backup on USB
/opt/pabs/backup.sh --verify=/path/to/backup-dir
```

Exit `0` if every checksum matches, `1` on corruption. Safe to schedule via cron between full backups.

---

## Documentation

| Document | Contents |
| :-------- | :------- |
| [Setup wizard](docs/setup-wizard.md) | Guided install, step reference, re-run scenarios |
| [Configuration](docs/configuration.md) | Every `config.sh` variable with type, default, and examples |
| [Restore](docs/restore.md) | Partial restore, full DR from USB, full DR from offsite |
| [VM agents](docs/vm-agents.md) | Docker, HAOS, Minecraft, generic — `--set` flag reference |
| [Offsite sync](docs/offsite.md) | rclone setup, free-tier sizing, encryption, OAuth refresh |
| [USB health](docs/usb-health.md) | Signal layers, example output, when to act |
| [Architecture](docs/architecture.md) | Data flow, integrity model, module structure |
| [Testing](docs/testing.md) | Running the BATS suite, what is covered |

<details>
<summary>File layout</summary>

```
pabs/
├── backup.sh            Entry point — run directly or via cron
├── config.sh            Your configuration — the only file you edit
├── setup.sh             Interactive setup wizard
├── install-agent.sh     Deploys the VM agent to a guest over SSH (once per VM)
├── update-agents.sh     Pushes the current agent files to all registered guests
├── config.template.sh   Template for config.sh
├── pabs-status.sh       Health check — USB, backup integrity, agents, offsite
├── docs/                Documentation
├── tests/               pabs.bats
└── src/
    ├── lib/             env.sh · core.sh · backups.sh · ssh.sh · validate.sh · preflight.sh · sections.sh · offsite.sh · usb_health.sh · host_health.sh
    ├── helpers/         manifest.sh · output.sh
    ├── setup/           ui.sh · config_editor.sh · steps/
    └── vm-agent/        agent.sh · types/ (docker · haos · minecraft · generic)
```

</details>

---

## Contributing

Issues and pull requests are welcome. See the [architecture doc](docs/architecture.md) for an overview of the module structure before making changes. Run `bats tests/pabs.bats` to verify nothing is broken.

## License

[MIT](LICENSE)
