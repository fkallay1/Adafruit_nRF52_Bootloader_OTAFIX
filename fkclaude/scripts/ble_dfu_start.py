#!/usr/bin/env python3
"""Open a Nordic legacy (SDK11) BLE DFU session and abandon it mid-flight.

Just enough of the protocol to reproduce an interrupted BLE OTA: START_DFU plus
the image-size packet is what makes the bootloader erase bank 0, which is the
point where it records the transport it is updating over. We then walk away
without finishing, exactly like a phone going out of range.

  python fkclaude/scripts/ble_dfu_start.py --name PROM_DFU --pkg firmware.zip
  python fkclaude/scripts/ble_dfu_start.py --name PROM_DFU --pkg firmware.zip --send-init

Exit 0 if the bootloader accepted START_DFU.
"""
import argparse
import asyncio
import struct
import sys
import zipfile

from bleak import BleakClient, BleakScanner

DFU_SERVICE = "00001530-1212-efde-1523-785feabcd123"
DFU_CONTROL = "00001531-1212-efde-1523-785feabcd123"
DFU_PACKET = "00001532-1212-efde-1523-785feabcd123"

OP_START_DFU = 0x01
OP_INIT_PARAMS = 0x02
UPDATE_MODE_APP = 0x04
RESP_OPCODE = 0x10
RESP_SUCCESS = 0x01


def read_pkg(path):
    """Return (app_bin_size, init_packet_bytes) from an adafruit-nrfutil zip."""
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        bin_name = next(n for n in names if n.endswith(".bin"))
        dat_name = next((n for n in names if n.endswith(".dat")), None)
        app = z.read(bin_name)
        init = z.read(dat_name) if dat_name else b""
    return len(app), init


async def run(name, size, init, send_init):
    print(f"scanning for {name!r} ...", flush=True)
    dev = await BleakScanner.find_device_by_name(name, timeout=20.0)
    if dev is None:
        print("device not found - is it advertising in BLE DFU mode?", file=sys.stderr)
        return 2
    print(f"found {dev.address}, connecting", flush=True)

    async with BleakClient(dev) as client:
        got = asyncio.Queue()
        await client.start_notify(DFU_CONTROL,
                                 lambda _c, d: got.put_nowait(bytes(d)))

        print(f"START_DFU (application, {size} bytes)", flush=True)
        await client.write_gatt_char(DFU_CONTROL,
                                     bytes([OP_START_DFU, UPDATE_MODE_APP]),
                                     response=True)
        # sizes: softdevice, bootloader, application
        await client.write_gatt_char(DFU_PACKET, struct.pack("<III", 0, 0, size),
                                     response=False)

        resp = await asyncio.wait_for(got.get(), timeout=15.0)
        print("response:", resp.hex(), flush=True)
        ok = len(resp) >= 3 and resp[0] == RESP_OPCODE and resp[2] == RESP_SUCCESS
        if not ok:
            print("bootloader rejected START_DFU", file=sys.stderr)
            return 3
        print("START_DFU accepted -> bank 0 is being erased", flush=True)

        if send_init and init:
            print(f"sending init packet ({len(init)} bytes)", flush=True)
            await client.write_gatt_char(DFU_CONTROL,
                                         bytes([OP_INIT_PARAMS, 0x00]), response=True)
            await client.write_gatt_char(DFU_PACKET, init, response=False)
            await client.write_gatt_char(DFU_CONTROL,
                                         bytes([OP_INIT_PARAMS, 0x01]), response=True)
            try:
                print("response:", (await asyncio.wait_for(got.get(), 15.0)).hex(),
                      flush=True)
            except asyncio.TimeoutError:
                print("(no init response)", flush=True)

        print(">>> abandoning the session (simulated interrupted BLE OTA)", flush=True)
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="PROM_DFU")
    ap.add_argument("--pkg", required=True)
    ap.add_argument("--send-init", action="store_true")
    a = ap.parse_args()
    size, init = read_pkg(a.pkg)
    return asyncio.run(run(a.name, size, init, a.send_init))


if __name__ == "__main__":
    sys.exit(main())
