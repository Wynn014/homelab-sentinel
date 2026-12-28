#!/usr/bin/env bash
set -euo pipefail

# Self-contained, zero-AI, break-proof Arch update & auto-heal utility.
# Modes:
#   safe-update.sh              -> pre-backup, pacman/yay update, post-update verify & auto-heal
#   safe-update.sh --check-only -> pre-backup + verify & auto-heal (no package updates)
#   safe-update.sh --heal-only  -> verify & auto-heal using existing verified backups (used on boot)
#   safe-update.sh --self-test  -> run isolated sandbox tests for backup, corruption fallback, atomic restore

DATA_ROOT="${SAFE_UPDATE_DATA_ROOT:-$HOME/.local/share/homelab-ops}"
BACKUP_ROOT="$DATA_ROOT/config-backups"
LOCK_FILE="$DATA_ROOT/safe-update.lock"
LOG_FILE="$DATA_ROOT/safe-update.log"
MODE="${1:-update}"

mkdir -p "$BACKUP_ROOT"

log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  printf '%s\n' "$msg" | tee -a "$LOG_FILE" >&2
}

# Single-instance lock so overlapping runs can never collide
acquire_lock() {
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "ERROR: Another safe-update instance is already running (lock: $LOCK_FILE)."
    exit 1
  fi
}

# Clean up any half-written staging folders left by a prior power loss or crash
cleanup_stale_staging() {
  find "$BACKUP_ROOT" -maxdepth 1 -mindepth 1 -type d -name '.staging-*' -exec rm -rf {} + 2>/dev/null || true
}

# Atomic, SHA-256 verified config backup
backup_configs() {
  local stamp staging final tmp_latest
  stamp="$(date +%Y-%m-%d_%H-%M-%S)_$$"
  staging="$BACKUP_ROOT/.staging-$stamp"
  final="$BACKUP_ROOT/$stamp"

  cleanup_stale_staging
  mkdir -p "$staging"

  local targets=(
    "$HOME/.config/hypr"
    "$HOME/.config/caelestia"
    "$HOME/.config/quickshell"
    "$HOME/.config/fcitx5"
    "$HOME/.bashrc"
    "$HOME/.bash_profile"
  )

  local copied=0
  for target in "${targets[@]}"; do
    if [ -e "$target" ]; then
      cp -a "$target" "$staging/"
      copied=$((copied + 1))
    fi
  done

  if [ "$copied" -eq 0 ]; then
    rm -rf "$staging"
    log "WARN: No config targets found to back up."
    return 0
  fi

  # Write SHA-256 manifest for every regular file in the snapshot
  (
    cd "$staging"
    find . -type f ! -name 'MANIFEST.sha256' -print0 | sort -z | xargs -0 -r sha256sum > MANIFEST.sha256
  )

  # Flush to disk, then atomically promote staging -> final snapshot
  sync "$staging/MANIFEST.sha256" 2>/dev/null || true
  mv "$staging" "$final"

  # Atomically update LATEST pointer
  tmp_latest="$BACKUP_ROOT/.LATEST.tmp.$$"
  printf '%s\n' "$final" > "$tmp_latest"
  sync "$tmp_latest" 2>/dev/null || true
  mv -f "$tmp_latest" "$BACKUP_ROOT/LATEST"

  # Keep only the 5 newest complete snapshots
  find "$BACKUP_ROOT" -maxdepth 1 -mindepth 1 -type d ! -name '.staging-*' -printf '%T@ %p\n' 2>/dev/null \
    | sort -nr | awk 'NR>5 {print $2}' | xargs -r rm -rf

  log "[OK] Verified config snapshot saved: $final"
}

# Verify a single file against a snapshot's MANIFEST.sha256
verify_snapshot_file() {
  local snap_dir="$1"
  local rel_path="$2"
  [ -f "$snap_dir/$rel_path" ] || return 1
  [ -f "$snap_dir/MANIFEST.sha256" ] || return 1
  local expected actual
  expected=$(awk -v p="./$rel_path" '$2 == p {print $1; exit}' "$snap_dir/MANIFEST.sha256")
  [ -n "$expected" ] || return 1
  actual=$(sha256sum "$snap_dir/$rel_path" | awk '{print $1}')
  [ "$expected" = "$actual" ]
}

# Atomically restore a file from the newest uncorrupted backup snapshot
atomic_restore_file() {
  local rel_path="$1"
  local dest_path="$2"
  local snap_dir tmp_dest

  while IFS= read -r snap_dir; do
    [ -n "$snap_dir" ] || continue
    if verify_snapshot_file "$snap_dir" "$rel_path"; then
      mkdir -p "$(dirname "$dest_path")"
      tmp_dest="${dest_path}.restore-tmp.$$"
      cp -a "$snap_dir/$rel_path" "$tmp_dest"
      sync "$tmp_dest" 2>/dev/null || true
      mv -f "$tmp_dest" "$dest_path"
      log "[AUTO-FIX] Restored verified '$rel_path' atomically from $snap_dir"
      return 0
    else
      log "[WARN] Snapshot $snap_dir failed checksum for '$rel_path', trying older snapshot..."
    fi
  done < <(find "$BACKUP_ROOT" -maxdepth 1 -mindepth 1 -type d ! -name '.staging-*' -printf '%T@ %p\n' 2>/dev/null | sort -nr | awk '{print $2}')

  log "[ERROR] No valid backup found for '$rel_path'."
  return 1
}

# Check for conflicting or stale pacman lock before running updates
check_pacman_lock() {
  if [ -e /var/lib/pacman/db.lck ]; then
    if pgrep -x pacman >/dev/null 2>&1 || pgrep -x yay >/dev/null 2>&1; then
      log "[ERROR] Another pacman/yay process is currently running. Wait for it to finish first."
      exit 1
    else
      log "[WARN] Found stale /var/lib/pacman/db.lck with no pacman running -> removing stale lock..."
      sudo rm -f /var/lib/pacman/db.lck
    fi
  fi
}

run_updates() {
  check_pacman_lock
  log "[2/4] Updating official Arch packages (pacman -Syu)..."
  sudo pacman -Syu
  log "[3/4] Updating AUR packages (yay -Sua)..."
  yay -Sua
}

verify_and_heal() {
  local allow_rebuild="${1:-yes}"
  log "[VERIFY] Checking Qt/quickshell, Hyprland, Caelestia, and homelab services..."

  # 1. Check if qt6-base is newer than quickshell-git build date
  if command -v pacman >/dev/null 2>&1; then
    local qt_install qs_build qt_epoch qs_epoch
    qt_install=$(pacman -Qi qt6-base 2>/dev/null | awk -F': ' '/Install Date/{print $2}' || true)
    qs_build=$(pacman -Qi quickshell-git 2>/dev/null | awk -F': ' '/Build Date/{print $2}' || true)
    if [ -n "$qt_install" ] && [ -n "$qs_build" ]; then
      qt_epoch=$(date -d "$qt_install" +%s 2>/dev/null || echo 0)
      qs_epoch=$(date -d "$qs_build" +%s 2>/dev/null || echo 0)
      if [ "$qt_epoch" -gt "$qs_epoch" ]; then
        if [ "$allow_rebuild" = "yes" ] && command -v yay >/dev/null 2>&1; then
          log "[AUTO-FIX] qt6-base is newer than quickshell-git -> rebuilding quickshell-git..."
          yay -S --rebuild --answerclean All --answerdiff None quickshell-git || log "[WARN] quickshell-git rebuild exited non-zero"
        else
          log "[WARN] qt6-base is newer than quickshell-git; run 'safe-update' interactively to rebuild quickshell-git."
        fi
      else
        log "  [OK] quickshell-git matches current qt6-base"
      fi
    fi
  fi

  # 2. Prevent stale local ~/.config/quickshell/caelestia override from clashing with system package
  if [ -d "$HOME/.config/quickshell/caelestia" ] && [ -d "/etc/xdg/quickshell/caelestia" ]; then
    local stamp
    stamp="$(date +%Y-%m-%d_%H-%M-%S)"
    log "  [AUTO-FIX] Moving stale local ~/.config/quickshell/caelestia override out of the way..."
    mv "$HOME/.config/quickshell/caelestia" "$HOME/.config/quickshell/caelestia.bak-$stamp"
  fi

  # 3. Verify Hyprland config; atomically restore hyprland.lua if errors appear
  local uid_num his errs
  uid_num="$(id -u)"
  his=$(ls "/run/user/$uid_num/hypr/" 2>/dev/null | head -1 || true)
  if [ -n "$his" ] && command -v hyprctl >/dev/null 2>&1; then
    errs=$(HYPRLAND_INSTANCE_SIGNATURE="$his" hyprctl configerrors 2>/dev/null || true)
    if [ -n "$errs" ]; then
      log "  [AUTO-FIX] Hyprland config errors detected -> restoring hyprland.lua from verified backup..."
      atomic_restore_file "hypr/hyprland.lua" "$HOME/.config/hypr/hyprland.lua" || true
      HYPRLAND_INSTANCE_SIGNATURE="$his" hyprctl reload >/dev/null 2>&1 || true
    else
      log "  [OK] Hyprland config has zero errors"
    fi

    # 4. Verify Caelestia shell is running; relaunch and restore shell.json if needed
    #    Prefer the supervised homelab-caelestia-shell.service (auto-restarts on crash).
    local caelestia_svc=no
    if systemctl --user cat homelab-caelestia-shell.service >/dev/null 2>&1; then
      caelestia_svc=yes
    fi
    start_caelestia() {
      if [ "$caelestia_svc" = yes ]; then
        systemctl --user reset-failed homelab-caelestia-shell.service >/dev/null 2>&1 || true
        systemctl --user start homelab-caelestia-shell.service >/dev/null 2>&1 || true
      else
        WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-1}" XDG_RUNTIME_DIR="/run/user/$uid_num" \
          HYPRLAND_INSTANCE_SIGNATURE="$his" caelestia shell start -d >/dev/null 2>&1 || true
      fi
    }
    caelestia_ok() {
      if [ "$caelestia_svc" = yes ]; then
        systemctl --user is-active --quiet homelab-caelestia-shell.service && pgrep -f "qs -c caelestia" >/dev/null 2>&1
      else
        pgrep -f "qs -c caelestia" >/dev/null 2>&1
      fi
    }
    if ! caelestia_ok; then
      log "  [AUTO-FIX] Caelestia is not running -> starting it (supervised service if installed)..."
      start_caelestia
      sleep 3
      if ! caelestia_ok; then
        log "  [AUTO-FIX] Restoring caelestia/shell.json from verified backup and retrying..."
        atomic_restore_file "caelestia/shell.json" "$HOME/.config/caelestia/shell.json" || true
        start_caelestia
        sleep 3
      fi
    fi
    if caelestia_ok; then
      if [ "$caelestia_svc" = yes ]; then
        log "  [OK] Caelestia shell is running under homelab-caelestia-shell.service"
      else
        log "  [OK] Caelestia shell is running"
      fi
    else
      log "  [WARN] Caelestia shell is still not running after auto-heal"
    fi

    # 4b. Keep the fcitx5 tray icon disabled (it triggered the Quickshell icon-loader crash)
    local fcitx_cfg="$HOME/.config/fcitx5/config"
    if [ -f "$fcitx_cfg" ] && grep -q '^0=notificationitem$' "$fcitx_cfg"; then
      log "  [OK] fcitx5 tray addon (notificationitem) is disabled"
    elif [ -d "$HOME/.config/fcitx5" ]; then
      if atomic_restore_file "fcitx5/config" "$fcitx_cfg" && grep -q '^0=notificationitem$' "$fcitx_cfg"; then
        log "  [AUTO-FIX] Restored fcitx5 config with notificationitem disabled"
      else
        mkdir -p "$HOME/.config/fcitx5"
        if [ -s "$fcitx_cfg" ]; then
          grep -q '^\[Behavior/DisabledAddons\]$' "$fcitx_cfg" || printf '\n[Behavior/DisabledAddons]\n' >> "$fcitx_cfg"
          grep -q '^0=notificationitem$' "$fcitx_cfg" || sed -i '/^\[Behavior\/DisabledAddons\]$/a 0=notificationitem' "$fcitx_cfg"
        else
          printf '[Behavior/DisabledAddons]\n0=notificationitem\n' > "$fcitx_cfg"
        fi
        log "  [AUTO-FIX] Re-disabled fcitx5 tray addon (notificationitem)"
      fi
    fi
    local fcitx_autostart="$HOME/.config/autostart/org.fcitx.Fcitx5.desktop"
    if [ -f /etc/xdg/autostart/org.fcitx.Fcitx5.desktop ] && ! grep -q '^Hidden=true$' "$fcitx_autostart" 2>/dev/null; then
      mkdir -p "$HOME/.config/autostart"
      printf '[Desktop Entry]\nType=Application\nName=Fcitx 5\nHidden=true\n' > "$fcitx_autostart"
      log "  [AUTO-FIX] Re-created user autostart override that hides the plain fcitx5 autostart"
    fi
  fi

  # 5. Verify key homelab user services
  if command -v systemctl >/dev/null 2>&1; then
    for svc in arch-noc.service homelab-remote-listen.service; do
      if systemctl --user list-unit-files "$svc" >/dev/null 2>&1; then
        if ! systemctl --user is-active --quiet "$svc"; then
          log "  [AUTO-FIX] Restarting $svc..."
          systemctl --user restart "$svc" || true
        else
          log "  [OK] $svc is active"
        fi
      fi
    done
  fi

  log "[OK] Verification and auto-heal complete."
}

run_self_test() {
  SELFTEST_TMP=""
  SELFTEST_TMP=$(mktemp -d /tmp/safe-update-selftest.XXXXXX)
  trap 'rm -rf "$SELFTEST_TMP"' EXIT

  local old_home="$HOME"
  export HOME="$SELFTEST_TMP/home"
  DATA_ROOT="$SELFTEST_TMP/data"
  BACKUP_ROOT="$DATA_ROOT/config-backups"
  LOCK_FILE="$DATA_ROOT/safe-update.lock"
  LOG_FILE="$DATA_ROOT/safe-update.log"
  mkdir -p "$HOME/.config/hypr" "$HOME/.config/caelestia" "$BACKUP_ROOT"

  # Test 1: Atomic backup + SHA-256 manifest creation
  printf 'good-hypr-v1\n' > "$HOME/.config/hypr/hyprland.lua"
  printf '{"ok": true}\n' > "$HOME/.config/caelestia/shell.json"
  backup_configs
  sleep 1

  # Test 2: Second backup + simulate power-loss stale staging dir
  printf 'good-hypr-v2\n' > "$HOME/.config/hypr/hyprland.lua"
  mkdir -p "$BACKUP_ROOT/.staging-interrupted"
  backup_configs
  if [ -d "$BACKUP_ROOT/.staging-interrupted" ]; then
    echo "FAIL: Stale staging directory was not cleaned up" >&2
    exit 1
  fi

  # Test 3: Corrupt the newest backup snapshot and verify fallback to older good snapshot
  local newest
  newest=$(cat "$BACKUP_ROOT/LATEST")
  printf 'CORRUPTED-BACKUP-DATA\n' > "$newest/hypr/hyprland.lua"
  printf 'BROKEN-LIVE-CONFIG\n' > "$HOME/.config/hypr/hyprland.lua"
  atomic_restore_file "hypr/hyprland.lua" "$HOME/.config/hypr/hyprland.lua"
  if [ "$(cat "$HOME/.config/hypr/hyprland.lua")" != "good-hypr-v1" ]; then
    echo "FAIL: Did not fall back to uncorrupted backup v1" >&2
    exit 1
  fi

  # Test 4: Verify no leftover temp restore files
  if ls "$HOME/.config/hypr/"*.restore-tmp.* >/dev/null 2>&1; then
    echo "FAIL: Leftover temp restore file found" >&2
    exit 1
  fi

  # Test 5: Missing backup directory handled cleanly without crashing
  rm -rf "$BACKUP_ROOT"/*
  if atomic_restore_file "hypr/hyprland.lua" "$HOME/.config/hypr/hyprland.lua"; then
    echo "FAIL: Expected non-zero when no backups exist" >&2
    exit 1
  fi

  export HOME="$old_home"
  echo "SELF-TEST PASSED: all 5 break-proof checks succeeded!"
}

case "$MODE" in
  --self-test)
    run_self_test
    ;;
  --check-only)
    acquire_lock
    backup_configs
    verify_and_heal no
    ;;
  --heal-only)
    acquire_lock
    verify_and_heal no
    ;;
  update|"")
    acquire_lock
    backup_configs
    # Even if pacman/yay is interrupted (Ctrl+C, network drop), still verify & auto-heal on exit
    trap 'verify_and_heal yes' EXIT
    run_updates
    ;;
  *)
    echo "Usage: $0 [--check-only|--heal-only|--self-test]" >&2
    exit 2
    ;;
esac
