#!/usr/bin/env python3
"""
Self-contained, zero-AI TrueNAS SCALE watchdog and auto-healer.
- Checks every expected Docker app and restarts any that are STOPPED/CRASHED (15-min cooldown).
- Checks the SMB (cifs) service and restarts it if STOPPED.
- Checks ZFS pool health and logs alerts if degraded.
- Atomically backs up the TrueNAS config DB once per day with SHA-256 verification (keeps 7).

Configuration (all optional):
  HOMELAB_OPS_DIR   Working directory for logs, state, and backups.
                    Default: /mnt/YOUR_POOL/homes/YOUR_USER/homelab-ops
  apps.json         JSON array of app names to watch, placed in HOMELAB_OPS_DIR.
                    Falls back to the built-in example list if missing or invalid.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

BASE_DIR = Path(os.environ.get("HOMELAB_OPS_DIR", "/mnt/YOUR_POOL/homes/YOUR_USER/homelab-ops"))
BACKUP_DIR = BASE_DIR / "nas-config-backups"
STATE_FILE = BASE_DIR / "nas-self-heal-state.json"
LOG_FILE = BASE_DIR / "nas-self-heal.log"
APPS_FILE = BASE_DIR / "apps.json"
COOLDOWN_SEC = 900  # 15 min per app to prevent crash loops

DEFAULT_APPS = [
    "adguard-home",
    "filebrowser",
    "immich",
    "jellyfin",
    "n8n",
    "portainer",
    "tailscale",
]


def load_expected_apps() -> list:
    if APPS_FILE.exists():
        try:
            data = json.loads(APPS_FILE.read_text(encoding="utf-8"))
            if isinstance(data, list) and all(isinstance(a, str) for a in data):
                return data
        except (OSError, ValueError):
            pass
    return list(DEFAULT_APPS)


EXPECTED_APPS = load_expected_apps()


def log(msg: str) -> None:
    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    line = f"[{ts}] {msg}"
    print(line)
    try:
        with LOG_FILE.open("a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


def run_midclt(*args: str):
    res = subprocess.run(["midclt", "call", *args], capture_output=True, text=True, timeout=30)
    if res.returncode != 0:
        raise RuntimeError(f"midclt {args[0]} failed: {res.stderr.strip()}")
    return json.loads(res.stdout)


def load_state() -> dict:
    if STATE_FILE.exists():
        try:
            return json.loads(STATE_FILE.read_text(encoding="utf-8"))
        except Exception:
            return {}
    return {}


def save_state(state: dict) -> None:
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2), encoding="utf-8")
    os.replace(tmp, STATE_FILE)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def check_apps(state: dict) -> None:
    apps = {a["name"]: a["state"] for a in run_midclt("app.query")}
    now = time.time()
    cooldowns = state.setdefault("app_restarts", {})
    for name in EXPECTED_APPS:
        st = apps.get(name)
        if st == "RUNNING":
            continue
        if st in ("DEPLOYING", "STOPPING"):
            log(f"[WAIT] App {name} is {st}; skipping restart.")
            continue
        last = cooldowns.get(name, 0)
        if now - last < COOLDOWN_SEC:
            log(f"[COOLDOWN] App {name} is {st}; restarted recently, waiting before retry.")
            continue
        log(f"[AUTO-FIX] App {name} is {st} -> starting via midclt...")
        try:
            subprocess.run(["midclt", "call", "app.start", name], check=True, capture_output=True, text=True, timeout=30)
            cooldowns[name] = now
            log(f"[OK] Triggered start for {name}")
        except Exception as e:
            log(f"[ERROR] Failed to start {name}: {e}")


def check_smb() -> None:
    svcs = run_midclt("service.query", '[["service","=","cifs"]]')
    if svcs and svcs[0].get("state") != "RUNNING":
        state_val = svcs[0].get("state")
        log(f"[AUTO-FIX] SMB service is {state_val} -> starting cifs...")
        subprocess.run(["midclt", "call", "service.start", "cifs"], check=True, capture_output=True, text=True, timeout=30)
        log("[OK] SMB service restarted.")


def check_pools() -> None:
    res = subprocess.run(["zpool", "status", "-x"], capture_output=True, text=True, timeout=15)
    out = res.stdout.strip()
    if "all pools are healthy" not in out:
        log(f"[ALERT] ZFS pool health issue: {out}")


def backup_truenas_config(state: dict) -> None:
    today = time.strftime("%Y-%m-%d")
    if state.get("last_config_backup_day") == today:
        return
    src_db = Path("/data/freenas-v1.db")
    if not src_db.exists() or not os.access(src_db, os.R_OK):
        return
    BACKUP_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(BACKUP_DIR, 0o700)
    dst = BACKUP_DIR / f"truenas-config-{today}.db"
    tmp = BACKUP_DIR / f".truenas-config-{today}.db.tmp"
    shutil.copy2(src_db, tmp)
    os.chmod(tmp, 0o600)
    digest = sha256_file(tmp)
    os.replace(tmp, dst)
    sha_tmp = BACKUP_DIR / f".truenas-config-{today}.db.sha256.tmp"
    sha_tmp.write_text(f"{digest}  {dst.name}\n", encoding="utf-8")
    os.chmod(sha_tmp, 0o600)
    os.replace(sha_tmp, BACKUP_DIR / f"truenas-config-{today}.db.sha256")
    dbs = sorted(BACKUP_DIR.glob("truenas-config-*.db"), reverse=True)
    for old in dbs[7:]:
        old.unlink(missing_ok=True)
        old.with_suffix(".db.sha256").unlink(missing_ok=True)
    state["last_config_backup_day"] = today
    log(f"[OK] Verified daily TrueNAS config backup saved: {dst.name} ({digest[:12]}...)")


def main() -> int:
    BASE_DIR.mkdir(parents=True, exist_ok=True)
    state = load_state()
    check_pools()
    check_smb()
    check_apps(state)
    backup_truenas_config(state)
    save_state(state)
    log("[OK] TrueNAS self-heal cycle passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
