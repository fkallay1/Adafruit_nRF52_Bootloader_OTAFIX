#!/usr/bin/env python3
"""Scan for the bootloader's BLE DFU advertisement.

The whole point of the recovery design is "did it end up on USB or on BLE?", so
the BLE half needs to be observable too, not inferred from LED blink speed.

  python fkclaude/scripts/ble_scan.py --name PROM_DFU --timeout 8
Exit 0 if seen, 1 if not.
"""
import argparse
import asyncio
import sys

from bleak import BleakScanner

# Nordic legacy DFU service (SDK11 / dfu_transport_ble.c)
DFU_SERVICE_UUID = "00001530-1212-efde-1523-785feabcd123"


async def scan(name, timeout, verbose):
    hits = {}

    def cb(dev, adv):
        uuids = [u.lower() for u in (adv.service_uuids or [])]
        is_dfu = DFU_SERVICE_UUID in uuids
        local = adv.local_name or dev.name or ""
        match = (name and name.lower() in local.lower()) or is_dfu
        if match and dev.address not in hits:
            hits[dev.address] = (local, adv.rssi, is_dfu)
            print(f"FOUND {dev.address}  name={local!r}  rssi={adv.rssi}  "
                  f"dfu_service={is_dfu}", flush=True)
        elif verbose and dev.address not in hits:
            hits.setdefault("_seen_" + dev.address, None)
            print(f"  (other) {dev.address} {local!r}", flush=True)

    scanner = BleakScanner(detection_callback=cb)
    await scanner.start()
    deadline = asyncio.get_event_loop().time() + timeout
    while asyncio.get_event_loop().time() < deadline:
        if any(k for k in hits if not k.startswith("_seen_")):
            break
        await asyncio.sleep(0.25)
    await scanner.stop()
    return [k for k in hits if not k.startswith("_seen_")]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="PROM_DFU",
                    help="advertised name substring (board.mk DEVICE_NAME)")
    ap.add_argument("--timeout", type=float, default=8.0)
    ap.add_argument("--verbose", action="store_true", help="list every device seen")
    a = ap.parse_args()

    found = asyncio.run(scan(a.name, a.timeout, a.verbose))
    if found:
        print(f"RESULT: BLE DFU advertising ({len(found)} match)")
        return 0
    print("RESULT: no BLE DFU advertisement seen")
    return 1


if __name__ == "__main__":
    sys.exit(main())
