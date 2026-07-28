#!/usr/bin/env python3
"""Decode the nRF52840 bootloader settings page + GPREGRET into plain English.

Reads the device live via nrfjprog, so it reports what the chip actually holds
instead of what we think it holds.
"""
import re
import subprocess
import sys

SETTINGS_ADDR = 0x000FF000
GPREGRET_ADDR = 0x4000051C
APP_ADDR = 0x00026000

BANK_STATE = {
    0xFFFF: "EMPTY_FLASH",
    0x00FF: "BANK_INVALID_APP",
    0x0001: "BANK_VALID_APP",
    0x0002: "BANK_VALID_SD",
    0x0003: "BANK_VALID_BOOT",
}

MAGIC = {
    0x00: "(none)",
    0xB1: "DFU_MAGIC_OTA_APPJUM",
    0xA8: "DFU_MAGIC_OTA_RESET",
    0x4E: "DFU_MAGIC_SERIAL_ONLY_RESET",
    0x57: "DFU_MAGIC_UF2_RESET",
    0x6D: "DFU_MAGIC_SKIP",
}


def memrd(addr, nbytes):
    out = subprocess.run(
        ["nrfjprog", "-f", "nrf52", "--memrd", hex(addr), "--n", str(nbytes)],
        capture_output=True, text=True, check=True).stdout
    words = []
    for line in out.splitlines():
        m = re.match(r"^0x[0-9A-Fa-f]+:\s+((?:[0-9A-Fa-f]{8}\s*)+)", line)
        if m:
            words += [int(w, 16) for w in m.group(1).split()]
    return words


def main():
    s = memrd(SETTINGS_ADDR, 16)
    g = memrd(GPREGRET_ADDR, 8)
    app = memrd(APP_ADDR, 8)

    bank_0 = s[0] & 0xFFFF
    bank_0_crc = (s[0] >> 16) & 0xFFFF
    bank_1 = s[1] & 0xFFFF
    bank_0_size = s[2]

    print(f"bank_0       = 0x{bank_0:04X}  {BANK_STATE.get(bank_0, '?')}")
    print(f"bank_0_crc   = 0x{bank_0_crc:04X}"
          + ("   (0 => boot-time CRC check DISABLED)" if bank_0_crc == 0 else ""))
    print(f"bank_1       = 0x{bank_1:04X}  {BANK_STATE.get(bank_1, '?')}")
    print(f"bank_0_size  = {bank_0_size} (0x{bank_0_size:X})")

    gpregret = g[0] & 0xFF
    print(f"GPREGRET     = 0x{gpregret:02X}  {MAGIC.get(gpregret, '(unknown)')}")
    print(f"GPREGRET2    = 0x{g[1] & 0xFF:02X}")

    empty = app[0] == 0xFFFFFFFF and app[1] == 0xFFFFFFFF
    print(f"app@0x26000  = SP 0x{app[0]:08X} PC 0x{app[1]:08X}"
          f"{'  (ERASED)' if empty else ''}")

    valid = (bank_0 == 0x0001) and not empty
    print(f"=> bootloader_app_is_valid() would return: {valid}")
    if not valid:
        print("=> !valid_app: bootloader will enter DFU recovery mode")
    return 0


if __name__ == "__main__":
    sys.exit(main())
