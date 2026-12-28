#!/usr/bin/env bash
# backup-arch.sh - nightly encrypted restic backup of this Arch laptop to TrueNAS over SFTP.
# Repo:     sftp:truenas:/mnt/YOUR_POOL/homes/YOUR_USER/backups/arch-restic
# Password: ~/.config/homelab-ops/restic.key (chmod 600, never printed)
# Usage:    backup-arch.sh            -> init repo if needed, back up, prune old snapshots, notify ntfy
#           backup-arch.sh --dry-run  -> show what would be backed up, change nothing
set -uo pipefail

# ---- 1. Settings -------------------------------------------------------------
HOMELAB_COMMON="$HOME/.local/bin/homelab-ops/homelab-common.sh"
# shellcheck disable=SC1090
[[ -f "$HOMELAB_COMMON" ]] && source "$HOMELAB_COMMON"
NTFY_URL="${NTFY_URL:-http://YOUR_TRUENAS_IP:8088}"
NTFY_TOPIC="${BACKUP_NTFY_TOPIC:-homelab-alerts}"

export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-sftp:truenas:/mnt/YOUR_POOL/homes/YOUR_USER/backups/arch-restic}"
export RESTIC_PASSWORD_FILE="$HOME/.config/homelab-ops/restic.key"
LOG_DIR="$HOME/.local/state/homelab-ops"
LOG_FILE="$LOG_DIR/restic-backup.log"
LOCK_FILE="$LOG_DIR/restic-backup.lock"
mkdir -p "$LOG_DIR"

SOURCES=("$HOME/.config" "$HOME/.local/bin/homelab-ops" "$HOME/Documents")
EXCLUDES=(
  --exclude "$HOME/.config/*/Cache*"
  --exclude 'Cache' --exclude 'CacheStorage' --exclude 'Code Cache' --exclude 'GPUCache'
  --exclude 'cache2' --exclude '.cache'
  --exclude '*.log' --exclude 'node_modules' --exclude '.git' --exclude '*.iso'
)
KEEP=(--keep-daily 7 --keep-weekly 4 --keep-monthly 3)

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE"; }

notify() {
  # notify "title" "message" "priority" "tags"
  curl -sS --max-time 10 -X POST "$NTFY_URL/$NTFY_TOPIC" \
    -H "Title: $1" -H "Priority: ${3:-default}" -H "Tags: ${4:-floppy_disk}" \
    --data-binary "$2" >/dev/null 2>&1 || true
}

fail() {
  log "FAILED: $*"
  (( DRY_RUN )) || notify "Arch backup FAILED" "$* (see $LOG_FILE)" high warning
  exit 1
}

# ---- 2. Pre-checks -----------------------------------------------------------
exec 9>"$LOCK_FILE"
flock -n 9 || { log "Another backup is already running; exiting."; exit 0; }

command -v restic >/dev/null 2>&1 || fail "restic is not installed (run: sudo pacman -S --needed restic)"
[[ -s "$RESTIC_PASSWORD_FILE" ]] || fail "Missing restic password file $RESTIC_PASSWORD_FILE"
ssh -o BatchMode=yes -o ConnectTimeout=10 truenas true 2>/dev/null || fail "TrueNAS (ssh truenas) is not reachable"

EXISTING=()
for src in "${SOURCES[@]}"; do
  if [[ -e "$src" ]]; then EXISTING+=("$src"); else log "Note: $src does not exist, skipping it."; fi
done
(( ${#EXISTING[@]} )) || fail "None of the backup sources exist."

# ---- 3. Dry run --------------------------------------------------------------
if (( DRY_RUN )); then
  log "Dry run: repo $RESTIC_REPOSITORY"
  if restic cat config >/dev/null 2>&1; then log "Repo exists and password works."; else log "Repo not initialized yet (or wrong password)."; fi
  restic backup --dry-run --verbose=1 "${EXCLUDES[@]}" --tag arch-nightly "${EXISTING[@]}" 2>&1 | tail -n 15 | tee -a "$LOG_FILE"
  exit "${PIPESTATUS[0]}"
fi

# ---- 4. Init repo if needed, then back up ------------------------------------
if ! restic cat config >/dev/null 2>&1; then
  log "Initializing restic repo at $RESTIC_REPOSITORY"
  restic init >>"$LOG_FILE" 2>&1 || fail "restic init failed"
fi

log "Starting backup of: ${EXISTING[*]}"
restic backup "${EXCLUDES[@]}" --tag arch-nightly --host "$(hostname)" "${EXISTING[@]}" >>"$LOG_FILE" 2>&1
rc=$?
# rc 0 = ok, rc 3 = snapshot made but some files could not be read
if (( rc != 0 && rc != 3 )); then
  fail "restic backup exited with code $rc"
fi
WARN=""
(( rc == 3 )) && WARN=" (some files could not be read)"

# ---- 5. Retention: keep 7 daily, 4 weekly, 3 monthly --------------------------
restic forget "${KEEP[@]}" --prune --tag arch-nightly >>"$LOG_FILE" 2>&1 || fail "restic forget/prune failed"

SNAP_COUNT="$(restic snapshots --tag arch-nightly --json 2>/dev/null | python3 -c 'import sys,json; print(len(json.load(sys.stdin)))' 2>/dev/null || echo '?')"
log "Backup finished OK${WARN}. Snapshots kept: $SNAP_COUNT"
notify "Arch backup OK" "Nightly restic backup to TrueNAS finished${WARN}. Snapshots kept: $SNAP_COUNT" default white_check_mark
exit 0
