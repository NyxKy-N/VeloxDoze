#!/system/bin/sh
# ==============================================================================
# VeloxDoze Status & Diagnostics Report
# ==============================================================================
MODDIR="${0%/*}"
[ "$MODDIR" = "$0" ] && MODDIR="$(pwd)"

PID_FILE="$MODDIR/state/daemon.pid"
SNAPSHOT_FILE="$MODDIR/state/snapshot.env"
BOOT_COUNT_FILE="$MODDIR/state/boot_count"
FROZEN_LIST="$MODDIR/state/frozen_uids.list"
LOG_FILE="$MODDIR/logs/velox_doze.log"

echo "================ VeloxDoze Status ================"
if [ -f "$PID_FILE" ]; then
  pid=$(cat "$PID_FILE" 2>/dev/null)
  if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
    echo "Daemon      : RUNNING (PID=$pid)"
  else
    echo "Daemon      : STOPPED (stale PID file)"
  fi
else
  echo "Daemon      : STOPPED"
fi

echo "Disabled    : $([ -f "$MODDIR/disable" ] && echo YES || echo NO)"
echo "Boot Count  : $(cat "$BOOT_COUNT_FILE" 2>/dev/null || echo 0)"
echo "Snapshot    : $([ -f "$SNAPSHOT_FILE" ] && echo PRESENT || echo NONE)"

echo "--- VM & ZRAM ---"
echo "swappiness            = $(cat /proc/sys/vm/swappiness 2>/dev/null)"
echo "watermark_scale_factor= $(cat /proc/sys/vm/watermark_scale_factor 2>/dev/null)"
echo "page-cluster          = $(cat /proc/sys/vm/page-cluster 2>/dev/null)"
echo "vfs_cache_pressure    = $(cat /proc/sys/vm/vfs_cache_pressure 2>/dev/null)"
awk '/zram0/ {printf "zram0                 = %dMB used / %dMB total\n", $4/1024, $3/1024}' /proc/swaps 2>/dev/null

echo "--- Cgroup & Scheduling (Scene-Safe) ---"
echo "top-app uclamp        = min:$(cat /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null) max:$(cat /dev/cpuctl/top-app/cpu.uclamp.max 2>/dev/null)"
echo "background uclamp     = max:$(cat /dev/cpuctl/background/cpu.uclamp.max 2>/dev/null) cpus:$(cat /dev/cpuset/background/cpus 2>/dev/null)"
echo "sys-background uclamp = max:$(cat /dev/cpuctl/system-background/cpu.uclamp.max 2>/dev/null) cpus:$(cat /dev/cpuset/system-background/cpus 2>/dev/null)"

echo "--- Doze, Network & Freezer ---"
dumpsys deviceidle 2>/dev/null | grep -E "mState=|mScreenOn=|mForceIdle=" | head -n 4
mcast_state="INACTIVE"
iptables -L VELOX_DOZE_MCAST -n >/dev/null 2>&1 && mcast_state="ACTIVE"
echo "Multicast Filter      = $mcast_state"
frozen_cnt=0
[ -f "$FROZEN_LIST" ] && frozen_cnt=$(wc -l < "$FROZEN_LIST" 2>/dev/null | tr -dc '0-9')
echo "VeloxDoze Frozen UIDs = ${frozen_cnt:-0}"

if [ -f "$LOG_FILE" ]; then
  echo "--- Recent Logs (last 8 lines) ---"
  tail -n 8 "$LOG_FILE" 2>/dev/null
fi
echo "=================================================="
