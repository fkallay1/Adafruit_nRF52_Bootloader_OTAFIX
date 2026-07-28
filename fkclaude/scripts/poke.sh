#!/bin/sh
# Write RAM words over SWD without disturbing a live USB DFU session (see peek.sh).
#
#   fkclaude/scripts/poke.sh 0x2000CE30=4
# Each argument is <addr>=<value>.
set -e
JLINK=${JLINK:-/c/Program Files/SEGGER/JLink_V794e/JLink.exe}
SCRIPT=$(mktemp)

{
  echo "si swd"
  echo "speed 4000"
  echo "device nrf52840_xxaa"
  echo "connect"
  echo "halt"
  for a in "$@"; do
    addr=$(echo "$a" | cut -d= -f1)
    val=$(echo "$a" | cut -d= -f2)
    echo "w4 $addr, $val"
  done
  echo "go"
  echo "q"
} > "$SCRIPT"

"$JLINK" -CommanderScript "$SCRIPT" -NoGui 1 2>&1 | grep -iE "writing|error" | head -5
rm -f "$SCRIPT"
