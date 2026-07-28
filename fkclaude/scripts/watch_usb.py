#!/usr/bin/env python3
"""Poll the host's serial-port list fast enough to catch a device that only
appears briefly (e.g. a bootloader that USB-DFUs for 3 s then reboots to BLE).

  python fkclaude/scripts/watch_usb.py --seconds 15 --vid 239A
"""
import argparse
import sys
import time

from serial.tools import list_ports


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seconds", type=float, default=15.0)
    ap.add_argument("--vid", default="239A")
    ap.add_argument("--interval", type=float, default=0.2)
    a = ap.parse_args()

    vid = int(a.vid, 16)
    t0 = time.time()
    prev = None
    while time.time() - t0 < a.seconds:
        now = tuple(sorted(
            f"{p.device}(pid={p.pid:04X})" for p in list_ports.comports()
            if p.vid == vid))
        if now != prev:
            print(f"[{time.time() - t0:6.2f}s] {', '.join(now) if now else '(none)'}",
                  flush=True)
            prev = now
        time.sleep(a.interval)
    print(f"[{time.time() - t0:6.2f}s] done")
    return 0


if __name__ == "__main__":
    sys.exit(main())
