#!/system/bin/sh
# ==============================================================================
# VeloxDoze Instant Stop & Full Rollback Script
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
    kill -TERM "$pid" 2>/dev/null
    # Wait up to 3 seconds for graceful trap rollback
    i=0
    while [ "$i" -lt 6 ] && [ -d "/proc/$pid" ]; do
      sleep 0.5
      i=$((i + 1))
    done
    [ -d "/proc/$pid" ] && kill -KILL "$pid" 2>/dev/null
  fi
fi

# Always ensure full rollback even if daemon was killed or not running
sh "$MODDIR/bin/watchdog.sh" rollback "stop_sh"
echo "[VeloxDoze] Stopped and rolled back all kernel/cgroup/network/Doze settings."
