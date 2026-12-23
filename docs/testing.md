# Testing

PABS ships with an automated test suite in `tests/pabs.bats` using [bats-core](https://github.com/bats-core/bats-core).

Tests run without a real USB drive and without a Proxmox environment. System commands are replaced by shell functions. CI runs ShellCheck, then the suite as a normal user, then again as root.

---

## Prerequisites

Install bats-core (not in the default Debian repos):

```bash
git clone https://github.com/bats-core/bats-core /opt/bats
/opt/bats/install.sh /usr/local
```

Shared stubs are in `tests/helpers.bash`. A test that needs a tool that is not installed (`flock`, `zstd`, `gpg`) or real symlinks is skipped. Because the suite also runs as root, a new test must not write to or delete from a real system path.

---

## Running the tests

```bash
# Run all tests
bats tests/pabs.bats

# TAP output (for CI pipelines)
bats tests/pabs.bats --tap

# Run a subset by name pattern
bats tests/pabs.bats --filter rotate      # rotation tests only
bats tests/pabs.bats --filter manifest    # manifest tests only
bats tests/pabs.bats --filter log         # log counter tests only
bats tests/pabs.bats --filter docker      # docker volume policy tests only
```

---

## What is tested

The test names describe each case. The main areas:

- backup rotation, completeness, space purge, interrupted and failed transfers
- manifest generation and verification
- preflight checks: drive identity, dependencies, staging ownership, dry run, lock
- offsite upload, encryption, pruning, and the restic engine against a local folder as the remote
- the missed-run alert, the offsite restore check and the status overview
- alerts
- agent staging, notices, bundle pull, timeouts and cleanup
- Docker, Home Assistant, Minecraft and generic handlers
- config editing, agent install and update, setup wizard steps
- the generated restore script and recovery playbook

## Fault injection

The tests named `fault: ...` start from one good backup on the USB and in a restic repository. A second run then fails at one step, or is killed there with `SIGKILL`. After that, each test checks that a complete backup still verifies on the USB, that a complete snapshot still restores from the remote and matches its checksums, and that the next normal run works and leaves nothing behind. They need `restic` and `rclone`, and are skipped without them.

## End-to-end install

`tests/e2e-install.sh` sets PABS up on the machine it runs on: packages, `/opt/pabs`, a mounted ext4 image as the backup drive, root's crontab. It then runs the wizard steps, the first backup, the offsite restore check and the status check. CI runs it on a fresh runner. It refuses to start unless `PABS_E2E_THROWAWAY=yes` is set. Do not run it on a real host.

## What is not tested

These need real infrastructure. The LUKS setup, first-time SSH host key pinning and the wizard flow are covered by stubbed tests only. USB writes, SSH connections, `rclone` remotes and Proxmox tools are stubbed. `backup.sh --dry-run` and `pabs-status.sh` serve as checks against a real system.

---

## Adding a test

1. Add a `@test "description" { ... }` block to `tests/pabs.bats`.
2. Call the appropriate `_source_*` helper at the top of the test.
3. Create needed fixture files under `$BATS_TEST_TMPDIR`.
4. Use `run <function>` for tests that check exit codes; call functions directly when testing side-effects.

To add a new `_source_*` helper for a library not yet covered, stub out only the variables and functions that library directly calls — keep stubs minimal so tests do not pass due to a stub hiding a real dependency.
