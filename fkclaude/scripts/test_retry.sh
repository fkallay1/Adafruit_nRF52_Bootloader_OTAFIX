#!/bin/sh
# Measure how often a serial DFU retry succeeds after an interrupted flash, with no
# reset in between. This is the behaviour that decides whether a web-flash can recover
# on its own, and it is intermittent - so it needs a tally over several cycles, not a
# single run.
#
#   fkclaude/scripts/test_retry.sh [cycles] [port] [pkg]
#
# Each cycle: 1200-touch into DFU, abort partway, then retry without any reset.
# Exit code 4 from dfu_serial.py means the COM port was unavailable (stale client) -
# a harness problem, not a device verdict, so those cycles are reported separately and
# retried once.
REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$REPO_ROOT"
. "$REPO_ROOT/fkclaude/scripts/win_env.sh"

CYCLES=${1:-5}
PORT=${2:-COM5}
PKG=${3:-/d/FkDev/FkProj/VSC/MeshCore/.pio/build/ProMicro_repeater_fota/firmware.zip}

ok=0; fail=0; skipped=0

i=1
while [ "$i" -le "$CYCLES" ]; do
  marks=$((120 + i * 55))
  printf '=== cycle %s/%s (abort after %s marks) ===\n' "$i" "$CYCLES" "$marks"

  python3 fkclaude/scripts/dfu_serial.py --port "$PORT" --pkg "$PKG" --touch \
          --abort-hashes "$marks" >/tmp/abort.log 2>&1
  rc=$?
  if [ "$rc" = 4 ]; then
    echo "  abort step: PORT BUSY -> skipping cycle"
    skipped=$((skipped + 1)); i=$((i + 1)); sleep 5; continue
  fi
  if ! grep -q "killed mid-flight" /tmp/abort.log; then
    echo "  abort step did not transfer -> skipping cycle"
    grep -oE "Target is not in DFU mode|PORT NOT AVAILABLE.*" /tmp/abort.log | head -1 | sed 's/^/    /'
    skipped=$((skipped + 1)); i=$((i + 1)); sleep 5; continue
  fi
  grep -oE "killed mid-flight after [0-9]+ marks" /tmp/abort.log | head -1 | sed 's/^/  /'

  sleep 5    # retry while the previous session is still dirty
  python3 fkclaude/scripts/dfu_serial.py --port "$PORT" --pkg "$PKG" >/tmp/retry.log 2>&1
  rc=$?
  if [ "$rc" = 4 ]; then
    echo "  retry: PORT BUSY -> not counted"
    skipped=$((skipped + 1))
  elif grep -q "Device programmed" /tmp/retry.log; then
    echo "  retry WITHOUT reset: OK"
    ok=$((ok + 1))
  else
    echo "  retry WITHOUT reset: FAILED"
    grep -oE "Target is not in DFU mode|error[^\"]*" /tmp/retry.log | head -1 | sed 's/^/    /'
    fail=$((fail + 1))
    # Leave the device usable for the next cycle.
    nrfjprog -f nrf52 --reset >/dev/null 2>&1
    sleep 5
    python3 fkclaude/scripts/dfu_serial.py --port "$PORT" --pkg "$PKG" >/dev/null 2>&1
  fi

  i=$((i + 1)); sleep 5
done

echo
echo "RESULT: retry-without-reset OK=$ok FAILED=$fail (skipped=$skipped)"
