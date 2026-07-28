#!/bin/sh
# Read a few RAM words over SWD *without* disturbing a live USB DFU session.
#
# nrfjprog --memrd connects, halts, reads, disconnects. Doing that while the
# bootloader has an enumerated USB DFU session hangs nrfjprog outright (and kills
# the enumeration). J-Link Commander can halt, read and `go` in one session, which
# survives it.
#
#   fkclaude/scripts/peek.sh 0x2000CE30,2 0x20009984,1 0x20009C54,1
# Each argument is <addr>,<word count>.
set -e
REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
JLINK=${JLINK:-/c/Program Files/SEGGER/JLink_V794e/JLink.exe}
SCRIPT=$(mktemp)

{
  echo "si swd"
  echo "speed 4000"
  echo "device nrf52840_xxaa"
  echo "connect"
  echo "halt"
  for a in "$@"; do echo "mem32 $a"; done
  echo "go"
  echo "q"
} > "$SCRIPT"

"$JLINK" -CommanderScript "$SCRIPT" -NoGui 1 2>&1 | grep -E "^[0-9A-F]{8} = |^0x[0-9A-F]+ = "
rm -f "$SCRIPT"
