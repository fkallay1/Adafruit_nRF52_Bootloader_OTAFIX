#!/usr/bin/env python3
"""Ask a bootloader in serial DFU mode to reboot into a chosen DFU mode.

Uses DFU_REBOOT_PACKET (0x06), a local extension to the Nordic legacy serial DFU protocol.
The serial transport otherwise has no equivalent of the BLE transport's BLE_DFU_SYS_RESET,
so the only ways to reach UF2 mode (mass storage) were a physical double tap or destroying
the application to force a recovery boot. This does it non-destructively - the application
is left untouched.

  python fkclaude/scripts/dfu_reboot.py --port COM5 --mode uf2
  python fkclaude/scripts/dfu_reboot.py --port COM5 --mode serial
  python fkclaude/scripts/dfu_reboot.py --port COM5 --mode ota
  python fkclaude/scripts/dfu_reboot.py --port COM5 --mode app      # plain reset, boots the app

The device must already be in serial DFU (1200-baud touch, double tap, or a recovery boot).
A bootloader that predates the extension ignores packet type 0x06 entirely, so this is a
safe probe: if nothing re-enumerates, the device has an older bootloader.

Exit 0 if the packet was sent (a reboot is not acknowledged - the device is gone).
"""
import argparse
import importlib.util
import os
import sys
import time

# Reuse the HCI/SLIP framing from the esp32 project's reference tool rather than
# reimplementing it, so the on-wire format cannot drift between the two.
NRF_DFU_PY = os.environ.get(
    "NRF_DFU_PY", r"D:\FkDev\FkProj\VSC\esp32-s3_USBIP\tools\nrf_dfu.py")

MODES = {"uf2": 0x57, "serial": 0x4E, "ota": 0xA8, "app": 0x00}

# Local packet types live at 0xF0+; Nordic's legacy DFU only defines 0x00..0x05, so a high
# value is unmistakably a local extension and cannot collide if upstream ever extends.
DFU_REBOOT_PACKET = 0xF6


def load_framing(path):
    spec = importlib.util.spec_from_file_location("nrf_dfu_ref", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", required=True)
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--mode", choices=sorted(MODES), default="uf2")
    a = ap.parse_args()

    if not os.path.isfile(NRF_DFU_PY):
        print(f"framing reference not found: {NRF_DFU_PY}", file=sys.stderr)
        print("set NRF_DFU_PY to point at the esp32 project's tools/nrf_dfu.py",
              file=sys.stderr)
        return 2

    ref = load_framing(NRF_DFU_PY)
    import serial

    # 4-byte packet type followed by a full 32-bit word for the mode. The bootloader
    # derives its payload length as (total_len / 4) - 1 words, so a 5-byte payload rounds
    # down to zero words and the mode would be silently ignored (which just resets).
    payload = bytes([DFU_REBOOT_PACKET, 0, 0, 0, MODES[a.mode], 0, 0, 0])
    pkt = ref.build_hci_packet(1, payload)          # seq 1 = start of a fresh session

    print(f"sending DFU_REBOOT_PACKET mode={a.mode} (0x{MODES[a.mode]:02X}) to {a.port}")
    with serial.Serial(a.port, a.baud, timeout=1) as s:
        s.write(pkt)
        s.flush()
        time.sleep(0.3)
    print("sent - the device reboots without acknowledging, so no reply is expected")
    return 0


if __name__ == "__main__":
    sys.exit(main())
