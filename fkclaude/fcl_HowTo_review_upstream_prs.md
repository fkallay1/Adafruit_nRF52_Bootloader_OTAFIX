# The upstream submissions - what is out there, and how to follow up

**Submitted 2026-07-28.** The four bootloader PRs are open against `oltaco`, and two further
changes are prepared but deliberately not sent. Current state:

| what | where | status |
|---|---|---|
| recover serial/USB DFU after a failed flash | [oltaco #47](https://github.com/oltaco/Adafruit_nRF52_Bootloader_OTAFIX/pull/47) | open, `mergeable=clean` |
| reboot when a started transfer goes silent | [oltaco #48](https://github.com/oltaco/Adafruit_nRF52_Bootloader_OTAFIX/pull/48) | open, `mergeable=clean` |
| accept a new session after an interrupted transfer | [oltaco #49](https://github.com/oltaco/Adafruit_nRF52_Bootloader_OTAFIX/pull/49) | open, `mergeable=clean` |
| serial reboot command (`DFU_REBOOT_PACKET`) | [oltaco #50](https://github.com/oltaco/Adafruit_nRF52_Bootloader_OTAFIX/pull/50) | open, `mergeable=clean` |
| CI onto Node 24 actions | branch `feature/ci-node24-actions` | **prepared, not sent** |
| touch 2400 for UF2 mode | `adafruit/Adafruit_TinyUSB_Arduino`, branch in the scratchpad | **prepared, not sent** |
| serial CLI lockup (a separate project) | [meshcore-dev #2978](https://github.com/meshcore-dev/MeshCore/pull/2978) | open since 2026-07-18, nudged |

Each PR cross-references the other three in order of importance, and #47/#48 are linked to
upstream issues #40 and #41 with `Related to` - deliberately not `Fixes`, since neither issue is
fully answered. Comments explaining what is and is not covered are posted under both issues.

Everything for reading them is in **`fkclaude/docs/upstream-prs/`** - one `.diff` (the code) and
one `.msg.md` (the commit message, which is also the PR description) per change.

Related: `fkclaude/fcl_readme_dfu_recovery.md` (what the changes do), `fkclaude/scripts/README.md`
(the test rig), `fkclaude/docs/2026-07-28-dfu-recovery-investigation.md` (how it was diagnosed,
including the dead ends).

## The four PRs

Target branch is **`oltaco/Adafruit_nRF52_Bootloader_OTAFIX` `dev`**. Each branch is exactly
`upstream/dev` **+ 1 commit**, and they are independent - any subset can be accepted, in any
order.

| # | branch | files | diff | what it fixes |
|---|---|---|---|---|
| 1 | `feature/dfu-recover-on-usb` | `src/main.c`, `bootloader.c`, `bootloader_types.h` | 148+/7- | an interrupted serial/USB DFU came back only on BLE - now it comes back on USB, and a dead BLE OTA still resumes on BLE |
| 2 | `feature/dfu-stall-timeout` | `bootloader.c`, `dfu_single_bank.c` | 68+/2- | a transfer that goes silent left the bootloader waiting forever with the app erased - now it self-resets after 15 s |
| 3 | `feature/dfu-retry-after-abort` | `hci_transport.c`, `dfu_single_bank.c` | 62+/1- | retrying after an abort wrote nothing while the host reported success |
| 4 | `feature/dfu-serial-reboot-command` | `dfu_types.h`, `dfu_transport_serial.c` | 44+ | no way for a serial host to ask for a specific DFU mode - adds `DFU_REBOOT_PACKET` (0xF6) |

PR 1 is the headline one and the only one that touches `main.c`. It is also the only one that
introduces `DFU_USB_ENUM_TIMEOUT`; PRs 3 and 4 deliberately do **not** carry a copy of it, so
they stay confined to their own subsystem.

## Step 1 - read the four descriptions

```sh
less fkclaude/docs/upstream-prs/dfu-recover-on-usb.msg.md        # start here
less fkclaude/docs/upstream-prs/dfu-stall-timeout.msg.md
less fkclaude/docs/upstream-prs/dfu-retry-after-abort.msg.md
less fkclaude/docs/upstream-prs/dfu-serial-reboot-command.msg.md
```

The first line of each file is the commit subject; everything after the blank line is the body.
Each body leads with the problem and the fix, then gives the detail and the measured results.

## Step 2 - read the code

Either the saved diffs, or straight from git with your usual viewer:

```sh
less fkclaude/docs/upstream-prs/dfu-recover-on-usb.diff         # saved copy
git diff upstream/dev..feature/dfu-recover-on-usb               # same thing, live
git difftool upstream/dev..feature/dfu-recover-on-usb           # or in a GUI
```

To see it as the maintainer will, per commit and with the message attached:

```sh
git show feature/dfu-recover-on-usb
```

Code comments follow **summary first, then detail** - the big blocks open with a `Summary:`
paragraph and mark the deep part `Detail`.

## Step 3 - check each branch really is clean

Every branch must be one commit on top of `upstream/dev` and must touch nothing else - no
`fkclaude/`, no `.blenv/`, no build output, no line-ending churn:

```sh
git fetch upstream
for b in dfu-recover-on-usb dfu-stall-timeout dfu-retry-after-abort dfu-serial-reboot-command; do
  echo "=== $b"
  git log --oneline upstream/dev..feature/$b          # expect exactly 1 line
  git diff --stat upstream/dev..feature/$b            # expect only the files in the table above
done
```

A line-ending flip would show as a whole file rewritten. The SDK blobs are CRLF and `src/main.c`
is LF; the patches preserve each file's own endings, so the diffs are small.

## Step 4 - build, and flash a candidate if you want to re-check on hardware

```sh
. fkclaude/scripts/win_env.sh
git checkout feature/dfu-recover-on-usb
fkclaude/scripts/bl_build_flash.sh --flash        # BOARD=promicro_nrf52840 by default
```

Or build the whole set as a maintainer merging all four would get it:

```sh
git checkout -B tmp/merged-all upstream/dev
for b in dfu-recover-on-usb dfu-stall-timeout dfu-retry-after-abort dfu-serial-reboot-command; do
  git merge --no-edit feature/$b || echo "CONFLICT in $b"
done
fkclaude/scripts/bl_build_flash.sh --flash
```

Behaviour to expect after flashing, and the scripts that exercise it, are in
`fkclaude/fcl_readme_dfu_recovery.md`. Remember `make clean` after any header change - this
Makefile tracks no header dependencies.

## What has already been verified

| build | FLASH | Δ vs baseline |
|---|---|---|
| `upstream/dev` (baseline) | 32924 B | - |
| PR 1 recover-on-usb | 33108 B | +184 B |
| PR 2 stall-timeout | 32356 B | **-568 B** |
| PR 3 retry-after-abort | 33012 B | +88 B |
| PR 4 reboot-command | 32996 B | +72 B |
| all four merged | 32660 B | -264 B |

PR 2 shrinks the image because it stopped feeding a runtime value into `APP_TIMER_TICKS()`,
whose 64-bit divide had been pulling libgcc's `__udivmoddi4` (716 B) into the bootloader. That
matters here - the region is 38 KB and the baseline already uses 84.8% of it.

- All five builds are clean: no errors, no warnings.
- Merge matrix is clean: all four in five different orders, and all twelve ordered pairs.
- **Every branch was flashed to a ProMicro nRF52840 on its own** and asked for exactly what it
  claims, because a maintainer may take only one of them - plus the three combinations that
  interact and all four merged. 26 of 26 checks passed; full log in
  `fkclaude/docs/2026-07-28-pr-hardware-matrix.log`, reproduce with
  `fkclaude/scripts/pr_hw_matrix.sh`.

| case | what was confirmed on the device |
|---|---|
| PR 1 alone | recovery comes up as CDC + mass storage with the `PROMICRO` volume; the BLE transport hint is written to GPREGRET (`0xA8`) by an interrupted OTA, and the next boot stays on BLE rather than switching to USB |
| PR 2 alone | an abandoned transfer self-resets 16.4 s after the abort; a healthy 29 s flash, ~10 s of it erasing, does not trip the stall |
| PR 3 alone | a retry after an abort writes the image (2/3 in this run) |
| PR 4 alone | reboot command reaches UF2 mode, `mode=app` boots the application, `bank_0` unchanged across both |
| PR 1 + PR 2 | recovery on USB, then a stalled transfer self-resets 16.1 s after the abort with USB back 0.2 s later |
| PR 2 + PR 3 | retry 3/3, and the healthy flash still does not trip the stall |
| PR 1 + PR 3 | recovery on USB followed by a successful retry |
| all four | all seven checks, self-reset 15.0 s after the abort, USB back 0.2 s later |

- Verdicts come from the device - settings page, GPREGRET and program counter over SWD, and USB
  enumeration - never from a DFU client's exit status. A client reporting success while nothing was
  written is one of the bugs being fixed here.
- Retry landed 10/12 across this run and 13/15 including the earlier one, which matches what PR 3's
  description already states: one retry in roughly thirteen still fails transiently, and PR 2's
  stall timeout is the backstop.
- Regressions checked: a valid application still boots, a normal serial flash completes, and a full
  BLE OTA completes.

Known limits, stated in the PR bodies rather than hidden: one retry in 13 still fails
transiently (the PR 2 stall timeout is the backstop), and the nRF52832 path is compiled out in
this fork - no board here selects a non-nRF52840 MCU - so PR 2's effect on it is argued
arithmetically, not measured.

## Step 5 - how these were submitted, and how to follow up

`gh` is **not installed system-wide**; a portable copy lives at `D:\FkDev\GHcli\bin\gh.exe`
(v2.96.0, plain zip, no installer). It authenticates from the Git Credential Manager token:

```sh
GH=/d/FkDev/GHcli/bin/gh.exe
export GH_TOKEN=$(printf "protocol=https\nhost=github.com\n\n" | git credential fill | sed -n 's/^password=//p')
"$GH" pr create -R oltaco/Adafruit_nRF52_Bootloader_OTAFIX --base dev \
  --head fkallay1:feature/dfu-recover-on-usb \
  --title "$(git log -1 --format=%s feature/dfu-recover-on-usb)" \
  --body-file fkclaude/docs/upstream-prs/dfu-recover-on-usb.body
```

Two things that cost time and are worth keeping:

- The body must not repeat the title. Split the commit message: `--format=%s` for the title,
  `--format=%b` for the body.
- **`gh pr edit` fails on this token** - it goes through GraphQL, which demands the `read:org`
  scope even to change a body. The REST path works with the plain `repo` scope:
  `gh api repos/OWNER/REPO/pulls/N --method PATCH --input payload.json`.

To push a change to an open PR, commit on the branch and push normally - the PR follows the
branch. The branches are regenerated from pristine `upstream/dev` by a script rather than
edited in place, so a wording or code change means rebuilding that one branch; the other three
keep their SHAs.

## A mistake worth not repeating

**Never write `#NN` in a commit message on a branch pushed to this fork.** The fork is in
`oltaco`'s fork network, so GitHub turns every `#NN` in a pushed commit into a `referenced`
event on that upstream PR, with the commit subject on display. Two internal `fkclaude:` commits
mentioning `#47` and `#50` therefore leaked working notes into the timelines of PR #47 and #50.

It cannot be undone. Rewriting the messages and force-pushing stops *new* references, but the
events already recorded stay - GitHub keeps them after the commit becomes unreachable, the
orphaned commit is still fetchable by SHA so the link still opens it, and the REST API has no
endpoint to delete a timeline event. Only GitHub Support can purge that.

Write `PR 50`, not `#50`. Check before pushing:

```sh
git log --format=%B origin/master..HEAD | grep -oE '#[0-9]+'
```

File *content* is safe - a `#NN` inside a committed document creates nothing. Only commit
messages, PR/issue bodies and comments autolink.
