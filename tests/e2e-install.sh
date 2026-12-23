#!/bin/bash
# =============================================================================
# End-to-end install test. Run it as root on a throwaway Debian or Ubuntu
# machine (CI does). It creates a small ext4 image as the "USB drive", sets
# PABS up through the wizard's own steps, and checks that the result is a
# scheduled, verified backup on the drive and offsite.
#
# It changes the machine: packages, root's crontab, a mount, /opt/pabs.
# Do not run it on a real host.
# =============================================================================
set -euo pipefail

[[ "${PABS_E2E_THROWAWAY:-}" == "yes" ]] || {
    echo "Refusing to run: set PABS_E2E_THROWAWAY=yes on a throwaway machine."
    exit 1
}
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PABS=/opt/pabs
MOUNT=/mnt/backup-usb
IMAGE=/var/tmp/pabs-e2e-usb.img
REMOTE=/srv/pabs-e2e-remote

step() { echo; echo "=== $* ==="; }
fail() { echo "E2E FAILED: $*"; exit 1; }

step "Packages"
# The dependency and offsite steps of the wizard offer these. An unattended
# run takes the default answer, which is no for the optional ones.
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq restic rclone zstd rsync e2fsprogs cron python3 curl >/dev/null

step "Install PABS at $PABS"
rm -rf "$PABS"
mkdir -p "$PABS"
tar -C "$REPO" --exclude=.git --exclude=config.sh -cf - . | tar -xf - -C "$PABS"
find "$PABS" -type f \( -name '*.sh' -o -name '*.bash' \) -exec sed -i 's/\r$//' {} +

step "Create and mount the backup drive"
# Sparse, so it takes only what the backups use. A CI runner holds several
# hundred MB in /etc and /usr/local/bin.
truncate -s 6G "$IMAGE"
mkfs.ext4 -q -F "$IMAGE"
mkdir -p "$MOUNT" "$REMOTE"
mountpoint -q "$MOUNT" || mount -o loop "$IMAGE" "$MOUNT"
UUID=$(blkid -s UUID -o value "$IMAGE")
[[ -n "$UUID" ]] || fail "the drive has no UUID"
# PABS reads the UUID of the mounted drive with lsblk. In a container without
# udev, lsblk reports none, and the drive check cannot be part of the run.
udevadm settle 2>/dev/null || true
if ! lsblk -nso UUID "$(findmnt -n -o SOURCE "$MOUNT")" 2>/dev/null | grep -qi "$UUID"; then
    echo "NOTE: lsblk reports no UUID here. The run continues without TARGET_UUID."
    UUID=""
fi

step "Stand-ins for a Proxmox node"
# This machine is no Proxmox node. Without these the run is rightly marked
# incomplete, which is not what this test is about.
if ! command -v qm >/dev/null 2>&1; then
    mkdir -p /etc/pve
    echo "dir: local" > /etc/pve/storage.cfg
    for tool in qm pct; do
        printf '#!/bin/bash\n[[ "$1" != list ]] || echo "VMID NAME STATUS"\n' > "/usr/local/sbin/$tool"
        chmod +x "/usr/local/sbin/$tool"
    done
    printf '#!/bin/bash\necho "pve-manager/0.0 (e2e stand-in)"\n' > /usr/local/sbin/pveversion
    chmod +x /usr/local/sbin/pveversion
fi

step "Wizard: dependencies"
bash "$PABS/setup.sh" --yes --step deps < /dev/null

step "Write the settings with the wizard's config editor"
(
    CONFIG="$PABS/config.sh"
    [[ -f "$CONFIG" ]] || cp "$PABS/config.template.sh" "$CONFIG"
    source "$PABS/src/setup/ui.sh"
    source "$PABS/src/setup/config_editor.sh"
    _cfg_set USB_MOUNT "$MOUNT"
    _cfg_set TARGET_UUID "$UUID"
    _cfg_set BACKUP_ZFS false
    _cfg_set OFFSITE_ENGINE restic
    _cfg_set RCLONE_REMOTE "$REMOTE"
    _cfg_set RCLONE_ENCRYPTION_PASSWORD "e2e-passphrase"
    _cfg_set RCLONE_EXTRA_OPTS ""
)

step "Wizard: schedule"
bash "$PABS/setup.sh" --yes --step cron < /dev/null
crontab -l | grep -qF "bash $PABS/backup.sh >>"                || fail "no backup schedule"
crontab -l | grep -qF "bash $PABS/pabs-status.sh --alert-if-stale" || fail "no missed-run check"
crontab -l | grep -qF "bash $PABS/backup.sh --verify-offsite"  || fail "no offsite restore check"

step "Wizard: first backup"
bash "$PABS/setup.sh" --yes --step run < /dev/null | tee /tmp/pabs-e2e-run.log
grep -q "The first backup is verified" /tmp/pabs-e2e-run.log || fail "the wizard did not verify the first backup"

step "The backup is on the drive and verifies"
bash "$PABS/backup.sh" --verify || fail "the backup on the drive does not verify"
ls "$MOUNT"/proxmox-backup/20*/RUN-SUMMARY.json >/dev/null || fail "no run summary"

step "The offsite copy restores and matches"
bash "$PABS/backup.sh" --verify-offsite || fail "the offsite copy does not restore"

step "The missed-run check is quiet"
bash "$PABS/pabs-status.sh" --alert-if-stale || fail "the missed-run check reports a problem"

step "Status"
# The exit status also covers the health of this machine's own disks, which
# is not what this test is about. The two lines about the copies are.
bash "$PABS/pabs-status.sh" | tee /tmp/pabs-e2e-status.log || true
grep -q "✓  USB drive: newest complete backup" /tmp/pabs-e2e-status.log || fail "the status shows no complete backup on the drive"
grep -q "✓  Offsite ($REMOTE): newest complete copy" /tmp/pabs-e2e-status.log || fail "the status shows no complete offsite copy"
grep -q "Last full restore check" /tmp/pabs-e2e-status.log || fail "the status shows no restore check"

step "A second run uploads only the change"
sleep 1
bash "$PABS/backup.sh" || fail "the second backup failed"

echo
echo "E2E OK"
