#!/bin/sh
# One-command build (+ optional J-Link flash) of the bootloader.
#
#   fkclaude/scripts/bl_build_flash.sh                     # build only (default board)
#   fkclaude/scripts/bl_build_flash.sh --flash             # build + flash BL only (sectorerase, app kept)
#   fkclaude/scripts/bl_build_flash.sh --flash --with-sd   # build + flash BL+SoftDevice
#   fkclaude/scripts/bl_build_flash.sh --flash --chiperase # clean slate (wipes app too)
#   fkclaude/scripts/bl_build_flash.sh --clean --flash
#   BOARD=xiao_nrf52840_ble fkclaude/scripts/bl_build_flash.sh
#
set -e

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=${BL_REPO_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}
cd "$REPO_ROOT"
# shellcheck source=win_env.sh
. "$SCRIPT_DIR/win_env.sh"

BOARD=${BOARD:-promicro_nrf52840}
DO_FLASH=0
DO_CLEAN=0
WITH_SD=0
ERASE=--sectoranduicrerase
RESET=--reset

while [ $# -gt 0 ]; do
  case "$1" in
    --flash)     DO_FLASH=1 ;;
    --clean)     DO_CLEAN=1 ;;
    --with-sd)   WITH_SD=1 ;;
    --chiperase) ERASE=--chiperase ;;
    --no-reset)  RESET= ;;
    --board)     shift; BOARD="$1" ;;
    -h|--help)   sed -n '2,12p' "$0"; exit 0 ;;
    *)           echo "unknown arg: $1" >&2; exit 2 ;;
  esac
  shift
done

BUILD_DIR="_build/build-$BOARD"

[ "$DO_CLEAN" = 1 ] && make BOARD="$BOARD" MKDIR="mkdir -p" clean

make BOARD="$BOARD" MKDIR="mkdir -p" all

# Derive the artifact name exactly the way the Makefile does. Do NOT glob:
# GIT_VERSION carries a "-dirty" suffix as soon as the tree is modified, so the
# build dir accumulates differently-named hexes and a glob happily picks a stale
# one - which silently reflashes an old bootloader and invalidates every test.
GIT_VERSION=$(git describe --dirty --always --tags)
OUT_NAME="${BOARD}_bootloader-${GIT_VERSION}"

if [ "$WITH_SD" = 1 ]; then
  # bootloader + MBR + SoftDevice; pair with --chiperase for a clean slate
  HEX=$(ls "$BUILD_DIR/${OUT_NAME}"_s*_*.hex 2>/dev/null | head -1)
else
  # _nosd.hex = bootloader + UICR only -> SoftDevice and app survive.
  # Same artifact/erase mode as the Makefile's own `make flash` target.
  HEX="$BUILD_DIR/${OUT_NAME}_nosd.hex"
fi
[ -f "$HEX" ] || { echo "expected hex not found: $HEX" >&2; exit 1; }

# Guard against flashing something older than the sources.
NEWEST_SRC=$(find src -name '*.c' -o -name '*.h' | xargs ls -t 2>/dev/null | head -1)
if [ -n "$NEWEST_SRC" ] && [ "$NEWEST_SRC" -nt "$HEX" ]; then
  echo "REFUSING: $HEX is older than $NEWEST_SRC (build did not produce it)" >&2
  exit 1
fi

echo "BUILT: $HEX  ($(date -r "$HEX" '+%H:%M:%S'))"

if [ "$DO_FLASH" = 1 ]; then
  echo "FLASHING $HEX ($ERASE)"
  # --verify: nrfjprog warns that programming can fail silently without it.
  nrfjprog -f nrf52 --program "$HEX" $ERASE --verify $RESET
  echo "FLASHED+VERIFIED OK"
fi
