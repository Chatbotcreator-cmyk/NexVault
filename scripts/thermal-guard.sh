#!/usr/bin/env bash
# ==============================================================================
#  thermal-guard.sh  --  NexVault
#
#  The Pi 5 in this build has NO active fan (/sys/class/pwm is empty), so it
#  relies on passive cooling. Under sustained load it reaches the 85 C
#  soft-temperature limit and the kernel sets the 'soft-temp-limit' throttle
#  flag - which slows the CPU and can make a live stream stutter.
#
#  This guard:
#    * reads the current temperature and throttle flags
#    * if it is hot, lowers the CPU max frequency to reduce heat (and clears
#      the flag once it cools)
#    * it does NOT need root to read; it DOES need root to change frequency
#
#  Usage:
#    bash scripts/thermal-guard.sh            # report only
#    sudo bash scripts/thermal-guard.sh --cool  # report + lower max freq if hot
#    sudo bash scripts/thermal-guard.sh --auto     # start the watcher in this shell
#    sudo bash scripts/thermal-guard.sh --install # install as a boot service
#    sudo bash scripts/thermal-guard.sh --status   # service state + current temp
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MODE=report
case "${1:-}" in
  --cool)    MODE=cool ;;
  --auto)    MODE=auto ;;
  --status)  MODE=status ;;
  --install) MODE=install ;;
  --loop)    MODE=loop ;;
esac

# Tuned on this box after measurement:
#   * /sys/firmware/devicetree/base/cooling_fan/status is "disabled" and
#     /sys/class/pwm is empty -> there is NO fan on this Pi. Cooling is purely
#     passive, so the only lever we have is how hard the CPU works.
#   * At full 2.4 GHz an idle desktop session idles around 82 C, and sustained
#     load reaches the 85 C soft limit where the kernel throttles. Throttling
#     mid-demo shows up as a stuttering video stream, which is the worst
#     possible failure in front of an audience.
#   * Capping to 1.5 GHz dropped the idle temperature to ~80 C but was measured
#     to coincide with the Wi-Fi chip losing association. A gentler 2.0 GHz cap
#     sheds heat without starving the radio. Change it if you fit a fan.
THRESH_HOT=82      # C - above this we act
THRESH_COOL=76      # C - below this we restore full speed
MAX_HOT=2000000     # 2.0 GHz when hot (from 2.4 GHz)
MAX_NORMAL=2400000  # full speed when cool
CPUS=4

cpu_temp() { vcgencmd measure_temp 2>/dev/null | sed -n "s/temp=\([0-9.]*\)'C/\1/p"; }
throttle() { vcgencmd get_throttled 2>/dev/null | sed -n 's/.*=//p'; }
set_max_khz() {
  local khz="$1"
  for c in /sys/devices/system/cpu/cpu[0-$((CPUS-1))]/cpufreq; do
    [ -w "$c/scaling_max_freq" ] && echo "$khz" > "$c/scaling_max_freq" 2>/dev/null
  done
}
cur_max_khz() { cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq 2>/dev/null; }

report() {
  local t flag
  t="$(cpu_temp)"; flag="$(throttle)"
  printf '  CPU temp : %s C\n' "${t:-?}"
  printf '  Throttle : %s\n' "${flag:-?}"
  printf '  Max freq : %s kHz (cap)\n' "$(cur_max_khz)"
  printf '  Fan      : %s\n' "$( [[ -e /sys/class/pwm/pwmchip0/pwm0 ]] && echo present || echo 'ABSENT (passive cooling only)')"
  if [[ "${flag:-0}" != "0x0" ]]; then
    echo "  NOTE: a non-zero throttle flag means the SoC is being limited."
    echo "        Decode with:  vcgencmd get_throttled   (0x8 = soft-temp-limit)"
  fi
}

if [[ "$MODE" == report ]]; then report; exit 0; fi

[[ $EUID -eq 0 ]] || { echo "Needs root to change CPU frequency. Use sudo."; report; exit 1; }

if [[ "$MODE" == cool ]]; then
  T="$(cpu_temp)"
  if [[ -n "$T" ]] && awk -v t="$T" 'BEGIN{exit !(t>'"$THRESH_HOT"')}'; then
    set_max_khz "$MAX_HOT"
    echo "  [act] ${T} C > ${THRESH_HOT} C -> capped CPU to ${MAX_HOT} kHz to shed heat"
  else
    set_max_khz "$MAX_NORMAL"
    echo "  [ok]  ${T} C is fine -> CPU restored to full speed"
  fi
  report
  exit 0
fi

# ---- --install: run it as a service so it survives logout and reboot -------
if [[ "$MODE" == install ]]; then
  [[ $EUID -eq 0 ]] || { echo "Needs root: sudo bash $0 --install"; exit 1; }
  install -m 0755 "$HERE/thermal-guard.service" /etc/systemd/system/thermal-guard.service
  systemctl daemon-reload
  systemctl enable thermal-guard.service >/dev/null 2>&1
  systemctl restart thermal-guard.service
  sleep 3
  if systemctl is-active --quiet thermal-guard.service; then
    echo "  [ok]   thermal-guard.service installed, enabled and running"
  else
    echo "  [ERR]  service did not start - check: journalctl -u thermal-guard"
    exit 1
  fi
  report
  exit 0
fi

if [[ "$MODE" == status ]]; then
  echo "  service: $(systemctl is-active thermal-guard.service 2>/dev/null)"
  echo "  enabled: $(systemctl is-enabled thermal-guard.service 2>/dev/null)"
  report
  exit 0
fi

# ---- the watch loop ----------------------------------------------------------
# Shared by two entry points:
#   --auto  backgrounds the loop and returns, for interactive use
#   --loop  runs it in the FOREGROUND, which is what systemd needs. A unit
#           pointing at --auto would exit immediately, systemd would call that
#           a clean exit and restart it every few seconds forever.
watch_loop() {
  echo "  guard loop active (act above ${THRESH_HOT} C, restore below ${THRESH_COOL} C)"
  while true; do
    # systemd sets this on stop; exit cleanly so no orphan loop is left behind.
    [[ -f /tmp/annualday-thermal-guard.stop ]] && { rm -f /tmp/annualday-thermal-guard.stop; break; }
    T="$(cpu_temp)"
    CUR="$(cur_max_khz)"
    if [[ -n "$T" ]]; then
      if awk -v t="$T" 'BEGIN{exit !(t>'"$THRESH_HOT"')}' && [[ "$CUR" != "$MAX_HOT" ]]; then
        set_max_khz "$MAX_HOT"
        echo "$(date -Is) capped to ${MAX_HOT} kHz (${T} C)"
      elif awk -v t="$T" 'BEGIN{exit !(t<'"$THRESH_COOL"')}' && [[ "$CUR" != "$MAX_NORMAL" ]]; then
        set_max_khz "$MAX_NORMAL"
        echo "$(date -Is) cooled to ${T} C - full speed restored"
      fi
    fi
    sleep 20
  done
}

if [[ "$MODE" == loop ]]; then
  [[ $EUID -eq 0 ]] || { echo "Needs root to change CPU frequency."; exit 1; }
  trap 'rm -f /tmp/annualday-thermal-guard.stop; exit 0' TERM INT
  watch_loop
  exit 0
fi

# ---- --auto: background watcher loop ----------------------------------------
echo "  Starting thermal guard (threshold ${THRESH_HOT} C). Ctrl-C to stop."
LOCK=/tmp/annualday-thermal-guard.pid
if [[ -f "$LOCK" ]] && kill -0 "$(cat "$LOCK")" 2>/dev/null; then
  echo "  Already running (pid $(cat "$LOCK"))."; exit 0
fi
(
  while true; do
    # Exit cleanly when systemd stops the service, so no orphaned loop is left.
    [[ -f /tmp/annualday-thermal-guard.stop ]] && break
    T="$(cpu_temp)"
    CUR="$(cur_max_khz)"
    if [[ -n "$T" ]]; then
      if awk -v t="$T" 'BEGIN{exit !(t>'"$THRESH_HOT"')}' && [[ "$CUR" != "$MAX_HOT" ]]; then
        set_max_khz "$MAX_HOT"
        echo "$(date -Is) throttled to ${MAX_HOT} kHz (${T} C)"
      elif awk -v t="$T" 'BEGIN{exit !(t<'"$THRESH_COOL"')}' && [[ "$CUR" != "$MAX_NORMAL" ]]; then
        set_max_khz "$MAX_NORMAL"
        echo "$(date -Is) cooled to ${T} C -> full speed restored"
      fi
    fi
    sleep 20
  done
) &
echo $! > "$LOCK"
echo "  Guard running as pid $(cat "$LOCK"). Stop with: kill \$(cat $LOCK)"