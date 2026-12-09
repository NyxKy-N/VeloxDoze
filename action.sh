#!/system/bin/sh
# ==============================================================================
# VeloxDoze KernelSU Manager One-Tap Action Toggle
# ==============================================================================
MODDIR="${0%/*}"
PID_FILE="$MODDIR/state/daemon.pid"

is_running=0
if [ -f "$PID_FILE" ]; then
  pid=$(cat "$PID_FILE" 2>/dev/null)
  [ -n "$pid" ] && [ -d "/proc/$pid" ] && is_running=1
fi

if [ "$is_running" -eq 1 ]; then
  echo "[VeloxDoze] Currently RUNNING (PID=$pid) -> Stopping and rolling back..."
  sh "$MODDIR/stop.sh"
else
  echo "[VeloxDoze] Currently STOPPED -> Starting without reboot..."
  # Remove disable flag if user explicitly taps Action to re-enable
  rm -f "$MODDIR/disable" 2>/dev/null
  sh "$MODDIR/start.sh"
fi

echo ""
sh "$MODDIR/status.sh"
