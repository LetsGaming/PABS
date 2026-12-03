# Integration guide

> This file is a quick-reference summary. Full documentation is in `docs/`:
>
> - [docs/vm-agents.md](docs/vm-agents.md) — complete agent setup, `--set` flags, per-type config
> - [docs/configuration.md](docs/configuration.md) — every `config.sh` variable
> - [docs/offsite.md](docs/offsite.md) — cloud sync, encryption, free-tier sizing
> - [docs/restore.md](docs/restore.md) — restore procedures and DR walkthrough
> - [docs/architecture.md](docs/architecture.md) — data flow and design decisions

---

## Adding a VM or LXC

### 1. Deploy the agent

Run once per VM from the Proxmox host:

```bash
# Basic install — auto-detect type
./install-agent.sh root@<vm-ip>

# With a dedicated SSH key
./install-agent.sh root@<vm-ip> --key /root/.ssh/id_ed25519_pabs_agent

# Pass configuration at install time — no manual SSH into the VM afterwards
./install-agent.sh root@<mc-vm-ip> \
    --set MINECRAFT_BASE=/home/alice/minecraft-server/backups

./install-agent.sh root@<docker-vm-ip> \
    --set DOCKER_MANAGER=portainer \
    --set PORTAINER_TOKEN=ptr_abc123
```

`install-agent.sh` copies the agent files, runs the first-time setup, applies `--set` values to the config that the agent reads (`config` next to `agent.sh`, else `/etc/pabs-agent/config`), pins the SSH host key, and adds the `VM_AGENTS` entry to `config.sh`. Use `--set-stdin` for secrets.

### 2. Check `config.sh`

```bash
VM_AGENTS=(
    "docker-vm    192.168.1.10   root     /opt/pabs-agent/agent.sh"
    "haos         192.168.1.20   root     /opt/pabs-agent/agent.sh"
    "pihole-lxc   192.168.1.30   root     /opt/pabs-agent/agent.sh"
    "mc-server    192.168.1.40   root     /opt/pabs-agent/agent.sh"
)
```

### 3. Test

```bash
sudo /opt/pabs/backup.sh --dry-run
sudo /opt/pabs/backup.sh
```

---

## `--set` flags — quick reference

| Type | Key variables |
| :--- | :------------ |
| `docker` | `DOCKER_MANAGER` (`auto`/`none`/`dockge`/`portainer`), `DOCKGE_STACKS_DIR`, `PORTAINER_TOKEN`, `PORTAINER_URL`, `DOCKER_INCLUDE_VOLUMES`, `DOCKER_EXCLUDE_VOLUMES`, `DOCKER_VOLUME_MAX_SIZE_MB`, `DOCKER_QUIESCE_STACKS` |
| `haos` | `HAOS_BACKUP_TYPE` (`full`/`partial`), `HAOS_BACKUP_PASSWORD`, `HAOS_KEEP_ON_HOST`, `HAOS_WAIT_SECONDS` |
| `minecraft` | `MINECRAFT_BASE`, `MC_KEEP_WEEKLY`, `MC_KEEP_DAILY`, `MC_MIN_AGE_MINUTES` |
| `generic` | `EXTRA_PATHS`, `GENERIC_EXCLUDE_PATHS`, `GENERIC_INCLUDE_ETC`, `GENERIC_INCLUDE_PACKAGES` |
| all types | `PABS_TYPE` (override auto-detection), `AGENT_LABEL`, `EXTRA_PATHS` |

See [docs/vm-agents.md](docs/vm-agents.md) for the full per-type reference.

---

## SSH host keys

`install-agent.sh` registers each VM's host key in `/root/.ssh/pabs_known_hosts` automatically, enabling `StrictHostKeyChecking=yes` during cron runs.

A changed host key is refused. If it changed for a known reason (e.g. an OS reinstall), remove the old key, then re-run `install-agent.sh`. For a port other than 22, use `[<vm-ip>]:<port>` in the first command.

```bash
ssh-keygen -R <vm-ip> -f /root/.ssh/pabs_known_hosts
./install-agent.sh root@<vm-ip>
```
