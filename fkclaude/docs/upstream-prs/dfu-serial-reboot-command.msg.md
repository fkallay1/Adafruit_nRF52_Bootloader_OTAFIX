dfu serial: add a reboot command so a host can ask for a specific DFU mode

The serial transport has no equivalent of the BLE transport's BLE_DFU_SYS_RESET, so a host
has no way to say 'start over' or 'come back with mass storage'. The only routes into UF2
mode were a physical double tap or destroying the application to force a recovery boot -
awkward for anything driving DFU remotely, and impossible for a bootloader update, since a
DFU package cannot carry one.

Adds packet type 0xF6 with a one-word payload holding the GPREGRET magic to boot with:
0x57 UF2 (CDC+MSC), 0x4e serial only, 0xa8 BLE OTA, 0x00 plain reset.

Local packet types are placed at 0xF0 and above (DFU_LOCAL_PACKET_BASE). Nordic defines
0x00..0x05, so keeping local additions high leaves the low range free should that ever be
extended, and makes it obvious on the wire that a type is not part of the standard protocol.
The type is carried in a full byte and only 0x00 is reserved, so any high value is free.

Backward compatible by construction: process_dfu_packet() drops unrecognised types in its
default case, so a bootloader predating this ignores the packet and carries on. Verified by
flashing a build without the change, sending the packet and watching USB - no
re-enumeration, application untouched. A host can therefore probe with it safely and treat
'nothing re-enumerated' as 'older bootloader'.

Verified on a ProMicro nRF52840: from serial-only DFU, mode=uf2 comes back as CDC+MSC with
bank_0 still BANK_VALID_APP, so the application is untouched; mode=ota comes up advertising
with no USB device; mode=app boots the application (program counter read back inside the
application region).

Re-verified on the final branch, alone and merged with the other three. On a ProMicro nRF52840,
read over SWD: mode=uf2 reaches CDC + mass storage, mode=app boots the application, and bank_0 is
unchanged across both reboots. On a XIAO nRF52840 Sense (S140 7.3.0, no debugger): mode=uf2 reaches
UF2 mode, and mode=app boots the application again.

Note the payload must occupy a whole word - the transport derives its length as
(total_len / 4) - 1 words, so a shorter payload rounds down to zero words and the mode is
silently ignored, leaving a plain reset.

