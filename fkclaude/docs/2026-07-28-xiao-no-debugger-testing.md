# Testing the PRs on a board with no debugger (XIAO nRF52840 Sense)

The ProMicro carries a J-Link, so every verdict there comes from the device: settings page,
GPREGRET, program counter. The XIAO has none of that. This note records what can and cannot be
established without it, what was actually observed, and the state the board was left in.

Board: Seeed XIAO nRF52840 **Sense** (`BOARD=xiao_nrf52840_ble_sense`, Board-ID
`nRF52840-SeeedXiaoSense-v1`), **SoftDevice S140 7.3.0** - not the 6.1.1 the ProMicro runs, which
is why the two boards need different application packages. UF2 drive is `E:` / `XIAO-SENSE`.
Application package: `MeshCore/.pio/build/Xiao_nrf52_repeater_fota/firmware.zip`.

## What replaces the debugger

| on the ProMicro | on the XIAO |
|---|---|
| `bank_0` from the settings page | whether the application boots at all |
| program counter, app region vs bootloader | USB product ID: `PID_8044` application, `PID_0045` bootloader |
| `GPREGRET` | inferred from which mode came up, if at all |
| `nrfjprog --reset` | nothing, unless the installed bootloader has PR 4's reboot command |

The product ID is the workhorse: it distinguishes application from bootloader without any debug
access. Presence of the `MI_02` interface distinguishes UF2 mode (CDC+MSC) from serial-only (CDC).

## Getting a bootloader onto it

Only the project's own **SD+BL** DFU package works over USB (`make BOARD=... ` produces
`*_s140_7.3.0.zip`; its `softdevice_req` is the `0xFFFE` wildcard, so no fwid matching is needed).
Two consequences:

- It stages through the application region, so **the application is destroyed by every bootloader
  update** and has to be reflashed afterwards.
- It ends in `ACTIVATE_N_RESET`, so installing a bootloader is itself a reset. On a board with no
  other way to reset, that is the only reset available.

The 1200-baud touch works and reaches DFU in ~1.7 s, but gives **serial-only** DFU (`0x4E`, CDC, no
mass storage), so the "copy a .uf2 to the drive" route is not reachable from a running application.

`fkclaude/scripts/xiao_bl_case.sh <case>` automates the whole cycle: build, install the bootloader,
then restore the application over whichever transport the board came up on (USB DFU or BLE OTA).

## What was observed

With the **PR 1 alone** bootloader installed, all verdicts taken from the device's behaviour:

| check | result |
|---|---|
| application flash over serial DFU | 28.3 s, 928 marks, application booted (`PID_0045` → `PID_8044`) |
| 1200-baud touch | reaches DFU in 1.68 s, serial-only, no mass storage |
| abort mid-transfer | interrupted cleanly at 312 marks |
| **no self-reset 30 s after the abort** | correct - PR 1 alone has no stall timeout, so it waits forever |
| **retry after the abort wrote nothing** | the client reported `Device programmed.` with 928 marks, yet the application did not boot |
| BLE OTA restore of the application | 100.3 s, validated, activated, application back up |

The retry result is the important one, and it is the reason verdicts must not be taken from the DFU
client: on a second board, with a different SoftDevice, adafruit-nrfutil again reported a complete,
successful flash while nothing had been written. That is exactly the defect PR 3 fixes.

## The deadlock, reproduced by accident

After the aborted transfer and the false-success retry, the bootloader would **accept no further
session at all** - the next bootloader update was refused with "Target is not in DFU mode". With
PR 1 only:

- no PR 3, so the stale HCI sequence number blocks every new session on that boot;
- no PR 2, so nothing resets the device;
- no PR 4, so the host cannot ask it to reboot;
- no SWD, so GPREGRET cannot be written either.

The board could only be recovered by physically pressing reset. This is the situation PR 2's stall
timeout resolves on its own in 15 s, and it is worth remembering as the concrete cost of not having
it: a device that is unreachable by any means the host has.

## PR 1's resume claim, from the one reset that was needed

Pressing reset once, with the application invalid and the transport hint at `0x57`, brought the
board up as `PID_0045` + `MI_02` + volume `XIAO-SENSE` - **UF2 mode on USB, not BLE**, with
`INFO_UF2.TXT` reporting `0.9.2-OTAFIX2.2-BP1.3-1-g7f4d408`, the PR 1 branch tip. So the hint
survives a reset on a second board and a different SoftDevice, and an interrupted serial/USB DFU
resumes on USB.

## A much better way to replace the bootloader

Once in UF2 mode, copy `update-<board>_bootloader-*_nosd.uf2` onto the drive. Measured against the
SD+BL route used above:

| | SD+BL over serial DFU | `.uf2` copied to the drive |
|---|---|---|
| duration | ~20 s, plus ~100 s of BLE OTA to put the application back | **2.1 s** |
| rewrites the SoftDevice | yes, 152 KB of it | no |
| destroys the application | yes - it stages through the application region | **no** |
| where it lands | BLE OTA (USB does not enumerate inside the 10 s window) | stays in UF2 mode |

The SD+BL route is what produced both the wiped application and the deadlock described above. Use
the `.uf2` route whenever mass storage is available; keep SD+BL only for reaching a board that is
in serial-only DFU and cannot be got into UF2 mode.

## The four behaviours, on the merged bootloader

`INFO_UF2.TXT`: `0.9.2-OTAFIX2.2-BP1.3-7-g453da12` (all four branches merged), installed by copying
the `.uf2`. Run with `fkclaude/scripts/xiao_pr_tests.sh`:

| claim | result |
|---|---|
| application flashes and boots | `PID_0045` → `PID_8044` |
| **PR 4** reboot command → UF2 mode | `PID_0045` + mass storage |
| **PR 4** reboot command `mode=app` | application booted |
| **PR 2** abandoned transfer self-resets | **15.5 s** after the abort (abort at 19 s, USB down at 34.48 s) |
| **PR 1** recovery on the boot that follows | USB DFU **with mass storage**, not BLE |
| **PR 3** retry after the abort | image written, application booted |

One interaction is worth knowing, and it cost a false failure first: **with PR 2 installed, a host
has about 15 s to retry before the device resets itself.** The first attempt at the retry test slept
3 s and made two PnP queries at ~1 s each, missed the window, and reported the retry as broken when
what actually happened was PR 2 doing its job. The test now retries immediately and accepts either
outcome - a prompt retry landing, or the stall reset arriving first and the retry then succeeding
against the recovered bootloader.

## State the board was left in

Bootloader **all four merged** (`-7-g453da12`), application flashed and running (`PID_8044`,
`COM15`). Nothing pending.
