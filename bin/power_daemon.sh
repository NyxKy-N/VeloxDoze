#!/system/bin/sh
# ==============================================================================
# VeloxDoze Power & Fluidity State Machine Daemon (v1.1.0)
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

POLL_SCREEN_ON=5                                 # Low-overhead polling when screen is ON
POLL_SCREEN_OFF=10                               # Even lower overhead when screen is OFF
POLL_DOZE_DEEP=20                                # Adaptive backoff once deep doze active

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

# ------------------------------------------------------------------------------
# Dynamic Little-Core Topology Detection (Supports 2+6, 1+3+4, 4+4, etc.)
# ------------------------------------------------------------------------------
detect_bg_cpuset() {
  rel=$(safe_read /sys/devices/system/cpu/cpufreq/policy0/related_cpus)
  if [ -n "$rel" ]; then
    # Take up to first 4 cores of policy0 so 2+6 topologies keep bg on 0-3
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
# Signal Traps: Graceful Exit & Hot Reload
# ------------------------------------------------------------------------------
handle_signal() {
  STOP_REQUESTED=1
  log_msg "INFO" "Received termination signal; initiating safe rollback..."
  rollback_all "signal_trap"
  exit 0
}
handle_reload() {
  RELOAD_REQUESTED=1
}
trap handle_signal TERM INT HUP
trap handle_reload USR1

# ------------------------------------------------------------------------------
# Telemetry Helpers for Screen-OFF Session Delta Report
# ------------------------------------------------------------------------------
read_wakeup_ec() {
  target_name="$1"
  for w in /sys/class/wakeup/wakeup*; do
    [ -d "$w" ] || continue
    n=$(cat "$w/name" 2>/dev/null)
    if [ "$n" = "$target_name" ]; then
      ec=$(cat "$w/event_count" 2>/dev/null | tr -dc '0-9')
      printf '%s' "${ec:-0}"
      return 0
    fi
  done
  printf '0'
}

read_kswapd_ticks() {
  kpid=$(ps -A 2>/dev/null | awk '/\[kswapd0\]/{print $2; exit}')
  if [ -n "$kpid" ]; then
    tk=$(awk '{print ($14+$15)}' "/proc/$kpid/stat" 2>/dev/null | tr -dc '0-9')
    printf '%s' "${tk:-0}"
  else
    printf '0'
  fi
}

read_battery_level() {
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
  ipa_now=$(read_wakeup_ec "IPA_WS")
  rx_now=$(read_wakeup_ec "qcom_rx_wakelock")
  alm_now=$(read_wakeup_ec "alarmtimer.2.auto")
  cat <<EOF > "$SESSION_START_FILE"
S_TS=${ts_now:-0}
S_BAT=${bat_now:-0}
S_KSWAPD=${ks_now:-0}
S_IPA=${ipa_now:-0}
S_RX=${rx_now:-0}
S_ALARM=${alm_now:-0}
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
  ipa_end=$(read_wakeup_ec "IPA_WS")
  rx_end=$(read_wakeup_ec "qcom_rx_wakelock")
  alm_end=$(read_wakeup_ec "alarmtimer.2.auto")
  mcast_drop=$(read_mcast_dropped)

  d_bat=$(( ${S_BAT:-0} - ${bat_end:-0} ))
  [ "$d_bat" -lt 0 ] && d_bat=0
  d_ks=$(( ${ks_end:-0} - ${S_KSWAPD:-0} ))
  [ "$d_ks" -lt 0 ] && d_ks=0
  d_ipa=$(( ${ipa_end:-0} - ${S_IPA:-0} ))
  [ "$d_ipa" -lt 0 ] && d_ipa=0
  d_rx=$(( ${rx_end:-0} - ${S_RX:-0} ))
  [ "$d_rx" -lt 0 ] && d_rx=0
  d_alm=$(( ${alm_end:-0} - ${S_ALARM:-0} ))
  [ "$d_alm" -lt 0 ] && d_alm=0

  end_str=$(date '+%H:%M:%S' 2>/dev/null)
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
# Screen State & Hotspot/Casting Detection
# ------------------------------------------------------------------------------
is_screen_on() {
  pw=$(dumpsys power 2>/dev/null | grep -m1 "mWakefulness=")
  case "$pw" in
    *Awake*) return 0 ;;
    *) return 1 ;;
  esac
}

is_hotspot_or_casting_active() {
  # 1. Check active SoftAP / Wi-Fi hotspot interfaces
  if ip -o link show up 2>/dev/null | grep -qE ' (ap[0-9]|wlan1|softap|swlan)'; then
    return 0
  fi
  # 2. Check active Wi-Fi Display / Virtual Screen Casting
  if dumpsys display 2>/dev/null | grep -qE 'type WIFI|type VIRTUAL.*STATE_ON'; then
    return 0
  fi
  return 1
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

  # Protect any UID actively playing audio
  audio_uids=$(dumpsys audio 2>/dev/null | sed -n 's/.*u\/\([0-9][0-9]*\).*/\1/p' | sort -u)
  [ -n "$audio_uids" ] && exempt_uids="$exempt_uids $audio_uids"

  # Protect any UID holding an active HIGH_ACCURACY GPS navigation request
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

  # Capture screen-off session delta BEFORE clearing multicast chain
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
# Main Daemon Loop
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

  log_msg "INFO" "VeloxDoze v1.1.0 daemon started (PID=$$, MODDIR=$MODDIR)."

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
      sleep "$POLL_SCREEN_ON"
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
        fi
        sleep "$POLL_SCREEN_OFF"
      else
        sleep "$POLL_DOZE_DEEP"
      fi
    fi
  done
}

main "$@"
