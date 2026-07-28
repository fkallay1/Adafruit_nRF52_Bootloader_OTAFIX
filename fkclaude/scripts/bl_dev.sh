#!/bin/sh
# Device introspection / control helpers over J-Link (nrfjprog).
# Everything the DFU-recovery test matrix needs to *observe* state instead of guess.
#
# WARNING: nrfjprog --memrd halts the CPU. Doing that while the bootloader has a
# live USB DFU session kills the enumeration - the COM port vanishes and the device
# then looks like it is in neither USB nor BLE mode, which is easy to misread as a
# bootloader bug. Observe USB/BLE FIRST, read memory afterwards, or reset after
# reading. Never interleave memory reads with a USB DFU transfer.
#
#   fkclaude/scripts/bl_dev.sh state        # settings page + GPREGRET + app vectors, decoded
#   fkclaude/scripts/bl_dev.sh settings     # raw settings page dump
#   fkclaude/scripts/bl_dev.sh gpregret     # raw GPREGRET / GPREGRET2
#   fkclaude/scripts/bl_dev.sh setmagic 4e  # write GPREGRET (4e=serial-only, 57=uf2, a8=ota, 6d=skip)
#   fkclaude/scripts/bl_dev.sh reset        # soft reset (GPREGRET retained)
#   fkclaude/scripts/bl_dev.sh pinreset     # pin reset (GPREGRET retained, RESETREAS=RESETPIN)
#   fkclaude/scripts/bl_dev.sh dfu-serial   # setmagic 4e + reset  -> come up in serial DFU
#   fkclaude/scripts/bl_dev.sh invalidate   # force bank_0 = INVALID_APP (simulates aborted flash)
#   fkclaude/scripts/bl_dev.sh recover      # nrfjprog --recover + reflash known-good BL+SD
#   fkclaude/scripts/bl_dev.sh ports        # list nRF-looking COM ports
set -e

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=${BL_REPO_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}
cd "$REPO_ROOT"
. "$SCRIPT_DIR/win_env.sh"

SETTINGS_ADDR=0x000FF000
GPREGRET_ADDR=0x4000051C
APP_ADDR=0x00026000

cmd=${1:-state}; shift 2>/dev/null || true

case "$cmd" in
  settings)
    nrfjprog -f nrf52 --memrd $SETTINGS_ADDR --n 32
    ;;
  gpregret)
    nrfjprog -f nrf52 --memrd $GPREGRET_ADDR --n 8
    ;;
  state)
    echo "--- bootloader settings ($SETTINGS_ADDR) ---"
    nrfjprog -f nrf52 --memrd $SETTINGS_ADDR --n 16
    echo "--- GPREGRET / GPREGRET2 ($GPREGRET_ADDR) ---"
    nrfjprog -f nrf52 --memrd $GPREGRET_ADDR --n 8
    echo "--- app vector table ($APP_ADDR) ---"
    nrfjprog -f nrf52 --memrd $APP_ADDR --n 8
    echo "--- decoded ---"
    python3 "$SCRIPT_DIR/decode_state.py"
    ;;
  setmagic)
    val=${1:?usage: setmagic <hex byte>}
    nrfjprog -f nrf52 --memwr $GPREGRET_ADDR --val "0x$val"
    echo "GPREGRET = 0x$val"
    ;;
  reset)
    nrfjprog -f nrf52 --reset
    ;;
  pinreset)
    nrfjprog -f nrf52 --pinreset
    ;;
  dfu-serial)
    nrfjprog -f nrf52 --memwr $GPREGRET_ADDR --val 0x4E
    nrfjprog -f nrf52 --reset
    echo "requested serial-only DFU (GPREGRET=0x4E) + reset"
    ;;
  invalidate)
    # bank_0 (uint16 @ +0) = 0x00FF (BANK_INVALID_APP), keep bank_1 nibble/size as-is.
    # Page must be erased before write (flash), so rewrite word0 only via full page ops.
    python3 "$SCRIPT_DIR/invalidate_app.py"
    ;;
  recover)
    nrfjprog -f nrf52 --recover
    nrfjprog -f nrf52 --program .blenv/backup/knowngood_bl_s140.hex --chiperase --reset
    echo "recovered: known-good BL + SoftDevice flashed (app is gone -> expect DFU mode)"
    ;;
  ports)
    powershell.exe -NoProfile -Command "Get-CimInstance Win32_SerialPort | Where-Object { \$_.PNPDeviceID -like '*VID_239A*' } | Select-Object DeviceID,Description,PNPDeviceID | Format-List"
    ;;
  *)
    sed -n '2,20p' "$0"; exit 2 ;;
esac
