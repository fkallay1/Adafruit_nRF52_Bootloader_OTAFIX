# nRF52 bootloader - DFU recovery and reboot command

What our bootloader changes do, how the device behaves after them, and how to flash them.

- State of the upstream submissions, and how to follow up: `fkclaude/fcl_HowTo_review_upstream_prs.md`
- Releases and CI, and the traps in both: `fkclaude/fcl_HowTo_release_and_ci.md`
- Script reference for the test rig: `fkclaude/scripts/README.md`
- Testing on a board with no debugger: `fkclaude/docs/2026-07-28-xiao-no-debugger-testing.md`
- How it was diagnosed, including the dead ends: `fkclaude/docs/2026-07-28-dfu-recovery-investigation.md`
- Original design brief: `esp32-s3_USBIP/fkclaude/docs/2026-07-27-bootloader-dfu-recovery-design.md`

## The problem

A failed **BLE** OTA recovered on its own; a failed **serial/USB** DFU did not. An interrupted
transfer correctly marks the application invalid, but the bootloader then defaulted `!valid_app`
to BLE: `ble_stack_init()` ran, `usb_init()` never did, so the device **disappeared from USB
completely** and only a physical double-tap brought it back. Over the ESP web-flash bridge that
meant a mid-flash abort stranded the device.

## What changed, in order of importance

| # | change | effect |
|---|---|---|
| 1 | recovery comes up on **USB** instead of BLE | an interrupted serial/USB DFU is immediately re-flashable, no double-tap |
| 2 | remember the transport an interrupted update was using | a dead **BLE** OTA resumes on BLE even with USB attached |
| 3 | accept a new DFU session after an interruption | a retry actually writes the image instead of silently doing nothing |
| 4 | reboot when a started transfer goes silent for 15 s | recovers by itself even if the host never comes back |
| 5 | `DFU_REBOOT_PACKET` (0xF6) | a host can ask for UF2 / serial / OTA mode, or the app, without erasing anything |

### 1. Recovery lands on USB

When nothing but a missing application forces DFU, the bootloader now brings USB up and lets
**enumeration** decide: if a host answers, it stays in USB DFU; if nothing answers within
`DFU_USB_ENUM_TIMEOUT` (battery, or a charger with no data host) it reboots into BLE OTA.
Explicit requests still win - GPREGRET magics, double reset, DFU+FRESET buttons.

Gating this on `VBUS` first does **not** work: measured on a ProMicro, `USBREGSTATUS.VBUSDETECT`
still reads 0 this early in boot and only asserts tens of ms later, so an early read reports
"battery" with a host attached. Enumeration already subsumes VBUS.

### 2. Transport resume

The transport is recorded in `GPREGRET` at `DFU_BANK_0_ERASED` - the moment the application is
erased and the update becomes interruptible - reusing the magics the bootloader already
understands. On the OTA path the SoftDevice is enabled, so it goes through
`sd_power_gpregret_clr/set`. Cleared on success and before `bootloader_app_start()`. Re-armed on
BLE entry only while `!valid_app`, which is what stops a device with a working application from
being trapped in DFU.

A power loss clears `GPREGRET`, so recovery then falls back to case 1 - which is the intent.

### 3. A retry actually works now

Two defects combined, and both had to go:

- `hci_transport.c` only initialises `m_packet_expected_seq_number` in `hci_transport_open()`
  (once per boot). After an interruption it sits mid-stream, the next session's packets
  mismatch, and the mismatch path **acknowledges then discards** them - so the host believes its
  START was delivered, streams the whole image into a state machine that never started, and
  `adafruit-nrfutil` still prints "Device programmed." while nothing was written.
- `dfu_start_pkt_handle()` refused a START while parked mid-stream. On serial that error is
  `APP_ERROR_CHECK`ed, which **rebooted the chip mid-handshake**; on BLE it could only be
  reported, never recovered from.

### 4. Stall supervision

15 s of no DFU activity, once a transfer has actually started, triggers `NVIC_SystemReset()`.
Two details matter: the erase loop reports each page as activity (erasing 460 KB takes ~10 s,
768 KB ~17 s, with no packets at all), and the check measures **elapsed time**, because a long
blocking erase stops `app_timer` and it then catches up with a burst of calls.

### 5. Reboot command

Packet type **0xF6** (local extensions live at `0xF0`+), payload = one word holding the
GPREGRET magic: `0x57` UF2, `0x4e` serial, `0xa8` OTA, `0x00` plain reset. Gives serial DFU what
BLE has in `BLE_DFU_SYS_RESET`. Old bootloaders ignore unknown packet types, so a host can probe
with it harmlessly.

```sh
python fkclaude/scripts/dfu_reboot.py --port COM5 --mode uf2
```

## Resulting behaviour

| situation | where the device ends up |
|---|---|
| valid app, normal boot | application |
| interrupted serial/USB DFU, host present | **USB DFU** (CDC+MSC), re-flashable |
| interrupted BLE OTA, even with USB attached | **BLE OTA** |
| interrupted DFU, then power loss | USB if a host enumerates, otherwise BLE |
| no host answers (battery / dumb charger) | BLE OTA |
| transfer dies and nobody retries | self-reset after 15 s, back on USB |
| 1200-baud touch | serial-only DFU (CDC) - the *application* chooses this magic |

## Which interfaces appear, and why it matters

`main.c` passes `serial_only_dfu = (gpregret == 0x4E)` as `usb_init(cdc_only)`:

| entry | GPREGRET | interfaces |
|---|---|---|
| 1200-baud touch (app-driven; the ESP's `enter_dfu`) | 0x4E | CDC |
| recovery: invalid app, no magic | none | CDC + MSC |
| self-reset after a dead transfer | 0x57 | CDC + MSC |
| double reset | none | CDC + MSC |
| `dfu_reboot.py --mode uf2` | 0x57 | CDC + MSC |

A recovered device therefore exposes UF2 mass storage - and **UF2 can carry a bootloader
update, which the DFU zip path cannot** (`dfu_nrf.cpp` hardcodes `DFU_UPDATE_MODE_APP` and the
web page requires `manifest.application`). That is the route for updating a bootloader over the
ESP bridge, once the ESP can issue SCSI `WRITE10`; `ghostfat` parses UF2 blocks straight out of
the writes, so no FAT driver is needed.

Optional app-side change for the same effect on a *healthy* device: in the Arduino core's
`TinyUSB_Port_EnterDFU()`, call `enterUf2Dfu()` instead of `enterSerialDfu()` - both keep CDC,
MSC is simply added, and it works with **old** bootloaders too. Tested on the ProMicro. Note
MeshCore pins a fork of the core (`platformio.ini` -> `meshcore-dev/Adafruit_nRF52_Arduino`),
installed as `framework-arduinoadafruitnrf52@src-<hash>`; patching the stock package has no
effect, and PlatformIO needs `-t clean` to notice a package edit. Patch kept at
`.blenv/patches/touch1200-enter-uf2.patch` (untracked - it belongs upstream in the fork).

### Why that patch is kept, and when we would need it

It is the **hedge against none of the bootloader changes being accepted**, and it exists for the ESP
bridge specifically. The bridge drives a board nobody is standing next to, so reaching UF2 mode has
to be possible purely in software.

Two routes, and the important thing is that they sit on opposite sides of the boundary and go to
**different upstreams**:

| route | change lives in | goes to | needs a bootloader update |
|---|---|---|---|
| `DFU_REBOOT_PACKET` (PR #50) | the **bootloader** - a host asks for the mode it wants | `oltaco/…Bootloader` | yes |
| `enterUf2Dfu()` in `TinyUSB_Port_EnterDFU()` | the **application** side, Arduino core | `meshcore-dev/Adafruit_nRF52_Arduino` | **no** |

That independence is the point. If all four bootloader PRs are turned down, the core patch is still a
live path: it needs a different maintainer's agreement, and once it ships in the library the ESP can
reach a device over **serial or UF2** on the bootloaders **already in the field** - no bootloader
update at all. Which matters, because updating a bootloader remotely is the riskiest thing in this
whole picture: on a board without SWD it costs the application (the SD+BL package stages through the
application region) and it can strand the device if it goes wrong.

PR #50 is still the better engineering answer where it is available - it is explicit, a host asking
for a mode rather than a side effect, and it leaves the 1200-baud touch meaning what it always meant.
The patch changes the behaviour of *every* touch for *every* application built on that core. So: #50
preferred, patch as the route that survives rejection.

One dependency stays open either way: uploading a `.uf2` over the bridge needs the ESP to issue SCSI
`WRITE10`, which is not implemented. Getting *into* UF2 mode and being able to *write* to it are two
separate problems - the patch only solves the first.

Currently **not applied** anywhere, confirmed by measurement: a 1200-baud touch on the XIAO brings up
CDC with no mass storage, i.e. the unpatched `enterSerialDfu()`.

### A third route, which is better than the patch

`enterUf2Dfu()` is declared in the core's **public** header `cores/nRF5/wiring.h`, next to
`enterSerialDfu()` and `enterOTADfu()`. So the **application can call it itself** - a MeshCore command
"reboot to UF2" needs no core change at all.

That is strictly better than patching `TinyUSB_Port_EnterDFU()`. The patch changes what a 1200-baud
touch means for every application built on that core, and since the touch *is* the normal Arduino
upload path, on Windows a removable drive would appear on **every upload** - drive letter, Explorer,
and an indexer or antivirus scanning a freshly mounted FAT volume exactly while a serial DFU is in
flight. That is the first objection a maintainer would raise, and it is a fair one.

Worth knowing for that argument: serial DFU **does** work with MSC mounted. The XIAO was flashed from
UF2 mode (`PID_0045` + mass storage) in 28.33 s, 928 marks, `Device programmed.` - so MSC is a
nuisance here, not a breakage.

Neither route makes the others redundant, because the three device states do not overlap:

| device state | what reaches UF2 mode |
|---|---|
| application running | a MeshCore command calling `enterUf2Dfu()` |
| application invalid, or a transfer was interrupted | recovery (PR #47) comes up CDC + MSC by itself |
| bootloader already sitting in serial-only DFU | **only `DFU_REBOOT_PACKET` (PR #50)**, else a physical double tap |

One caution against over-optimism: `meshcore-dev/MeshCore` is as much an upstream as
`oltaco/…Bootloader` - a command added there needs its own PR and its own maintainer's agreement. The
difference is not the upstream, it is the cost of carrying the change until it lands: the command sits
in the MeshCore fork that is already maintained and built from, whereas the core patch would mean
forking `meshcore-dev/Adafruit_nRF52_Arduino` and re-pinning `platformio.ini` - or being overwritten
by PlatformIO on the next framework reinstall.

## Verification

All on a ProMicro nRF52840 + J-Link, verdicts read from the device (`bank_0` over SWD), never
from the DFU client's exit status.

| test | result |
|---|---|
| T0 valid app boots, no DFU | pass |
| T1 normal serial flash (1200-touch) | pass |
| T2 abort + reset -> USB DFU, re-flashed with no double-tap | pass |
| T3 same with `GPREGRET=0` | pass |
| T5 charger-only (VBUS, no data host) -> falls back to BLE | pass |
| T7 full BLE OTA (460008 B, ~95 s) | pass |
| T9 `--recover` + reflash restores a bad BL | pass |
| retry after interruption, device-verified | **12/13** (baseline 0/3) |
| 786 KB image, ~17 s erase, stall must not trip | pass |
| abandoned transfer -> self-reset | 15.07 s, USB back at 15.29 s |
| T10 XIAO Sense over the ESP bridge, 6 abort/recover cycles | **6/6 recovered unaided** |

Bootloader size after all of it: **32 668 of 38 912 bytes** (~6.2 KB free); the whole set costs
roughly 300 bytes.

## Flashing these changes

```sh
. fkclaude/scripts/win_env.sh
BOARD=xiao_nrf52840_ble_sense fkclaude/scripts/bl_build_flash.sh        # build
```

Then either UF2 (double-tap, drop `update-*_nosd.uf2` on the board's drive - **keeps the
application and the SoftDevice**), or SWD:

```sh
fkclaude/scripts/bl_build_flash.sh --flash                             # BL only, app+SD survive
```

Avoid the `_s140_*.zip` DFU package unless you intend to lose the application: every DFU package
is staged at `DFU_BANK_0_REGION_START` and erases the app region, whereas the UF2 stages high at
`0xE0000`.
