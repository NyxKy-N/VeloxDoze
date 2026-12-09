#!/system/bin/sh
# ==============================================================================
# VeloxDoze KernelSU / Magisk Boot Service Entry (late_start service mode)
# ==============================================================================
MODDIR="${0%/*}"
export VELOX_MODDIR="$MODDIR"

# Safety Layer 1 & 2: Bootloop Guard + Safe Mode + Volume-Down Emergency Fuse
sh "$MODDIR/bin/watchdog.sh" boot_guard_enter
if [ $? -ne 0 ]; then
  exit 0
fi

# Launch power state-machine daemon in background
nohup sh "$MODDIR/bin/power_daemon.sh" >/dev/null 2>&1 &

# Wait for sys.boot_completed=1 + 90s stability window, then reset boot_count=0
sh "$MODDIR/bin/watchdog.sh" boot_guard_mark_stable &
