#!/system/bin/sh
# VeloxDoze KernelSU/Magisk installation script
SKIPUNZIP=0

ui_print "****************************************"
ui_print "  VeloxDoze (velox_doze) v1.0.0"
ui_print "  Qualcomm WALT Power & Fluidity Engine"
ui_print "****************************************"

ui_print "- Checking environment..."
if [ -n "$KSU" ]; then
  ui_print "- KernelSU detected (KSU_VER=$KSU_VER)"
elif [ -n "$MAGISK_VER" ]; then
  ui_print "- Magisk detected (MAGISK_VER=$MAGISK_VER)"
else
  ui_print "- Standalone / Temporary Root mode"
fi

# Verify no systemless overlay is used
ui_print "- Runtime-only mode: no /system files modified."

# Set executable permissions
ui_print "- Setting script permissions..."
set_perm_recursive "$MODPATH" 0 0 0755 0644
for f in \
  "$MODPATH/service.sh" \
  "$MODPATH/action.sh" \
  "$MODPATH/start.sh" \
  "$MODPATH/stop.sh" \
  "$MODPATH/status.sh" \
  "$MODPATH/uninstall.sh" \
  "$MODPATH/bin/watchdog.sh" \
  "$MODPATH/bin/power_daemon.sh" \
  "$MODPATH/bin/ui_api.sh"
do
  [ -f "$f" ] && set_perm "$f" 0 0 0755
done

# Preserve existing user configs if upgrading
for cfg in whitelist.conf settings.conf; do
  OLD_CFG="/data/adb/modules/velox_doze/config/$cfg"
  if [ -f "$OLD_CFG" ] && [ "$OLD_CFG" != "$MODPATH/config/$cfg" ]; then
    ui_print "- Preserving existing user $cfg..."
    cp -f "$OLD_CFG" "$MODPATH/config/$cfg"
  fi
done

mkdir -p "$MODPATH/state" "$MODPATH/logs"
chmod 0755 "$MODPATH/state" "$MODPATH/logs"

ui_print "- Installation complete! Supports no-reboot start via start.sh."
