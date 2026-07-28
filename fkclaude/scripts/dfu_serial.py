#!/usr/bin/env python3
"""Host-side serial DFU driver for the test matrix, with a mid-flash abort mode.

Wraps adafruit-nrfutil (the canonical Nordic legacy serial DFU client) so we get
the exact on-wire protocol the bootloader expects, and adds the one thing the
recovery tests need: killing the transfer partway through.

  # normal full flash (test T1)
  python fkclaude/scripts/dfu_serial.py --port COM5 --pkg firmware.zip

  # abort partway through the data phase (test T2/T3) -> leaves bank_0 invalid
  python fkclaude/scripts/dfu_serial.py --port COM5 --pkg firmware.zip --abort-hashes 300
  python fkclaude/scripts/dfu_serial.py --port COM5 --pkg firmware.zip --abort-after 10

adafruit-nrfutil renders progress as a row of '#' marks (one per data burst), not
percentages, so --abort-hashes is the byte-proportional knob; a full ProMicro app
flash is ~860 marks / ~28 s.

  # 1200-baud touch to make a running app jump to serial DFU first
  python fkclaude/scripts/dfu_serial.py --port COM5 --pkg firmware.zip --touch

Exit codes: 0 = completed, 10 = aborted as requested, other = failure.
"""
import argparse
import os
import subprocess
import sys
import time

NRFUTIL = os.environ.get("NRFUTIL", "adafruit-nrfutil")


def ensure_port_free(port, timeout=20.0):
    """Refuse to run until the COM port can actually be opened.

    An aborted transfer can leave an orphaned nrfutil holding the port. Every later
    attempt then fails with "Access is denied" -> nrfutil reports "Target is not in
    DFU mode", which is indistinguishable from a bootloader fault and silently
    invalidates test results. So kill strays and verify, instead of hoping.
    """
    import serial

    if os.name == "nt":
        subprocess.run(
            ["powershell", "-NoProfile", "-Command",
             "Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match "
             "'adafruit-nrfutil' } | ForEach-Object { Stop-Process -Id $_.ProcessId "
             "-Force -ErrorAction SilentlyContinue }"],
            capture_output=True)

    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            serial.Serial(port, 115200, timeout=1).close()
            return True
        except Exception as e:
            last = e
            time.sleep(1.0)
    print(f"PORT NOT AVAILABLE: {port}: {last}", file=sys.stderr)
    print("(stale DFU client, or the device is not enumerated)", file=sys.stderr)
    return False


def kill_tree(proc):
    """Kill nrfutil *and its children*.

    adafruit-nrfutil is reached through a shim, so proc.kill() only reaps the
    launcher and leaves the real python process holding the COM port open. The
    orphan then blocks every later test with "Access is denied" / "Target is not
    in DFU mode", which looks exactly like a bootloader failure. Don't let it.
    """
    if os.name == "nt":
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(proc.pid)],
                       capture_output=True)
    proc.kill()


def run_dfu(port, pkg, baud, touch, abort_hashes, abort_after):
    cmd = [NRFUTIL, "--verbose", "dfu", "serial",
           "--package", pkg, "-p", port, "-b", str(baud), "--singlebank"]
    if touch:
        cmd += ["--touch", "1200"]

    print("RUN:", " ".join(cmd), flush=True)
    # adafruit-nrfutil writes its progress bar to stdout with \r; read raw bytes.
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, bufsize=0)
    started = time.time()
    aborted = False
    hashes = 0
    seen = bytearray()

    try:
        while True:
            chunk = proc.stdout.read(1)
            if not chunk:
                break
            if chunk == b"#":
                hashes += 1
            seen += chunk
            sys.stdout.write(chunk.decode("utf-8", "replace"))
            sys.stdout.flush()

            if aborted:
                continue

            if abort_hashes is not None and hashes >= abort_hashes:
                print(f"\n>>> ABORT after {hashes} progress marks "
                      f"({time.time() - started:.1f}s)", flush=True)
                kill_tree(proc)
                aborted = True
                continue

            if abort_after is not None and (time.time() - started) >= abort_after:
                print(f"\n>>> ABORT after {abort_after}s", flush=True)
                kill_tree(proc)
                aborted = True
    finally:
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            kill_tree(proc)

    if aborted:
        print(f">>> transfer killed mid-flight after {hashes} marks "
              f"(device left with an incomplete image)")
        return 10

    # adafruit-nrfutil exits 0 even when it gave up: it catches the exception, prints
    # "Failed to upgrade target" plus a list of possible causes, and returns success. Passing
    # that on turns a failed transfer into a silent pass, so judge the output instead.
    out = bytes(seen)
    if b"Failed to upgrade target" in out or b"Device programmed" not in out:
        print(f">>> FAILED, {hashes} progress marks total "
              f"(adafruit-nrfutil exited {proc.returncode} regardless)")
        return 1

    print(f">>> completed, {hashes} progress marks total")
    return proc.returncode


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", required=True, help="e.g. COM5")
    ap.add_argument("--pkg", required=True, help="DFU .zip package")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--touch", action="store_true",
                    help="1200-baud touch first (app -> serial DFU)")
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--abort-hashes", type=int, metavar="N",
                   help="kill the transfer after N '#' progress marks")
    g.add_argument("--abort-after", type=float, metavar="SEC",
                   help="kill the transfer after SEC seconds")
    a = ap.parse_args()

    if not os.path.isfile(a.pkg):
        print(f"package not found: {a.pkg}", file=sys.stderr)
        return 2
    if not ensure_port_free(a.port):
        return 4   # harness problem, NOT a device/bootloader failure
    return run_dfu(a.port, a.pkg, a.baud, a.touch, a.abort_hashes, a.abort_after)


if __name__ == "__main__":
    sys.exit(main())
