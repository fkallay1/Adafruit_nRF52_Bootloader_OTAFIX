# Releases and CI - how the automation actually behaves

Everything here was established by running it, on `fkallay1/Adafruit_nRF52_Bootloader_OTAFIX`
(2026-07-28/29). Nothing was tried against `oltaco`.

## What builds, and when

`.github/workflows/githubci.yml` builds **on release creation only**:

```yaml
on:
  #  pull_request:
  #  push:
  release:
    types: [created]
```

`push` and `pull_request` are commented out, which has one consequence worth knowing before you
send anything upstream: **pull requests get no CI at all there.** No maintainer sees a green
check on our PRs, so the measured results written into the PR bodies are the only evidence
offered.

On a release it generates the board matrix from `src/boards/*` (14 boards today), builds each on
a GitHub-hosted `ubuntu-latest` runner with ARM GCC 12.3.Rel1 - nothing runs locally - and
attaches three files per board: `<board>_bootloader-*.zip`, `*.hex`, and
`update-<board>_bootloader-*_nosd.uf2`. 14 x 3 = the 42 assets each upstream release has.

## Cutting a release

```sh
GH=/d/FkDev/GHcli/bin/gh.exe
export GH_TOKEN=$(printf "protocol=https\nhost=github.com\n\n" | git credential fill | sed -n 's/^password=//p')
"$GH" release create <tag> -R fkallay1/Adafruit_nRF52_Bootloader_OTAFIX \
  --target <branch> --title "<tag>" --notes "..."
```

Four things that will bite:

**The tag names the artifacts.** The version comes from `git describe`, so it lands in all 42
asset names *and* in `INFO_UF2.TXT` on the device *and* in `BLEDIS_FW_VERSION` (the Firmware
Revision in the BLE Device Information Service). Tag the exact commit you mean - anywhere else
and you get `-<n>-g<sha>` glued into every filename. Do not invent a version number: follow the
upstream scheme, e.g. `0.9.2-OTAFIX2.2-BP1.3-dfu-recovery-v1`, which says what it is without
claiming to be 0.9.3.

**Releases are repo-level, their content is per-commit.** One list of releases for the repo, but
each is pinned to a tag, and that tag can sit on any branch. Building a release from a feature
branch is normal.

**The workflow comes from the tagged commit, not from the default branch.** Measured: `master`
pinned `checkout@v4` while the tagged branch pinned `@v7`, and `@v7` is what ran. So CI changes
can be tested without touching `master`.

**`default_workflow_permissions` must be `write`.** A fork defaults to `read`, and then every
board builds fine and the last step dies with `Resource not accessible by integration` - which
reads like a code failure and is not:

```sh
"$GH" api repos/OWNER/REPO/actions/permissions/workflow --method PUT -f default_workflow_permissions=write
```

Also: `release: types: [created]` does not reliably fire when you publish a saved **draft**.
Create the release directly, not draft-then-publish.

## The Node deprecation

Every job used to carry `Node 20 is deprecated ... forced to run on Node.js 24`. That is a
warning, not an error - the run is green and the assets appear. But when the fallback is
withdrawn, as it was for Node 12 and 16, the steps will not start, and with `pull_request`
disabled the first sign would be a release producing nothing.

The actions were three majors behind, and the Node version does **not** track the major:

| action | was | Node | now | Node |
|---|---|---|---|---|
| `actions/checkout` | v4 | node20 | v7 | node24 |
| `actions/upload-artifact` | v4 | node20 | v7 | node24 (v5 is *still* node20 - v6 is the first that helps) |
| `softprops/action-gh-release` | v1 | **node16** | v3 | node24 |

Bumped on `feature/serial-dfu-auto-recovery` and verified by a release: 14 boards, 42 assets, and
the annotation gone from every job. The same four-line change is staged for upstream as
`feature/ci-node24-actions` - see `fkclaude/docs/upstream-prs/ci-node24-actions.*`.
