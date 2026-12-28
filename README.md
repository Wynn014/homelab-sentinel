# Homelab Self-Healing

Local, zero-AI self-healing for an Arch Linux desktop (Hyprland and Caelestia) and a TrueNAS SCALE server. Every backup, checksum check, lock guard, service restart, and snapshot task runs on your own hardware with standard Linux, systemd, Python, and TrueNAS tools. Nothing depends on an AI model or an external cloud API.

## Architecture

| Layer | Component | Trigger | What it protects |
| --- | --- | --- | --- |
| Arch updates and desktop configs | `arch/safe-update.sh` | On demand, before and during system updates | Atomic SHA-256 backups of Hyprland, Caelestia, Quickshell, fcitx5, and shell configs; stale pacman lock cleanup; Qt and quickshell ABI check; automatic restore on failure |
| Arch nightly backup | `arch/backup-arch.sh` | Nightly systemd user timer | Encrypted restic backup of configs, homelab scripts, and Documents to TrueNAS over SFTP; keeps 7 daily, 4 weekly, 3 monthly snapshots; sends an ntfy alert on success or failure |
| Arch boot healing | `arch/homelab-boot-heal.service` | Every login, after a 4-second delay | Runs `safe-update.sh --heal-only` so a broken desktop or user service fixes itself after reboot |
| TrueNAS apps, SMB, and pools | `truenas/nas-self-heal.py` | Every 5 minutes via TrueNAS cron (runs as root, survives OS upgrades) | Restarts stopped or crashed apps (15-minute cooldown), restarts SMB if stopped, checks pool health, saves a daily SHA-256 config DB backup |
| Home datasets | `truenas/zfs-and-cron.example.json` | Daily recursive ZFS snapshots, 14-day retention | Point-in-time rollback after accidental deletion or corruption |
| Pool integrity | `truenas/zfs-and-cron.example.json` | Weekly ZFS scrub | Detects and repairs silent bit rot |

## Repository layout

```
arch/safe-update.sh                 Arch update, backup, verify, and auto-heal script
arch/backup-arch.sh                 Nightly encrypted restic backup of the Arch laptop to TrueNAS
arch/homelab-boot-heal.service      systemd user unit for boot-time healing
truenas/nas-self-heal.py            TrueNAS SCALE watchdog and daily config backup
truenas/apps.example.json           Example list of apps to watch
truenas/zfs-and-cron.example.json   Example cron, snapshot, and scrub payloads
.github/workflows/ci.yml            Syntax, self-test, and JSON checks on push and pull request
```

## Quick start: Arch Linux

1. Copy the script into place and make it executable:

   ```bash
   mkdir -p ~/.local/bin/homelab-ops
   cp arch/safe-update.sh ~/.local/bin/homelab-ops/safe-update.sh
   chmod +x ~/.local/bin/homelab-ops/safe-update.sh
   ```

2. Run the sandbox self-test. It only touches a temporary folder:

   ```bash
   ~/.local/bin/homelab-ops/safe-update.sh --self-test
   ```

3. Optional: choose which systemd user services are checked. The value is a space-separated list.

   ```bash
   export HOMELAB_USER_SERVICES="arch-noc.service homelab-remote-listen.service"
   ```

4. Install the boot-time healer:

   ```bash
   mkdir -p ~/.config/systemd/user
   cp arch/homelab-boot-heal.service ~/.config/systemd/user/
   systemctl --user daemon-reload
   systemctl --user enable homelab-boot-heal.service
   ```

Modes:

- `safe-update.sh`: back up configs, run `pacman -Syu` and `yay -Sua`, then verify and heal.
- `safe-update.sh --check-only`: back up configs, then verify and heal, with no package updates.
- `safe-update.sh --heal-only`: verify and heal from existing backups (used at login).
- `safe-update.sh --self-test`: isolated sandbox tests.

Backups are stored in `~/.local/share/homelab-ops/config-backups/` (override the parent folder with `SAFE_UPDATE_DATA_ROOT`). The 5 newest snapshots are kept.

### Walkthrough: safe-update.sh

1. Takes a single-instance `flock` lock and clears a stale `/var/lib/pacman/db.lck` so two updates cannot collide.
2. Copies the Hyprland, Caelestia, Quickshell, fcitx5, and shell configs into a staging folder, writes a SHA-256 manifest, and atomically renames it into a timestamped backup.
3. Runs the system update, then checks whether a Qt upgrade is newer than the quickshell-git build and rebuilds quickshell-git if needed.
4. Verifies Hyprland config errors, the Caelestia shell (restarted through its supervised user service when installed), the fcitx5 tray setting, and the homelab user services, including from an EXIT trap if the update is interrupted.
5. If a config fails, it checks the newest backup against its SHA-256 manifest, falls back to an older good snapshot if needed, and restores the file atomically.

### Walkthrough: homelab-boot-heal.service

1. Declares a oneshot user service that starts after the graphical session is up.
2. Waits 4 seconds (`sleep 4`) so Hyprland and Caelestia finish their normal startup.
3. Runs `safe-update.sh --heal-only`, which does not update packages.
4. Checks Hyprland, Caelestia, and the homelab user services, restoring from the latest verified backup if something is broken.
5. Records each run in the journal: `journalctl --user -u homelab-boot-heal.service`.

### Nightly backup: backup-arch.sh

`arch/backup-arch.sh` makes an encrypted restic backup of `~/.config`, `~/.local/bin/homelab-ops`, and `~/Documents` to TrueNAS over SFTP.

1. Takes a lock so two backups cannot run at the same time, then checks that restic is installed, the password file exists, and TrueNAS is reachable over SSH.
2. Initializes the restic repo on first run, backs up the sources (skipping caches, logs, and `.git`), and prunes old snapshots (7 daily, 4 weekly, 3 monthly).
3. Sends an ntfy notification when the backup finishes or fails. Use `--dry-run` to preview without changing anything.

The restic password is read from `~/.config/homelab-ops/restic.key` and is never printed or committed. Set `RESTIC_REPOSITORY`, `NTFY_URL`, and `BACKUP_NTFY_TOPIC` to match your own server; the defaults use placeholders.

## Quick start: TrueNAS SCALE

1. Copy the script and your app list to a dataset path, replacing the placeholders:

   ```bash
   mkdir -p /mnt/YOUR_POOL/homes/YOUR_USER/homelab-ops
   cp truenas/nas-self-heal.py /mnt/YOUR_POOL/homes/YOUR_USER/homelab-ops/
   cp truenas/apps.example.json /mnt/YOUR_POOL/homes/YOUR_USER/homelab-ops/apps.json
   ```

2. Edit `apps.json` so it lists the app names you want kept running. If `apps.json` is missing, the script uses the example list. To use a different folder, set `HOMELAB_OPS_DIR`.

3. Create the scheduled tasks from `truenas/zfs-and-cron.example.json`. From the TrueNAS shell, as an administrator:

   ```bash
   midclt call cronjob.create '<cron_job_watchdog payload>'
   midclt call pool.snapshottask.create '<snapshot_task_homes payload>'
   midclt call pool.scrub.create '<scrub_task payload>'
   ```

   For the scrub task, replace `"pool": "YOUR_POOL"` with the numeric pool id from `midclt call pool.query`. Skip the scrub task if a weekly scrub already exists.

Config DB backups are written to `nas-config-backups/` inside the working folder, with mode 600. The 7 newest daily backups are kept.

### Walkthrough: nas-self-heal.py

1. `check_pools()` runs `zpool status -x` and logs an alert if any ZFS pool is not healthy.
2. `check_smb()` reads the SMB (`cifs`) service state through `midclt` and starts it if it is stopped.
3. `check_apps()` loads the app list from `apps.json`, checks each app, and starts any that are stopped or crashed, with a 15-minute cooldown stored in the state file to avoid crash loops.
4. `backup_truenas_config()` copies `/data/freenas-v1.db` once per day through a temporary file, writes a SHA-256 checksum next to it, sets mode 600, and removes backups beyond the newest 7.
5. `main()` runs the checks in order and saves state. TrueNAS cron runs it every 5 minutes.

## Continuous integration

On every push and pull request, GitHub Actions runs:

- `bash -n arch/safe-update.sh`
- `bash arch/safe-update.sh --self-test`
- `python3 -m py_compile truenas/nas-self-heal.py`
- JSON validation of both example files

## Limits

Local scripts cannot cover every failure:

1. Hardware failure, power loss, or total loss of the NAS. Snapshots, scrubs, and local backups protect against bad updates, accidental deletion, and bit rot, not a dead power supply, multi-drive failure, fire, or theft. Keep at least one offsite copy of irreplaceable data, following the 3-2-1 backup rule.
2. Router and ISP outages. The gateway, router, and internet link are separate devices. Scripts on the desktop or NAS cannot repair router firmware or an ISP outage. Keep an exported router config backup.
3. Zero-knowledge vault recovery keys. An encrypted vault cannot be opened without its password or recovery key. No snapshot or script can recover a lost key, so store the recovery key safely offline.

Config DB backups contain system settings. They are excluded from this repository by `.gitignore` and should stay private.
