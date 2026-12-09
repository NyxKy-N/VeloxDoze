#!/system/bin/sh
# ==============================================================================
# VeloxDoze WebUI Safe Backend API v1.1.0 (Instant Hot-Apply & Session Delta)
# ==============================================================================
MODDIR="${VELOX_MODDIR:-$(cd "$(dirname "$0")/.." && pwd)}"
export VELOX_MODDIR="$MODDIR"

SETTINGS_FILE="$MODDIR/config/settings.conf"
WHITELIST_FILE="$MODDIR/config/whitelist.conf"
PID_FILE="$MODDIR/state/daemon.pid"
BOOT_COUNT_FILE="$MODDIR/state/boot_count"
SNAPSHOT_FILE="$MODDIR/state/snapshot.env"
FROZEN_LIST="$MODDIR/state/frozen_uids.list"
LAST_SESSION_FILE="$MODDIR/state/last_session.env"
LOG_FILE="$MODDIR/logs/velox_doze.log"
CRASH_LOG="$MODDIR/logs/bootloop_guard.log"

clamp_int() {
  val="$1"; min="$2"; max="$3"; def="$4"
  clean=$(printf '%s' "$val" | tr -dc '0-9')
  [ -n "$clean" ] || clean="$def"
  [ "$clean" -lt "$min" ] && clean="$min"
  [ "$clean" -gt "$max" ] && clean="$max"
  printf '%s' "$clean"
}

clamp_bool() {
  case "$1" in
    0) printf '0' ;;
    *) printf '1' ;;
  esac
}

safe_write_fast() {
  [ -w "$1" ] && printf '%s' "$2" > "$1" 2>/dev/null
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/\r//g' | awk '{printf "%s%s", (NR>1?"\\n":""), $0}'
}

read_settings() {
  SWAPPINESS=60
  WATERMARK_SCALE_FACTOR=20
  VFS_CACHE_PRESSURE=80
  BG_UCLAMP_ON=35
  SBG_UCLAMP_ON=45
  BG_UCLAMP_OFF=20
  SBG_UCLAMP_OFF=30
  SCREEN_OFF_DELAY=20
  ENABLE_FREEZER=1
  ENABLE_MCAST_FILTER=1
  ENABLE_DEEP_DOZE=1
  ENABLE_WIFI_PS=1

  if [ -r "$SETTINGS_FILE" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        SWAPPINESS) SWAPPINESS="$v" ;;
        WATERMARK_SCALE_FACTOR) WATERMARK_SCALE_FACTOR="$v" ;;
        VFS_CACHE_PRESSURE) VFS_CACHE_PRESSURE="$v" ;;
        BG_UCLAMP_ON) BG_UCLAMP_ON="$v" ;;
        SBG_UCLAMP_ON) SBG_UCLAMP_ON="$v" ;;
        BG_UCLAMP_OFF) BG_UCLAMP_OFF="$v" ;;
        SBG_UCLAMP_OFF) SBG_UCLAMP_OFF="$v" ;;
        SCREEN_OFF_DELAY) SCREEN_OFF_DELAY="$v" ;;
        ENABLE_FREEZER) ENABLE_FREEZER="$v" ;;
        ENABLE_MCAST_FILTER) ENABLE_MCAST_FILTER="$v" ;;
        ENABLE_DEEP_DOZE) ENABLE_DEEP_DOZE="$v" ;;
        ENABLE_WIFI_PS) ENABLE_WIFI_PS="$v" ;;
      esac
    done < "$SETTINGS_FILE"
  fi

  SWAPPINESS=$(clamp_int "$SWAPPINESS" 20 90 60)
  WATERMARK_SCALE_FACTOR=$(clamp_int "$WATERMARK_SCALE_FACTOR" 10 50 20)
  VFS_CACHE_PRESSURE=$(clamp_int "$VFS_CACHE_PRESSURE" 50 120 80)
  BG_UCLAMP_ON=$(clamp_int "$BG_UCLAMP_ON" 20 60 35)
  SBG_UCLAMP_ON=$(clamp_int "$SBG_UCLAMP_ON" 25 70 45)
  BG_UCLAMP_OFF=$(clamp_int "$BG_UCLAMP_OFF" 10 40 20)
  SBG_UCLAMP_OFF=$(clamp_int "$SBG_UCLAMP_OFF" 15 50 30)
  SCREEN_OFF_DELAY=$(clamp_int "$SCREEN_OFF_DELAY" 10 120 20)
  ENABLE_FREEZER=$(clamp_bool "$ENABLE_FREEZER")
  ENABLE_MCAST_FILTER=$(clamp_bool "$ENABLE_MCAST_FILTER")
  ENABLE_DEEP_DOZE=$(clamp_bool "$ENABLE_DEEP_DOZE")
  ENABLE_WIFI_PS=$(clamp_bool "$ENABLE_WIFI_PS")
}

write_settings_file() {
  mkdir -p "$MODDIR/config" 2>/dev/null
  cat <<EOF > "$SETTINGS_FILE"
# VeloxDoze Safe Runtime Configuration (Managed by WebUI / Clamped)
SWAPPINESS=$SWAPPINESS
WATERMARK_SCALE_FACTOR=$WATERMARK_SCALE_FACTOR
VFS_CACHE_PRESSURE=$VFS_CACHE_PRESSURE
BG_UCLAMP_ON=$BG_UCLAMP_ON
SBG_UCLAMP_ON=$SBG_UCLAMP_ON
BG_UCLAMP_OFF=$BG_UCLAMP_OFF
SBG_UCLAMP_OFF=$SBG_UCLAMP_OFF
SCREEN_OFF_DELAY=$SCREEN_OFF_DELAY
ENABLE_FREEZER=$ENABLE_FREEZER
ENABLE_MCAST_FILTER=$ENABLE_MCAST_FILTER
ENABLE_DEEP_DOZE=$ENABLE_DEEP_DOZE
ENABLE_WIFI_PS=$ENABLE_WIFI_PS
EOF
}

apply_live_if_running() {
  if [ -f "$PID_FILE" ]; then
    pid=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
      # Instant 0.2s hot-apply for screen-on interactive parameters
      safe_write_fast /proc/sys/vm/swappiness "$SWAPPINESS"
      safe_write_fast /proc/sys/vm/watermark_scale_factor "$WATERMARK_SCALE_FACTOR"
      safe_write_fast /proc/sys/vm/vfs_cache_pressure "$VFS_CACHE_PRESSURE"
      safe_write_fast /dev/cpuctl/background/cpu.uclamp.max "$BG_UCLAMP_ON"
      safe_write_fast /dev/cpuctl/system-background/cpu.uclamp.max "$SBG_UCLAMP_ON"
      kill -USR1 "$pid" 2>/dev/null
      return 0
    fi
  fi
  return 1
}

cmd_status_json() {
  read_settings

  mod_ver=$(awk -F= '/^version=/{print $2; exit}' "$MODDIR/module.prop" 2>/dev/null | tr -d '\r\n')
  [ -n "$mod_ver" ] || mod_ver="v1.1.0"

  daemon_running="false"
  daemon_pid=0
  if [ -f "$PID_FILE" ]; then
    p=$(cat "$PID_FILE" 2>/dev/null | tr -dc '0-9')
    if [ -n "$p" ] && [ -d "/proc/$p" ]; then
      daemon_running="true"
      daemon_pid="$p"
    fi
  fi

  disabled="false"
  [ -f "$MODDIR/disable" ] && disabled="true"

  snapshot="false"
  [ -f "$SNAPSHOT_FILE" ] && snapshot="true"

  boot_count=$(cat "$BOOT_COUNT_FILE" 2>/dev/null | tr -dc '0-9')
  [ -n "$boot_count" ] || boot_count=0

  cur_swap=$(cat /proc/sys/vm/swappiness 2>/dev/null | tr -dc '0-9')
  cur_wm=$(cat /proc/sys/vm/watermark_scale_factor 2>/dev/null | tr -dc '0-9')
  cur_pc=$(cat /proc/sys/vm/page-cluster 2>/dev/null | tr -dc '0-9')
  cur_vfs=$(cat /proc/sys/vm/vfs_cache_pressure 2>/dev/null | tr -dc '0-9')

  zram_used_mb=0
  zram_total_mb=0
  if [ -r /proc/swaps ]; then
    zline=$(awk '/zram0/ {printf "%d %d", $4/1024, $3/1024; exit}' /proc/swaps 2>/dev/null)
    if [ -n "$zline" ]; then
      zram_used_mb=$(printf '%s' "$zline" | awk '{print $1}')
      zram_total_mb=$(printf '%s' "$zline" | awk '{print $2}')
    fi
  fi

  top_min=$(cat /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null | tr -d '\r\n')
  top_max=$(cat /dev/cpuctl/top-app/cpu.uclamp.max 2>/dev/null | tr -d '\r\n')
  bg_max=$(cat /dev/cpuctl/background/cpu.uclamp.max 2>/dev/null | tr -d '\r\n')
  sbg_max=$(cat /dev/cpuctl/system-background/cpu.uclamp.max 2>/dev/null | tr -d '\r\n')
  bg_cpus=$(cat /dev/cpuset/background/cpus 2>/dev/null | tr -d '\r\n')
  gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null | tr -d '\r\n')

  doze_state=$(dumpsys deviceidle 2>/dev/null | awk -F'mState=' '/mState=/{split($2,a," "); print a[1]; exit}')
  [ -n "$doze_state" ] || doze_state="UNKNOWN"

  mcast_active="false"
  iptables -L VELOX_DOZE_MCAST -n >/dev/null 2>&1 && mcast_active="true"

  frozen_cnt=0
  [ -f "$FROZEN_LIST" ] && frozen_cnt=$(wc -l < "$FROZEN_LIST" 2>/dev/null | tr -dc '0-9')
  [ -n "$frozen_cnt" ] || frozen_cnt=0

  kswapd_ticks=0
  kpid=$(ps -A 2>/dev/null | awk '/\[kswapd0\]/{print $2; exit}')
  [ -n "$kpid" ] && kswapd_ticks=$(awk '{print ($14+$15)}' "/proc/$kpid/stat" 2>/dev/null | tr -dc '0-9')
  [ -n "$kswapd_ticks" ] || kswapd_ticks=0

  ipa_ec=0; qcom_rx_ec=0; alarm_ec=0; reclaim_ec=0
  for w in /sys/class/wakeup/wakeup*; do
    [ -d "$w" ] || continue
    n=$(cat "$w/name" 2>/dev/null)
    case "$n" in
      IPA_WS) ipa_ec=$(cat "$w/event_count" 2>/dev/null | tr -dc '0-9') ;;
      qcom_rx_wakelock) qcom_rx_ec=$(cat "$w/event_count" 2>/dev/null | tr -dc '0-9') ;;
      alarmtimer.2.auto) alarm_ec=$(cat "$w/event_count" 2>/dev/null | tr -dc '0-9') ;;
      reclaim_wakeup_source) reclaim_ec=$(cat "$w/event_count" 2>/dev/null | tr -dc '0-9') ;;
    esac
  done

  # Read last screen-off session delta report if present
  has_session="false"
  LAST_END_TIME=""
  LAST_DURATION_SEC=0
  LAST_BAT_DROP=0
  LAST_KSWAPD_DELTA=0
  LAST_IPA_DELTA=0
  LAST_RX_DELTA=0
  LAST_ALARM_DELTA=0
  LAST_MCAST_DROPPED=0
  if [ -r "$LAST_SESSION_FILE" ]; then
    # shellcheck disable=SC1090
    . "$LAST_SESSION_FILE"
    has_session="true"
  fi

  logs_raw=""
  [ -f "$LOG_FILE" ] && logs_raw=$(tail -n 30 "$LOG_FILE" 2>/dev/null)
  logs_json=$(json_escape "$logs_raw")

  crash_raw=""
  [ -f "$CRASH_LOG" ] && crash_raw=$(tail -n 15 "$CRASH_LOG" 2>/dev/null)
  crash_json=$(json_escape "$crash_raw")

  printf '{'
  printf '"version":"%s",' "$(json_escape "$mod_ver")"
  printf '"daemon":{"running":%s,"pid":%s,"disabled":%s,"bootCount":%s,"snapshot":%s},' \
    "$daemon_running" "$daemon_pid" "$disabled" "$boot_count" "$snapshot"
  printf '"live":{'
  printf '"swappiness":%s,"watermark":%s,"pageCluster":%s,"vfsCache":%s,' \
    "${cur_swap:-0}" "${cur_wm:-0}" "${cur_pc:-0}" "${cur_vfs:-0}"
  printf '"zramUsedMb":%s,"zramTotalMb":%s,' "${zram_used_mb:-0}" "${zram_total_mb:-0}"
  printf '"topAppUclamp":"%s / %s","bgUclamp":"%s","sbgUclamp":"%s","bgCpus":"%s","governor":"%s",' \
    "${top_min:-0}" "${top_max:-max}" "${bg_max:-max}" "${sbg_max:-max}" "${bg_cpus:-0-3}" "${gov:-walt}"
  printf '"dozeState":"%s","mcastActive":%s,"frozenCount":%s,"kswapdTicks":%s,' \
    "$doze_state" "$mcast_active" "$frozen_cnt" "$kswapd_ticks"
  printf '"wakeups":{"ipa":%s,"qcomRx":%s,"alarm":%s,"reclaim":%s}' \
    "${ipa_ec:-0}" "${qcom_rx_ec:-0}" "${alarm_ec:-0}" "${reclaim_ec:-0}"
  printf '},'
  printf '"lastSession":{"available":%s,"endTime":"%s","durationSec":%s,"batDrop":%s,"kswapdDelta":%s,"ipaDelta":%s,"rxDelta":%s,"alarmDelta":%s,"mcastDropped":%s},' \
    "$has_session" "$(json_escape "$LAST_END_TIME")" "${LAST_DURATION_SEC:-0}" "${LAST_BAT_DROP:-0}" \
    "${LAST_KSWAPD_DELTA:-0}" "${LAST_IPA_DELTA:-0}" "${LAST_RX_DELTA:-0}" "${LAST_ALARM_DELTA:-0}" "${LAST_MCAST_DROPPED:-0}"
  printf '"config":{'
  printf '"SWAPPINESS":%s,"WATERMARK_SCALE_FACTOR":%s,"VFS_CACHE_PRESSURE":%s,' \
    "$SWAPPINESS" "$WATERMARK_SCALE_FACTOR" "$VFS_CACHE_PRESSURE"
  printf '"BG_UCLAMP_ON":%s,"SBG_UCLAMP_ON":%s,"BG_UCLAMP_OFF":%s,"SBG_UCLAMP_OFF":%s,' \
    "$BG_UCLAMP_ON" "$SBG_UCLAMP_ON" "$BG_UCLAMP_OFF" "$SBG_UCLAMP_OFF"
  printf '"SCREEN_OFF_DELAY":%s,"ENABLE_FREEZER":%s,"ENABLE_MCAST_FILTER":%s,"ENABLE_DEEP_DOZE":%s,"ENABLE_WIFI_PS":%s' \
    "$SCREEN_OFF_DELAY" "$ENABLE_FREEZER" "$ENABLE_MCAST_FILTER" "$ENABLE_DEEP_DOZE" "$ENABLE_WIFI_PS"
  printf '},'
  printf '"logs":"%s","crashLogs":"%s"' "$logs_json" "$crash_json"
  printf '}\n'
}

cmd_save_config() {
  read_settings
  shift
  for pair in "$@"; do
    k="${pair%%=*}"
    v="${pair#*=}"
    case "$k" in
      SWAPPINESS) SWAPPINESS=$(clamp_int "$v" 20 90 60) ;;
      WATERMARK_SCALE_FACTOR) WATERMARK_SCALE_FACTOR=$(clamp_int "$v" 10 50 20) ;;
      VFS_CACHE_PRESSURE) VFS_CACHE_PRESSURE=$(clamp_int "$v" 50 120 80) ;;
      BG_UCLAMP_ON) BG_UCLAMP_ON=$(clamp_int "$v" 20 60 35) ;;
      SBG_UCLAMP_ON) SBG_UCLAMP_ON=$(clamp_int "$v" 25 70 45) ;;
      BG_UCLAMP_OFF) BG_UCLAMP_OFF=$(clamp_int "$v" 10 40 20) ;;
      SBG_UCLAMP_OFF) SBG_UCLAMP_OFF=$(clamp_int "$v" 15 50 30) ;;
      SCREEN_OFF_DELAY) SCREEN_OFF_DELAY=$(clamp_int "$v" 10 120 20) ;;
      ENABLE_FREEZER) ENABLE_FREEZER=$(clamp_bool "$v") ;;
      ENABLE_MCAST_FILTER) ENABLE_MCAST_FILTER=$(clamp_bool "$v") ;;
      ENABLE_DEEP_DOZE) ENABLE_DEEP_DOZE=$(clamp_bool "$v") ;;
      ENABLE_WIFI_PS) ENABLE_WIFI_PS=$(clamp_bool "$v") ;;
    esac
  done
  write_settings_file
  reloaded="false"
  apply_live_if_running && reloaded="true"
  printf '{"ok":true,"reloaded":%s}\n' "$reloaded"
}

cmd_reset_defaults() {
  SWAPPINESS=60
  WATERMARK_SCALE_FACTOR=20
  VFS_CACHE_PRESSURE=80
  BG_UCLAMP_ON=35
  SBG_UCLAMP_ON=45
  BG_UCLAMP_OFF=20
  SBG_UCLAMP_OFF=30
  SCREEN_OFF_DELAY=20
  ENABLE_FREEZER=1
  ENABLE_MCAST_FILTER=1
  ENABLE_DEEP_DOZE=1
  ENABLE_WIFI_PS=1
  write_settings_file
  reloaded="false"
  apply_live_if_running && reloaded="true"
  printf '{"ok":true,"reloaded":%s}\n' "$reloaded"
}

cmd_whitelist_get() {
  printf '{"packages":['
  first=1
  if [ -r "$WHITELIST_FILE" ]; then
    grep -vE '^\s*(#|$)' "$WHITELIST_FILE" 2>/dev/null | sort -u | while IFS= read -r pkg; do
      [ -n "$pkg" ] || continue
      if [ "$first" -eq 1 ]; then
        first=0
      else
        printf ','
      fi
      printf '"%s"' "$(json_escape "$pkg")"
    done
  fi
  printf ']}\n'
}

cmd_whitelist_add() {
  pkg=$(printf '%s' "$2" | tr -cd 'a-zA-Z0-9._-')
  if [ -z "$pkg" ]; then
    printf '{"ok":false,"error":"invalid_package"}\n'
    exit 1
  fi
  mkdir -p "$MODDIR/config" 2>/dev/null
  touch "$WHITELIST_FILE" 2>/dev/null
  if ! grep -qx "$pkg" "$WHITELIST_FILE" 2>/dev/null; then
    printf '%s\n' "$pkg" >> "$WHITELIST_FILE" 2>/dev/null
  fi
  printf '{"ok":true,"package":"%s"}\n' "$pkg"
}

cmd_whitelist_remove() {
  pkg=$(printf '%s' "$2" | tr -cd 'a-zA-Z0-9._-')
  if [ -z "$pkg" ] || [ ! -f "$WHITELIST_FILE" ]; then
    printf '{"ok":false,"error":"not_found"}\n'
    exit 1
  fi
  tmp="$WHITELIST_FILE.tmp"
  grep -vx "$pkg" "$WHITELIST_FILE" > "$tmp" 2>/dev/null && mv -f "$tmp" "$WHITELIST_FILE" 2>/dev/null
  printf '{"ok":true,"package":"%s"}\n' "$pkg"
}

cmd_list_user_apps() {
  printf '{"apps":['
  first=1
  pm list packages -3 2>/dev/null | sed 's/^package://' | sort | while IFS= read -r pkg; do
    [ -n "$pkg" ] || continue
    if [ "$first" -eq 1 ]; then
      first=0
    else
      printf ','
    fi
    printf '"%s"' "$(json_escape "$pkg")"
  done
  printf ']}\n'
}

case "$1" in
  status) cmd_status_json ;;
  save_config) cmd_save_config "$@" ;;
  reset_defaults) cmd_reset_defaults ;;
  whitelist_get) cmd_whitelist_get ;;
  whitelist_add) cmd_whitelist_add "$@" ;;
  whitelist_remove) cmd_whitelist_remove "$@" ;;
  list_user_apps) cmd_list_user_apps ;;
  start)
    rm -f "$MODDIR/disable" 2>/dev/null
    out=$(sh "$MODDIR/start.sh" 2>&1)
    printf '{"ok":true,"output":"%s"}\n' "$(json_escape "$out")"
    ;;
  stop)
    out=$(sh "$MODDIR/stop.sh" 2>&1)
    printf '{"ok":true,"output":"%s"}\n' "$(json_escape "$out")"
    ;;
  clear_disable)
    rm -f "$MODDIR/disable" "$BOOT_COUNT_FILE" 2>/dev/null
    printf '{"ok":true}\n'
    ;;
  *)
    printf '{"ok":false,"error":"unknown_action"}\n'
    exit 1
    ;;
esac
