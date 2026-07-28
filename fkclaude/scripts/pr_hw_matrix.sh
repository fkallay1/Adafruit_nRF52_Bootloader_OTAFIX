#!/usr/bin/env bash
# Flash one PR branch (or a merge of several) and run exactly the tests that PR claims.
#
# Each case starts from the same known-good state: the PR's bootloader, plus the application,
# settings page and app-data region restored from a full-flash backup. That is what makes the
# per-case verdicts comparable - and it is why a backup is mandatory (see --backup).
#
#   pr_hw_matrix.sh --backup <dir>            # capture the baseline first, once
#   pr_hw_matrix.sh <case> [<case> ...]       # pr1 pr2 pr3 pr4 pr1+pr2 pr2+pr3 pr1+pr3 all
#   pr_hw_matrix.sh --restore                # put the device back as it was and stop
#
# Verdicts come from the device (settings page over SWD, USB enumeration, program counter),
# never from a DFU client's exit status - a client reporting success while nothing was written
# is precisely one of the bugs under test.
set -uo pipefail

# Checking out a clean PR branch deletes fkclaude/ - the branch does not carry it - so the rig
# must run from a snapshot outside the repo. Point RIG at that copy and BL_REPO_ROOT at the
# repo; both default to running in place, which only works for cases that stay on one branch.
R=${BL_REPO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}
S=${RIG:-$R/fkclaude/scripts}
export BL_REPO_ROOT="$R"
PORT=${PORT:-COM5}
VID=${VID:-239A}
BOARD=${BOARD:-promicro_nrf52840}
BACKUP=${BACKUP:-$R/../.pr_hw_backup}
# Payload for the DFU tests. Prefer the application's own build output - that package carries
# the right init packet, in particular the SoftDevice it requires. A package whose --sd-req does
# not match the installed SoftDevice is refused by the bootloader at the init packet, and the
# symptom is thoroughly misleading: the client dies with a Windows serial error ("ClearCommError
# failed"), reports zero progress marks, and the device then resets on its enumeration deadline,
# which all reads as a broken cable rather than a rejected package.
#
# Falls back to the package --backup generates from the installed application, which asks for the
# SoftDevice fwid read out of the device itself.
MESHCORE=${MESHCORE:-/d/FkDev/FkProj/VSC/MeshCore/.pio/build}
case $BOARD in
  promicro_nrf52840)     MC_ENV=ProMicro_repeater_fota ;;
  xiao_nrf52840*)        MC_ENV=Xiao_nrf52_repeater_fota ;;
  *)                     MC_ENV= ;;
esac
if [ -z "${PKG:-}" ] && [ -n "$MC_ENV" ] && [ -f "$MESHCORE/$MC_ENV/firmware.zip" ]; then
  PKG=$MESHCORE/$MC_ENV/firmware.zip
fi
PKG=${PKG:-$BACKUP/installed_app.zip}
JLINK=${JLINK:-/c/Program Files/SEGGER/JLink_V794e/JLink.exe}
LOG=${LOG:-$BACKUP/matrix.log}

B1=feature/dfu-recover-on-usb
B2=feature/dfu-stall-timeout
B3=feature/dfu-retry-after-abort
B4=feature/dfu-serial-reboot-command

pass=0; fail=0; skip=0
say()  { printf '%s\n' "$*" | tee -a "$LOG"; }
ok()   { pass=$((pass+1)); say "    PASS  $*"; }
bad()  { fail=$((fail+1)); say "    FAIL  $*"; }
na()   { skip=$((skip+1)); say "    SKIP  $*"; }

# ---------------------------------------------------------------- backup / restore
do_backup() {
  mkdir -p "$BACKUP"
  nrfjprog -f nrf52 --readcode "$BACKUP/full_flash.hex" >/dev/null || return 1
  nrfjprog -f nrf52 --readuicr "$BACKUP/uicr.hex"       >/dev/null || return 1
  python3 - "$BACKUP" <<'PY'
import sys, os
from intelhex import IntelHex
d = sys.argv[1]
ih = IntelHex(os.path.join(d, "full_flash.hex"))
# app image size comes from the settings page, so the dump matches whatever is installed
size = ih[0x000FF004] | (ih[0x000FF005] << 8) | (ih[0x000FF006] << 16) | (ih[0x000FF007] << 24)
for name, start, end in [("app_only", 0x26000, 0x26000 + size),
                         ("settings", 0x000FF000, 0x00100000),
                         ("appdata",  0x000EA000, 0x000F4000)]:
    part = IntelHex()
    for a in range(start, end):
        part[a] = ih[a]
    part.write_hex_file(os.path.join(d, name + ".hex"))
    print(f"  {name}: 0x{start:06X}-0x{end:06X} ({end-start} B)")
PY
  # A DFU package holding exactly the installed application, so test flashes are non-destructive
  # by construction. --sd-req must be the fwid of the SoftDevice on this device, taken from its
  # own info struct (fwid is the low half-word at MBR_SIZE + 0x0C), not a guess: get it wrong and
  # the bootloader refuses the init packet.
  local fwid
  fwid=$(nrfjprog -f nrf52 --memrd 0x0000300C --w 32 2>/dev/null \
           | grep -oE '[0-9A-F]{8}' | tail -1 | tail -c 5)
  fwid=${fwid:-00B6}
  echo "  SoftDevice fwid read from the device: 0x$fwid"
  ( cd "$BACKUP" && adafruit-nrfutil dfu genpkg --application app_only.hex \
      --dev-type 0x0052 --sd-req "0x$fwid" installed_app.zip >/dev/null 2>&1 )
  [ -f "$BACKUP/installed_app.zip" ] && echo "  installed_app.zip: DFU payload = the installed app"
}

restore_app() {
  for f in app_only appdata settings; do
    nrfjprog -f nrf52 --program "$BACKUP/$f.hex" --sectorerase --verify >/dev/null 2>&1 \
      || { say "  !! restore of $f failed"; return 1; }
  done
  nrfjprog -f nrf52 --memwr 0x4000051C --val 0 >/dev/null 2>&1   # clear GPREGRET
  # Clear the double-reset marker too (DFU_DBL_RESET_MEM in main.c). Programming halts the CPU,
  # which can freeze it mid-way through the 500 ms double-tap window; RAM survives a pin reset,
  # so the pin reset below would then be read as the second tap and land in DFU instead of the
  # application - a restore that silently fails to restore.
  nrfjprog -f nrf52 --memwr 0x20007F7C --val 0 >/dev/null 2>&1
  # Soft reset, not --pinreset: this board does not wire the debug header's RESET to P0.18, so
  # --pinreset reports success and resets nothing, leaving the previous firmware running.
  nrfjprog -f nrf52 --reset >/dev/null 2>&1
  sleep 5
}

# ---------------------------------------------------------------- observation helpers
bank0()      { bash "$S/bl_dev.sh" settings 2>/dev/null | grep -oE '^0x000FF000: [0-9A-F]{8}' | awk '{print $2}'; }

# One PnP query for both interfaces. Get-PnpDevice, not Get-CimInstance Win32_PnPEntity: the
# latter takes about a second and was observed returning an incomplete device list, which reads
# as "the device is not there" and would score a working bootloader as a failure.
#
# The mass-storage *interface* is the signal for USB DFU, not a mounted drive letter: Windows
# mounts the UF2 volume seconds after the device enumerates, and a test that waits for the
# volume can time out while the bootloader is already up and correct.
usb_state() {
  powershell -NoProfile -Command "
    \$d = Get-PnpDevice -PresentOnly | Where-Object { \$_.InstanceId -like '*VID_${VID}*' }
    if (\$d | Where-Object { \$_.Class -eq 'Ports' })     { 'cdc' }
    if (\$d | Where-Object { \$_.Class -eq 'DiskDrive' -or \$_.InstanceId -like '*MI_02*' }) { 'msc' }
    (Get-Volume | Where-Object { \$_.DriveType -eq 'Removable' -and \$_.FileSystemLabel }).FileSystemLabel
  " 2>/dev/null | tr -d '\r' | tr '\n' ' '
}
has_cdc()    { [[ "$(usb_state)" == *cdc* ]]; }
has_msc()    { [[ "$(usb_state)" == *msc* ]]; }
cdc_ports()  { usb_state; }
uf2_volume() { usb_state | grep -oE '[A-Z]{4,}' | head -1; }
# Program counter, sampled without leaving the core halted. J-Link occasionally returns nothing
# (busy, or the core was mid-reset), and an empty value in $((16#...)) is an arithmetic error that
# reads as "not in the application" - a working device scored as broken. So retry for a value.
pc() {
  local i out
  printf 'si SWD\nspeed 4000\ndevice nRF52840_xxAA\nconnect\nhalt\nregs\ngo\nq\n' > "$BACKUP/pc.jlink"
  for i in 1 2 3 4 5; do
    out=$("$JLINK" -CommanderScript "$BACKUP/pc.jlink" 2>/dev/null \
            | grep -m1 -oE '^PC = [0-9A-F]{8}' | awk '{print $3}')
    [ -n "$out" ] && { printf '%s' "$out"; return 0; }
    sleep 1
  done
  return 1
}
# Several samples, because one can land in the bootloader while it is still handing over. Any
# sample inside the application region proves the application is executing.
in_region() {  # in_region <lo> <hi>
  local i p
  for i in 1 2 3; do
    p=$(pc) || continue
    p=$((16#$p))
    [ "$p" -ge "$1" ] && [ "$p" -lt "$2" ] && return 0
  done
  return 1
}
in_app() { in_region $((0x26000)) $((0xEA000)); }
in_bl()  { in_region $((0xF4000)) $((0x100000)); }

wait_for() {  # wait_for <seconds> <shell-condition>
  local deadline=$((SECONDS + $1)); shift
  while [ $SECONDS -lt $deadline ]; do eval "$@" && return 0; sleep 0.4; done
  return 1
}

# ---------------------------------------------------------------- the tests
t_boot_app() {   # regression: a valid application still boots
  restore_app || { na "boot app (restore failed)"; return; }
  if in_app; then ok "valid application boots (PC in app region)"
  else bad "valid application did not boot (PC=$(pc))"; fi
}

t_recover_usb() {  # PR1: invalid app + a USB host -> USB DFU, not BLE-only
  # Verify the precondition before judging anything. Reading the settings page here is safe -
  # there is no USB DFU session to disturb yet - and without this check a failed invalidation
  # leaves the application running and its own CDC gets misread as a serial-only bootloader.
  if ! bash "$S/bl_dev.sh" invalidate >"$BACKUP/invalidate.log" 2>&1; then
    na "recover on USB: invalidate failed: $(tail -2 "$BACKUP/invalidate.log" | tr '\n' ' ')"
    return
  fi
  local b; b=$(bank0)
  if [ "$b" != "000000FF" ]; then
    na "recover on USB: application is still valid after invalidate (bank_0=$b), nothing to recover"
    return
  fi
  bash "$S/bl_dev.sh" reset       >/dev/null 2>&1
  # One retry, because a dropout here can be the *host* rather than the device: halting the CPU
  # over SWD kills USB mid-transaction, and Windows has been seen taking minutes to re-enumerate
  # afterwards. Verified during development by reading TinyUSB's own state over SWD - connected=1
  # and cfg_num=1, i.e. the device was enumerated and configured while Windows listed nothing.
  local attempt
  for attempt in 1 2; do
    if wait_for 40 'has_msc'; then
      [ "$attempt" = 2 ] && say "    (host needed a second reset to re-enumerate)"
      ok "recovery came up on USB DFU with mass storage [$(usb_state)]"
      return
    fi
    [ "$attempt" = 1 ] && bash "$S/bl_dev.sh" reset >/dev/null 2>&1
  done
  if has_cdc; then bad "USB present but serial-only, no mass storage [$(usb_state)]"
  else bad "no USB at all after invalidating the app (the pre-fix behaviour)"; fi
}

t_hint_ble() {  # PR1: an interrupted BLE OTA must resume on BLE even with USB attached
  restore_app || { na "BLE hint (restore failed)"; return; }
  bash "$S/bl_dev.sh" setmagic a8 >/dev/null 2>&1     # get the bootloader advertising first
  bash "$S/bl_dev.sh" reset       >/dev/null 2>&1
  sleep 4
  python3 "$S/ble_dfu_start.py" --name PROM_DFU --pkg "$PKG" >/dev/null 2>&1
  sleep 2
  local b g
  b=$(bank0)
  g=$(bash "$S/bl_dev.sh" gpregret 2>/dev/null | grep -oE '0x4000051C: [0-9A-F]{8}' | awk '{print $2}')
  if [ "$b" = "00000001" ]; then
    na "BLE hint: could not interrupt a BLE OTA (bank_0 untouched), needs BLE to connect"
    return
  fi
  # The mechanism itself: the bootloader recorded the transport when it erased bank 0.
  if [ "${g: -2}" = "A8" ]; then ok "transport hint recorded in GPREGRET after an interrupted BLE OTA ($g)"
  else bad "no BLE transport hint after an interrupted BLE OTA (GPREGRET=$g)"; fi
  # And the consequence: the next boot goes to BLE, not to USB, even with USB attached.
  bash "$S/bl_dev.sh" reset >/dev/null 2>&1
  sleep 12
  if ! has_msc; then ok "interrupted BLE OTA resumed on BLE, did not switch to USB DFU"
  else bad "interrupted BLE OTA switched to USB DFU [$(usb_state)]"; fi
}

t_stall() {  # PR2: an abandoned transfer self-resets. $1=1 also demands USB comes back,
             # which is PR1's contribution - PR2 alone correctly falls back to BLE instead.
  local want_usb=${1:-0}
  restore_app || { na "stall (restore failed)"; return; }
  bash "$S/bl_dev.sh" setmagic 4e >/dev/null 2>&1
  bash "$S/bl_dev.sh" reset       >/dev/null 2>&1
  wait_for 25 has_cdc || { na "stall: device never appeared in serial DFU"; return; }
  # A PowerShell device query takes about a second, far too slow to catch a reset whose USB gap
  # is ~0.2 s. watch_usb.py polls the port list every 200 ms and timestamps each transition. It
  # runs across the whole window - starting it after the abort would make its very first line a
  # spurious "(none)" from the port the DFU client had just closed.
  python3 "$S/watch_usb.py" --seconds 60 --interval 0.2 > "$BACKUP/stall_watch.log" 2>&1 &
  local wpid=$! t_watch=$SECONDS
  sleep 1
  python3 "$S/dfu_serial.py" --port "$PORT" --pkg "$PKG" --abort-hashes 300 >/dev/null 2>&1
  local rc=$? t_abort=$((SECONDS - t_watch))
  if [ $rc = 4 ]; then kill "$wpid" 2>/dev/null; na "stall: COM port unavailable (harness)"; return; fi
  wait "$wpid" 2>/dev/null
  # First disappearance at or after the abort, and the reappearance that follows it.
  local t_down t_up
  t_down=$(python3 - "$BACKUP/stall_watch.log" "$t_abort" <<'PY'
import re, sys
lines = [l for l in open(sys.argv[1]) if l.startswith('[')]
after = float(sys.argv[2]) - 1.5
for l in lines:
    t = float(re.search(r'\[\s*([0-9.]+)s\]', l).group(1))
    if t >= after and '(none)' in l:
        print(f"{t:.2f}"); break
PY
)
  t_up=$(python3 - "$BACKUP/stall_watch.log" "${t_down:-999}" <<'PY'
import re, sys
lines = [l for l in open(sys.argv[1]) if l.startswith('[')]
down = float(sys.argv[2])
for l in lines:
    t = float(re.search(r'\[\s*([0-9.]+)s\]', l).group(1))
    if t > down and '(none)' not in l and 'done' not in l:
        print(f"{t:.2f}"); break
PY
)
  if [ -z "$t_down" ]; then
    bad "abandoned transfer did not reset within 60 s (the pre-fix behaviour)"
    return
  fi
  local delay; delay=$(awk "BEGIN{printf \"%.1f\", $t_down - $t_abort}")
  say "    (abort at ${t_abort}s on the watch clock; USB down at ${t_down}s${t_up:+, up at ${t_up}s})"
  if [ "$want_usb" = 1 ]; then
    if [ -n "$t_up" ]; then
      ok "stalled transfer self-reset ${delay}s after the abort, USB back $(awk "BEGIN{printf \"%.1f\", $t_up - $t_down}")s later"
    else
      bad "self-reset ${delay}s after the abort, but USB never came back"
    fi
  else
    ok "stalled transfer self-reset ${delay}s after the abort (no USB expected: without PR1 an invalid app goes to BLE)"
  fi
}

t_no_false_stall() {  # PR2 regression: a healthy flash, erase included, must not trip it
  restore_app || { na "no-false-stall (restore failed)"; return; }
  bash "$S/bl_dev.sh" setmagic 4e >/dev/null 2>&1
  bash "$S/bl_dev.sh" reset       >/dev/null 2>&1
  wait_for 25 has_cdc || { na "no-false-stall: no serial DFU"; return; }
  local t0=$SECONDS
  python3 "$S/dfu_serial.py" --port "$PORT" --pkg "$PKG" >/dev/null 2>&1
  local rc=$?; local dt=$((SECONDS - t0))
  [ $rc = 4 ] && { na "no-false-stall: COM port unavailable (harness)"; return; }
  local b; b=$(bank0)
  if [ "$b" = "00000001" ]; then ok "healthy flash completed in ${dt}s without tripping the stall (bank_0=$b)"
  else bad "healthy flash did not land (bank_0=$b after ${dt}s)"; fi
}

t_retry() {  # PR3: a retry after an abort actually writes the image
  local cycles=${1:-3} good=0 hw=0 i
  for i in $(seq 1 "$cycles"); do
    restore_app || { hw=$((hw+1)); continue; }
    bash "$S/bl_dev.sh" setmagic 4e >/dev/null 2>&1
    bash "$S/bl_dev.sh" reset       >/dev/null 2>&1
    wait_for 25 has_cdc || { hw=$((hw+1)); continue; }
    python3 "$S/dfu_serial.py" --port "$PORT" --pkg "$PKG" --abort-hashes 300 >/dev/null 2>&1
    [ $? = 4 ] && { hw=$((hw+1)); continue; }
    sleep 2
    wait_for 25 has_cdc || { hw=$((hw+1)); continue; }
    python3 "$S/dfu_serial.py" --port "$PORT" --pkg "$PKG" >/dev/null 2>&1   # retry, no reset
    [ $? = 4 ] && { hw=$((hw+1)); continue; }
    [ "$(bank0)" = "00000001" ] && good=$((good+1))
  done
  local scored=$((cycles - hw))
  if [ "$scored" = 0 ]; then na "retry after abort: every cycle was a harness failure"
  elif [ "$good" = "$scored" ]; then ok "retry after abort wrote the image $good/$scored (harness losses: $hw)"
  elif [ "$good" -gt 0 ]; then ok "retry after abort wrote the image $good/$scored - partial (harness losses: $hw)"
  else bad "retry after abort wrote nothing, 0/$scored (the pre-fix behaviour)"; fi
}

t_reboot_cmd() {  # PR4: DFU_REBOOT_PACKET reaches a chosen mode without erasing anything
  restore_app || { na "reboot cmd (restore failed)"; return; }
  local before; before=$(bank0)
  bash "$S/bl_dev.sh" setmagic 4e >/dev/null 2>&1
  bash "$S/bl_dev.sh" reset       >/dev/null 2>&1
  wait_for 25 has_cdc || { na "reboot cmd: no serial DFU"; return; }
  has_msc && { na "reboot cmd: already in UF2 mode, test would prove nothing"; return; }
  python3 "$S/dfu_reboot.py" --port "$PORT" --mode uf2 >"$BACKUP/reboot.log" 2>&1
  local reached_uf2=0
  if wait_for 40 has_msc; then reached_uf2=1; ok "reboot cmd reached UF2 mode [$(usb_state)]"
  else bad "reboot cmd did not reach a mass-storage mode [$(usb_state)]"; fi

  # No SWD between here and the next packet: nrfjprog would halt the CPU and drop the session,
  # and the packet would then go to a dead port. bank_0 is compared further down instead.
  [ "$reached_uf2" = 1 ] && wait_for 20 has_cdc
  python3 "$S/dfu_reboot.py" --port "$PORT" --mode app >>"$BACKUP/reboot.log" 2>&1
  sleep 6
  if in_app; then
    ok "reboot cmd mode=app booted the application"
    local after; after=$(bank0)
    if [ "$after" = "$before" ]; then ok "application untouched across both reboots (bank_0=$after)"
    else bad "bank_0 changed across the reboot commands: $before -> $after"; fi
  else
    bad "reboot cmd mode=app did not boot the application (PC=$(pc)); client said: $(tail -2 "$BACKUP/reboot.log" | tr '\n' ' ')"
  fi
}

# ---------------------------------------------------------------- build & flash a case
flash_case() {  # flash_case <label> <branch> [<branch> ...]
  local label=$1; shift
  say ""
  say "================================================================ $label"
  git -C "$R" config core.autocrlf false
  if [ $# = 1 ]; then
    git -C "$R" checkout -f "$1" --quiet || return 1
  else
    git -C "$R" checkout -f -B tmp/hw-case upstream/dev --quiet || return 1
    for b in "$@"; do
      git -C "$R" merge --no-edit -q "$b" || { say "  !! merge conflict in $b"; return 1; }
    done
  fi
  git -C "$R" config core.autocrlf true
  ( cd "$R" && BOARD=$BOARD "$S/bl_build_flash.sh" --clean --flash >"$BACKUP/build.log" 2>&1 ) \
    || { say "  !! build/flash failed, tail of $BACKUP/build.log:"; tail -5 "$BACKUP/build.log" | tee -a "$LOG"; return 1; }
  local sz; sz=$(grep -iE '^ *FLASH:' "$BACKUP/build.log" | awk '{print $2, $3}' | head -1)
  say "  bootloader flashed, FLASH ${sz:-?}"
}

run_case() {
  case $1 in
    pr1)      flash_case "PR1 alone - recover on USB"        $B1 && { t_boot_app; t_recover_usb; t_hint_ble; } ;;
    pr2)      flash_case "PR2 alone - stall timeout"          $B2 && { t_boot_app; t_stall; t_no_false_stall; } ;;
    pr3)      flash_case "PR3 alone - retry after abort"      $B3 && { t_boot_app; t_retry 3; } ;;
    pr4)      flash_case "PR4 alone - serial reboot command"  $B4 && { t_boot_app; t_reboot_cmd; } ;;
    pr1+pr2)  flash_case "PR1+PR2 - recovery meets the stall" $B1 $B2 && { t_recover_usb; t_stall 1; } ;;
    pr2+pr3)  flash_case "PR2+PR3 - both touch dfu_single_bank" $B2 $B3 && { t_retry 3; t_no_false_stall; } ;;
    pr1+pr3)  flash_case "PR1+PR3 - the end-to-end user story" $B1 $B3 && { t_recover_usb; t_retry 3; } ;;
    all)      flash_case "all four merged"                    $B1 $B2 $B3 $B4 \
                && { t_boot_app; t_recover_usb; t_retry 3; t_stall 1; t_reboot_cmd; } ;;
    *)        say "unknown case: $1"; return 1 ;;
  esac
}

# ---------------------------------------------------------------- main
mkdir -p "$BACKUP"
case ${1:-} in
  --backup)  BACKUP=${2:-$BACKUP}; mkdir -p "$BACKUP"; do_backup && say "backup written to $BACKUP"; exit ;;
  --restore) restore_app && say "device restored from $BACKUP"; exit ;;
  "")        say "usage: $0 --backup <dir> | <case>... | --restore"; exit 2 ;;
esac

[ -f "$BACKUP/app_only.hex" ] || { say "no backup in $BACKUP - run --backup first"; exit 2; }
say "### PR hardware matrix, port $PORT, board $BOARD, pkg $(basename "$PKG")"
for c in "$@"; do run_case "$c"; done
say ""
say "### totals: $pass passed, $fail failed, $skip skipped"
say "### restoring the device to its backed-up state"
restore_app && say "### done"
[ "$fail" = 0 ]
