#!/usr/bin/env python3
"""Force bank_0 = BANK_INVALID_APP in the bootloader settings page.

Synthetic shortcut for the state an interrupted serial/USB DFU leaves behind
(bootloader.c: DFU_BANK_0_ERASED -> bank_0 = BANK_INVALID_APP). Faster and more
deterministic than aborting a real transfer; use the real abort for end-to-end runs.
"""
import subprocess
import sys

SETTINGS_ADDR = 0x000FF000


def nrfjprog(*args):
    subprocess.run(["nrfjprog", "-f", "nrf52", *args], check=True)


def main():
    # Flash: must erase the page before writing.
    nrfjprog("--erasepage", hex(SETTINGS_ADDR))
    # word0 = bank_0(u16)=0x00FF | bank_0_crc(u16)=0x0000
    nrfjprog("--memwr", hex(SETTINGS_ADDR), "--val", "0x000000FF")
    # word1 = bank_1(u16)=0x00FF
    nrfjprog("--memwr", hex(SETTINGS_ADDR + 4), "--val", "0x000000FF")
    print("bank_0 = BANK_INVALID_APP written")
    return 0


if __name__ == "__main__":
    sys.exit(main())
