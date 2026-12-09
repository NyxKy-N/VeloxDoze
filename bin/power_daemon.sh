#!/system/bin/sh
# ==============================================================================
# VeloxDoze Power & Fluidity State Machine Daemon (v1.2.0 - Event Driven)
# ==============================================================================
# NOTE: Intentionally NO `set -e` so transient errors never leave broken state.

MODDIR="${VELOX_MODDIR:-$(cd "$(dirname "$0")/.." && pwd)}"
export VELOX_MODDIR="$MODDIR"

# Source watchdog helpers (logging, safe_write, snapshot, rollback)
# shellcheck disable=SC1091
. "$MODDIR/bin/watchdog.sh"

SETTINGS_FILE="$MODDIR/config/settings.conf"
SESSION_START_FILE="$STATE_DIR/session_start.env"
LAST_SESSION_FILE="$STATE_DIR/last_session.env"
HISTORY_FILE="$STATE_DIR/history.jsonl"
WAKEUP_CACHE_FILE="$STATE_DIR/wakeup_paths.env"
KSWAPD_PID_CACHE="$STATE_DIR/kswapd.pid"

# Safe defaults (overridden & double-clamped by load_safe_settings)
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

# High-speed download exemption threshold (150 KB/s)
DL_EXEMPT_BPS=153600

# Hardcoded System Protection List (NEVER frozen, NEVER restricted)
PROTECTED_PKGS="
android
com.android.systemui
com.android.phone
com.android.mms
com.android.incallui
com.android.dialer
com.android.providers.telephony
com.android.server.telecom
org.codeaurora.ims
com.qualcomm.qti.ims
com.android.bluetooth
com.android.nfc
com.android.settings
com.android.shell
com.miui.home
com.android.launcher
com.android.launcher3
com.google.android.apps.nexuslauncher
com.miui.securitycenter
com.xiaomi.xmsf
com.google.android.gms
com.google.android.gsf
com.rifsxd.ksunext
me.weishu.kernelsu
com.omarea.vtools
com.topjohnwu.magisk
"

STATE_CURRENT="UNKNOWN"
SCREEN_OFF_SINCE=0
DOZE_ENGAGED=0
STOP_REQUESTED=0
RELOAD_REQUESTED=0
BG_CPUSET_CORES="0-3"
BACKLIGHT_NODE=""
WAIT_CHILD_PID=""

# ------------------------------------------------------------------------------
# Hardware Node Discovery & Caching (Zero Repeated Directory Scans)
# ------------------------------------------------------------------------------
detect_backlight_node() {
  for cand in \
    /sys/class/backlight/panel0-backlight/brightness \
    /sys/class/backlight/backlight/brightness \
    /sys/class/leds/lcd-backlight/brightness
  do
    if [ -r "$cand" ]; then
      BACKLIGHT_NODE="$cand"
      return 0
    fi
  done
  for cand in /sys/class/backlight/*/brightness; do
    if [ -r "$cand" ]; then
      BACKLIGHT_NODE="$cand"
      return 0
    fi
  done
  BACKLIGHT_NODE=""
}

build_wakeup_cache() {
  w_ipa=""; w_rx=""; w_alm=""; w_rec=""
  for w in /sys/class/wakeup/wakeup*; do
    [ -d "$w" ] || continue
    n=$(cat "$w/name" 2>/dev/null)
    case "$n" in
      IPA_WS) w_ipa="$w/event_count" ;;
      qcom_rx_wakelock) w_rx="$w/event_count" ;;
      alarmtimer.2.auto) w_alm="$w/event_count" ;;
      reclaim_wakeup_source) w_rec="$w/event_count" ;;
    esac
  done
  cat <<EOF > "$WAKEUP_CACHE_FILE"
W_IPA='${w_ipa}'
W_RX='${w_rx}'
W_ALARM='${w_alm}'
W_RECLAIM='${w_rec}'
EOF
}

detect_bg_cpuset() {
  rel=$(safe_read /sys/devices/system/cpu/cpufreq/policy0/related_cpus)
  if [ -n "$rel" ]; then
    first=$(printf '%s' "$rel" | awk '{print $1}')
    cnt=$(printf '%s' "$rel" | awk '{print NF}')
    if [ "$cnt" -gt 4 ]; then
      last=$(printf '%s' "$rel" | awk '{print $4}')
    else
      last=$(printf '%s' "$rel" | awk '{print $NF}')
    fi
    case "$first" in ''|*[!0-9]*) first=0 ;; esac
    case "$last" in ''|*[!0-9]*) last=3 ;; esac
    if [ "$first" -le "$last" ]; then
      BG_CPUSET_CORES="${first}-${last}"
      return 0
    fi
  fi
  BG_CPUSET_CORES="0-3"
}

# ------------------------------------------------------------------------------
# Safe Integer Clamping (Double-layer Anti-Brick Guard)
# ------------------------------------------------------------------------------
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

load_safe_settings() {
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
  if [ -n "$VELOX_SCREEN_OFF_DELAY" ]; then
    SCREEN_OFF_DELAY=$(clamp_int "$VELOX_SCREEN_OFF_DELAY" 3 120 20)
  else
    SCREEN_OFF_DELAY=$(clamp_int "$SCREEN_OFF_DELAY" 10 120 20)
  fi
  ENABLE_FREEZER=$(clamp_bool "$ENABLE_FREEZER")
  ENABLE_MCAST_FILTER=$(clamp_bool "$ENABLE_MCAST_FILTER")
  ENABLE_DEEP_DOZE=$(clamp_bool "$ENABLE_DEEP_DOZE")
  ENABLE_WIFI_PS=$(clamp_bool "$ENABLE_WIFI_PS")
}

# ------------------------------------------------------------------------------
# Signal Traps: Clean Child Waiters, Graceful Exit & Hot Reload
# ------------------------------------------------------------------------------
kill_wait_child() {
  if [ -n "$WAIT_CHILD_PID" ]; then
    kill "$WAIT_CHILD_PID" 2>/dev/null
    WAIT_CHILD_PID=""
  fi
}

handle_signal() {
  STOP_REQUESTED=1
  kill_wait_child
  log_msg "INFO" "Received termination signal; initiating safe rollback..."
  rollback_all "signal_trap"
  exit 0
}
handle_reload() {
  RELOAD_REQUESTED=1
  kill_wait_child
}
trap handle_signal TERM INT HUP
trap handle_reload USR1

# ------------------------------------------------------------------------------
# Fast Cached Telemetry & Multi-Day History JSONL
# ------------------------------------------------------------------------------
read_cached_wakeups() {
  [ -f "$WAKEUP_CACHE_FILE" ] || build_wakeup_cache
  # shellcheck disable=SC1090
  . "$WAKEUP_CACHE_FILE"
  CUR_IPA=0; CUR_RX=0; CUR_ALARM=0
  [ -r "$W_IPA" ] && CUR_IPA=$(cat "$W_IPA" 2>/dev/null | tr -dc '0-9')
  [ -r "$W_RX" ] && CUR_RX=$(cat "$W_RX" 2>/dev/null | tr -dc '0-9')
  [ -r "$W_ALARM" ] && CUR_ALARM=$(cat "$W_ALARM" 2>/dev/null | tr -dc '0-9')
  : "${CUR_IPA:=0}" "${CUR_RX:=0}" "${CUR_ALARM:=0}"
}

read_kswapd_ticks() {
  kpid=""
  if [ -r "$KSWAPD_PID_CACHE" ]; then
    cpid=$(cat "$KSWAPD_PID_CACHE" 2>/dev/null | tr -dc '0-9')
    if [ -n "$cpid" ] && [ "$(cat "/proc/$cpid/comm" 2>/dev/null)" = "kswapd0" ]; then
      kpid="$cpid"
    fi
  fi
  if [ -z "$kpid" ]; then
    kpid=$(ps -A 2>/dev/null | awk '/\[kswapd0\]/{print $2; exit}')
    [ -n "$kpid" ] && printf '%s\n' "$kpid" > "$KSWAPD_PID_CACHE" 2>/dev/null
  fi
  if [ -n "$kpid" ]; then
    tk=$(awk '{print ($14+$15)}' "/proc/$kpid/stat" 2>/dev/null | tr -dc '0-9')
    printf '%s' "${tk:-0}"
  else
    printf '0'
  fi
}

read_battery_level() {
  if [ -r /sys/class/power_supply/battery/capacity ]; then
    lvl=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null | tr -dc '0-9')
    [ -n "$lvl" ] && { printf '%s' "$lvl"; return 0; }
  fi
  lvl=$(dumpsys battery 2>/dev/null | awk '/level:/ {print $2; exit}' | tr -dc '0-9')
  printf '%s' "${lvl:-0}"
}

read_mcast_dropped() {
  p4=$(iptables -L "$CHAIN_NAME" -vxn 2>/dev/null | awk 'NR>2 {s+=$1} END {print s+0}')
  p6=$(ip6tables -L "$CHAIN_NAME" -vxn 2>/dev/null | awk 'NR>2 {s+=$1} END {print s+0}')
  printf '%s' $(( ${p4:-0} + ${p6:-0} ))
}

record_session_start() {
  ts_now=$(date +%s 2>/dev/null)
  bat_now=$(read_battery_level)
  ks_now=$(read_kswapd_ticks)
  read_cached_wakeups
  cat <<EOF > "$SESSION_START_FILE"
S_TS=${ts_now:-0}
S_BAT=${bat_now:-0}
S_KSWAPD=${ks_now:-0}
S_IPA=${CUR_IPA:-0}
S_RX=${CUR_RX:-0}
S_ALARM=${CUR_ALARM:-0}
EOF
}

finalize_session_report() {
  [ -f "$SESSION_START_FILE" ] || return 0
  # shellcheck disable=SC1090
  . "$SESSION_START_FILE"
  rm -f "$SESSION_START_FILE" 2>/dev/null

  ts_end=$(date +%s 2>/dev/null)
  dur=$(( ${ts_end:-0} - ${S_TS:-0} ))
  [ "$dur" -lt 10 ] && return 0

  bat_end=$(read_battery_level)
  ks_end=$(read_kswapd_ticks)
  read_cached_wakeups
  mcast_drop=$(read_mcast_dropped)

  d_bat=$(( ${S_BAT:-0} - ${bat_end:-0} ))
  [ "$d_bat" -lt 0 ] && d_bat=0
  d_ks=$(( ${ks_end:-0} - ${S_KSWAPD:-0} ))
  [ "$d_ks" -lt 0 ] && d_ks=0
  d_ipa=$(( ${CUR_IPA:-0} - ${S_IPA:-0} ))
  [ "$d_ipa" -lt 0 ] && d_ipa=0
  d_rx=$(( ${CUR_RX:-0} - ${S_RX:-0} ))
  [ "$d_rx" -lt 0 ] && d_rx=0
  d_alm=$(( ${CUR_ALARM:-0} - ${S_ALARM:-0} ))
  [ "$d_alm" -lt 0 ] && d_alm=0

  end_str=$(date '+%H:%M:%S' 2>/dev/null)
  short_ts=$(date '+%m-%d %H:%M' 2>/dev/null)
  cat <<EOF > "$LAST_SESSION_FILE"
LAST_END_TIME='${end_str}'
LAST_DURATION_SEC=${dur}
LAST_BAT_DROP=${d_bat}
LAST_KSWAPD_DELTA=${d_ks}
LAST_IPA_DELTA=${d_ipa}
LAST_RX_DELTA=${d_rx}
LAST_ALARM_DELTA=${d_alm}
LAST_MCAST_DROPPED=${mcast_drop:-0}
EOF

  # Append compact record to history.jsonl (keep latest 14 sessions)
  printf '{"ts":"%s","dur":%s,"bat":%s,"mcast":%s,"ks":%s}\n' \
    "$short_ts" "$dur" "$d_bat" "${mcast_drop:-0}" "$d_ks" >> "$HISTORY_FILE" 2>/dev/null
  if [ -f "$HISTORY_FILE" ]; then
    tail -n 14 "$HISTORY_FILE" > "${HISTORY_FILE}.tmp" 2>/dev/null && mv -f "${HISTORY_FILE}.tmp" "$HISTORY_FILE" 2>/dev/null
  fi

  log_msg "INFO" "Screen-OFF report: dur=${dur}s bat=-${d_bat}% kswapd=+${d_ks} ipa=+${d_ipa} rx=+${d_rx} mcast_drop=${mcast_drop:-0}"
}

# ------------------------------------------------------------------------------
# Static / Baseline Safe Tuning (Scene-Compatible, Zero Foreground Penalty)
# ------------------------------------------------------------------------------
apply_vm_and_zram_tuning() {
  load_safe_settings
  detect_bg_cpuset

  safe_write /proc/sys/vm/swappiness "$SWAPPINESS"
  safe_write /proc/sys/vm/watermark_scale_factor "$WATERMARK_SCALE_FACTOR"
  safe_write /proc/sys/vm/page-cluster 0
  safe_write /proc/sys/vm/vfs_cache_pressure "$VFS_CACHE_PRESSURE"

  if [ -r /proc/swaps ]; then
    zram_used_kb=$(awk '/zram0/ {print $4; exit}' /proc/swaps 2>/dev/null)
    case "$zram_used_kb" in ''|*[!0-9]*) zram_used_kb=0 ;; esac
    if [ "$zram_used_kb" -gt 102400 ]; then
      log_msg "INFO" "ZRAM safe-guard: zram0 has ${zram_used_kb}KB in use (>100MB); skipping ZRAM reset."
    fi
  fi

  if [ "$DOZE_ENGAGED" -eq 1 ]; then
    safe_write /dev/cpuctl/background/cpu.uclamp.max "$BG_UCLAMP_OFF"
    safe_write /dev/cpuctl/system-background/cpu.uclamp.max "$SBG_UCLAMP_OFF"
  else
    safe_write /dev/cpuctl/background/cpu.uclamp.max "$BG_UCLAMP_ON"
    safe_write /dev/cpuctl/system-background/cpu.uclamp.max "$SBG_UCLAMP_ON"
  fi
  safe_write /dev/cpuctl/background/cpu.shares 512
  safe_write /dev/cpuctl/system-background/cpu.shares 768
  safe_write /dev/cpuset/background/cpus "$BG_CPUSET_CORES"
  safe_write /dev/cpuset/system-background/cpus "$BG_CPUSET_CORES"

  if [ "$ENABLE_DEEP_DOZE" = "1" ]; then
    settings put global device_idle_constants \
      "light_after_inactive_to=30000,light_pre_idle_to=30000,light_idle_to=300000,inactive_to=60000,sensing_to=0,locating_to=0,location_accuracy=20.0,motion_inactive_to=30000,idle_after_inactive_to=60000" \
      >/dev/null 2>&1
  else
    settings delete global device_idle_constants >/dev/null 2>&1
  fi

  log_msg "INFO" "Applied safe config: swap=$SWAPPINESS wm=$WATERMARK_SCALE_FACTOR vfs=$VFS_CACHE_PRESSURE bg_on=$BG_UCLAMP_ON/$SBG_UCLAMP_ON cpus=$BG_CPUSET_CORES delay=${SCREEN_OFF_DELAY}s"
}

# ------------------------------------------------------------------------------
# Ultra-Fast Screen State & Scenario Protections
# ------------------------------------------------------------------------------
is_screen_on() {
  if [ -n "$BACKLIGHT_NODE" ] && [ -r "$BACKLIGHT_NODE" ]; then
    br=$(cat "$BACKLIGHT_NODE" 2>/dev/null | tr -dc '0-9')
    if [ -n "$br" ]; then
      [ "$br" -gt 0 ] && return 0 || return 1
    fi
  fi
  pw=$(dumpsys power 2>/dev/null | grep -m1 "mWakefulness=")
  case "$pw" in
    *Awake*) return 0 ;;
    *) return 1 ;;
  esac
}

is_hotspot_or_casting_active() {
  if ip -o link show up 2>/dev/null | grep -qE ' (ap[0-9]|wlan1|softap|swlan)'; then
    return 0
  fi
  if dumpsys display 2>/dev/null | grep -qE 'type WIFI|type VIRTUAL.*STATE_ON'; then
    return 0
  fi
  return 1
}

read_total_net_bytes() {
  total=0
  for p in /sys/class/net/wlan0/statistics/rx_bytes /sys/class/net/wlan0/statistics/tx_bytes /sys/class/net/rmnet_data*/statistics/rx_bytes /sys/class/net/rmnet_data*/statistics/tx_bytes; do
    [ -r "$p" ] || continue
    b=$(cat "$p" 2>/dev/null | tr -dc '0-9')
    [ -n "$b" ] && total=$((total + b))
  done
  printf '%s' "$total"
}

is_active_download_running() {
  b1=$(read_total_net_bytes)
  sleep 1
  b2=$(read_total_net_bytes)
  rate=$((b2 - b1))
  if [ "$rate" -ge "$DL_EXEMPT_BPS" ]; then
    log_msg "INFO" "Active background transfer detected (${rate} B/s >= ${DL_EXEMPT_BPS} B/s) -> deferring app freeze."
    return 0
  fi
  return 1
}

# ------------------------------------------------------------------------------
# Event-Driven Sleep Waiter (Zero-Polling During Deep Screen-OFF)
# ------------------------------------------------------------------------------
wait_for_screen_event() {
  timeout_sec="${1:-0}"
  if command -v logcat >/dev/null 2>&1; then
    now_ts=$(date '+%m-%d %H:%M:%S.000' 2>/dev/null)
    if [ "$timeout_sec" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
      timeout "$timeout_sec" logcat -b events -T "$now_ts" -m 1 -v raw -s screen_toggled:I >/dev/null 2>&1 &
    else
      logcat -b events -T "$now_ts" -m 1 -v raw -s screen_toggled:I >/dev/null 2>&1 &
    fi
    WAIT_CHILD_PID="$!"
    wait "$WAIT_CHILD_PID" 2>/dev/null
    WAIT_CHILD_PID=""
  else
    # Fallback low-frequency sleep if logcat unavailable
    sleep "${timeout_sec:-15}" &
    WAIT_CHILD_PID="$!"
    wait "$WAIT_CHILD_PID" 2>/dev/null
    WAIT_CHILD_PID=""
  fi
}

# ------------------------------------------------------------------------------
# Whitelist & Active Foreground/Audio/GPS UID Builder
# ------------------------------------------------------------------------------
build_exempt_uids() {
  exempt_pkgs="$PROTECTED_PKGS"
  if [ -r "$WHITELIST_FILE" ]; then
    user_pkgs=$(grep -vE '^\s*(#|$)' "$WHITELIST_FILE" 2>/dev/null)
    exempt_pkgs="$exempt_pkgs $user_pkgs"
  fi

  launcher=$(cmd shortcut get-default-launcher 2>/dev/null | sed -n 's/.*ComponentInfo{\([^/]*\)\/.*/\1/p' | head -n 1)
  [ -n "$launcher" ] && exempt_pkgs="$exempt_pkgs $launcher"

  exempt_uids=""
  if [ -r /data/system/packages.list ]; then
    for p in $exempt_pkgs; do
      u=$(awk -v pkg="$p" '$1==pkg {print $2; exit}' /data/system/packages.list 2>/dev/null)
      [ -n "$u" ] && exempt_uids="$exempt_uids $u"
    done
  fi

  audio_uids=$(dumpsys audio 2>/dev/null | sed -n 's/.*u\/\([0-9][0-9]*\).*/\1/p' | sort -u)
  [ -n "$audio_uids" ] && exempt_uids="$exempt_uids $audio_uids"

  gps_uids=$(dumpsys location 2>/dev/null | grep "HIGH_ACCURACY" | sed -n 's/.*WorkSource{\([0-9][0-9]*\).*/\1/p' | sort -u)
  [ -n "$gps_uids" ] && exempt_uids="$exempt_uids $gps_uids"

  printf '%s' "$exempt_uids"
}

uid_in_list() {
  needle="$1"
  haystack=" $2 "
  case "$haystack" in
    *" $needle "*) return 0 ;;
    *) return 1 ;;
  esac
}

# ------------------------------------------------------------------------------
# Screen-OFF Power Saving Actions (Triggered after SCREEN_OFF_DELAY)
# ------------------------------------------------------------------------------
enable_multicast_filter() {
  if is_hotspot_or_casting_active; then
    log_msg "INFO" "Hotspot or screen-casting detected -> exempting multicast filter."
    return 0
  fi

  if command -v iptables >/dev/null 2>&1; then
    iptables -N "$CHAIN_NAME" 2>/dev/null
    iptables -F "$CHAIN_NAME" 2>/dev/null
    iptables -A "$CHAIN_NAME" -d 224.0.0.0/4 -p udp --dport 5353 -j DROP 2>/dev/null
    iptables -A "$CHAIN_NAME" -d 224.0.0.0/4 -p udp --dport 1900 -j DROP 2>/dev/null
    iptables -A "$CHAIN_NAME" -p udp -m multiport --dports 137,138 -j DROP 2>/dev/null
    iptables -A "$CHAIN_NAME" -d 224.0.0.0/4 -p igmp -j DROP 2>/dev/null
    if ! iptables -C INPUT -i wlan0 -j "$CHAIN_NAME" 2>/dev/null; then
      iptables -I INPUT 1 -i wlan0 -j "$CHAIN_NAME" 2>/dev/null
    fi
  fi
  if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -N "$CHAIN_NAME" 2>/dev/null
    ip6tables -F "$CHAIN_NAME" 2>/dev/null
    ip6tables -A "$CHAIN_NAME" -d ff00::/8 -p udp --dport 5353 -j DROP 2>/dev/null
    ip6tables -A "$CHAIN_NAME" -d ff00::/8 -p udp --dport 1900 -j DROP 2>/dev/null
    if ! ip6tables -C INPUT -i wlan0 -j "$CHAIN_NAME" 2>/dev/null; then
      ip6tables -I INPUT 1 -i wlan0 -j "$CHAIN_NAME" 2>/dev/null
    fi
  fi
}

freeze_non_whitelisted_apps() {
  [ -d /sys/fs/cgroup/apps ] || return 0
  if is_active_download_running; then
    return 0
  fi

  exempt_uids=$(build_exempt_uids)
  frozen_count=0

  for udir in /sys/fs/cgroup/apps/uid_*; do
    [ -d "$udir" ] || continue
    uid="${udir##*/uid_}"
    case "$uid" in ''|*[!0-9]*) continue ;; esac
    [ "$uid" -lt 10000 ] && continue

    if uid_in_list "$uid" "$exempt_uids"; then
      continue
    fi

    fnode="$udir/cgroup.freeze"
    [ -w "$fnode" ] || continue

    cur=$(safe_read "$fnode")
    if [ "$cur" = "0" ]; then
      if printf '1' > "$fnode" 2>/dev/null; then
        printf '%s\n' "$uid" >> "$FROZEN_LIST" 2>/dev/null
        frozen_count=$((frozen_count + 1))
      fi
    fi
  done

  if [ -f "$FROZEN_LIST" ]; then
    sort -u "$FROZEN_LIST" -o "$FROZEN_LIST" 2>/dev/null
  fi
  log_msg "INFO" "Screen-OFF freeze complete: froze $frozen_count non-whitelisted app UIDs."
}

enter_deep_doze_mode() {
  load_safe_settings
  log_msg "INFO" "Screen-OFF delay (${SCREEN_OFF_DELAY}s) elapsed -> engaging VeloxDoze power-saving state."

  safe_write /dev/cpuctl/background/cpu.uclamp.max "$BG_UCLAMP_OFF"
  safe_write /dev/cpuctl/system-background/cpu.uclamp.max "$SBG_UCLAMP_OFF"

  if [ "$ENABLE_WIFI_PS" = "1" ]; then
    settings put global wifi_scan_always_enabled 0 >/dev/null 2>&1
    if command -v iw >/dev/null 2>&1; then
      iw dev wlan0 set power_save on >/dev/null 2>&1
    fi
  fi

  if [ "$ENABLE_MCAST_FILTER" = "1" ]; then
    enable_multicast_filter
  fi

  if [ "$ENABLE_FREEZER" = "1" ]; then
    freeze_non_whitelisted_apps
  fi

  if [ "$ENABLE_DEEP_DOZE" = "1" ]; then
    batt_plugged=$(dumpsys battery 2>/dev/null | awk '/AC powered|USB powered|Wireless powered/ && /true/ {print 1; exit}')
    if [ "$batt_plugged" != "1" ]; then
      dumpsys deviceidle force-idle deep >/dev/null 2>&1
      log_msg "INFO" "Device on battery -> triggered dumpsys deviceidle force-idle deep."
    else
      log_msg "INFO" "Device charging -> skipped force-idle deep."
    fi
  fi

  DOZE_ENGAGED=1
}

# ------------------------------------------------------------------------------
# Safety Layer 4: Screen-ON Deadman Switch (Instant Unfreeze & Fluidity Restore)
# ------------------------------------------------------------------------------
deadman_heal_screen_on() {
  load_safe_settings

  finalize_session_report

  unfreeze_all_tracked
  unfreeze_whitelist_safety
  clear_multicast_rules
  dumpsys deviceidle unforce >/dev/null 2>&1

  safe_write /dev/cpuctl/background/cpu.uclamp.max "$BG_UCLAMP_ON"
  safe_write /dev/cpuctl/system-background/cpu.uclamp.max "$SBG_UCLAMP_ON"

  if [ -f "$SNAPSHOT_FILE" ]; then
    orig_ws=$(awk -F"'" '/^ORIG_WIFI_SCAN=/{print $2}' "$SNAPSHOT_FILE" 2>/dev/null)
    [ "$orig_ws" = "1" ] && settings put global wifi_scan_always_enabled 1 >/dev/null 2>&1
  fi

  DOZE_ENGAGED=0
  SCREEN_OFF_SINCE=0
  log_msg "INFO" "Screen-ON Deadman Switch executed: all apps unfrozen, multicast rules cleared, Doze released."
}

# ------------------------------------------------------------------------------
# Main Event-Driven Loop (Zero-Polling in Deep Sleep)
# ------------------------------------------------------------------------------
main() {
  if [ -f "$PID_FILE" ]; then
    old_pid=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$old_pid" ] && [ -d "/proc/$old_pid" ] && [ "$old_pid" != "$$" ]; then
      log_msg "WARN" "VeloxDoze daemon already running (PID=$old_pid). Exiting."
      exit 0
    fi
  fi
  printf '%s\n' "$$" > "$PID_FILE" 2>/dev/null

  detect_backlight_node
  build_wakeup_cache
  log_msg "INFO" "VeloxDoze v1.2.0 event-driven daemon started (PID=$$, backlight=${BACKLIGHT_NODE:-dumpsys})."

  take_snapshot
  apply_vm_and_zram_tuning

  while [ "$STOP_REQUESTED" -eq 0 ]; do
    if [ -f "$DISABLE_FILE" ]; then
      log_msg "WARN" "Disable flag detected at runtime; rolling back and exiting."
      rollback_all "runtime_disable"
      exit 0
    fi

    if [ "$RELOAD_REQUESTED" -eq 1 ]; then
      RELOAD_REQUESTED=0
      log_msg "INFO" "Hot-reloading settings.conf via SIGUSR1..."
      apply_vm_and_zram_tuning
    fi

    if is_screen_on; then
      if [ "$STATE_CURRENT" != "ON" ]; then
        STATE_CURRENT="ON"
        deadman_heal_screen_on
      fi
      # Block cleanly on screen_toggled event (with 60s safety heartbeat)
      wait_for_screen_event 60
    else
      now=$(date +%s 2>/dev/null)
      if [ "$STATE_CURRENT" != "OFF" ]; then
        STATE_CURRENT="OFF"
        SCREEN_OFF_SINCE="$now"
        DOZE_ENGAGED=0
        record_session_start
        log_msg "INFO" "Screen turned OFF; waiting ${SCREEN_OFF_DELAY}s debounce before Doze."
      fi

      if [ "$DOZE_ENGAGED" -eq 0 ]; then
        elapsed=$((now - SCREEN_OFF_SINCE))
        if [ "$elapsed" -ge "$SCREEN_OFF_DELAY" ]; then
          enter_deep_doze_mode
        else
          rem=$((SCREEN_OFF_DELAY - elapsed))
          [ "$rem" -lt 1 ] && rem=1
          wait_for_screen_event "$rem"
        fi
      else
        # Deep sleep: block indefinitely until screen_toggled event (0 polling, 0 wakeups!)
        wait_for_screen_event 0
      fi
    fi
  done
}

main "$@"
