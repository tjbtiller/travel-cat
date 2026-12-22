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
The published image contains nothing secret (the SSID is broadcast anyway; no PSK, no root
password — §4 — and no TLS private key: the channel carries only the generic image, below), so a
public repository is fine. **Alternative:** any static webroot behind an HTTPS name —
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
             "B": { "file": "travelcat-1.0.0-25.12.6-unit-A-sysupgrade.bin", "sha256": "…", "size": 7602451 } } }
```

| Field | Meaning |
|---|---|
| `build_id` | **The order of releases.** UTC to the minute of the build (`date -u +%Y%m%d%H%M`), one number for every image a `build-image.sh` run produces. Newer = install, same/older = nothing to do. Downgrades and replays of old signed manifests are impossible by construction. |
| `version` | The name people see (`VERSION` in the repo; `tools/bump-version.sh`). Not used for ordering. |
| `units` | One entry per unit, and every entry names the same file: the channel carries the GENERIC (public, keyless) image for all of them (owner decision). A unit adopting it keeps its name, because the kept `unit.conf` wins over the ROM's identity. The real-identity images (A, B) carry the TLS private key and are never uploaded — cable-flash only; `tools/ota-lib.sh` refuses them at the one upload choke point, and `tools/publish-ota.sh` builds and stages only the generic image by default (a real-identity select is refused for a public publish). |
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
cat alone until the next night and writes nothing to flash. "Local" is the cat's own clock, and
the image sets that clock. Since `70-travelcat-migrate` schema 3 a cat runs on **US Mountain
time**, `MST7MDT,M3.2.0,M11.1.0` — a POSIX rule with its daylight-saving dates, because the image
carries no zoneinfo package and so has no `zonename` to set. The rule replaces the stock `GMT0`
once, at the first boot of a new ROM — stamped only once the rule is really set, so a write that
did not take is simply tried again at the next boot — and the stock `zonename 'UTC'` goes with it, because
`/etc/init.d/system` follows a zonename whose zoneinfo file exists, so a later image with zoneinfo
aboard would otherwise fall back to UTC — and it is never asserted again: a zone the owner chooses for a
cat afterwards (`uci set system.@system[0].timezone=…`) stays. `/etc/init.d/system` writes the
rule to `/tmp/TZ` at every boot and every process reads it through `/etc/TZ` — crond, and
`tc-ota` under crond. So a stock cat's 03:00 is three in the morning there, not the evening before
in the United States, and the blocklist refresh and the Library rescan moved with it.
`tools/simulate-ota.sh clock` proves the quiet hour and the cron line on that clock with the
image's own `date` and `crond`; a household in another zone still sets it by hand until the
walkthrough's own time-zone step (DESIGN §4) ships.

**`tc-ota run --force` is the same pass the moment someone asks for it** — the PWA's Update now
(through `ota.install`), or an operator at a shell. No command of the updater takes an admin
grant. The gates that stand only because nobody asked for the nightly one do not hold an
asked-for pass; the two that protect the cat whoever asks do, and every gate that decides WHAT
goes on the cat stands exactly as at night. It publishes `busy: "checking"` at once, so whoever
asked sees the pass was taken.

| Gate | Skips when | Why | `--force` |
|---|---|---|---|
| auto-update | `travelcat.config.ota_auto = 0` | the one switch the PWA has | not held: a request is a request |
| settling | an update is already in flight (`pending` on flash) | `postboot` owns that | **holds** |
| set-up | the walkthrough is not finished | a brand-new cat mid-walkthrough must not reboot | not held |
| clock | `/var/run/travelcat/ntp.synced` is missing (ntpd's hotplug chain, `/etc/hotplug.d/ntp/30-travelcat-ota`) | before that the clock is the image's build date: "03:00" would be any real hour | not held: the hour is not asked |
| quiet hour | the hour is not `ota_hour` | defends against a stray manual/cron call at noon | not held |
| jitter | + 0–9 random minutes | two cats never flash in the same minute | not held |
| sign-in | the engine is in `PORTAL` | someone is in a hotel captive portal | **holds**: the reboot would kill their sign-in |
| app in use | `tc-api` was asked for state in the last 15 min (`/var/run/travelcat/ui/active`, touched by the unprivileged CGI) | someone has the app open | not held: that is who asked |

Then: fetch `latest.json` + signature → verify → compare → and only if the channel offers a
newer build:

| # | Gate | Fails as |
|---|---|---|
| 1 | usign signature against `/etc/travelcat/ota.pubkey` | `unsigned` — "did not pass its security check" |
| 2 | `build_id` newer, not in `blocked`, `≥ min_build`, schema/product right | `same`/`older` (nothing to do), `blocked`, `too-old`, `malformed` |
| 3 | `board` is this board | `board` |
| 4 | downloaded size and sha256 are the manifest's | `image` — "did not match what was signed" |
| 5 | `sysupgrade -T` — the image's own validator (metadata, board, `compat_version` incl. "keep config allowed") | `validator` — "cannot take that update" |

`tc-ota check` runs 1–3 and stops (never installs); an asked-for check always records itself, so
`last_check` moves even for a second ask inside the hour. `tc-ota run --force` is the whole pass
on demand. There is no `tc-ota install`: one asked-for command, and it is the nightly one.

### 3.2 Install

1. Room check: `MemAvailable ≥ 16 MiB + image`, `/tmp` free ≥ image + 2 MiB. The image lands in
   `/tmp`, which is RAM, and so does what `sysupgrade` needs beside it. **Short is not at once a
   refusal.** An update reboots the box, so whatever that reboot would stop and the next boot would
   start again may stop a little earlier for it — in this order, and only as far as the check still
   asks, with a look again after each:
   1. every installed extra is asked to quiesce: `sh /usr/lib/travelcat/extras/<name>/engine.sh
      quiesce`, run as a command and never sourced (§5.1). 0 = it stopped its worker and let its
      memory go; anything else — a bundle from before the verb existed answers 2 — is skipped and
      said in the log. Thirty seconds each.
   2. the Library: `tc-media quiesce <pid>` stops lighttpd, minidlna, wsdd2 and ksmbd the way
      `tc-media stop` does. The stick stays mounted and no setting moves, and they *stay* stopped
      while the updater lives: a `tc-media sync` the engine starts meanwhile starts nothing. Only
      when RAM is the short side — the services keep nothing in `/tmp`, their files are on the stick.
   3. the kernel: the updater's own leftover `image.part` (tmpfs is RAM), `sync`, then
      `echo 3 > /proc/sys/vm/drop_caches`.

   When the check passes the update goes on, and the reboot brings everything back. When it still
   refuses — or anything after it refuses or fails — the updater gives the room back before it
   returns: `engine.sh resume` for each extra that answered (a bundle that answers non-zero is
   said in the log, as one that declines `quiesce` is), then `tc-media resume`. **A quiet always
   ends.** The first thing a pass stops is written down with the pass's own pid and start time, and
   two watchers are left behind — `tc-media`'s for the Library, the updater's for the extras and its
   part of the image. Once that pass is gone (a recycled pid is not it: the start time says so) and
   no update is under way (`update.running`), they give everything back; a resume that finds a
   `sync` holding tc-media's lock keeps the quiet and is asked again. Every step's figures are in the
   log (`room:` lines: the entry figures, then after the extras, the Library and the kernel). The
   thresholds do not move. A cat that is still short is refused as before, and
   the sentence now says what was tried: "Not enough free memory to update right now, even after
   pausing the Library and your extras. Nothing was changed." Nothing that takes the update is
   touched — dnsmasq, the AP, the web server. The rollback in §3.3 makes room the same way.
2. Download to `/tmp/travelcat-ota/image.bin` (tmpfs; the flash is never a scratchpad).
3. **On flash, before the flash:** `pending = {target, from, started, boots: 0, rollback: false}`
   in `/etc/travelcat/ota-state.json` — the only file of ours an upgrade keeps. The backup
   archive `sysupgrade` builds a moment later carries it into the new image.
4. `touch /var/run/travelcat/update.running` — the engine's own flag: rapid white LED, and a
   `reboot` asked for meanwhile is refused.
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
| running = `from` twice | the upgrade was not written: give up, "did not finish" — and say who to ask |
| neither | something else was flashed by hand: nothing of ours to settle |
| the rollback image is unhealthy too, or the previous release is not on the channel | stop: `outcome = failed` — a person is needed, and the status says who to ask |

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
| `update-available` | — | Update available · [Update now] · [Check again] |
| `unreachable` | — | Couldn't check — can't reach the update server · [Try again] (a hotel without internet is normal) |
| `updated` | — | Up to date · checked <when> (the sheet that started it says "All done!") |
| `rolled-back` | "Travel Cat went back to its previous version because the update did not work well here. Everything is working as before — there is nothing for you to do." | "Went back to the previous version"; the sheet is headed "Update was undone — nothing to do" |
| `failed` | a calm sentence or null | as is. The three that need a person name one: "Ask … for help" / "Ask … to update it for you", where … is the identity's support contact (`support`, written by the owner in `tools/gen-identity.sh`; DESIGN §5) or, when none was written, "the person who gave you Travel Cat". Never "an admin", never "by cable" |

## 4. What an upgrade keeps — and the two traps it set

`sysupgrade` without `-n` backs up `/etc/sysupgrade.conf` + `/lib/upgrade/keep.d/*` plus every
package config file the device changed, and unpacks that archive on the new ROM. In practice
(proven by `tools/simulate-ota.sh keep`, with the image's own `sysupgrade -b`):

| Survives | How |
|---|---|
| cat name, SSIDs, open AP, LAN address, `travel.cat` | the unit identity (`unit.conf`/`unit.json`) is now in keep.d too; `board.d` prefers a kept `unit.conf` over a public-image `identity-override.conf`, and re-applies it when `board.json` is regenerated |
| per-unit identity across a public-identity OTA | `/etc/travelcat/unit.conf`, `/etc/travelcat/unit.json` (in our keep.d): a real-identity unit stays real when adopting a `--public-identity` build; a fresh public image is generic. **Boundary:** that is the keep path only — a true factory reset (`firstboot`/`jffs2reset`) wipes the overlay, keep.d included, and the public-identity image then re-arms **generic** (`Unit A express`). Only a real-identity ROM is reset-proof (FLASH-CHEAT §7) |
| the trusted https origin (DESIGN §install) | `/etc/travelcat/tls/privkey.pem` + `fullchain.pem` (in our keep.d). The key is in no channel image, so the kept one is all a cat has after an upgrade: it rides over byte for byte, and https is back on at the first boot. **Boundary:** the keep path only — after a factory reset a real-identity ROM brings its baked pair back; a channel-image cat that got its pair by push (`tools/tls-push.sh`) has http until the owner pushes again |
| a renewed cert | every image carries the cert. At the first boot of the new ROM `tc-tls` takes the ROM's over the kept one when it is for this cat's key and strictly newer with time left; anything else is left exactly as it was |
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
> `extras-state.json`, the per-unit identity `unit.conf`/`unit.json`, and the TLS pair
> `tls/privkey.pem`/`tls/fullchain.pem`.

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
(FLASH-CHEAT §4). Publishing a release refuses an image without a version stamp, one carrying a
private key, and one whose cert has less than 30 days left.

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
| `POST ?op=ota.check` | — | queue a channel check (never installs); poll `state` — `last_check` moves for every asked-for check |
| `POST ?op=ota.install` | — | the nightly pass on demand (`tc-ota run --force`, §3.1): the same five gates; no admin grant — the signature is the gate; `busy` is `checking` within a second or two, then the cat reboots — show "Updating…", then the reconnect banner; if `busy` never came, say after 20 s that it did not start |
| `POST ?op=ota.auto` | `{"auto": false}` | the switch; persists in uci |

A manual install from the PWA needs no admin grant: what gets flashed is only ever what the
release key signed, so the five gates are the security boundary, not the side switch (owner
ruling: the signature is the gate, not a physical toggle). The cat's own nightly automatic
update never needed one either — it is the same verified, keep-config step. (The `ota` object
is `null` until `tc-ota` has written a status — early in boot.)

**Settings row (every tier) → the Software update sheet:** the row reads `busy`, `available`,
`problem`, `outcome` and `last_check` — "Update available", "Updating…", "Needs attention",
"Couldn't check", "Up to date · checked <when>"; the sheet shows what is on offer (the build's
stamp and its note) against what this cat runs, the `problem` sentence as it is, "Check again",
**Update now** (`ota.install`) and the automatic-updates control (`ota.auto`); while `busy` is
set it only says the cat is updating. Opening the sheet asks the channel itself
(`ota.check`) when no offer is waiting and the last look is over 15 min old. A pass the updater
never took is said out loud after 20 s, never left silent. Never a modal: an update available is
a row, not an interruption. The package-list ops `update.check` / `update.install` and the
`update` object are gone with it: the firmware's release is the one update, and the cron line
`apk update` only keeps the package index fresh; nothing in the PWA installs packages.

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
| `engine.sh quiesce` / `engine.sh resume` | asked by `tc-ota` when an update is short of memory (§3.2), as a command: `sh engine.sh quiesce`. The bundle stops its worker, lets its memory go and answers 0; `resume` follows when the update does not happen, and is to start it again. Anything else — nothing to stop, or a bundle from before the verbs — is skipped. Thirty seconds each; a bundle that stays silent is killed and gone on without. A bundle that quiesces something the reboot would not bring back must bring it back itself when no `resume` comes (the updater was killed) — at the latest the next time it is needed. A worker that the next request wakes anyway needs no `resume`. |
| `admin-ops` | optional, one op or CGI script name per line: these need the 60 s side-switch grant. `tc-api` refuses them without it and `tc-state` asks again before the action runs, so no bundle gets around the admin law (DESIGN §4). |

`<name>` matches `^[a-z][a-z0-9-]*$` (32 characters at most, and never `extras`); `<op>` is
`^[a-z0-9._-]+$`, and so is `<script>` (a file name). `<id>` is the name with every `-` as `_`. The firmware's
own ops always win: a bundle cannot shadow one. The engine's `extras.*` ops (install, remove, …)
are the firmware's and not a bundle's.

The bundle's own page (`www/travelcat/extras/<name>/`) has the same shape of hook on the PWA's side, and
it is the one every bundle needs to be seen at all. For an installed bundle that is present the app loads its
`extra.js` once (named with the bundle's version), offers it the state on every render as
`window.extrasRender(state)`, routes any screen it registers in `window.extrasScreens`, and hands that screen
the rest of its path as `window.extrasRoute(name, sub)` — `""`, `guide`, `source/p1`. A bundle the cat reports
as missing is not loaded, and a script that fails to load is asked for again with the next state. No bundle's
name is in the app. A page's scripts and styles stay same-origin (`script-src 'self'`); `media-src` allows
`blob:` because a player script on this origin feeds a `<video>` through MediaSource.

## 6. Host side — building, signing, publishing, watching

| Tool | Does |
|---|---|
| `tools/build-image.sh` | as before, plus the stamp: `/etc/travelcat/version.json` = `VERSION`, `build_id` (UTC minute of the run; `TC_BUILD_ID` overrides), git commit (`-dirty` when the tree is not committed), OpenWrt pin, date — and `keys/ota.pubkey`. One `build_id` for all three images of a run. |
| `VERSION` + `tools/bump-version.sh [major\|minor\|patch]` | the name people see; commits the one-line change. Not what orders updates. |
| `tools/ota-keygen.sh` | the release key pair, once (§Keys). |
| `tools/ota-usign …` | usign on the host (the image's own binary under qemu when none is native). |
| `tools/publish-ota.sh [--channel stable\|beta] [--notes "…"] [--bump patch] [--no-build] [--no-upload] [--identity generic\|A\|B] [--local]` | bump → build the image → **run the three simulators** (`simulate-firstboot.sh`, `simulate-tcstate.sh`, `simulate-ota.sh`; any red = no release) → one signed release directory `build/ota/v<build_id>/` → upload → point the channel. The default `--identity generic` builds and stages the public, keyless generic image for both units; the real-identity images (`A`, `B`) are refused for a public publish and only stage locally with the explicit `--identity A\|B --local` (requires `TC_OTA_UPLOAD=none`). Refuses a dirty tree, an uncommitted stamp, or a `build_id` staged before. |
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
   its branches, the firmware in its releases. Since 2026-12-20 the branches carry snapshot
   commits only: one public commit per publish, whose tree equals the development tip the build
   was made from (`~/tools/travelcat-gh-push.sh`). A release manifest's `commit` field names the
   private development commit — GitHub does not carry it, so match published source by tree, not
   by SHA. It must stay **public**: devices fetch anonymously,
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
| `install` | the asked-for pass: `sysupgrade -T` then `sysupgrade -v`, never `-n`/`-F`; pending marker on flash before the flash; `update.running` flag; sha256 and size mismatches, a refusing validator, a sysupgrade that gives up before the hand-off, no RAM, a blocked build, a cat without identity — each stops before the flash, says so at once and leaves nothing behind; `unblock` |
| `force` | `tc-ota run --force`: with auto-update off, the walkthrough flag gone, the clock unset, the app open at 14:00 and no side-switch grant ever on the cat, it takes the signed release — `busy` `checking` at once, no skip, no jitter; a tampered image, a tampered manifest, another key, another board are refused exactly as at night; a portal sign-in and a settling update still hold; nothing offered is said so; `tc-ota install` is usage |
| `room` | a cat 2000 KiB short with the Library's four services and an extra's worker running (`/proc/meminfo` and `df` are the mock's; the daemons are stubs `tc-media` starts and stops for real): the extra is asked first — a bundle without the verb says so and is skipped — then the Library's services stop, and the check passes there, so the caches are left alone; the update goes to the flash and nothing is resumed. Short beyond all of it: three steps, the gate holds, the sentence names what was tried, everything is back before the updater returns and no stored setting moved. `/tmp` short with RAM to spare: the Library is left alone. A hand-off procd refuses, and a rollback procd refuses (`postboot`): given back. A pass that ends without giving it back: the Library comes back by itself. A bundle that quiesces and then fails to resume: said. The pass killed mid-download, by SIGKILL and by SIGTERM, after a `tc-media sync` tried to start the Library under it: the watchers give it back — the extra asked to resume, the part of the image gone. A resume that finds a sync holding the lock: the quiet stays, and the watcher keeps asking until the lock is free. `TC_OTA_AS=<commit>` is the "before" — the same cat on the previous updater is refused at once |
| `handoff` | what a non-zero `sysupgrade -v` means, read from the box (§3.2, §9): an accepted hand-off — the call dies `Connection failed`, pid 1 becomes `upgraded`, at once or on the updater's next look — keeps the image byte for byte, the marker and the flag for stage2, and is confirmed after the reboot; procd answering the hand-off with an error is a failure at once; a call that dies with nothing starting is a failure after the grace window — and neither refusal leaves the nightly pass blocked |
| `gates` | each nightly gate skips (auto off, walkthrough unfinished, clock unset, wrong hour, portal sign-in, app in use, still settling) and writes nothing; all open = it installs; no uplink = try tomorrow |
| `postboot` | healthy = confirmed; unhealthy or three boots = rollback to the previous release (signed, verified) with the bad build withdrawn; no way back = "needs manual support"; still the old image once/twice; foreign build; nothing pending |
| `health` | each health component fails on its own; the AP check uses the real netifd shape (radio `up`, one radio down still healthy, both radios down, disabled AP, no AP interface); no uplink is not a failure |
| `keep` | the image's own `sysupgrade -b` on a configured cat → unpacked on a new ROM → booted with every uci-defaults script again: identity, settings, the joined network with its key, the root password and the pending marker survive; stamp/key/pending are the new image's; one `travel.cat` record; a switched-off service stays off. And the counter-proof: the old wide keep list makes the old stamp and key shadow the new image |
| `api` | the PWA's path end to end: `POST ota.auto` → uci + status at once; `POST ota.check` → engine → offer; `GET state` carries `ota`; `POST ota.install` → engine → `tc-ota run --force` → `sysupgrade` with settings kept, with no token on the cat; an unsigned offer stops at the gates; bad values and unknown ops refused |
| `live` (opt-in) | the channel as it stands on the image a cat really runs — §10 "will tonight's pass take it?" |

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
| `jq .ota` → `problem` saying "Ask … for help" / "Ask … to update it for you" | an update did not settle and there was no way back, the upgrade was not written (twice on the old image with a marker in flight), or the release is too far ahead for one step (`min_build`) | this is the one case a recipient is told to come to you: read `logread \| grep -E 'tc-ota\|upgrade'` and `/var/run/travelcat/ota.log`; fix by cable (`sysupgrade -n -v` the current release, FLASH-CHEAT §3) |
| `outcome: "rolled-back"` | the new version was not well on this cat; it is back on the previous one and the bad build is withdrawn here | nothing for the user; for the operator: find out what was unhealthy (`logread`), and do not expect that build on this cat again |
| `outcome: "unreachable"` for days | no internet at night (normal on trip), or the channel moved/GitHub is down | nothing; if it persists at home, `tc-ota check` by ssh shows curl's error |
| `outcome: "failed"`, "could not start" | the hand-off was refused, or nothing started within 60 s of `sysupgrade -v` returning — after the download and every check passed | read `/var/run/travelcat/ota.log` at once (tmpfs, gone after a reboot: tail it over ssh during the attempt). "Failed to create the configuration backup" names a file under `/etc`; anything after "Commencing upgrade" is procd's own answer to the hand-off. Without flashing anything: `sysupgrade -b - >/dev/null; echo $?` |
| `outcome: "failed"`, "too far behind" | the release needs a migration the updater cannot do | update that cat by cable |
| `outcome: "failed"`, "Not enough free memory to update right now" | less than 16 MiB + the image free — when the sentence goes on "even after pausing …", the updater already asked every extra to quiesce, stopped the Library's services and dropped the caches for it (§3.2), and all of that is back | `logread \| grep 'room:'` has the figures before and after each step; a cat with a 72 MB RSS class add-on aboard (Tailscale, docs/EXTRAS-STORAGE-MUSIC.md §5) may be too full to take an update by itself: update it by cable |
| no answer at all after an update, no AP | the image does not boot: the one case software cannot undo | Cudy u-boot TFTP recovery with the stock firmware (reset button at boot, RESEARCH §4, FLASH-CHEAT §9), then hops 2–3 again. Have the stock firmware in `images/upstream/cudy/` before the cats leave |
| the app shows nothing / stale after a toggle | `ota` is `null` early in boot | wait a minute; `tc-ota status` by ssh rebuilds it |
| Update now did nothing, and said after 20 s that it did not start | the asked-for pass was held by the one gate that holds whoever asks: someone was mid sign-in to a network, or an update is still settling | wait for the sign-in or the settle; if the row keeps saying so with neither true, read `logread | grep tc-ota` for the `skip:` line |

Operator commands on a cat: `tc-ota status` · `tc-ota health` · `tc-ota check` · `tc-ota run --force`
· `tc-ota unblock <build_id>` · `uci set travelcat.config.ota_{auto,channel,hour,url}` ·
`tc-media resume` (the Library back, should it ever be found stopped for an update that is not under way).

**Will tonight's pass take it?** Before a cat has to take a release on its own — a cat stuck on
a build whose only way forward is the nightly line — run that build's own updater against the
channel as it stands, on that build's own userland, ROM key, stamp and identity, with the
image's real `sysupgrade -T`; only the flash is recorded:

```sh
d=$(mktemp -d); b=https://github.com/tjbtiller/travel-cat/releases/download; mkdir -p "$d"/stable "$d"/v<BUILD>
curl -fsSL -o "$d"/stable/latest.json      "$b"/stable/latest.json
curl -fsSL -o "$d"/stable/latest.json.sig  "$b"/stable/latest.json.sig
curl -fsSL -o "$d"/v<BUILD>/manifest.json     "$b"/v<BUILD>/manifest.json
curl -fsSL -o "$d"/v<BUILD>/manifest.json.sig "$b"/v<BUILD>/manifest.json.sig
curl -fsSL -o "$d"/v<BUILD>/<FILE>            "$b"/v<BUILD>/<FILE>          # .units.<unit>.file of the manifest
TC_OTA_CHANNEL_DIR="$d" TRAVELCAT_SIM_IMAGE=<the cat's image> \
  TC_OTA_OLDER_IMAGE=1 TC_OTA_AS=<its commit> tools/simulate-ota.sh live
```

`TC_OTA_AS` makes the device run that commit's updater pair — `/usr/bin/tc-ota` and its `tc-media`, the
bytes the cat runs (it stages them for every scenario, `room`'s "before" included);
`TC_OTA_OLDER_IMAGE=1` lets a shipped image under this tree's overlay. A green `live` is: a
check offers the channel's build, and the quiet-hour pass takes it through the real validator,
byte for byte.
