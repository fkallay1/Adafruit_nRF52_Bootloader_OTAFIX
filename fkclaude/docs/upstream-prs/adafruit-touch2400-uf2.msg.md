Add touch 2400 to request the bootloader's mass storage (UF2) mode

**Target:** `adafruit/Adafruit_TinyUSB_Arduino`, base `master`
**Branch:** `feature/touch2400-enter-uf2-dfu` — 4 files, +21/−0, no deletions
**Status:** prepared, not submitted. Not yet verified on hardware (see the last section).

## The problem

A host that cannot reach the board physically has no way to ask for the mass storage side of the
bootloader. Touch 1200 is the only remote trigger this library exposes, and on nRF52 it lands in
serial-only DFU (CDC) — never the UF2 drive (CDC + MSC).

That gap has a concrete consequence: **UF2 is the only route that can carry a bootloader update.** A
DFU zip cannot, because that path requires an application manifest. So a remotely deployed nRF52
node — in our case reached over a USB/IP bridge, with nobody near the board — can have its
application updated but never its bootloader, purely because the mass storage mode is unreachable
without a physical double tap.

## What this changes

Three small additions and one nRF52 implementation:

- `TinyUSB_Port_EnterMassStorageDFU()`, a new **optional** port hook, invoked when the host
  disconnects CDC at **2400** baud.
- A **weak default** forwarding it to `TinyUSB_Port_EnterDFU()`. This follows the pattern already
  used in the same header for `TinyUSB_Device_Init`, `TinyUSB_Device_Task` and
  `TinyUSB_Device_FlushCDC`, so it is not a new mechanism here.
- The nRF52 port implements it with `enterUf2Dfu()`, which the core already provides right next to
  `enterSerialDfu()` in `wiring.h`. Nothing new is invented; an existing entry point is exposed.

**Touch 1200 is not modified on any port.** Existing tools, the Arduino/PlatformIO upload path, and
every board's current behaviour are untouched. Ports whose bootloader has no distinct mass storage
mode need no change at all — the weak default makes touch 2400 degrade to exactly what touch 1200
already does there. Of the five ports in the tree, only `nrf` gains a distinct behaviour:

| port | `EnterDFU` | overrides the new hook |
|---|---|---|
| nrf | yes | **yes** — `enterUf2Dfu()` |
| rp2040, samd, ch32, esp32 | yes | no — falls back via the weak default |

## Why not simply change what touch 1200 does

That was the first thing we tried, as a local patch: make `TinyUSB_Port_EnterDFU()` call
`enterUf2Dfu()`. It works, and we rejected it for two reasons.

**It changes the normal upload path for everybody.** The 1200-baud touch *is* how the IDE uploads, so
every upload on every sketch built with the core would start mounting a removable drive. On Windows
that means a drive letter, an Explorer window, and an indexer or antivirus scanning a freshly
appeared FAT volume — while a serial DFU transfer is in flight. Nuisance at best, and not something
to inflict on users who never asked for it.

**It removes the choice.** With a second baud rate the *host* decides, per touch, which mode it wants.
Nothing has to be rebuilt to switch intent, and a tool that only knows 1200 keeps working.

For completeness, we also measured whether the mass storage interface interferes with a serial DFU
transfer, since that would have been the stronger objection to either approach: it does not. A full
serial DFU flash completed normally with MSC mounted — 28.33 s, 928 progress marks, `Device
programmed.` on an nRF52840 already in UF2 mode. So the argument against changing the default is
about nuisance, not breakage.

## The choice of 2400, and its one hazard

2400 is proposed because it is archaic enough to be unused for real data, which is the same reason
1200 was chosen. The hazard is the same one 1200 already has: **open a serial monitor at 2400 baud
and close it, and the device reboots into UF2 mode.** Recoverable (a reset returns to the
application) but surprising.

If you would rather avoid that, the patch is trivially adaptable and we have no attachment to the
value:

- a different rate, or a deliberately odd one such as 1201, which no terminal offers by default;
- or gate the whole thing behind a build flag, so only firmware that wants it responds at all.

Say which you prefer and it will be changed — the mechanism is the point, not the number.

## What is and is not verified

Verified: the patch applies cleanly to `master`, the weak-default pattern matches existing usage in
the same header, and `enterUf2Dfu()` is already declared in the nRF52 core's public `wiring.h`
alongside `enterSerialDfu()`, so the nRF52 implementation compiles against what the core already
exposes.

The 2400 path has **not** yet been exercised on hardware. What has been measured, on an nRF52840
ProMicro and a XIAO nRF52840 Sense, is the behaviour on both sides of it: a 1200-baud touch reaching
serial-only DFU (CDC, no mass storage), and a device in UF2 mode (CDC + MSC) accepting a full serial
DFU flash. Happy to run the 2400 path on both boards before you spend time on this — say so and the
result will be posted here.
