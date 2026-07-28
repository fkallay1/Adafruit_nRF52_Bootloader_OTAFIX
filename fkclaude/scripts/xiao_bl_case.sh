#!/usr/bin/env bash
# Install one PR case's bootloader on a board with no debugger, then put its application back.
#
#   xiao_bl_case.sh <case>          # pr1 pr2 pr3 pr4 pr1+pr2 pr2+pr3 pr1+pr3 all
#
# Everything goes over USB and BLE, because the XIAO has no SWD. Two consequences shape this:
#
#   - The bootloader can only be replaced by the project's SD+BL DFU package, which stages
#     through the application region, so the application is destroyed every time and has to be
#     reflashed afterwards.
#   - There is no way to reset the board from the host unless the installed bootloader carries
#     the reboot command (PR4). The SD+BL update ends in ACTIVATE_N_RESET, so installing a
#     bootloader is itself the reset - which is why the matrix is driven case by case rather
#     than test by test.
#
# After the update the board lands either in USB DFU (PR1 present and USB enumerated) or in BLE
# OTA. Both are handled: the application goes back over whichever transport is actually there.
set -uo pipefail

R=${BL_REPO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}
S=${RIG:-$R/fkclaude/scripts}
BOARD=${BOARD:-xiao_nrf52840_ble_sense}
VID=${VID:-2886}
BLE_NAME=${BLE_NAME:-XIAO_DFU}
APP_PKG=${APP_PKG:-/d/FkDev/FkProj/VSC/MeshCore/.pio/build/Xiao_nrf52_repeater_fota/firmware.zip}
export BL_REPO_ROOT="$R"

B1=feature/dfu-recover-on-usb
B2=feature/dfu-stall-timeout
B3=feature/dfu-retry-after-abort
B4=feature/dfu-serial-reboot-command

say() { printf '%s\n' "$*"; }

port()   { powershell -NoProfile -Command "((Get-PnpDevice -PresentOnly -Class Ports | Where-Object { \$_.InstanceId -like '*VID_${VID}*' }).FriendlyName -replace '.*\((COM\d+)\).*','\$1') -join ','" 2>/dev/null | tr -d '\r'; }
pid_of() { powershell -NoProfile -Command "((Get-PnpDevice -PresentOnly | Where-Object { \$_.InstanceId -like '*VID_${VID}*' -and \$_.InstanceId -notlike '*MI_*' }).InstanceId -replace '.*(PID_\w+).*','\$1') -join ','" 2>/dev/null | tr -d '\r'; }
has_msc() { [ -n "$(powershell -NoProfile -Command "if (Get-PnpDevice -PresentOnly | Where-Object { \$_.InstanceId -like '*VID_${VID}*MI_02*' }) { 'y' }" 2>/dev/null | tr -d '\r')" ]; }
# The application and the bootloader use different product IDs, which is the only way to tell
# them apart here - there is no SWD to read the program counter or the settings page.
in_app() { [ "$(pid_of)" = "PID_8044" ]; }
in_bl()  { [ "$(pid_of)" = "PID_0045" ]; }

wait_for() { local d=$((SECONDS + $1)); shift; while [ $SECONDS -lt $d ]; do eval "$@" && return 0; sleep 0.5; done; return 1; }

touch1200() {  # application -> serial DFU
  local p; p=$(port); [ -z "$p" ] && return 1
  python3 - "$p" <<'PY'
import serial, sys, time
s = serial.Serial(sys.argv[1], 1200, write_timeout=1)
s.dtr = False
time.sleep(0.2)
s.close()
PY
  wait_for 20 in_bl
}

build_case() {
  local case=$1 branches=
  case $case in
    pr1) branches=$B1 ;; pr2) branches=$B2 ;; pr3) branches=$B3 ;; pr4) branches=$B4 ;;
    pr1+pr2) branches="$B1 $B2" ;; pr2+pr3) branches="$B2 $B3" ;; pr1+pr3) branches="$B1 $B3" ;;
    all) branches="$B1 $B2 $B3 $B4" ;;
    *) say "unknown case $case"; return 1 ;;
  esac
  git -C "$R" config core.autocrlf false
  local n=0; for b in $branches; do n=$((n+1)); done
  if [ "$n" = 1 ]; then
    git -C "$R" checkout -f "$branches" --quiet || return 1
  else
    git -C "$R" checkout -f -B tmp/xiao-case upstream/dev --quiet || return 1
    for b in $branches; do git -C "$R" merge --no-edit -q "$b" || { say "  !! conflict in $b"; return 1; }; done
  fi
  ( cd "$R" && make BOARD=$BOARD clean >/dev/null 2>&1 && make BOARD=$BOARD -j8 >/tmp/xiao_build.log 2>&1 ) \
    || { say "  !! build failed"; tail -5 /tmp/xiao_build.log; return 1; }
  git -C "$R" checkout -f feature/serial-dfu-auto-recovery --quiet
  git -C "$R" config core.autocrlf true
  ZIP=$(ls "$R"/_build/build-$BOARD/*_s140_*.zip 2>/dev/null | head -1)
  [ -n "$ZIP" ] || { say "  !! no SD+BL package produced"; return 1; }
  say "  built $(grep -oE 'FLASH: +[0-9]+ B' /tmp/xiao_build.log | head -1), package $(basename "$ZIP")"
}

install_bl() {
  in_bl || touch1200 || { say "  !! could not reach DFU to install the bootloader"; return 1; }
  local p; p=$(port)
  say "  installing the bootloader over serial DFU on $p (SD+BL, ends in ACTIVATE_N_RESET)"
  adafruit-nrfutil --verbose dfu serial --package "$ZIP" -p "$p" -b 115200 >/tmp/xiao_bl.log 2>&1
  grep -q "Device programmed" /tmp/xiao_bl.log || { say "  !! bootloader update failed"; tail -4 /tmp/xiao_bl.log; return 1; }
  say "  bootloader programmed, waiting to see where it lands"
  sleep 12
}

restore_app() {
  # The SD+BL staging destroyed the application, so put it back over whatever transport came up.
  if wait_for 25 in_bl && has_msc; then
    say "  landed in USB DFU with mass storage - restoring the application over serial DFU"
    python3 "$S/dfu_serial.py" --port "$(port)" --pkg "$APP_PKG" >/tmp/xiao_app.log 2>&1
  elif in_bl; then
    say "  landed in serial-only DFU - restoring the application over serial DFU"
    python3 "$S/dfu_serial.py" --port "$(port)" --pkg "$APP_PKG" >/tmp/xiao_app.log 2>&1
  else
    say "  no USB - assuming BLE OTA recovery, restoring the application over BLE"
    python3 "$S/ble_dfu_flash.py" --name "$BLE_NAME" --pkg "$APP_PKG" >/tmp/xiao_app.log 2>&1
  fi
  sleep 10
  if wait_for 40 in_app; then say "  application restored and running (PID_8044)"
  else say "  !! application did not come up: $(tail -3 /tmp/xiao_app.log | tr '\n' ' ')"; return 1; fi
}

case=${1:?usage: xiao_bl_case.sh <case>}
say "================================================================ XIAO: $case"
say "  before: pid=$(pid_of) port=$(port) msc=$(has_msc && echo yes || echo no)"
build_case "$case" && install_bl && restore_app
say "  after:  pid=$(pid_of) port=$(port) msc=$(has_msc && echo yes || echo no)"
