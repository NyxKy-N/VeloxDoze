#!/system/bin/sh
# ==============================================================================
# VeloxDoze Watchdog, Bootloop Guard, Snapshot & Full Rollback Engine
# ==============================================================================
# NOTE: Intentionally NO `set -e` to prevent partial-state crashes (Safety Layer 5).

MODDIR="${VELOX_MODDIR:-$(cd "$(dirname "$0")/.." && pwd)}"
STATE_DIR="$MODDIR/state"
LOG_DIR="$MODDIR/logs"
LOG_FILE="$LOG_DIR/velox_doze.log"
CRASH_LOG="$LOG_DIR/bootloop_guard.log"
BOOT_COUNT_FILE="$STATE_DIR/boot_count"
SNAPSHOT_FILE="$STATE_DIR/snapshot.env"
FROZEN_LIST="$STATE_DIR/frozen_uids.list"
PID_FILE="$STATE_DIR/daemon.pid"
DISABLE_FILE="$MODDIR/disable"
WHITELIST_FILE="$MODDIR/config/whitelist.conf"

MAX_LOG_BYTES=524288 # 512KB
CHAIN_NAME="VELOX_DOZE_MCAST"

mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null

# ------------------------------------------------------------------------------
# Logging & Log Rotation (Max 512KB)
# ------------------------------------------------------------------------------
rotate_log() {
  [ -f "$LOG_FILE" ] || return 0
  size=$(wc -c < "$LOG_FILE" 2>/dev/null)
  case "$size" in
    ''|*[!0-9]*) size=0 ;;
  esac
  if [ "$size" -ge "$MAX_LOG_BYTES" ]; then
    mv -f "$LOG_FILE" "${LOG_FILE}.old" 2>/dev/null
    : > "$LOG_FILE" 2>/dev/null
  fi
}

log_msg() {
  rotate_log
  ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
  printf '[%s] [%s] %s\n' "$ts" "${1:-INFO}" "$2" >> "$LOG_FILE" 2>/dev/null
}

# ------------------------------------------------------------------------------
# Safe Node I/O Helpers
# ------------------------------------------------------------------------------
safe_read() {
  if [ -r "$1" ]; then
    cat "$1" 2>/dev/null | head -n 1 | tr -d '\r\n'
  fi
}

safe_write() {
  target="$1"
  value="$2"
  if [ ! -e "$target" ]; then
    log_msg "SKIP" "Node not found: $target"
    return 1
  fi
  if [ ! -w "$target" ]; then
    log_msg "SKIP" "Node not writable: $target"
    return 1
  fi
  printf '%s' "$value" > "$target" 2>/dev/null
  if [ $? -eq 0 ]; then
    return 0
  else
    log_msg "WARN" "Failed writing '$value' -> $target"
    return 1
  fi
}

# ------------------------------------------------------------------------------
# Safety Layer 2: Safe Mode & Volume-Down Emergency Fuse
# ------------------------------------------------------------------------------
check_safe_mode() {
  if [ -f "/data/adb/ksu/.safemode" ] || [ "$(getprop persist.sys.safemode 2>/dev/null)" = "1" ] || [ "$(getprop ro.boot.safemode 2>/dev/null)" = "1" ]; then
    return 0
  fi
  return 1
}

check_vol_down_fuse() {
  # Detect KEY_VOLUMEDOWN pressed during startup window (~1.5s)
  vol_dev=$(getevent -pl 2>/dev/null | awk '
    /^add device/ { dev=$4 }
    /KEY_VOLUMEDOWN/ { print dev; exit }
  ')
  [ -n "$vol_dev" ] || return 1
  # Sample briefly using timeout if available
  if command -v timeout >/dev/null 2>&1; then
    hit=$(timeout 1.5 getevent -c 2 "$vol_dev" 2>/dev/null | grep -E "0001 0072 00000001")
    if [ -n "$hit" ]; then
      return 0
    fi
  fi
  return 1
}

trigger_emergency_disable() {
  reason="$1"
  touch "$DISABLE_FILE" 2>/dev/null
  ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
  printf '[%s] [EMERGENCY-DISABLE] %s\n' "$ts" "$reason" >> "$CRASH_LOG" 2>/dev/null
  log_msg "CRIT" "Emergency fuse triggered: $reason -> created $DISABLE_FILE"
  rollback_all "emergency_fuse"
}

# ------------------------------------------------------------------------------
# Safety Layer 1: Bootloop Guard (boot_count >= 2 => auto disable)
# ------------------------------------------------------------------------------
boot_guard_enter() {
  if [ -f "$DISABLE_FILE" ]; then
    log_msg "WARN" "Module is disabled ($DISABLE_FILE exists). Aborting startup."
    return 1
  fi

  if check_safe_mode; then
    trigger_emergency_disable "KernelSU/Android Safe Mode detected"
    return 1
  fi

  if [ "${VELOX_SKIP_VOL_CHECK:-0}" != "1" ] && check_vol_down_fuse; then
    trigger_emergency_disable "Volume-Down emergency fuse held during startup"
    return 1
  fi

  cur_count=0
  if [ -f "$BOOT_COUNT_FILE" ]; then
    cur_count=$(cat "$BOOT_COUNT_FILE" 2>/dev/null | tr -dc '0-9')
    [ -n "$cur_count" ] || cur_count=0
  fi

  if [ "$cur_count" -ge 2 ]; then
    trigger_emergency_disable "Bootloop Guard tripped: boot_count=$cur_count (>=2)"
    return 1
  fi

  next_count=$((cur_count + 1))
  printf '%s\n' "$next_count" > "$BOOT_COUNT_FILE" 2>/dev/null
  sync 2>/dev/null
  log_msg "INFO" "Bootloop Guard entered: boot_count incremented to $next_count"
  return 0
}

boot_guard_mark_stable() {
  wait_sec="${VELOX_STABLE_WAIT:-90}"
  # Wait until Android finishes boot
  while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; do
    sleep 2
  done
  log_msg "INFO" "sys.boot_completed=1 detected; waiting ${wait_sec}s stability window..."
  sleep "$wait_sec"
  # Only clear if module was not disabled in the meantime
  if [ ! -f "$DISABLE_FILE" ]; then
    printf '0\n' > "$BOOT_COUNT_FILE" 2>/dev/null
    sync 2>/dev/null
    log_msg "INFO" "System stable for ${wait_sec}s; boot_count reset to 0."
  fi
}

# ------------------------------------------------------------------------------
# Safety Layer 3: Snapshot Original Values (Idempotent - Never Overwrites Baseline)
# ------------------------------------------------------------------------------
take_snapshot() {
  if [ -f "$SNAPSHOT_FILE" ]; then
    log_msg "INFO" "Existing baseline snapshot found at $SNAPSHOT_FILE (preserved)."
    return 0
  fi

  orig_swappiness=$(safe_read /proc/sys/vm/swappiness)
  orig_watermark=$(safe_read /proc/sys/vm/watermark_scale_factor)
  orig_page_cluster=$(safe_read /proc/sys/vm/page-cluster)
  orig_vfs_cache=$(safe_read /proc/sys/vm/vfs_cache_pressure)

  orig_bg_uclamp_max=$(safe_read /dev/cpuctl/background/cpu.uclamp.max)
  orig_sbg_uclamp_max=$(safe_read /dev/cpuctl/system-background/cpu.uclamp.max)
  orig_bg_shares=$(safe_read /dev/cpuctl/background/cpu.shares)
  orig_sbg_shares=$(safe_read /dev/cpuctl/system-background/cpu.shares)
  orig_bg_cpus=$(safe_read /dev/cpuset/background/cpus)
  orig_sbg_cpus=$(safe_read /dev/cpuset/system-background/cpus)

  orig_doze_const=$(settings get global device_idle_constants 2>/dev/null | tr -d '\r\n')
  [ -n "$orig_doze_const" ] || orig_doze_const="null"
  orig_wifi_scan=$(settings get global wifi_scan_always_enabled 2>/dev/null | tr -d '\r\n')
  [ -n "$orig_wifi_scan" ] || orig_wifi_scan="null"

  orig_wifi_ps="unknown"
  if command -v iw >/dev/null 2>&1; then
    ps_line=$(iw dev wlan0 get power_save 2>/dev/null | grep -i "Power save:" | awk '{print $3}')
    [ -n "$ps_line" ] && orig_wifi_ps="$ps_line"
  fi

  cat <<EOF > "$SNAPSHOT_FILE"
ORIG_SWAPPINESS='${orig_swappiness}'
ORIG_WATERMARK='${orig_watermark}'
ORIG_PAGE_CLUSTER='${orig_page_cluster}'
ORIG_VFS_CACHE='${orig_vfs_cache}'
ORIG_BG_UCLAMP_MAX='${orig_bg_uclamp_max}'
ORIG_SBG_UCLAMP_MAX='${orig_sbg_uclamp_max}'
ORIG_BG_SHARES='${orig_bg_shares}'
ORIG_SBG_SHARES='${orig_sbg_shares}'
ORIG_BG_CPUS='${orig_bg_cpus}'
ORIG_SBG_CPUS='${orig_sbg_cpus}'
ORIG_DOZE_CONST='${orig_doze_const}'
ORIG_WIFI_SCAN='${orig_wifi_scan}'
ORIG_WIFI_PS='${orig_wifi_ps}'
EOF
  log_msg "INFO" "Baseline snapshot captured to $SNAPSHOT_FILE"
}

# ------------------------------------------------------------------------------
# Network Rule Cleanup & Cgroup Unfreeze Helpers
# ------------------------------------------------------------------------------
clear_multicast_rules() {
  if command -v iptables >/dev/null 2>&1; then
    while iptables -C INPUT -i wlan0 -j "$CHAIN_NAME" 2>/dev/null; do
      iptables -D INPUT -i wlan0 -j "$CHAIN_NAME" 2>/dev/null
    done
    iptables -F "$CHAIN_NAME" 2>/dev/null
    iptables -X "$CHAIN_NAME" 2>/dev/null
  fi
  if command -v ip6tables >/dev/null 2>&1; then
    while ip6tables -C INPUT -i wlan0 -j "$CHAIN_NAME" 2>/dev/null; do
      ip6tables -D INPUT -i wlan0 -j "$CHAIN_NAME" 2>/dev/null
    done
    ip6tables -F "$CHAIN_NAME" 2>/dev/null
    ip6tables -X "$CHAIN_NAME" 2>/dev/null
  fi
}

unfreeze_all_tracked() {
  if [ -f "$FROZEN_LIST" ]; then
    while IFS= read -r uid; do
      [ -n "$uid" ] || continue
      fnode="/sys/fs/cgroup/apps/uid_${uid}/cgroup.freeze"
      [ -w "$fnode" ] && printf '0' > "$fnode" 2>/dev/null
    done < "$FROZEN_LIST"
    : > "$FROZEN_LIST" 2>/dev/null
  fi
}

unfreeze_whitelist_safety() {
  # Ensure critical/whitelisted apps are never left frozen
  [ -f "$WHITELIST_FILE" ] || return 0
  pkgs=$(grep -vE '^\s*(#|$)' "$WHITELIST_FILE" 2>/dev/null)
  [ -n "$pkgs" ] || return 0
  # Resolve UIDs from packages.list in one fast pass
  if [ -r /data/system/packages.list ]; then
    for pkg in $pkgs; do
      uid=$(awk -v p="$pkg" '$1==p {print $2; exit}' /data/system/packages.list 2>/dev/null)
      [ -n "$uid" ] || continue
      fnode="/sys/fs/cgroup/apps/uid_${uid}/cgroup.freeze"
      [ -w "$fnode" ] && printf '0' > "$fnode" 2>/dev/null
    done
  fi
}

# ------------------------------------------------------------------------------
# Complete Rollback (stop.sh / uninstall.sh / signal trap / bootloop fuse)
# ------------------------------------------------------------------------------
rollback_all() {
  reason="${1:-manual}"
  log_msg "INFO" "Starting full rollback (reason=$reason)..."

  # 1. Always unfreeze tracked & whitelisted apps first
  unfreeze_all_tracked
  unfreeze_whitelist_safety

  # 2. Remove custom iptables/ip6tables multicast chain
  clear_multicast_rules

  # 3. Release forced Doze
  dumpsys deviceidle unforce >/dev/null 2>&1

  # 4. Restore snapshotted kernel & Android settings
  if [ -f "$SNAPSHOT_FILE" ]; then
    # shellcheck disable=SC1090
    . "$SNAPSHOT_FILE"
    [ -n "$ORIG_SWAPPINESS" ] && safe_write /proc/sys/vm/swappiness "$ORIG_SWAPPINESS"
    [ -n "$ORIG_WATERMARK" ] && safe_write /proc/sys/vm/watermark_scale_factor "$ORIG_WATERMARK"
    [ -n "$ORIG_PAGE_CLUSTER" ] && safe_write /proc/sys/vm/page-cluster "$ORIG_PAGE_CLUSTER"
    [ -n "$ORIG_VFS_CACHE" ] && safe_write /proc/sys/vm/vfs_cache_pressure "$ORIG_VFS_CACHE"

    [ -n "$ORIG_BG_UCLAMP_MAX" ] && safe_write /dev/cpuctl/background/cpu.uclamp.max "$ORIG_BG_UCLAMP_MAX"
    [ -n "$ORIG_SBG_UCLAMP_MAX" ] && safe_write /dev/cpuctl/system-background/cpu.uclamp.max "$ORIG_SBG_UCLAMP_MAX"
    [ -n "$ORIG_BG_SHARES" ] && safe_write /dev/cpuctl/background/cpu.shares "$ORIG_BG_SHARES"
    [ -n "$ORIG_SBG_SHARES" ] && safe_write /dev/cpuctl/system-background/cpu.shares "$ORIG_SBG_SHARES"
    [ -n "$ORIG_BG_CPUS" ] && safe_write /dev/cpuset/background/cpus "$ORIG_BG_CPUS"
    [ -n "$ORIG_SBG_CPUS" ] && safe_write /dev/cpuset/system-background/cpus "$ORIG_SBG_CPUS"

    if [ "$ORIG_DOZE_CONST" = "null" ] || [ -z "$ORIG_DOZE_CONST" ]; then
      settings delete global device_idle_constants >/dev/null 2>&1
    else
      settings put global device_idle_constants "$ORIG_DOZE_CONST" >/dev/null 2>&1
    fi

    if [ "$ORIG_WIFI_SCAN" = "null" ] || [ -z "$ORIG_WIFI_SCAN" ]; then
      settings delete global wifi_scan_always_enabled >/dev/null 2>&1
    else
      settings put global wifi_scan_always_enabled "$ORIG_WIFI_SCAN" >/dev/null 2>&1
    fi

    if [ "$ORIG_WIFI_PS" = "on" ] || [ "$ORIG_WIFI_PS" = "off" ]; then
      iw dev wlan0 set power_save "$ORIG_WIFI_PS" >/dev/null 2>&1
    fi

    rm -f "$SNAPSHOT_FILE" 2>/dev/null
    log_msg "INFO" "Snapshot restored and removed."
  else
    log_msg "WARN" "No snapshot file found; runtime rules and freezes still cleared."
  fi

  rm -f "$PID_FILE" 2>/dev/null
  log_msg "INFO" "Full rollback completed."
}

# CLI dispatcher when invoked directly
case "$1" in
  boot_guard_enter) boot_guard_enter; exit $? ;;
  boot_guard_mark_stable) boot_guard_mark_stable ;;
  take_snapshot) take_snapshot ;;
  rollback) rollback_all "${2:-cli}" ;;
  clear_mcast) clear_multicast_rules ;;
  unfreeze) unfreeze_all_tracked; unfreeze_whitelist_safety ;;
  *)
    if [ "${0##*/}" = "watchdog.sh" ]; then
      echo "Usage: $0 {boot_guard_enter|boot_guard_mark_stable|take_snapshot|rollback|clear_mcast|unfreeze}"
    fi
    ;;
esac
