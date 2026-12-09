#!/system/bin/sh
# ==============================================================================
# VeloxDoze No-Reboot Start / Temporary-Root Recovery Script
# ==============================================================================
MODDIR="${0%/*}"
[ "$MODDIR" = "$0" ] && MODDIR="$(pwd)"
export VELOX_MODDIR="$MODDIR"

if [ "$(id -u)" != "0" ]; then
  echo "[VeloxDoze] ERROR: Root privileges required. Run via 'su -c sh $0'."
  exit 1
fi

PID_FILE="$MODDIR/state/daemon.pid"
if [ -f "$PID_FILE" ]; then
  pid=$(cat "$PID_FILE" 2>/dev/null)
  if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
    echo "[VeloxDoze] Already running (PID=$pid)."
    exit 0
  fi
fi

# Skip interactive volume-down wait on manual CLI start, but still check disable/safe mode
export VELOX_SKIP_VOL_CHECK=1
if [ -f "$MODDIR/disable" ]; then
  echo "[VeloxDoze] Module is disabled ($MODDIR/disable exists)."
  echo "  Remove $MODDIR/disable first if you want to re-enable it."
  exit 1
fi

# Reset boot_count on explicit manual start after system is already booted
if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
  mkdir -p "$MODDIR/state" "$MODDIR/logs" 2>/dev/null
  printf '0\n' > "$MODDIR/state/boot_count" 2>/dev/null
fi

nohup sh "$MODDIR/bin/power_daemon.sh" >/dev/null 2>&1 &
sleep 1

if [ -f "$PID_FILE" ]; then
  new_pid=$(cat "$PID_FILE" 2>/dev/null)
  if [ -n "$new_pid" ] && [ -d "/proc/$new_pid" ]; then
    echo "[VeloxDoze] Started successfully (PID=$new_pid). No reboot required."
    exit 0
  fi
fi

echo "[VeloxDoze] WARN: Daemon did not confirm PID yet; check $MODDIR/logs/velox_doze.log"
exit 1
