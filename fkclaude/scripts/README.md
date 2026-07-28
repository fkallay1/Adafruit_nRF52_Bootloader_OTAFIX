# Bootloader DFU test rig - script reference

Tooling for developing and verifying the nRF52 bootloader's DFU behaviour on a
**ProMicro nRF52840 + J-Link**, taking every verdict from the device instead of guessing
from LED blink rates or trusting a DFU client's exit status.

- What the bootloader changes actually do: `../fcl_readme_dfu_recovery.md`
- How the findings were arrived at, including the dead ends: `../docs/2026-07-28-dfu-recovery-investigation.md`

Everything runs from Git Bash unless marked otherwise. Source the environment first:

```sh
. fkclaude/scripts/win_env.sh          # source it, do not execute it
```

Requirements: ARM GCC toolchain, `nrfjprog` (nRF Command Line Tools), SEGGER J-Link tools,
and Python with `pyserial` + `bleak`.

## Every script, what it is for

| script | purpose |
|---|---|
| `win_env.sh` | Build environment. Creates `.blenv/` shims (make, `python3`, `adafruit-nrfutil`, intelhex) and puts the toolchain, nrfjprog and those shims on `PATH`. **Source it**, don't run it. |
| `bl_build_flash.sh` | Build and optionally flash the bootloader. Derives the artifact name the way the Makefile does and always `--verify`s. |
| `bl_dev.sh` | Device introspection/control over J-Link: settings page, GPREGRET, reset, enter DFU, force an invalid app, recover, list ports. |
| `decode_state.py` | Reads the settings page + GPREGRET live and decodes them into plain English (`bank_0`, CRC, sizes, magic, whether `bootloader_app_is_valid()` would pass). Used by `bl_dev.sh state`. |
| `invalidate_app.py` | Writes `bank_0 = BANK_INVALID_APP` directly - a fast synthetic stand-in for an aborted transfer. Used by `bl_dev.sh invalidate`. |
| `dfu_serial.py` | Serial DFU client (wraps `adafruit-nrfutil`) **with a mid-flash abort**, which is the failure this rig exists to reproduce. Refuses to start unless the COM port really opens. |
| `dfu_reboot.py` | Sends `DFU_REBOOT_PACKET` (0xF6) to a bootloader already in serial DFU, asking it to reboot into UF2 / serial / OTA mode or into the app - without erasing anything. |
| `ble_dfu_flash.py` | Full BLE OTA client (Nordic legacy DFU over `bleak`), so "BLE OTA still works" can be checked without a phone. |
| `ble_dfu_start.py` | Opens a BLE DFU session and abandons it - reproduces an interrupted BLE OTA. |
| `ble_scan.py` | Scans for the bootloader's BLE DFU advertisement. Exit 0 if seen. |
| `watch_usb.py` | Polls the host's serial-port list fast enough to catch a device that appears only briefly (e.g. a self-reset). |
| `peek.sh` | Reads RAM words over SWD via J-Link Commander, **without** disturbing a live USB DFU session. |
| `poke.sh` | Writes RAM words over SWD the same way - used for single-variable controlled experiments. |
| `test_retry.sh` | Measures how often a retry after an interrupted flash succeeds, over several cycles, counting harness failures separately. |
| `pr_hw_matrix.sh` | Flashes one PR branch, or a merge of several, and runs exactly the tests that PR claims. Backs the device up first and restores it between cases, so per-case verdicts are comparable. |
| `xiao_bl_case.sh` | Same idea for a board with **no debugger**: installs one case's bootloader over USB (the project's SD+BL DFU package) and puts the application back over whichever transport the board came up on. |
| `observe.ps1` | PowerShell. One-shot observation: USB CDC ports, UF2 volume, and optionally the BLE advert. |
| `free_port.ps1` | PowerShell. Kills leftover DFU clients still holding the COM port. |

## Usage

### Build / flash

```sh
fkclaude/scripts/bl_build_flash.sh                                  # build only (BOARD=promicro_nrf52840)
fkclaude/scripts/bl_build_flash.sh --flash                          # + flash bootloader (SD and app survive)
fkclaude/scripts/bl_build_flash.sh --flash --with-sd --chiperase    # clean slate: BL+MBR+SD
BOARD=xiao_nrf52840_ble_sense fkclaude/scripts/bl_build_flash.sh    # another board
```

It derives the artifact name exactly as the Makefile does rather than globbing `_build/`,
because `GIT_VERSION` gains a `-dirty` suffix as soon as the tree is modified: the build dir
accumulates differently-named hexes and a glob will happily flash a **stale** one. It also
always passes `--verify`, since nrfjprog warns that programming can fail without reporting an
error.

**After editing any header, or changing `DEBUG`, run `make clean` first** - this Makefile
tracks no header dependencies and does not react to `CFLAGS` changes, so the build will
silently keep an old object file.

### Observe

```sh
fkclaude/scripts/bl_dev.sh state                        # settings page + GPREGRET, decoded
pwsh -File fkclaude/scripts/observe.ps1 -Ble            # USB CDC + UF2 volume + BLE advert
python fkclaude/scripts/watch_usb.py --seconds 15       # catch a briefly-present device
python fkclaude/scripts/ble_scan.py --timeout 8         # is the BLE DFU advert up?
```

Reading the USB view:

| observation | meaning |
|---|---|
| CDC port **and** `PROMICRO`/`XIAO-SENSE` volume | bootloader in UF2 DFU (CDC+MSC) |
| CDC port, **no** volume | serial-only DFU, **or** the application is running |
| no CDC port, BLE advert | bootloader in BLE OTA mode |

`bank_0` / `GPREGRET` from `bl_dev.sh state` disambiguate the middle row; the PC read via
`peek.sh` settles it definitively (application region is `0x26000..0xF4000`).

### Device control

```sh
fkclaude/scripts/bl_dev.sh dfu-serial      # GPREGRET=0x4E + reset -> serial-only DFU
fkclaude/scripts/bl_dev.sh setmagic 57     # 4e serial, 57 uf2, a8 ota, 6d skip
fkclaude/scripts/bl_dev.sh reset           # soft reset (GPREGRET retained)
fkclaude/scripts/bl_dev.sh invalidate      # force bank_0 = BANK_INVALID_APP
fkclaude/scripts/bl_dev.sh recover         # nrfjprog --recover + reflash known-good BL+SD
```

Prefer `setmagic` + `reset` over a 1200-baud touch in tests: it does not depend on a running
application, so a cycle cannot silently fail once the app has been erased.

### Drive a DFU

```sh
# serial, from a running app (1200-baud touch) or an already-open DFU session
python fkclaude/scripts/dfu_serial.py --port COM5 --pkg firmware.zip [--touch]

# interrupt a flash partway - the failure this rig exists for
python fkclaude/scripts/dfu_serial.py --port COM5 --pkg firmware.zip --touch --abort-hashes 250
python fkclaude/scripts/dfu_serial.py --port COM5 --pkg firmware.zip --abort-after 10

# ask a bootloader in serial DFU to come back in UF2 mode (application untouched)
python fkclaude/scripts/dfu_reboot.py --port COM5 --mode uf2      # uf2 | serial | ota | app

# BLE
python fkclaude/scripts/ble_dfu_flash.py --name PROM_DFU --pkg firmware.zip   # full OTA
python fkclaude/scripts/ble_dfu_start.py --name PROM_DFU --pkg firmware.zip   # start, abandon
```

`adafruit-nrfutil` renders progress as `#` marks (one per data burst), not percentages, so
`--abort-hashes` is the byte-proportional knob; a full ProMicro app flash is ~860 marks / ~28 s.

Exit codes from `dfu_serial.py`: `0` completed, `10` aborted as requested, **`4` the COM port
was unavailable** - a harness problem, never a device verdict - and `1` the transfer failed.

That last one exists because **adafruit-nrfutil exits 0 even when it gives up**: it catches the
exception, prints `Failed to upgrade target` and a list of possible causes, and returns success.
Forwarding that turns a failed transfer into a silent pass, so the wrapper judges the output
(`Device programmed` present, `Failed to upgrade target` absent) rather than the exit status. Even
so, a completed transfer is still not proof that anything was *written* - only the device can say
that, via `bank_0` over SWD or, with no debugger, by whether the application boots.

### Inspect / experiment over SWD

```sh
fkclaude/scripts/peek.sh 0x000FF000,4 0x4000051C,2      # <addr>,<word count> ...
fkclaude/scripts/poke.sh 0x20009C54=5                   # <addr>=<value>
```

Both go through J-Link Commander because `nrfjprog --memrd` hangs outright while the
bootloader has a live USB DFU session (and kills the enumeration). `poke.sh` is what makes
single-variable experiments possible: change one value in an otherwise healthy session and
see whether the symptom appears.

### Measure reliability

```sh
fkclaude/scripts/test_retry.sh 5        # cycles [port] [pkg]
```

Each cycle interrupts a flash and retries without a reset, reporting a tally. It counts
port-unavailable cycles separately so a harness failure is never scored as a device failure.

### Verify the upstream PR branches on hardware

```sh
BACKUP=~/.pr_hw_backup fkclaude/scripts/pr_hw_matrix.sh --backup ~/.pr_hw_backup   # once, first
fkclaude/scripts/pr_hw_matrix.sh pr1 pr2 pr3 pr4                # each PR on its own
fkclaude/scripts/pr_hw_matrix.sh pr1+pr2 pr2+pr3 pr1+pr3 all    # the combinations that interact
fkclaude/scripts/pr_hw_matrix.sh --restore                      # put the device back and stop
```

Each PR must work if a maintainer takes only that one, so every branch is flashed alone and asked
for exactly what it claims - and the pairs that touch the same file, or whose behaviours meet, are
run too. Every case starts from the same restored state: application, settings page and app-data
region, from a full-flash backup.

`--backup` also builds a DFU package from the installed application, so a test flash writes back
byte-for-byte what was already there. It reads the SoftDevice fwid off the device for `--sd-req`;
see the third trap below for why guessing that is expensive.

Because a clean PR branch has no `fkclaude/` directory, `git checkout` deletes the rig from under a
running harness. Run it from a copy outside the repo and point it back:

```sh
cp -r fkclaude/scripts /tmp/rig
RIG=/tmp/rig BL_REPO_ROOT=$PWD bash /tmp/rig/pr_hw_matrix.sh pr1
```

## Two traps that will waste your afternoon

1. **`nrfjprog --memrd` halts the CPU.** Reading memory during a live USB DFU session kills
   the enumeration, and the device then looks like it is in *neither* USB nor BLE mode. Use
   `peek.sh`, or observe first and read afterwards.
2. **Never trust the DFU client's report.** `adafruit-nrfutil` prints "Device programmed."
   even when the bootloader wrote nothing, because on serial the DFU-layer error never
   reaches the host. Always confirm from the device: `bank_0` should read `0x0001`
   (`BANK_VALID_APP`).

```sh
fkclaude/scripts/peek.sh 0x000FF000,1      # 00000001 = really programmed
```

## Recovery

A bad bootloader is always recoverable over SWD - verified, not assumed. `--recover` erases
UICR too, so the restore must include it:

```sh
nrfjprog -f nrf52 --recover
nrfjprog -f nrf52 --program _build/build-<board>/<name>_s140_<ver>.hex --chiperase --verify --reset
# the application is now gone -> the bootloader comes up in USB DFU; reflash it:
python fkclaude/scripts/dfu_serial.py --port COM5 --pkg firmware.zip
```

`.blenv/backup/` holds a full flash + UICR dump taken with `nrfjprog --readcode` / `--readuicr`.

## Reading bootloader printfs (SEGGER RTT)

`PRINTF` compiles to RTT only under `DEBUG=1`. Four things must line up, and each one alone
silently defeats it:

```sh
# 1. clean build - a stale bootloader_settings.o leaves UICR at 0xF4000 while code links at 0xEA000
make BOARD=<board> MKDIR="mkdir -p" DEBUG=1 clean && make BOARD=<board> MKDIR="mkdir -p" DEBUG=1 all
nrfjprog -f nrf52 --program _build/build-<board>/<name>_nosd.hex --sectoranduicrerase --verify --reset
nrfjprog -f nrf52 --memrd 0x10001014 --n 4        # must read 000EA000

# 2. keep the bootloader resident - the application overwrites the RTT control block
fkclaude/scripts/bl_dev.sh dfu-serial

# 3. wide search range - the default does not cover the bootloader's RAM
"/c/Program Files/SEGGER/JLink_V794e/JLinkRTTLogger.exe" -Device NRF52840_XXAA -If SWD \
   -Speed 4000 -RTTSearchRanges "0x20000000 0x40000" -RTTChannel 0 rtt.log &

# 4. do not run nrfjprog while the logger holds the probe - drive the device over USB
```

`DEBUG=1` moves the bootloader to `0xEA000` and sets `DFU_APP_DATA_RESERVED=0`, so it is a
diagnostic build only. `make clean` again before building a normal one.
