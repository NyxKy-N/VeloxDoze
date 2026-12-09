#!/system/bin/sh
# ==============================================================================
# VeloxDoze Uninstall & Complete Rollback Script
# ==============================================================================
MODDIR="${0%/*}"
export VELOX_MODDIR="$MODDIR"

# Stop daemon and restore all snapshotted parameters, cgroups & firewall rules
[ -f "$MODDIR/stop.sh" ] && sh "$MODDIR/stop.sh" >/dev/null 2>&1
[ -f "$MODDIR/bin/watchdog.sh" ] && sh "$MODDIR/bin/watchdog.sh" rollback "uninstall" >/dev/null 2>&1

rm -rf "$MODDIR/state" "$MODDIR/logs" 2>/dev/null
