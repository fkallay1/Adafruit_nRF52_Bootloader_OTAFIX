#!/usr/bin/env bash
# Check the PR behaviours on a board with no debugger, over USB and BLE only.
#
#   xiao_pr_tests.sh [pr1] [pr2] [pr3] [pr4]     # default: all four
#
# Verdicts come from what the board does, since nothing can be read out of it:
#
#   PID_8044 = application, PID_0045 = bootloader   (application booted, or did not)
#   MI_02 present = UF2 mode (CDC+MSC), absent = serial-only
#   timestamps from watch_usb.py = when the device reset itself
#
# "Did the retry write anything?" is answered by whether the application boots afterwards - which
# matters, because the DFU client reports success either way. That false success is the whole point
# of the retry fix, so trusting the client here would test nothing.
set -uo pipefail

R=${BL_REPO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}
S=${RIG:-$R/fkclaude/scripts}
VID=${VID:-2886}
BLE_NAME=${BLE_NAME:-XIAO_DFU}
APP_PKG=${APP_PKG:-/d/FkDev/FkProj/VSC/MeshCore/.pio/build/Xiao_nrf52_repeater_fota/firmware.zip}
TMP=${TMP:-/tmp}
export BL_REPO_ROOT="$R"

pass=0; fail=0; skip=0
say() { printf '%s\n' "$*"; }
ok()  { pass=$((pass+1)); say "    PASS  $*"; }
bad() { fail=$((fail+1)); say "    FAIL  $*"; }
na()  { skip=$((skip+1)); say "    SKIP  $*"; }

port()   { powershell -NoProfile -Command "((Get-PnpDevice -PresentOnly -Class Ports | Where-Object { \$_.InstanceId -like '*VID_${VID}*' }).FriendlyName -replace '.*\((COM\d+)\).*','\$1') -join ','" 2>/dev/null | tr -d '\r'; }
pid_of() { powershell -NoProfile -Command "((Get-PnpDevice -PresentOnly | Where-Object { \$_.InstanceId -like '*VID_${VID}*' -and \$_.InstanceId -notlike '*MI_*' }).InstanceId -replace '.*(PID_\w+).*','\$1') -join ','" 2>/dev/null | tr -d '\r'; }
has_msc(){ [ -n "$(powershell -NoProfile -Command "if (Get-PnpDevice -PresentOnly | Where-Object { \$_.InstanceId -like '*VID_${VID}*MI_02*' }) { 'y' }" 2>/dev/null | tr -d '\r')" ]; }
in_app() { [ "$(pid_of)" = "PID_8044" ]; }
in_bl()  { [ "$(pid_of)" = "PID_0045" ]; }
state()  { echo "$(pid_of) $(port) $(has_msc && echo msc || echo no-msc)"; }

wait_for() { local d=$((SECONDS + $1)); shift; while [ $SECONDS -lt $d ]; do eval "$@" && return 0; sleep 0.5; done; return 1; }

touch1200() {
  local p; p=$(port); [ -z "$p" ] && return 1
  python3 - "$p" <<'PY' >/dev/null 2>&1
import serial, sys, time
s = serial.Serial(sys.argv[1], 1200, write_timeout=1); s.dtr = False; time.sleep(0.2); s.close()
PY
  wait_for 25 in_bl
}

# Get to a bootloader DFU session, from wherever we are.
enter_dfu() { in_bl && return 0; in_app && touch1200 && return 0; return 1; }

ensure_app() {
  in_app && return 0
  if in_bl; then
    python3 "$S/dfu_serial.py" --port "$(port)" --pkg "$APP_PKG" >"$TMP/xiao_app.log" 2>&1
  else
    python3 "$S/ble_dfu_flash.py" --name "$BLE_NAME" --pkg "$APP_PKG" >"$TMP/xiao_app.log" 2>&1
  fi
  wait_for 45 in_app
}

# --------------------------------------------------------------------------- tests
t_app_boots() {
  if ensure_app; then ok "application flashed and running [$(state)]"
  else bad "application would not come up [$(tail -2 "$TMP/xiao_app.log" | tr '\n' ' ')]"; fi
}

t_reboot_cmd() {   # PR4
  enter_dfu || { na "reboot cmd: could not reach DFU"; return; }
  has_msc && { na "reboot cmd: already in UF2 mode, would prove nothing"; return; }
  python3 "$S/dfu_reboot.py" --port "$(port)" --mode uf2 >"$TMP/xiao_reboot.log" 2>&1
  if wait_for 30 has_msc; then ok "reboot cmd reached UF2 mode [$(state)]"
  else bad "reboot cmd did not reach UF2 mode [$(state)]"; return; fi
  python3 "$S/dfu_reboot.py" --port "$(port)" --mode app >>"$TMP/xiao_reboot.log" 2>&1
  if wait_for 30 in_app; then ok "reboot cmd mode=app booted the application [$(state)]"
  else bad "reboot cmd mode=app did not boot the application [$(state)]"; fi
}

t_stall_and_recover() {  # PR2, and PR1's recovery on the boot that follows
  ensure_app || { na "stall: no application to interrupt"; return; }
  enter_dfu || { na "stall: could not reach DFU"; return; }
  python3 "$S/watch_usb.py" --seconds 70 --interval 0.2 --vid "$VID" > "$TMP/xiao_stall.log" 2>&1 &
  local w=$! t0=$SECONDS
  sleep 1
  python3 "$S/dfu_serial.py" --port "$(port)" --pkg "$APP_PKG" --abort-hashes 300 >/dev/null 2>&1
  local t_abort=$((SECONDS - t0))
  wait "$w" 2>/dev/null
  local t_down
  t_down=$(python3 - "$TMP/xiao_stall.log" "$t_abort" <<'PY'
import re, sys
after = float(sys.argv[2]) - 1.5
for l in open(sys.argv[1]):
    if not l.startswith('['): continue
    t = float(re.search(r'\[\s*([0-9.]+)s\]', l).group(1))
    if t >= after and '(none)' in l:
        print(f"{t:.2f}"); break
PY
)
  if [ -z "$t_down" ]; then
    bad "abandoned transfer did not self-reset within 70 s"
  else
    say "    (abort at ${t_abort}s on the watch clock, USB down at ${t_down}s)"
    ok "stalled transfer self-reset $(awk "BEGIN{printf \"%.1f\", $t_down - $t_abort}")s after the abort"
  fi
  # The boot that follows has no valid application: PR1 should bring USB DFU up with mass storage
  # rather than falling back to BLE.
  if wait_for 40 has_msc; then ok "recovery came up on USB DFU with mass storage [$(state)]"
  elif in_bl; then bad "recovery came up serial-only, no mass storage [$(state)]"
  else bad "no USB after the self-reset - fell back to BLE [$(state)]"; fi
}

t_retry() {  # PR3
  ensure_app || { na "retry: no application to interrupt"; return; }
  enter_dfu || { na "retry: could not reach DFU"; return; }
  local p; p=$(port)
  python3 "$S/dfu_serial.py" --port "$p" --pkg "$APP_PKG" --abort-hashes 300 >/dev/null 2>&1
  # Retry at once, with no sleeps and no PnP queries in between. With the stall timeout also
  # installed, the device resets itself 15 s after the last activity, and a query costs about a
  # second - enough to miss the window and then blame the retry for a reset that was correct.
  python3 "$S/dfu_serial.py" --port "$p" --pkg "$APP_PKG" >"$TMP/xiao_retry.log" 2>&1
  if wait_for 45 in_app; then
    ok "retry immediately after the abort wrote the image - application booted [$(state)]"
    return
  fi
  # Second acceptable outcome: the stall timeout got there first. The device is then in recovery,
  # and the claim under test - that a fresh session is accepted after an interruption - is checked
  # against that recovered bootloader instead.
  say "    (first retry did not land: $(tail -1 "$TMP/xiao_retry.log"))"
  if wait_for 45 in_bl; then
    say "    (device had self-reset into recovery [$(state)], retrying against it)"
    python3 "$S/dfu_serial.py" --port "$(port)" --pkg "$APP_PKG" >>"$TMP/xiao_retry.log" 2>&1
    if wait_for 45 in_app; then ok "retry after the stall reset wrote the image - application booted [$(state)]"
    else bad "no retry wrote the image; the application never booted [$(state)]"; fi
  else
    bad "device did not come back at all after the abort [$(state)]"
  fi
}

want=${*:-pr1 pr2 pr3 pr4}
say "### XIAO functional tests, no debugger. start: [$(state)]"
for d in e f g h; do [ -f "/$d/INFO_UF2.TXT" ] && say "### $(head -1 "/$d/INFO_UF2.TXT")"; done
t_app_boots
case " $want " in *" pr4 "*) say "  -- PR4 reboot command";        t_reboot_cmd ;; esac
case " $want " in *" pr3 "*) say "  -- PR3 retry after abort";     t_retry ;; esac
case " $want " in *" pr2 "*|*" pr1 "*) say "  -- PR2 stall, then PR1 recovery"; t_stall_and_recover ;; esac
say "  -- leaving the board with its application"
ensure_app >/dev/null 2>&1
say "### totals: $pass passed, $fail failed, $skip skipped. end: [$(state)]"
[ "$fail" = 0 ]
