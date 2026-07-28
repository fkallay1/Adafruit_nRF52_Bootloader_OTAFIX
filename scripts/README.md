# Bootloader DFU-recovery test rig

Tooling for developing and verifying the serial/USB DFU auto-recovery behaviour on
a **ProMicro nRF52840 + J-Link**, without guessing at LED blink rates.

## Setup

Everything is driven from Git Bash. `win_env.sh` builds a local shim dir
(`.blenv/`, gitignored) because this machine has no `make`, no usable `python3`
and no ARM toolchain on `PATH`.

```sh
. scripts/win_env.sh            # source it, don't execute
```

Requires: an ARM GCC toolchain, `nrfjprog` (nRF Command Line Tools), and Python
with `pyserial` + `bleak` for the host-side test clients.

## Build / flash

```sh
scripts/bl_build_flash.sh                     # build only (BOARD=promicro_nrf52840)
scripts/bl_build_flash.sh --flash             # + flash bootloader (SD and app survive)
scripts/bl_build_flash.sh --flash --with-sd --chiperase   # clean slate: BL+MBR+SD
BOARD=xiao_nrf52840_ble scripts/bl_build_flash.sh --flash
```

The script derives the artifact name exactly the way the Makefile does rather than
globbing `_build/`. This matters: `GIT_VERSION` gains a `-dirty` suffix as soon as
the tree is modified, so the build dir accumulates differently-named hexes and a
glob will happily flash a **stale** one - silently reflashing an old bootloader
while you think you are testing your change. It also always passes `--verify`,
since nrfjprog warns that programming can fail without reporting an error.

## Observe

```sh
scripts/bl_dev.sh state                 # settings page + GPREGRET, decoded
pwsh -File scripts/observe.ps1 -Ble     # USB CDC + UF2 volume + BLE advertisement
python scripts/watch_usb.py --seconds 15   # catch a device that appears only briefly
python scripts/ble_scan.py --timeout 8     # is the BLE DFU advert up?
```

How to read the USB view:

| observation | meaning |
|---|---|
| CDC port **and** `PROMICRO` volume | bootloader in USB DFU (UF2+CDC) |
| CDC port, **no** volume | serial-only DFU, or the application is running |
| no CDC port, BLE advert | bootloader in BLE OTA mode |

`bank_0`/`GPREGRET` from `bl_dev.sh state` disambiguate the middle row.

## Drive a DFU

```sh
# serial, from a running app (1200-baud touch) or from an already-open DFU session
python scripts/dfu_serial.py --port COM5 --pkg firmware.zip [--touch]

# interrupt a flash to leave the app invalid (the failure this all exists for)
python scripts/dfu_serial.py --port COM5 --pkg firmware.zip --touch --abort-hashes 250

# BLE
python scripts/ble_dfu_flash.py --name PROM_DFU --pkg firmware.zip   # full OTA
python scripts/ble_dfu_start.py --name PROM_DFU --pkg firmware.zip   # start, then abandon
```

`scripts/invalidate_app.py` is a fast synthetic substitute for an aborted transfer
(writes `bank_0 = BANK_INVALID_APP` directly); use a real abort for end-to-end runs.

## Two traps that will waste your afternoon

1. **`nrfjprog --memrd` halts the CPU.** Reading memory during a live USB DFU
   session kills the enumeration, and the device then appears to be in *neither*
   USB nor BLE mode. Observe USB/BLE first, read memory after, or reset in between.
2. **Aborted transfers orphan the DFU client.** `adafruit-nrfutil` runs behind a
   shim, so killing it can leave a python process holding the COM port. Every
   later test then fails with "Access is denied" or "Target is not in DFU mode",
   which looks exactly like a bootloader failure. `dfu_serial.py` now kills the
   whole process tree; `pwsh -File scripts/free_port.ps1` cleans up strays.

## Recovery

A bad bootloader is always recoverable over SWD, and this was verified rather than
assumed - `--recover` erases UICR too, so the restore must include it:

```sh
nrfjprog -f nrf52 --recover
nrfjprog -f nrf52 --program _build/build-<board>/<name>_s140_6.1.1.hex \
         --chiperase --verify --reset
# the app is now gone -> the bootloader comes up in USB DFU; reflash it:
python scripts/dfu_serial.py --port COM5 --pkg firmware.zip
```

Keep a known-good hex before flashing anything new. `.blenv/backup/` holds a full
flash + UICR dump taken with `nrfjprog --readcode` / `--readuicr`.

## Test matrix

Results on ProMicro nRF52840, USB host attached unless stated:

| # | case | expected | status |
|---|---|---|---|
| T0 | valid app, reset | boots app, no DFU | pass |
| T1 | normal serial flash (1200-touch) | completes, app runs | pass |
| T2 | abort mid-flash + reset | USB DFU, re-flashable with no double-tap | pass |
| T3 | same with `GPREGRET=0` | still USB DFU | pass |
| T4 | abort + **no VBUS** (battery) | BLE advert after the enum timeout | not run - same code path as T5 |
| T5 | abort + **charger only** (VBUS, no data host) | USB up, no enumeration, falls back to BLE | pass (charge-only cable) |
| T6 | retry a dirty session without reset | unreliable (pre-existing); a reset always recovers | pass |
| T7 | full BLE OTA | completes, must not regress | pass |
| T8 | `GPREGRET` serial-only override | CDC only, no UF2 drive - override wins | pass |
| T9 | bad BL recovery | `--recover` + reflash restores | pass |
| T10 | XIAO over the ESP web-flash bridge | end-to-end recovery | **pass** - fully hands-free |

T10 needs the fixed bootloader on the XIAO first, and **the ESP bridge cannot deliver
it**: the bridge flashes *application* packages only (its flasher reads
`manifest["application"]` and sends an app-mode DFU START), while a bootloader update
is a `softdevice_bootloader` package (`sd_bl.bin`, SD+BL update mode). Flash the BL
with the XIAO plugged into the PC - double-tap and drop `update-xiao_..._nosd.uf2` on
the `XIAO-BOOT` drive, or `adafruit-nrfutil dfu serial --package
xiao_..._s140_7.3.0.zip` - then move it back to the ESP for the bridge scenarios.

Transport-resume behaviour (second commit):

| case | expected | status |
|---|---|---|
| interrupted serial DFU | `GPREGRET=0x57`, resumes USB DFU | pass |
| interrupted BLE OTA | `GPREGRET=0xA8`, resumes **BLE even with USB attached** | pass |
| repeated resets while advertising | stays on BLE | pass |
| successful update | hint cleared, app boots | pass |
| valid app + BLE OTA request | *not* sticky, reset boots the app | pass |
| power loss | `GPREGRET` cleared by POR -> try USB, fall back to BLE | by construction |

### T10 on a XIAO nRF52840 Sense over the ESP bridge

Bootloader delivered as `.uf2` (double-tap + drop on `XIAO-SENSE`), which kept both
the app and the SoftDevice. `INFO_UF2.TXT` confirmed the build.

| step | result |
|---|---|
| normal flash through the bridge | **pass** (36 s, `done`) |
| interrupt mid-flash | device **stays on USB**, listed at `/devices` as `2886:0045` - it does *not* disappear to BLE |
| retry **without** a reset | **fails** - `DFU write failed` / `bootloader did not appear` |
| after a single reset | comes back as `CDC,MSC` (UF2+CDC = the recovery path), flashes clean, app restored |

So the fix does what it claims over the bridge - recovery lands on USB instead of BLE
and needs no double-tap - but **one reset is still required** when the abort wedges
the DFU transport.

**Separate pre-existing bug this exposed.** `dfu_transport_serial.c:219` is written to
self-heal a dirty session:

```c
case START_PACKET:
    retval = dfu_start_pkt_handle(packet);
    APP_ERROR_CHECK(retval);      // INVALID_STATE -> fault handler -> NVIC_SystemReset()
```

A rejected START should reset the chip and recover. It does not: after the host
disconnects mid-transfer the serial transport stops ACKing anything at all, so no
START is ever processed and the self-healing reset never fires. Most likely the
`data_queue`/HCI buffers are left exhausted and packets are dropped in
`rpc_transport_event_handler` before reaching the DFU state machine.

This is independent of the recovery fix and predates it (it is the doc's optional
"§5 stretch"), but it is the real blocker for hands-free web-flash recovery: the
bridge has no way to reset the target (the bootloader ignores the 1200-baud touch -
no `tud_cdc_line_coding_cb` - and `esp_restart()` does not drop VBUS). On the
ProMicro the same wedge is T6; it stayed a footnote there only because a J-Link
reset was always one command away. It is also intermittent - an immediate retry
sometimes succeeds (T6b), a later one does not (T6c).

## RESOLVED: retry after an interrupted flash

**Root cause.** `m_packet_expected_seq_number` in `hci_transport.c` is initialised only
in `hci_transport_open()`, which runs once per boot, so an interrupted transfer leaves
it mid-stream. The next host session starts numbering again at
`INITIAL_ACK_NUMBER_EXPECTED`, so its first packets mismatch - and the mismatch path
**acknowledges the packet and then discards it**. The peer therefore believes its
packet was delivered. For DFU that is silently destructive: the START is thrown away,
the sequence numbers then drift into alignment, and the entire image is streamed into a
state machine that never started. Nothing is written and the host still reports success.

Proven with SWD-readable counters: during a retry, `START seen` stayed at 1 while 899
data packets were processed, and exactly 3 packets were ACKed-then-discarded (zero
during the original transfer).

**Fix, two parts, both needed:**

1. `hci_transport.c` - treat a jump back to the initial sequence number as a session
   restart and resync, so the new session's START is actually delivered. Safe because
   in normal operation the peer only sends the expected number or a retransmission of
   the previous one, since it advances solely on our acknowledgement.
2. `dfu_single_bank.c` - `dfu_start_pkt_handle()` accepts a START that arrives while the
   state machine is parked mid-stream, instead of returning `NRF_ERROR_INVALID_STATE`.
   The serial transport `APP_ERROR_CHECK`s that error and so rebooted the chip in the
   middle of the new host's handshake; BLE could only report it, never recover.
   `DFU_STATE_PREPARING` is still refused, because an erase may be in flight.

**Measured, verdict read from the device (`bank_0`), never from the DFU client:**

| bootloader | retry without reset |
|---|---|
| unmodified | **0 / 3** |
| part 2 only | 0 / 3 |
| part 1 only (implied - START delivered but then refused) | reboots mid-handshake |
| **both parts** | **12 / 13** |

Regressions after the fix: T0 app boots, T1 normal serial flash, T2 abort+reset lands on
USB DFU, T7 full BLE OTA (95 s) - all pass.

One retry in 13 still failed, transiently and not correlated with abort depth (5/5 at the
deepest setting). So this is a large improvement, not a proof of perfection.

## Investigation trail (kept for the dead ends; conclusions here were superseded above)

Root cause of "a retry after an aborted flash is a coin flip". Measured on a wedged
ProMicro over SWD with `scripts/peek.sh` / `scripts/poke.sh`, which read and write RAM
through J-Link Commander - `nrfjprog --memrd` hangs outright while the bootloader has
a live USB DFU session.

Two hypotheses were tested and **disproved**, both by controlled single-variable pokes
into an otherwise healthy session:

1. *Stale HCI sequence number.* `m_packet_expected_seq_number` is only initialised in
   `hci_transport_open()` (once per boot) and does sit mid-stream after an abort
   (measured 4 where a fresh session starts at 1). But forcing it to 4 in a healthy
   session still flashed fine, because `hci_transport.c` answers a mismatch with
   `ack_transmit()` carrying its expected number, so the host resyncs. By design.
2. *DFU data queue exhaustion alone.* Right after one abort `m_data_queue.count` was 0.

What the wedged device actually shows:

| symbol | value | meaning |
|---|---|---|
| `m_rx_buffer_queue.free_window_count` | 0 | HCI RX pool exhausted, `hci_mem_pool_rx_produce` returns `NO_MEM` |
| `m_rx_buffer_queue.free_available_count` | 16 | buffers allocated and never freed |
| `m_data_queue.count` | 3 | `DATA_QUEUE_FULL()` is `(MAX_BUFFERS-1)==count`, so the DFU queue is FULL |
| `m_dfu_state` | 5 | `DFU_STATE_RX_DATA_PKT` |

So the DFU data queue fills and stops draining, the HCI RX pool is therefore never
freed, and `hci_transport.c:286` falls back to registering the small `m_rx_ack_buffer`
- after which every real packet overflows and is discarded with no ACK. The transport
is dead *below* the DFU layer, which is why the host reports "Target is not in DFU
mode" / "DFU write failed" on its very first packet.

A second, separate defect found while reading that path: returning
`NRF_ERROR_INVALID_STATE` from `dfu_start_pkt_handle()` on a non-IDLE START is
actively harmful, because `dfu_transport_serial.c` `APP_ERROR_CHECK`s it and so
*reboots the chip in the middle of the new host's handshake*. Resetting the state
instead was tried and is **not sufficient on its own** (the START never arrives), so it
was reverted rather than shipped unverified.

Suspects worth checking next, in order:
- `process_dfu_packet()` returns early on `STOP_DATA_PACKET` **without** freeing that
  queue element, so every completed transfer may leak one of the 4 slots.
- whether `hci_transport_rx_pkt_consume()` is reached for packets dropped because
  `data_queue_element_alloc()` failed.
- `DATA_QUEUE_FULL()` wasting a slot via `(MAX_BUFFERS - 1)`.

### Two more attempts, both rejected (do not retry these)

**3. Reset the DFU state on a non-IDLE START.** Necessary but not sufficient - the
transport is already dead, so the START never arrives. Reverted.

**4. Stall timeout: reboot when an established transfer goes silent.** Superficially the
obvious fix, and the pieces are already there - the only DFU timer is
`APP_TIMER_MODE_SINGLE_SHOT` and its handler returns as soon as `tud_mounted()`, so
nothing supervises a live transfer, and `dfu_startup_packet_received` (set by
`process_dfu_packet` on every packet) is a ready-made activity flag. Implemented as a
repeated tick that reboots after 3 silent ticks.

**It made things worse and was reverted.** The reboot puts the device back through the
recovery path, which gives USB only `DFU_USB_ENUM_TIMEOUT` (3 s) to re-enumerate. After
a reset - especially several in a row - the host is not always that quick, so the
device fell through to the BLE fallback and *left USB entirely*. Measured: after the
stall reset the ProMicro was advertising `PROM_DFU` with no USB device at all. For the
web-flash case that is strictly worse than needing one reset press, because the device
disappears from `/devices` instead of waiting there.

So a fix must **keep USB up**: re-initialise the DFU session *in place* rather than
rebooting - reset `m_dfu_state` to IDLE, re-init the serial data queue
(`data_queue_init()`) and the HCI RX pool so `free_window_count` recovers, all without
dropping the USB connection. Doing that from a timer/interrupt context needs care
(the pool and queue are touched from the SLIP/HCI callbacks), which is why it was not
attempted at the end of a long session.

### Harness hygiene (this invalidated real measurements)

An aborted transfer can leave an orphaned `adafruit-nrfutil` holding the COM port, and
then *everything* fails with "Target is not in DFU mode" - indistinguishable from a
bootloader fault. This silently invalidated a whole round of conclusions, including
making a working device look wedged while its PC register showed it happily running the
application. `dfu_serial.py` now refuses to start until the port actually opens and
exits with code **4** for that case, so harness failures can never be mistaken for
device verdicts; `scripts/test_retry.sh` counts them separately.

### CORRECTION - the 5/5 below is wrong, adafruit-nrfutil lies

Everything in the section that follows was measured with "adafruit-nrfutil printed
Device programmed" as the success criterion. **That criterion is invalid.** On serial the
DFU-layer error never reaches the host: dfu_transport_serial.c only APP_ERROR_CHECK()s
it locally, so nothing goes back over the wire. The host therefore streams the whole
image into a session that ignores it, gets HCI-level ACKs for every packet, and reports
success while the device wrote nothing.

Re-measured with the verdict read from the device instead (`bank_0` in the settings page
over SWD, VALID_APP or not):

| bootloader | nrfutil says | bank_0 says |
|---|---|---|
| unmodified | "Device programmed." 3/3 | **NOT programmed 3/3** |
| + `dfu_start_pkt_handle` re-init | "Device programmed." 3/3 | **NOT programmed 3/3** |

So a retry after an interrupted flash **never** works without a reset, the bootloader
really is left wedged (`m_dfu_state = DFU_STATE_RX_DATA_PKT`), and the re-init fix
changes nothing measurable - `m_data_received` and `m_dfu_state` come out bit-identical
with and without it, i.e. the START never reaches dfu_start_pkt_handle because the
transport drops it first. The fix was therefore not committed.

The ESP bridge was the honest reporter all along: `web_flash.cpp` verifies the device
actually rebooted into the app, which is why it said "flashed, but the device did not
reboot into the app - the image was rejected or the bootloader session is dirty".

**Any future test of this must verify from the device side, never from the DFU client's
exit status.**

### Superseded: the (wrong) 5/5 measurement

Everything above assumed "retry after an aborted flash is broken on the bootloader
side". A controlled measurement says otherwise. Five cycles of abort-then-retry with
**no reset**, entering DFU deterministically over SWD (`GPREGRET=0x4E` + reset, so the
result never depends on a 1200-baud touch finding a running app) and with the port
hygiene guard in place:

| bootloader | retry without reset |
|---|---|
| unmodified (the two recovery commits only) | **OK=5 FAILED=0** |
| plus the `dfu_start_pkt_handle` re-init | OK=3 FAILED=2 |

So on the ProMicro over direct USB the retry already works every time, and the extra
"fix" was no improvement - it was discarded rather than committed. The earlier
"retry is a coin flip" impression came from a harness that was quietly failing:
orphaned `adafruit-nrfutil` processes holding the COM port, and `--touch` cycles run
against a device whose application had already been erased.

**What is actually still unexplained is the ESP bridge path**, where a retry did fail
repeatedly (`DFU write failed`, then `bootloader did not appear (timeout)`). That
differs from the direct-USB case in how the transfer dies - the web client closes a
WebSocket and the ESP then closes the CDC, rather than a host process being killed -
and in the ESP's own probe/re-enumeration logic (`web_flash.cpp`, `run_dfu(probe=true)`
then `enter_dfu` + `wait_for_reenum`). That is where the investigation should continue,
on the bridge, instead of patching the bootloader against a defect that direct-USB
measurements do not show.

Also worth knowing for any future attempt: the serial path erases the whole
application region up front, ~90 ms per page, so a 460 KB image means **~10 s with no
DFU packets** at the start of every flash (the ESP budgets exactly that:
`erase_ms = (image_size/4096 + 1) * 90`). Any inactivity-based supervision has to sit
well above that, which is what made the 4-second stall timeout reboot the chip during
normal flashes.

### Why BLE never gets stuck, and what that says about the ESP bridge

BLE DFU has a host-initiated reset opcode that serial does not
(`dfu_transport_ble.c`, `BLE_DFU_SYS_RESET` = op 6):

```c
case BLE_DFU_SYS_RESET:
    err_code = dfu_transport_ble_close();
    APP_ERROR_CHECK(err_code);
    dfu_reset();            // reboots the device
    break;
```

Nordic's phone DFU libraries (nRF Connect and friends) send it on abort/cleanup, and
the BLE transport also self-resets when activation fails (`dfu_image_activate()` ->
`dfu_reset()`). So a BLE OTA that dies halfway is recovered *by the host telling the
device to reboot* - which is why flashing from a phone never ends up wedged, however
often the transfer breaks.

The legacy serial protocol has no equivalent: only `STOP_DATA_PACKET` (end of image),
and `adafruit-nrfutil` never sends an abort. On serial the reset therefore happens
**by accident**: the retry's START is rejected, `dfu_transport_serial.c` APP_ERROR_CHECKs
it, the fault handler reboots the chip, and adafruit-nrfutil survives that and succeeds
on its own retry. That is why the direct-USB baseline measures 5/5 despite the state
machine never being cleaned up deliberately.

The ESP bridge takes the same reboot but does not survive it: `web_flash.cpp` treats the
write failure as fatal and then calls `wait_for_reenum()`, which waits for a **new**
busid - while the rebooted device comes back on the same one. Hence "DFU write failed"
followed by "bootloader did not appear (timeout)".

So the remaining failure is host-side, in the bridge, not in the bootloader: after a
failed probe or write it should re-probe the *same* busid rather than only waiting for a
new device to appear.

## Three follow-up questions, answered with measurements

**Does a reset fix the bad state? Yes - always.** A fresh boot runs
`hci_transport_open()` (which reinitialises `m_packet_expected_seq_number`) and
`dfu_init()` (which sets `DFU_STATE_IDLE`), so both defects behind the wedge are
cleared. Every test cycle in this file starts with a reset and its first flash always
works. A reset was never the problem; automating one was.

**So why is a timeout-triggered reset not a good fix?** Two measured reasons:

1. The serial path erases the whole application region up front, ~90 ms per page, so a
   460 KB image means **~10 s with no DFU packets at the start of every flash** (the ESP
   budgets exactly that: `erase_ms = (image_size/4096 + 1) * 90`). A 4-second inactivity
   threshold therefore fired *mid-erase* and rebooted the chip during **normal** flashes.
   Any such supervision has to sit well above 10 s.
2. After the reboot the device re-enters the recovery path, which grants USB only
   `DFU_USB_ENUM_TIMEOUT` (3 s) to re-enumerate. After repeated resets the host was not
   always that quick, so the device fell through to the BLE fallback and *left USB* -
   the opposite of what the web-flash case needs. Measured: `PROM_DFU` advertising with
   no USB device at all.

Both are fixable (threshold > 15 s, longer enumeration window), so a timeout reset is
implementable - but it is a blunt workaround: it loses the USB session and costs a reboot
plus a host retry every time, instead of letting the retry simply succeed. With the real
fix it is unnecessary. It would still have value as a *safety net* for the case no host
ever returns, leaving the device parked in DFU with an erased application forever.

**Why SEGGER RTT was abandoned - a stale object file, not an RTT problem.** The
bootloader's `PRINTF` goes to RTT under `DEBUG=1`, and `JLinkRTTClient/Logger/Viewer` are
installed. The `DEBUG=1` build appeared broken because its hex still carried
`UICR BOOTADDR = 0xF4000` while the code was linked at `0xEA000` (the debug linker moves
FLASH down by 40 K), which would have run the *stale* bootloader still sitting at
0xF4000. Cause: `m_uicr_bootloader_start_address = BOOTLOADER_REGION_START` lives in
`bootloader_settings.c`, and **make does not rebuild when only CFLAGS change**, so the
object file from the non-debug build was reused. A clean build is correct:

```sh
make BOARD=<board> MKDIR="mkdir -p" DEBUG=1 clean
make BOARD=<board> MKDIR="mkdir -p" DEBUG=1 all   # -> UICR BOOTADDR = 0xEA000
```

Always `make clean` when toggling `DEBUG`. This was the third stale-artifact trap in this
work, after the stale `_build` hex and the orphaned COM port - worth assuming staleness
first whenever a change appears to have no effect.

## Stall timeout (15 s) + self-reset, and how to use SEGGER RTT

### Stall supervision - implemented and verified

`bootloader.c` now drives two independent timeouts from one 1 s tick:

- **enumeration** - expires after `timeout_ms` (`DFU_USB_ENUM_TIMEOUT`, raised to 10 s) and
  leaves DFU, exactly as before;
- **stall** - `DFU_STALL_TICKS` (15) consecutive ticks with no DFU activity while a
  transfer had already started -> `NVIC_SystemReset()`.

`dfu_startup_packet_received` is the activity flag. Crucially the serial erase loop in
`dfu_single_bank.c` now sets it per page: erasing the region takes ~90 ms per page, about
10 s for a 460 KB image, with no packets arriving. Without that, a 15 s threshold trips
during a **normal** flash on a large image and reboots mid-erase - which is exactly how the
first attempt at this failed.

`DFU_USB_ENUM_TIMEOUT` was raised from 3 s to 10 s so the deliberate reboot cannot fall
through to the BLE fallback while the host is still bringing the port back up.

Measured on the ProMicro:

| test | result |
|---|---|
| normal flash (27.7 s, ~10 s of it erasing) | pass - stall does **not** trip |
| 786432-byte image, ~17.3 s of erase (longer than the 15 s threshold) | pass - see the elapsed-time note below |
| abort, then do nothing | self-reset at **15.07 s**, back on USB at **15.29 s** (0.22 s gap), **not** BLE |
| flash after the self-reset, no human action | pass, `bank_0 = VALID_APP` |
| retry within the 15 s window (no reset involved) | 3/3 pass - handled by the HCI resync + DFU re-init |
| T7 full BLE OTA | pass (OTA has no such timer, so it is unaffected) |
| T0 valid app boots | pass |

So the two mechanisms compose: a retry inside 15 s succeeds without any reboot, and if no
host ever comes back the device recovers itself and waits on USB, ready to be flashed.

### SEGGER RTT - working recipe

`PRINTF` in the bootloader goes to RTT under `DEBUG=1`. Four things must line up, and each
one silently defeats RTT on its own:

```sh
# 1. ALWAYS clean when toggling DEBUG - make does not rebuild on CFLAGS changes, and a
#    stale bootloader_settings.o leaves UICR pointing at the non-debug 0xF4000 while the
#    code links at 0xEA000, so the chip runs the OLD bootloader.
make BOARD=promicro_nrf52840 MKDIR="mkdir -p" DEBUG=1 clean
make BOARD=promicro_nrf52840 MKDIR="mkdir -p" DEBUG=1 all
nrfjprog -f nrf52 --program _build/build-<board>/<name>_nosd.hex --sectoranduicrerase --verify --reset
nrfjprog -f nrf52 --memrd 0x10001014 --n 4     # must read 000EA000

# 2. Keep the bootloader RESIDENT. Once it jumps to the application, the app's RAM
#    overwrites the RTT control block and the logger will never find it.
nrfjprog -f nrf52 --memwr 0x4000051C --val 0x4E && nrfjprog -f nrf52 --reset

# 3. Give a wide search range - the default does not cover the bootloader's RAM.
"/c/Program Files/SEGGER/JLink_V794e/JLinkRTTLogger.exe" -Device NRF52840_XXAA -If SWD \
   -Speed 4000 -RTTSearchRanges "0x20000000 0x40000" -RTTChannel 0 rtt.log &

# 4. Do NOT run nrfjprog while the logger holds the probe. Drive the device over USB
#    instead (scripts/dfu_serial.py).
```

Verified output during a real flash - 4142 bytes, the whole trace:

```
Bootloader Start
Erase 0x00026000 ... Erase 0x000EA000
Write 0x00026000 ... Write 0x00096000
App is valid
SD_MBR_COMMAND_INIT_SD
SoftDevice exist
```

The `DEBUG=1` layout moves the bootloader to `0xEA000` and sets
`DFU_APP_DATA_RESERVED=0`, so it is a diagnostic build only - do not ship it, and remember
to `make clean` again before building a normal one.

## T10 re-run with the complete fix: hands-free recovery over the ESP bridge

XIAO nRF52840 Sense, production bootloader `-13-g8a00dab`, delivered as `.uf2` (app and
SoftDevice preserved). The scenario that previously needed a physical reset:

```
normal flash over the bridge                      done, 35 s
abort mid-flash at 151552 bytes
  -> 1-5 | 2886:0045 | CDC        wedged bootloader (ESP had touched it to serial-only)
  -> 1-6 | 2886:0045 | CDC,MSC    self-reset at ~15 s, back via the recovery path, on USB
retry, no human action            done, 32.5 s
  -> 1-7 | 2886:8044 | CDC        application running again
```

**No ESP firmware change was needed** - the earlier proposal to re-probe the same busid is
unnecessary, and the trace shows why. The self-reset gives the device a *new* identity
(`1-5` -> `1-6`), which satisfies `wait_for_reenum()`'s "identity not in the snapshot"
condition, and `run_dfu(probe=true)` then finds a clean IDLE bootloader on the first try
(`log:checking 1-6...` straight into flashing, `enter_dfu` never called).

One timing note: the ESP's post-flash verification window is ~6 s while the self-reset
takes 15 s, so an attempt made *during* those 15 s can still report failure. The next one
succeeds. `BOOTLOADER_WAIT_MS` in web_flash.cpp is already 15 s, which is why the
re-enumeration is caught.

### The stall check must measure elapsed time, not count ticks

The first implementation counted handler invocations, assuming they are one second apart.
They are not. A long blocking erase stops `app_timer` from running, and it then **catches up
by calling the handler many times in immediate succession**. Only the first of that burst
sees the activity flag; the rest run the counter straight past the threshold.

Measured with a deliberately padded 786432-byte package (192 pages, ~17.3 s of erase):

| build | result |
|---|---|
| counting invocations, threshold 15 | **reset at 17.34 s** - killed a healthy flash the moment the erase finished |
| counting invocations, threshold 60 | passes (46.9 s) - which is what proved the stall timer was the culprit |
| **elapsed time via `app_timer_cnt_get()`, threshold 15 s** | **passes** (47.1 s, `bank_0=VALID`, size `0xC0000`) |

So marking each erased page as activity is necessary but not sufficient - the check itself
has to be time-based:

```c
uint32_t const now = app_timer_cnt_get();
if (dfu_startup_packet_received) { ...; m_dfu_last_activity = now; }
else if (m_dfu_transfer_started &&
         app_timer_cnt_diff_compute(now, m_dfu_last_activity) >= APP_TIMER_TICKS(DFU_STALL_MS))
    NVIC_SystemReset();
```

Re-verified afterwards: abandoned transfer still self-resets (15.94 s, USB back at 16.14 s),
normal flash unaffected, retry-within-the-window 2/2.

To reproduce the long-erase case, pad an image and repackage it - the erase loop length comes
from the size **declared in the START packet**, so a padded `.bin` is enough:

```python
padded = app + b"ÿ" * (0xC0000 - len(app))     # keep under 0xC4000 for nRF52840
# write at offset 0x26000, then: adafruit-nrfutil dfu genpkg --dev-type 0x0052 --application padded.hex out.zip
```

## Bridge reliability run (BL -15-g79655e5) and what selects CDC vs CDC+MSC

Six abort-then-recover cycles over the ESP bridge on a XIAO nRF52840 Sense, aborting at
151 kB .. 303 kB, verdict taken from `/devices` reporting the application's PID:

```
recovered on 1st attempt : 6 / 6
needed a 2nd attempt     : 0 / 6
still broken after 2     : 0 / 6
```

Each cycle followed the same shape: abort -> bootloader (`2886:0045`, `CDC`) -> stall
self-reset ~15 s later, re-appearing with a new busid and `CDC,MSC` -> flash `done` ->
application back (`2886:8044`). No human action anywhere.

(For contrast, the earlier 12/13 figure was measured *before* the stall timeout existed, so
a failed retry then had no automatic backstop. It now costs ~15 s and one more attempt.)

### Interface set: `usb_init(serial_only_dfu)`

`main.c` passes `serial_only_dfu = (gpregret == DFU_MAGIC_SERIAL_ONLY_RESET)` (0x4E) as
`cdc_only`, so:

| how DFU was entered | GPREGRET | interfaces |
|---|---|---|
| 1200-baud touch (app-driven; the ESP's `enter_dfu`) | 0x4E | CDC |
| recovery: invalid app, no magic | none | CDC + MSC |
| self-reset after a dead transfer | 0x57 (UF2) | CDC + MSC |
| double reset | none | CDC + MSC |

The touch is handled by the *application*, and the Adafruit core maps it to 0x4E - which is
why a touched device is CDC-only. The transport hint written at `DFU_BANK_0_ERASED`
deliberately uses the **UF2** magic rather than serial-only, so a recovery boot exposes MSC
as well.

**Consequence worth knowing:** a recovered device offers UF2 mass storage, and UF2 *can*
carry a bootloader update - which the DFU zip path cannot (`dfu_nrf.cpp` hardcodes
`DFU_UPDATE_MODE_APP`, and the web page requires `manifest.application`). So a future ESP
feature could offer ".uf2 upload" whenever a device is in UF2 mode, covering bootloader
updates over the bridge. It needs the ESP to issue SCSI WRITE10 - `ghostfat` parses UF2
blocks straight out of the writes, so no FAT driver is required - and it only applies when
the device is already in UF2 mode, because the ESP cannot force 0x57 through a 1200-touch.

## Reaching UF2 mode (mass storage) on demand, without destroying the application

Two independent routes, both verified on the ProMicro. Either gives `CDC + MSC` with
`bank_0` still `BANK_VALID_APP`, i.e. the application survives.

### 1. New bootloader command: `DFU_REBOOT_PACKET` (0x06)

The serial transport had no equivalent of the BLE transport's `BLE_DFU_SYS_RESET`, so a host
could not say "come back in UF2 mode". Added as a local extension - packet type `0x06`,
payload = the GPREGRET magic to boot with (`0x57` UF2, `0x4e` serial, `0xa8` OTA, `0x00`
plain reset). See `scripts/dfu_reboot.py`.

```sh
python scripts/dfu_reboot.py --port COM5 --mode uf2     # serial DFU -> UF2 DFU, app intact
```

Verified: `uf2` gives CDC+MSC with the app intact, `ota` comes up advertising over BLE with
no USB, `app` boots the application (PC read back inside the app region).

**It is backward compatible by construction.** Nordic defines packet types 0x00..0x05 and
`process_dfu_packet()` drops anything else in its `default:` case, so a bootloader that
predates the extension ignores it and carries on - verified by flashing the pre-extension
bootloader, sending the packet and watching USB: no re-enumeration, application untouched.
A host can therefore probe with it harmlessly: if the device re-enumerates it understood, if
nothing happens the bootloader is older.

Payload gotcha: the bootloader computes payload length as `(total_len / 4) - 1` **words**, so
the mode needs its own 32-bit word. A 5-byte payload rounds down to zero words and the mode
is silently ignored (the device just resets).

### 2. Patch the 1200-baud touch in the application's core

`enterSerialDfu()` -> `enterUf2Dfu()` in `Adafruit_TinyUSB_nrf.cpp`'s
`TinyUSB_Port_EnterDFU()`. Both magics keep CDC, so serial DFU still works; MSC is added.
`wiring.c` already provides `enterUf2Dfu()`, `enterSerialDfu()` and `enterOTADfu()`, all
declared in `wiring.h`, so no new core API is needed.

Verified: plain 1200-baud touch -> CDC+MSC, `bank_0` still valid.

**Two traps here.** MeshCore does not use the stock core - `platformio.ini` pins a fork,
`meshcore-dev/Adafruit_nRF52_Arduino#d541301`, installed as
`framework-arduinoadafruitnrf52@src-<hash>`. Patching the stock
`framework-arduinoadafruitnrf52` has no effect at all. And PlatformIO does not notice an
edit inside a package, so `pio run -t clean` is required before the change is compiled in.

Unlike route 1 this works with **old** bootloaders too, because `0x57` -> UF2 is stock
bootloader behaviour (the same path a double tap uses). That makes it the better route for
pushing a *bootloader* update to a healthy device, which the DFU zip path cannot carry at
all (`dfu_nrf.cpp` hardcodes `DFU_UPDATE_MODE_APP`, and the web page requires
`manifest.application`).

## Bootloader size

`promicro_nrf52840`, current branch:

| region | used | size | free |
|---|---|---|---|
| FLASH (code) | 32 668 B | 38 KB (38 912 B) | **6 244 B, 16 %** |
| RAM | 27 784 B | 224 KB | 12 % used |
| BOOTLOADER_CONFIG | 88 B | 2 KB | |
| BOOTLOADER_SETTINGS | 4 KB | 4 KB | fixed page |

Everything added in this work - USB recovery, transport resume, HCI resync, DFU re-init,
stall supervision and the reboot command - costs roughly **300 bytes** in total. The layout
is fixed: code at `0xF4000`..`0xFD800`, then `BOOTLOADER_CONFIG` (2 K), `MBR_PARAMS_PAGE`
(4 K at `0xFE000`), `BOOTLOADER_SETTINGS` (4 K at `0xFF000`), and `DFU_BL_IMAGE_MAX_SIZE`
(40 K) caps what a bootloader self-update can carry. Growing past 38 KB means moving
`BOOTLOADER_REGION_START`, which changes UICR, shrinks the application region and forces an
SWD reflash of every existing device rather than a UF2 update.

### A fourth stale-artifact trap: the Makefile does not track headers

Changing `DFU_REBOOT_PACKET` from `0x06` to `0xF6` in `dfu_types.h` appeared to break the
command - the device stopped entering UF2 mode. It had not broken: `dfu_transport_serial.o`
was two hours older than the header, because this Makefile has no header dependencies. The
old `0x06` binary was still running.

Confirm what is actually in the image rather than trusting the build:

```sh
arm-none-eabi-objdump -d _build/build-<board>/<name>.out | grep -E "cmp.*0xf6"
```

**Always `make clean` after editing a header.** That is the fourth instance of the same class
of failure in this work, after the stale `_build` hex, the orphaned COM port and the stale
object from a `CFLAGS` change.
