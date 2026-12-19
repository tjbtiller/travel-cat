# Travel Cat OTA — how every cat keeps itself up to date

Version 1.0 · implements the autonomous-update policy:

> "travel cat needs to automatically update itself … openwrt and if we make any changes to travel
> cat … autonomous as well so user can forget about it and it stays up to date properly. really
> seamless. really not for a tech person. it just has to work. no fuss."

This supersedes DESIGN §0.3 ("cannot silently reflash itself") and the old §4.1 ("no automatic
flashing, ever"). Nobody configures anything: auto-update is on from the first boot, the channel
address and the release key's public half are in the image, and the cat looks for a newer
Travel Cat at a quiet hour, checks it five ways, installs it keeping everything the user set
up, judges the result after the reboot, and goes back by itself if the new version is not well.

## 0. The one paragraph

**One signed channel carries everything a newer image is.** Upstream OpenWrt point releases are
rebuilt *into* our image and published there; every Travel Cat change rides the same rebuild.
The device never asks "is there a new OpenWrt" — it asks "is there a newer Travel Cat", and a
number in a signed manifest answers. Nothing is ever flashed unless the manifest's usign
signature verifies against the key baked into the image, the build is newer than the running
one, the board matches, the image's size and sha256 are the manifest's, and the image's own
`sysupgrade -T` validator accepts it. The upgrade keeps the configuration. After the reboot the
cat has 15 minutes to come up healthy; if it does not — or it keeps rebooting — the updater
goes back to the previous release by itself and never offers the bad build to that cat again.

## 1. What the hardware allows — and what it does not

Read from unit A on the bench (`cat /proc/mtd`, 2026-12-17) and the v25.12.6 device tree:

| Partition | Size | Note |
|---|---|---|
| `u-boot` | 0x30000 | Cudy's own, never replaced; holds the TFTP recovery |
| `u-boot-env` | 0x10000 | |
| `factory` | 0x10000 | radio calibration |
| **`firmware`** | **0xf80000 (15.5 MiB)** | kernel + squashfs + `rootfs_data` (the overlay, jffs2), split dynamically by the boot loader: mtd4 kernel, mtd5 rootfs, mtd6 rootfs_data |
| `debug`, `backup`, `bdinfo` | 64 KiB each | read-only; OpenWrt never touches them |

- **One firmware partition. No A/B, no dual boot, no boot-count fallback in the bootloader.**
  A sysupgrade overwrites the only image. An image that does not boot cannot be rolled back by
  software: the cat comes back through **Cudy's u-boot TFTP recovery** (stock firmware, reset
  button at boot — RESEARCH §4, FLASH-CHEAT §9), then hops 2–3 again.
- **128 MiB RAM, no RTC.** `/tmp` is tmpfs: a 7.3 MiB image fits many times over. Before ntpd
  fires the clock is only the image's build date (`sysfixtime`), so the nightly pass waits for
  a real clock.
- What software *can* protect, it does (§3): verification before the flash, a health judgement
  after it, and a rollback for every failure that still boots. The one unprotected window is
  the ~90 s flash itself (power loss then = TFTP recovery) — which is why the flash happens in
  the quiet hour and never while the app is in use.
- Upstream's own tools do not fit: `owut`/attended-sysupgrade builds an image from the
  *installed package list* on the ASU server ([wiki](https://openwrt.org/docs/guide-user/installation/sysupgrade.owut));
  Travel Cat's image is the ImageBuilder plus overlay files and a per-unit identity, which no
  package list can express. And `apk upgrade` has nothing to offer: a release's package feed is
  frozen at release, fixes arrive as the next point release — that is, as an image.

## 2. The channel

A channel is a **static tree on HTTPS**, nothing more. No server code, no account, no device
identity ever leaves the cat.

```
<base>/<channel>/latest.json          the channel's current manifest …
<base>/<channel>/latest.json.sig      … and its usign signature
<base>/v<build_id>/manifest.json      every release, immutable, for the lifetime of the channel
<base>/v<build_id>/manifest.json.sig
<base>/v<build_id>/travelcat-<version>-<openwrt>-unit-<A|B>-sysupgrade.bin
```

Channels are `stable` (what every cat takes) and `beta` (what the watcher publishes to first).
Promotion copies the pointer; a release is published once and never changed.

**Default host: a GitHub release tree.** `<base>` = `https://github.com/tjbtiller/travel-cat/releases/download`
(the repository's own releases);
each release is a tag `v<build_id>`, each channel a tag (`stable`, `beta`) whose only assets are
`latest.json` and its signature. Zero infrastructure, HTTPS with a public certificate the
image's `ca-bundle` knows, immutable per-release URLs for rollback, `gh release` to publish.
The images contain nothing secret (the SSID is broadcast anyway; no PSK, no root password —
§4), so a public repository is fine. **Alternative:** any static webroot behind an HTTPS name —
set `TC_OTA_UPLOAD=rsync` and `TC_OTA_RSYNC_DEST` in `$HOME/.config/travel-cat/ota.conf`; the
device side is identical.

### Manifest

```json
{ "schema": 1, "product": "travel-cat", "board": "cudy,tr1200-v1",
  "path": "v202612181830", "build_id": 202612181830,
  "version": "1.0.0", "commit": "579305f", "openwrt": "25.12.6", "date": "2026-12-18T18:30:00Z",
  "notes": "First OTA release", "min_build": 0,
  "url": "https://github.com/tjbtiller/travel-cat/releases/download",
  "units": { "A": { "file": "travelcat-1.0.0-25.12.6-unit-A-sysupgrade.bin", "sha256": "…", "size": 7602451 },
             "B": { "file": "…-unit-B-…", "sha256": "…", "size": 7602451 } } }
```

| Field | Meaning |
|---|---|
| `build_id` | **The order of releases.** UTC to the minute of the build (`date -u +%Y%m%d%H%M`), one number for every image a `build-image.sh` run produces. Newer = install, same/older = nothing to do. Downgrades and replays of old signed manifests are impossible by construction. |
| `version` | The name people see (`VERSION` in the repo; `tools/bump-version.sh`). Not used for ordering. |
| `units` | One image per identity — the SSID and cat name are in ROM, so a cat only ever takes *its own* image. A unit without a ROM identity (the generic image) never updates itself. |
| `min_build` | The oldest device `build_id` that may take this release in one step. For a release that needs a migration the updater cannot do, so the cat says a manual update by cable is needed instead of failing nightly. |
| `url` | Optional. A signed manifest is the **only** thing allowed to move the channel: if it differs from `ota_url`, the updater adopts it and commits. Hosting can change without touching a cat. |
| `notes` | One line, shown in the PWA. |

### Keys

OpenWrt **usign (Ed25519)** — the signer already in every image (`/usr/bin/usign`), so the host
signs with the very binary the device verifies with (`tools/ota-usign` runs the image's own
usign under qemu-user when no native one is installed).

- public: `keys/ota.pubkey` + `keys/ota.fingerprint` — in the repo, baked into every image as
  `/etc/travelcat/ota.pubkey`
- secret: `$HOME/.config/travel-cat/ota/release.sec` (0600; `TC_OTA_KEY` overrides) — this host
  only, never in git, never on a device

Generated once by `tools/ota-keygen.sh` (fingerprint `80c43204c820806d`). Back the secret key
up in the password manager: losing it means a new key, a rebuild and a reflash of every cat by
cable. Compromise of the build host's key is the one thing that could push a bad image, so the
secret key lives outside every repository and worktree.

## 3. What the device does — `/usr/bin/tc-ota`

A BusyBox-ash script using only what the image has (jq, curl, usign, sha256sum, flock, uci,
sysupgrade). Started by cron, by the engine (PWA buttons), or at boot — never a daemon.

### 3.1 The nightly pass (`tc-ota run`, cron: a random minute of the quiet hour, default 03:00 local)

Every gate answers "would anyone be surprised by a reboot right now?"; any `skip` leaves the
cat alone until the next night and writes nothing to flash.

| Gate | Skips when | Why |
|---|---|---|
| auto-update | `travelcat.config.ota_auto = 0` | the one switch the PWA has |
| settling | an update is already in flight (`pending` on flash) | `postboot` owns that |
| set-up | the walkthrough is not finished | a brand-new cat mid-walkthrough must not reboot |
| clock | `/var/run/travelcat/ntp.synced` is missing (ntpd's hotplug chain, `/etc/hotplug.d/ntp/30-travelcat-ota`) | before that the clock is the image's build date: "03:00" would be any real hour |
| quiet hour | the hour is not `ota_hour` | defends against a stray manual/cron call at noon |
| jitter | + 0–9 random minutes | two cats never flash in the same minute |
| sign-in | the engine is in `PORTAL` | someone is in a hotel captive portal |
| app in use | `tc-api` was asked for state in the last 15 min (`/var/run/travelcat/ui/active`, touched by the unprivileged CGI) | someone has the app open |

Then: fetch `latest.json` + signature → verify → compare → and only if the channel offers a
newer build:

| # | Gate | Fails as |
|---|---|---|
| 1 | usign signature against `/etc/travelcat/ota.pubkey` | `unsigned` — "did not pass its security check" |
| 2 | `build_id` newer, not in `blocked`, `≥ min_build`, schema/product right | `same`/`older` (nothing to do), `blocked`, `too-old`, `malformed` |
| 3 | `board` is this board | `board` |
| 4 | downloaded size and sha256 are the manifest's | `image` — "did not match what was signed" |
| 5 | `sysupgrade -T` — the image's own validator (metadata, board, `compat_version` incl. "keep config allowed") | `validator` — "cannot take that update" |

`tc-ota check` runs 1–3 and stops (never installs). `tc-ota install` — the PWA's "Update now" —
runs 1–5 with only the waiting skipped.

### 3.2 Install

1. Room check: `MemAvailable ≥ 16 MiB + image`, `/tmp` free ≥ image + 2 MiB.
2. Download to `/tmp/travelcat-ota/image.bin` (tmpfs; the flash is never a scratchpad).
3. **On flash, before the flash:** `pending = {target, from, started, boots: 0, rollback: false}`
   in `/etc/travelcat/ota-state.json` — the only file of ours an upgrade keeps. The backup
   archive `sysupgrade` builds a moment later carries it into the new image.
4. `touch /var/run/travelcat/update.running` — the engine's own flag: rapid white LED and
   `update.running` in the state.
5. `sysupgrade -v <image>` — **keep-config: never `-n`, never `-F`.** Its exit code is **not**
   the verdict (§9). A non-zero exit from before the hand-off — a check of sysupgrade's own, the
   settings backup — is a refusal: the pending marker is cleared and the status says so. Once
   sysupgrade has printed `Commencing upgrade. Closing all shell sessions.` and called procd,
   the box answers, not the exit code:
   - pid 1 runs `upgraded` → **taken.** Nothing is cleaned up: the image stays where stage2
     reads it, the flag stays up, and the marker on flash is what the next boot judges by.
   - procd still answers ubus → **refused.** The hand-off was not taken; the failure stands and
     is shown at once.
   - neither, for `TC_OTA_HANDOFF_WAIT` (60 s) → nothing started: a failure as well.

   Zero means procd replied and has it; treated as taken. On OpenWrt 25.12 it cannot happen
   (§9).

### 3.3 After the reboot (`tc-ota postboot`, from `/etc/init.d/tc-ota`, START=11)

| Found | Done |
|---|---|
| nothing pending | make sure the status file exists; nothing else |
| running = `target`, healthy twice in a row (a poll 30 s apart) within 15 min | **confirmed**: `last_applied`, `outcome = updated`, pending cleared |
| running = `target`, unhealthy for 15 min — or three boots on it without settling | **rollback**: fetch `v<from>/manifest.json` (signed), same gates 4–5, flash the previous release with `pending = {target: from, rollback: true}`; the bad build goes into `blocked` first, whatever happens next |
| running = `from` (still the old image) once | might be a power cut before the write, or an upgrade procd took whose flash failed: wait one more boot |
| running = `from` twice | the upgrade was not written: give up, "did not finish — needs manual update" |
| neither | something else was flashed by hand: nothing of ours to settle |
| the rollback image is unhealthy too, or the previous release is not on the channel | stop: `outcome = failed`, "needs manual support" — a human is needed, and the status says so |

**Health** (`tc-ota health`) is what the image must do by itself, with no uplink: `tc-state`
writing its state file, `/travelcat/` served, `tc-api?op=state` answering JSON, `travel.cat`
resolving on the LAN address, and at least one enabled AP interface on a radio that is up.
Netifd 25.12 answers `network.wireless status` as an array of radios (an object keyed by radio on
older builds); the radio carries `up`, while an interface carries `config`, `ifname`, `section`,
`stations`, `vlans` and no `up` key — the health test reads the radio's `up` together with
`config.mode == "ap"` and `config.disabled` not true. **The uplink is never judged** — hotel wifi
being down at 3 am says nothing about the image.

`blocked` builds are never offered again to that cat (manual install included) until the operator
runs `tc-ota unblock <build_id>`.

### 3.4 State and logs

- `/var/run/travelcat/ota.json` (tmpfs) — the status the PWA reads; rebuilt from flash at any
  time, so "Update available" and "Checked <when>" survive a reboot.
- `/etc/travelcat/ota-state.json` (flash, kept) — `pending`, `blocked`, the last check and what
  it saw, `last_applied`, `outcome`, `problem`. Written whole-or-not-at-all and only when the
  content changes: one small write per nightly check, none on a normal boot.
- `logread | grep tc-ota` and a capped `/var/run/travelcat/ota.log` (64 KiB) with what curl
  and sysupgrade said.
- One updater at a time: `flock` on fd 9 of the process; a second pass exits 75 without doing
  anything (cron, the engine's actions and postboot all go through it).

| `outcome` | `problem` | The PWA says |
|---|---|---|
| `up-to-date` | — | Up to date · checked <when> |
| `update-available` | — | Update available: <notes> · [Update now] |
| `unreachable` | — | nothing (a hotel without internet is normal; tried tonight) |
| `updated` | — | Updated to <version> |
| `rolled-back` | "The new version did not settle, so this cat went back to the previous one." | as is |
| `failed` | a calm sentence or null | as is; "needs manual support" ones deserve a call |

## 4. What an upgrade keeps — and the two traps it set

`sysupgrade` without `-n` backs up `/etc/sysupgrade.conf` + `/lib/upgrade/keep.d/*` plus every
package config file the device changed, and unpacks that archive on the new ROM. In practice
(proven by `tools/simulate-ota.sh keep`, with the image's own `sysupgrade -b`):

| Survives | How |
|---|---|
| cat name, SSIDs, open AP, LAN address, `travel.cat` | the unit identity (`unit.conf`/`unit.json`) is now in keep.d too; `board.d` prefers a kept `unit.conf` over a public-image `identity-override.conf`, and re-applies it when `board.json` is regenerated |
| per-unit identity across a public-identity OTA | `/etc/travelcat/unit.conf`, `/etc/travelcat/unit.json` (in our keep.d): a real-identity unit stays real when adopting a `--public-identity` build; a fresh public image is generic. **Boundary:** that is the keep path only — a true factory reset (`firstboot`/`jffs2reset`) wipes the overlay, keep.d included, and the public-identity image then re-arms **generic** (`Unit A express`). Only a real-identity ROM is reset-proof (FLASH-CHEAT §7) |
| joined networks and their keys | `/etc/config/wireless`, `/etc/config/travelmate` (all of `/etc/config/` is in base-files' keep list) |
| DNS profile, tier, family name, night mode, walkthrough flag, auto-update switch | `/etc/config/travelcat` |
| the root password field, dropbear host keys | `/etc/shadow`, `/etc/dropbear/` (base-files / dropbear keep lists) — and then `63-travelcat-root` asserts the root posture on top of whatever came back: password auth off, a kept blank root password locked, `authorized_keys` replaced by the image's owner key list (FLASH-CHEAT §4) |
| an update in flight, withdrawn builds | `/etc/travelcat/ota-state.json` (ours: `files/lib/upgrade/keep.d/travelcat`) |
| desired storage/library flags | `/etc/travelcat/storage-state.json` (re-asserted after an extroot pivot) |
| services the user switched off | `sysupgrade` writes `10_disable_services` into the archive |
| **Replaced by the new image:** `version.json`, `ota.pubkey`, the blocklist fallback, the PWA, every script | they live in ROM only |

**Trap 1 — a keep list that is too wide.** The list used to be the whole of `/etc/travelcat`.
A keep-config upgrade then restores the *old* `version.json`, `unit.*` and key over the new
ROM: an updated cat reports the version it came from (so the updater "rolls back" a good
update), and a changed identity or key never arrives. Hence the narrow list — and the rule:

> Anything under `/etc/travelcat` that a release changes must NOT be in
> `files/lib/upgrade/keep.d/travelcat`. The kept files are the cat's own state —
> `/etc/config/travelcat`, `ota-state.json`, `storage-state.json`, `library.auth`,
> `extras-state.json`, and the per-unit identity `unit.conf`/`unit.json`.

**Trap 2 — kept configuration shadows new defaults.** The same mechanism freezes `/etc/config`:
a new ROM's `/etc/config/firewall` never reaches an upgraded unit. So:

> Whatever a release requires of existing units — a firewall rule, a DNS option, a service
> state — is asserted by an **idempotent uci-defaults script** (they run again after every
> upgrade) or a step in `/etc/uci-defaults/70-travelcat-migrate`, never only by the ROM's
> config file. `70-travelcat-migrate` keys steps on `travelcat.config.schema`; append one step
> per release, never edit a shipped one.

(Found the same way: `uci add_list` does not dedupe, so the `travel.cat` record would have
doubled on every upgrade; `60-travelcat-identity` now takes it out first.)

**Also closed:** `unit.json` carries no `root_password`, and `gen-identity.sh` no longer generates
or stores that field. No image carries a password, and none needs a bench `passwd` either: root
has no password at all and SSH is key-only, asserted by `63-travelcat-root` on every first boot
(FLASH-CHEAT §4). Publishing a release refuses an image without a version stamp.

## 5. API contract (for the PWA)

`GET /cgi-bin/tc-api?op=state` gains one object:

```json
"ota": {
  "auto": true,                 // the auto-update switch (travelcat.config.ota_auto)
  "supported": true,            // false on a cat without ROM identity (generic image)
  "unit": "A",                  // or null
  "channel": "stable",
  "current": { "version": "1.0.0", "build_id": 202612181830, "openwrt": "25.12.6", "commit": "579305f" },
  "available": null,            // or { "build_id", "version", "notes", "size" } — null = up to date
  "busy": null,                 // or "checking" | "downloading" | "verifying" | "installing" | "settling"
  "last_check": 1766088000,     // epoch seconds, or null before the first check
  "last_applied": null,         // epoch seconds of the last confirmed update / rollback
  "last_applied_version": null,
  "outcome": "up-to-date",      // §3.4
  "problem": null               // a calm sentence to show as is, or null
}
```

| Op | Body | Does |
|---|---|---|
| `POST ?op=ota.check` | — | queue a channel check (never installs); poll `state` — `busy` clears, `last_check` moves |
| `POST ?op=ota.install` | — | install what the channel offers now, through the same five gates; needs the physical side-switch admin grant (`ERROR admin` otherwise); the cat reboots within about a minute — show "Updating…", then the reconnect banner |
| `POST ?op=ota.auto` | `{"auto": false}` | the switch; persists in uci |

A manual install from the PWA requires the physical side-switch admin grant (a fresh
`/var/run/travelcat/admin.token` from `/etc/rc.button/mode`, 60 s). The cat's own nightly
automatic update never needs a grant — it is the same verified, keep-config step it takes by
itself. (The `ota` object is `null` until `tc-ota` has written a status — early in boot.)

**Settings row (Simple tier):** status line from `available`/`outcome`/`last_check` — "Up to
date · checked yesterday 03:14", "Update available", "Updated to 1.0.1", or the `problem`
sentence; a "Check now" link; an "Auto-update" toggle bound to `ota.auto`; `busy` while a
check or install runs. `problem` sentences that end in "needs support" deserve the "call support"
hint. Never a modal: an update available is a row, not an interruption. The legacy
`update.check` / `update.install` ops (package list via `apk`) are superseded — nothing to
upgrade on a frozen release feed — and should go when this row lands.

### 5.1 Installed extras bundles

A bundle the extras channel installed (`tc-extras`: `usr/lib/travelcat/extras/<name>/`, with its own
`etc/travelcat/extras/<name>/` and `www/travelcat/extras/<name>/` beside it) is *installed* only when
both its record in `/etc/travelcat/extras-state.json` and its directory under `usr/lib` are there.
The firmware knows no bundle by name; what an installed one may hook into is the same for all of
them (`/usr/lib/travelcat/extras-hook.sh`, sourced by `tc-api` and `tc-state`):

| Request | What the firmware does |
|---|---|
| `POST ?op=<name>.<op>` | queued for `tc-state` like any write op. The engine hands the spool file to `<id>_engine_action <op> <spool-file>`, which the bundle defines in `engine.sh`. Exit status 75 = "ask again next pass", as for the engine's own actions. |
| `?op=extras/<name>/cgi/<script>[/path]` | `exec`'s `usr/lib/travelcat/extras/<name>/cgi/<script>` (a plain executable file, never a link) with `PATH_INFO=/path`, `TC_EXTRA_NAME`, `TC_EXTRA_OP`, the `QUERY_STRING` as it came and the POST body on stdin. The script writes the whole response, headers first. Anything else — unknown name, not installed, no such script, a path that climbs or carries anything but URL path characters — is `Status: 404`. |
| `engine.sh` | sourced into the engine's own shell at every start (boot, `tc-state restart`) and again whenever `tc-extras` installs, removes or restores a bundle (it keeps a counter in `/var/run/travelcat/extras.gen`; the engine compares it every pass). Definitions only: shell options and `IFS` are put back after it, a file that does not parse is skipped with a log line, and a bundle that fails to load never stops the engine. |
| `admin-ops` | optional, one op or CGI script name per line: these need the 60 s side-switch grant. `tc-api` refuses them without it and `tc-state` asks again before the action runs, so no bundle gets around the admin law (DESIGN §4). |

`<name>` matches `^[a-z][a-z0-9-]*$` (32 characters at most, and never `extras`); `<op>` is
`^[a-z0-9._-]+$`, and so is `<script>` (a file name). `<id>` is the name with every `-` as `_`. The firmware's
own ops always win: a bundle cannot shadow one. The engine's `extras.*` ops (install, remove, …)
are the firmware's and not a bundle's.

## 6. Host side — building, signing, publishing, watching

| Tool | Does |
|---|---|
| `tools/build-image.sh` | as before, plus the stamp: `/etc/travelcat/version.json` = `VERSION`, `build_id` (UTC minute of the run; `TC_BUILD_ID` overrides), git commit (`-dirty` when the tree is not committed), OpenWrt pin, date — and `keys/ota.pubkey`. One `build_id` for all three images of a run. |
| `VERSION` + `tools/bump-version.sh [major\|minor\|patch]` | the name people see; commits the one-line change. Not what orders updates. |
| `tools/ota-keygen.sh` | the release key pair, once (§Keys). |
| `tools/ota-usign …` | usign on the host (the image's own binary under qemu when none is native). |
| `tools/publish-ota.sh [--channel stable\|beta] [--notes "…"] [--bump patch] [--no-build] [--no-upload]` | bump → build all → **run the three simulators** (`simulate-firstboot.sh`, `simulate-tcstate.sh`, `simulate-ota.sh`; any red = no release) → one signed release directory `build/ota/v<build_id>/` → upload → point the channel. Refuses a dirty tree, an uncommitted stamp, or a `build_id` staged before. |
| `tools/promote-ota.sh <build_id> <channel>` | move a channel pointer to a release already on the channel. |
| `tools/watch-upstream.sh` (+ `tools/systemd/travelcat-ota.{service,timer}`, hourly) | the part nobody operates: see below. |

`$HOME/.config/travel-cat/ota.conf` — the only place settings live (never the repo):

```sh
TC_OTA_KEY="$HOME/.config/travel-cat/ota/release.sec"   # default
TC_OTA_UPLOAD=github                                     # none (stage only, default) | github | rsync
TC_OTA_GITHUB_REPO=tjbtiller/travel-cat
# TC_OTA_RSYNC_DEST=user@host:/srv/www/ota/tc            # for rsync; served at TC_OTA_URL
TC_OTA_SOAK_HOURS=72
TC_OTA_AUTO_PROMOTE=1
TC_UPSTREAM_AUTO=1          # 0 = only report a newer OpenWrt
TC_UPSTREAM_BASE=main       # the branch whose images ship
TC_UPSTREAM_PUSH=0          # 1 = push the watcher's pin-bump branch
TC_OTA_AUTO_PUBLISH=0       # 1 = also publish merged image changes (files/, web/, tools/, VERSION) to beta
```

### The watcher, hourly

1. **Upstream.** `https://downloads.openwrt.org/.versions.json` names the releases; if a
   `25.12.x` newer than the pin in `tools/build-image.sh` exists, the watcher — in a worktree of
   its own (`<repo>.upstream-watch`, branch `chore/upstream-25.12`, never the main checkout) —
   bumps the pin and `VERSION` (a patch), commits, and runs `publish-ota.sh --channel beta`:
   build, all three simulators, sign, upload. Red anywhere = nothing published.
   Only point releases of the pinned series are taken unwatched; a new series (26.x) is a
   bench decision.
2. **Promotion.** A build that has sat on `beta` for `TC_OTA_SOAK_HOURS` is promoted to
   `stable` automatically. `touch $HOME/.local/state/travel-cat-ota/hold` stops promotion while
   the file exists (and is the way to keep a bad beta from shipping).
3. **App changes** (opt-in, `TC_OTA_AUTO_PUBLISH=1`): the same, for merges into the base
   branch that touch the image.

State: `$HOME/.local/state/travel-cat-ota/` (`beta.json`, `published.json`). Logs: `journalctl
--user -u travelcat-ota.service`.

**Honest limits of the soak:** without a beta device nothing *runs* the beta. The soak is a
cancellation window, not a test: point a bench cat at `beta` (`uci set travelcat.config.ota_channel=beta`)
to make it one. What protects the shipped cats is the simulator gate plus the post-boot
rollback; what the sims cannot see (real radios, procd, the flash itself) is what the unit-A
end-to-end test (§9) is for, and why the first upstream bump is worth watching on the bench.

### One-time set-up (host requirements)

1. **Channel.** The repository itself: `tjbtiller/travel-cat` (created 2026-12-18) — the source on
   its branches, the firmware in its releases. It must stay **public**: devices fetch anonymously,
   and the content is what the images hold — no secrets, §4. Or a
   private static host: `TC_OTA_UPLOAD=rsync` + `TC_OTA_RSYNC_DEST`, and `TC_OTA_URL` in the
   images' `ota_url`.
2. **`$HOME/.config/travel-cat/ota.conf`** with `TC_OTA_UPLOAD=github`.
3. **Key:** already generated on this host (`keys/ota.pubkey`, fingerprint `80c43204c820806d`;
   secret at `$HOME/.config/travel-cat/ota/release.sec`). Back the secret up. To start over:
   `tools/ota-keygen.sh --force`, then rebuild — and every cat already flashed would need the
   new image by cable, so do it before the first OTA-capable image leaves the bench.
4. **First OTA-capable image by cable, once per cat** (the image on the units today has no
   updater): FLASH-CHEAT §3, then the walkthrough, and the joined network again —
   or `sysupgrade -v` keeping settings, which works between two Travel Cat images of the same
   identity (§4). From then on, never a cable for an update.
5. **`tools/watch-upstream.sh --check-only`** once by hand (prints the pin and the newest
   release), then the timer:
   `install -Dm644 tools/systemd/travelcat-ota.{service,timer} $HOME/.config/systemd/user/ && systemctl --user daemon-reload && systemctl --user enable --now travelcat-ota.timer`
6. **Recovery stock firmware** for TFTP in `images/upstream/cudy/` before the cats leave
   (FLASH-CHEAT §9; check before deployment).

## 7. Release rules

- A release is immutable: its `v<build_id>` directory/tag is written once. A fix is a new
  build (wait a minute, or `TC_BUILD_ID`).
- `stable` only ever moves forward by pointer; cats move with it at their next quiet hour.
- A build that made a cat roll back is on that cat's `blocked` list for good. Other cats are
  not affected unless they roll back too; if the build is simply bad, promote the previous
  one back (`tools/promote-ota.sh <previous> stable`) — cats that already took it will roll
  back only if it is *unhealthy* for them, so a quiet bug needs a new release, not a pointer move.
- Configuration-incompatible changes (a `compat_version` bump, a restructured config) cannot
  ride the autonomous channel: `sysupgrade -T` refuses them in keep-config mode. Ship them as
  a migration step (`70-travelcat-migrate`) or accept a cable.
- The key never rotates on the channel: replacing it means new images by cable.

## 8. Tests — `tools/simulate-ota.sh`

Runs `tc-ota` on the image's own BusyBox ash, jq, usign, sha256sum, curl and the real
`sysupgrade`/`crontab`/`uci`, inside the bubblewrap + qemu sandbox the other simulators use,
against a **local mock channel** (a directory served by `python3 -m http.server` on loopback,
filled by the real publisher code `tools/ota-lib.sh` and signed with the real release key when
this host has it — otherwise a throwaway pair the sandbox is made to trust). `sysupgrade` is a
shim that records every invocation and plays back what procd made of the hand-off (`handoff`).

| Scenario | Proves |
|---|---|
| `cron` | the nightly line: quiet hour, a minute of the cat's own, never two lines, follows a changed hour |
| `lock` | a second updater cannot take the lock while one is flashing; it is free afterwards |
| `check` | offer on show (build/version/size/notes); signature: tampered bytes, another key, another board, too far behind; unreachable is not an error; plain http off loopback refused; same/older = up to date; offer outlives a reboot; a check never downloads or flashes |
| `install` | `sysupgrade -T` then `sysupgrade -v`, never `-n`/`-F`; pending marker on flash before the flash; `update.running` flag; sha256 and size mismatches, a refusing validator, a sysupgrade that gives up before the hand-off, no RAM, a blocked build, a cat without identity — each stops before the flash, says so at once and leaves nothing behind; `unblock` |
| `handoff` | what a non-zero `sysupgrade -v` means, read from the box (§3.2, §9): an accepted hand-off — the call dies `Connection failed`, pid 1 becomes `upgraded`, at once or on the updater's next look — keeps the image byte for byte, the marker and the flag for stage2, and is confirmed after the reboot; procd answering the hand-off with an error is a failure at once; a call that dies with nothing starting is a failure after the grace window — and neither refusal leaves the nightly pass blocked |
| `gates` | each nightly gate skips (auto off, walkthrough unfinished, clock unset, wrong hour, portal sign-in, app in use, still settling) and writes nothing; all open = it installs; no uplink = try tomorrow |
| `postboot` | healthy = confirmed; unhealthy or three boots = rollback to the previous release (signed, verified) with the bad build withdrawn; no way back = "needs manual support"; still the old image once/twice; foreign build; nothing pending |
| `health` | each health component fails on its own; the AP check uses the real netifd shape (radio `up`, one radio down still healthy, both radios down, disabled AP, no AP interface); no uplink is not a failure |
| `keep` | the image's own `sysupgrade -b` on a configured cat → unpacked on a new ROM → booted with every uci-defaults script again: identity, settings, the joined network with its key, the root password and the pending marker survive; stamp/key/pending are the new image's; one `travel.cat` record; a switched-off service stays off. And the counter-proof: the old wide keep list makes the old stamp and key shadow the new image |
| `api` | the PWA's path end to end: `POST ota.auto` → uci + status at once; `POST ota.check` → engine → offer; `GET state` carries `ota`; `POST ota.install` → engine → `tc-ota` → `sysupgrade` with settings kept; bad values and unknown ops refused |

Run all three after any change: `tools/simulate-firstboot.sh all`, `tools/simulate-tcstate.sh`,
`tools/simulate-ota.sh` (≈3 min). What stays for the bench: procd's teardown when the real
`sysupgrade` hands over (the simulator only records what became of it, §9), the real flash, ntpd
firing the hotplug chain, jffs2, the LED.

The bench scripts have their own proof, `tools/e2e/selftest-abort.sh` (≈3 min, no hardware): the
real entry points (`channel-up.sh`, `run-e2e.sh`, `teardown.sh`) run unmodified against a
stand-in `ssh` whose cat is the staged baseline image in the same sandbox, on a private port with
a re-signed copy of the channel. A prep that fails right after the override, a SIGTERM mid-step,
SIGKILL of the process group, an aborted `negatives`, an unreachable cat (the restore is recorded
and done by the next entry point), teardown twice and without a prep, `assert-restored` catching a
leftover override, the dead-man cron line run the way crond runs a job, the nightly pass under
cron's PATH (`uci` lives in `/sbin`), and `install` on a flapping link — a refused download
retried, a flash told from a link flap by the time away and confirmed with ssh/uptime,
`install` recognising a flash already landed instead of POSTing again, the pre-install baseline
captured before the first POST, the got/want wording when the cat never comes back, and a
portable `reachable()` probe (`nc`/HTTP fallback, not bash `/dev/tcp` alone). The bench-only
helpers `health.sh` (read-only look at a cat) and `reflash.sh` (cable-path sysupgrade keeping
settings) live beside the steps. Run it after any change under `tools/e2e`.

## 9. Unit A, end to end — proven on hardware

**Status, bench day 2026-12-18 — gate passed.** Unit A ran the bench harness (`tools/e2e/`,
`STEPS.txt`): a channel that exists only on the laptop — served on loopback, carried onto the
cat by a reverse ssh tunnel, signed with the real key, nothing published. Baseline
`202612182019` → candidate `202612182020` **passed on real hardware**: `outcome: "updated"`,
post-boot health `ok`, config kept, `ota_url` restored. The AP-health fix (`4c639ef`; `tc-ota
health` reads netifd's real radio `up` + enabled `config.mode == "ap"` shape) ships in builds
≥ `202612182019` and is carried into the current final `202612191204`; the earlier
`202612181802` failure and hand-off/exit-status fixes are closed. `simulate-ota.sh` (**150/0**)
covers the gates, hand-off agreement, health/rollback and keep-config paths.

**E2E baseline: now `202612191204`** (the gift-weekend final build, `feat/open-wifi` @ `6f42c56`, RSA owner key included).

**Still owed — regression re-verification, not an open fix.** Restage and rerun the hardware E2E
before the next release: baseline = `202612191204`, candidate = its successor (not stamped until
that build exists; the earlier `202612182232` → `202612182233` restage
already ran the in-sim `selftest-abort.sh` at **50/0**). The harness tails the updater's log over ssh during the attempt (`logs/updater-*.log`; `/var/run/travelcat/ota.log` is tmpfs and gone after a
reboot) and runs the no-risk `sysupgrade -b -` first (the settings backup a real flash writes
before anything).

What follows is the procedure as written before the bench day. The cat needs a reachable channel,
so this is also the first real release: the channel must exist (§6, set-up 1–2) and the unit must
already run an OTA-capable image (set-up 4). Record every answer; nothing here prints a password
into chat.

**0 · Before.** On unit A: `cat /etc/travelcat/version.json`, `uci show travelmate`,
`uci get travelcat.config.{dns_profile,tier,family_name,walkthrough_done}`, both AP SSIDs, and
confirm ssh as root with the owner key and the joined uplink coming back after a
reboot. Keep a cable on the LAN port for the whole test.

**1 · Manual install (the PWA's path).** Publish a build one step newer than the unit's:
`tools/publish-ota.sh --channel beta --notes "OTA end-to-end test"`. On the unit
`uci set travelcat.config.ota_channel=beta && uci commit travelcat`, then
`curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state' | jq .ota` → `available` names the new
build. `curl -s -X POST 'http://127.0.0.1/cgi-bin/tc-api?op=ota.install'`, then from the laptop
watch `logread -f | grep -E 'tc-ota|upgrade'`: download, sha256, `-T`, "Commencing upgrade".
The unit reboots in ~90 s and is back in ~3 min.

*Pass:* same SSID (still open), same cat name, the owner key still logs in, the joined
uplink is back without touching anything, `walkthrough_done` still 1, DNS profile and family
name unchanged, `version.json` = the new build, `jq .ota` → `outcome: "updated"`,
`last_applied` set, `problem: null`; `cat /etc/travelcat/ota-state.json` has `pending: null`.
*Fail and how it shows:* still the old `version.json` → either procd refused the hand-off
(`outcome: "failed"`, "could not start") or it was taken and the flash did not happen (after a
second boot on the old image: `outcome: "failed"`, "did not finish"); new version but no
AP/uplink → after 15 min it rolls back by itself (`outcome: "rolled-back"`); no answer at all →
§10.

**2 · Nightly, by itself.** Publish a second build (`tools/bump-version.sh patch` first, so
the PWA shows a new name), promote it: `tools/promote-ota.sh <build_id> stable`. Put the unit
back on `stable` (`uci set travelcat.config.ota_channel=stable`), set the quiet hour to the
next full hour (`uci set travelcat.config.ota_hour=<HH>`), `reboot` (the cron line follows
the new hour at boot: `crontab -l`). Leave the unit alone with the app closed on every phone.
*Pass:* at `HH:<random minute>` plus 0–9 min `logread` shows the nightly pass and the flash;
after the reboot `version.json` is the second build and `jq .ota` → `updated`. *Also pass:*
set `ota_auto=0` first and nothing happens that night; `ota_auto=1` the next night installs.

**3 · Rolls back by itself.** Build a deliberately sick image and let the unit take it. An
image without the engine boots and serves the app but never writes `state.json`:

```sh
git worktree add /tmp/tc-sick HEAD && cd /tmp/tc-sick
git rm -q files/etc/init.d/tc-state && git commit -qm "drill: an image without the engine"
cp -a ../travel-cat/identities/unit-?.* identities/            # what git never carries
cp -a --reflink=auto ../travel-cat/imagebuilder . 2>/dev/null || true
tools/build-image.sh A                                          # a fresh build_id, a minute later than step 2's
. tools/ota-lib.sh                                              # publish-ota.sh would refuse it: the sims go red
id=$(ota_read_image images/travelcat-*-unit-A-sysupgrade.bin etc/travelcat/version.json | jq -r .build_id)
ota_stage_release "build/ota/v$id" "rollback drill" images/travelcat-*-unit-A-sysupgrade.bin
ota_upload_release "build/ota/v$id" "$id" drill drill; ota_set_pointer "build/ota/v$id" beta
```

Point the unit at `beta`, install (step 1), and wait.
*Pass:* within ~15 min of the reboot the unit flashes the previous release by itself
(`logread`: "did not settle: unhealthy after 900s: tc-state"), comes back on the previous
build, `jq .ota` → `outcome: "rolled-back"` with its sentence, `ota-state.json` → `blocked`
contains the sick build, and `ota.check` offers nothing even though `beta` still hands it out.
Then move `beta` back to the good build (`tools/promote-ota.sh <good build> beta`) and remove
the scratch worktree (`git worktree remove --force /tmp/tc-sick`).

**4 · Nothing unverified ever flashes.** On the channel, replace `beta/latest.json` with a
copy in which `notes` has one letter changed (signature now wrong). `ota.check` on the unit →
`outcome: "failed"`, the security sentence, nothing downloaded; `ota.install` → no
`sysupgrade` call in `logread`. Restore the file.

**5 · Two cats.** Repeat 1 on unit B (its own image, from the same release) with both units
powered side by side: two different minutes in the quiet hour, no interaction.

## 10. When something went wrong

| Symptom | What it is | Do |
|---|---|---|
| `jq .ota` → `problem` ending in "needs support" | an update did not settle and there was no way back, or the upgrade was not written (twice on the old image with a marker in flight) | read `logread \| grep -E 'tc-ota\|upgrade'` and `/var/run/travelcat/ota.log`; fix by cable (`sysupgrade -n -v` the current release, FLASH-CHEAT §3) |
| `outcome: "rolled-back"` | the new version was not well on this cat; it is back on the previous one and the bad build is withdrawn here | nothing for the user; for the operator: find out what was unhealthy (`logread`), and do not expect that build on this cat again |
| `outcome: "unreachable"` for days | no internet at night (normal on trip), or the channel moved/GitHub is down | nothing; if it persists at home, `tc-ota check` by ssh shows curl's error |
| `outcome: "failed"`, "could not start" | the hand-off was refused, or nothing started within 60 s of `sysupgrade -v` returning — after the download and every check passed | read `/var/run/travelcat/ota.log` at once (tmpfs, gone after a reboot: tail it over ssh during the attempt). "Failed to create the configuration backup" names a file under `/etc`; anything after "Commencing upgrade" is procd's own answer to the hand-off. Without flashing anything: `sysupgrade -b - >/dev/null; echo $?` |
| `outcome: "failed"`, "too far behind" | the release needs a migration the updater cannot do | update that cat by cable |
| no answer at all after an update, no AP | the image does not boot: the one case software cannot undo | Cudy u-boot TFTP recovery with the stock firmware (reset button at boot, RESEARCH §4, FLASH-CHEAT §9), then hops 2–3 again. Have the stock firmware in `images/upstream/cudy/` before the cats leave |
| the app shows nothing / stale after a toggle | `ota` is `null` early in boot | wait a minute; `tc-ota status` by ssh rebuilds it |

Operator commands on a cat: `tc-ota status` · `tc-ota health` · `tc-ota check` · `tc-ota install`
· `tc-ota unblock <build_id>` · `uci set travelcat.config.ota_{auto,channel,hour,url}`.
