#!/usr/bin/env python3
"""Flash a firmware package over BLE using Nordic legacy (SDK11) DFU.

Exists so "BLE OTA still works" can be verified from this machine instead of
needing a phone with nRF Connect. Uses packet receipt notifications for flow
control, which the bootloader relies on to avoid being overrun.

  python fkclaude/scripts/ble_dfu_flash.py --name PROM_DFU --pkg firmware.zip
"""
import argparse
import asyncio
import struct
import sys
import time
import zipfile

from bleak import BleakClient, BleakScanner

DFU_CONTROL = "00001531-1212-efde-1523-785feabcd123"
DFU_PACKET = "00001532-1212-efde-1523-785feabcd123"

PROC_START, PROC_INIT, PROC_RECEIVE_FW, PROC_VALIDATE, PROC_PRN_REQ = 1, 2, 3, 4, 8
OP_ACTIVATE_N_RESET = 5
RESP = 0x10
PRN = 0x11
SUCCESS = 0x01
UPDATE_MODE_APP = 0x04


def read_pkg(path):
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        app = z.read(next(n for n in names if n.endswith(".bin")))
        dat = next((n for n in names if n.endswith(".dat")), None)
        init = z.read(dat) if dat else b""
    return app, init


class Dfu:
    def __init__(self, client):
        self.c = client
        self.resp = asyncio.Queue()
        self.prn = asyncio.Queue()

    def on_notify(self, _char, data):
        data = bytes(data)
        if data and data[0] == PRN:
            self.prn.put_nowait(data)
        else:
            self.resp.put_nowait(data)

    async def expect(self, proc, timeout=30.0):
        r = await asyncio.wait_for(self.resp.get(), timeout)
        if not (len(r) >= 3 and r[0] == RESP and r[1] == proc and r[2] == SUCCESS):
            raise RuntimeError(f"procedure {proc} failed: {r.hex()}")
        return r

    async def cp(self, payload):
        await self.c.write_gatt_char(DFU_CONTROL, bytes(payload), response=True)

    async def pkt(self, payload):
        await self.c.write_gatt_char(DFU_PACKET, payload, response=False)


async def flash(name, app, init, chunk, prn_every):
    print(f"scanning for {name!r} ...", flush=True)
    dev = await BleakScanner.find_device_by_name(name, timeout=20.0)
    if dev is None:
        print("device not advertising", file=sys.stderr)
        return 2

    async with BleakClient(dev) as client:
        d = Dfu(client)
        await client.start_notify(DFU_CONTROL, d.on_notify)

        print(f"START_DFU, application {len(app)} bytes", flush=True)
        await d.cp([PROC_START, UPDATE_MODE_APP])
        await d.pkt(struct.pack("<III", 0, 0, len(app)))
        await d.expect(PROC_START)

        print(f"enable packet receipt notifications every {prn_every} packets",
              flush=True)
        await d.cp([PROC_PRN_REQ, prn_every & 0xFF, (prn_every >> 8) & 0xFF])

        print(f"init packet ({len(init)} bytes)", flush=True)
        await d.cp([PROC_INIT, 0x00])
        await d.pkt(init)
        await d.cp([PROC_INIT, 0x01])
        await d.expect(PROC_INIT)

        print(f"streaming firmware in {chunk}-byte packets", flush=True)
        await d.cp([PROC_RECEIVE_FW])

        t0 = time.time()
        sent = since_prn = 0
        for off in range(0, len(app), chunk):
            await d.pkt(app[off:off + chunk])
            sent += 1
            since_prn += 1
            if since_prn >= prn_every:
                since_prn = 0
                note = await asyncio.wait_for(d.prn.get(), 30.0)
                acked = struct.unpack("<I", note[1:5])[0]
                if sent % (prn_every * 20) == 0:
                    pct = 100.0 * acked / len(app)
                    print(f"  {acked}/{len(app)} bytes ({pct:.0f}%)", flush=True)

        await d.expect(PROC_RECEIVE_FW, timeout=60.0)
        print(f"image received in {time.time() - t0:.1f}s", flush=True)

        print("VALIDATE", flush=True)
        await d.cp([PROC_VALIDATE])
        await d.expect(PROC_VALIDATE, timeout=60.0)

        print("ACTIVATE_N_RESET", flush=True)
        try:
            await d.cp([OP_ACTIVATE_N_RESET])
        except Exception:
            pass  # the device resets, so the write may not be acknowledged
    print("BLE DFU COMPLETED")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="PROM_DFU")
    ap.add_argument("--pkg", required=True)
    ap.add_argument("--chunk", type=int, default=240,
                    help="bytes per data packet (must be a multiple of 4, <= MTU-3)")
    ap.add_argument("--prn", type=int, default=8,
                    help="packet receipt notification interval")
    a = ap.parse_args()
    app, init = read_pkg(a.pkg)
    try:
        return asyncio.run(flash(a.name, app, init, a.chunk, a.prn))
    except Exception as e:
        print(f"BLE DFU FAILED: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
