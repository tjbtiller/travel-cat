# USB extroot, Tailscale and AdGuard Home on the TR1200

Research/design note, 2026-12-18 (unit A not touched). Verified against the official
OpenWrt **25.12.6** indexes for `ramips/mt76x8` / `mipsel_24kc` with the ImageBuilder
host `apk` (apk-tools 3.0.5). Sources:

```
https://downloads.openwrt.org/releases/25.12.6/targets/ramips/mt76x8/packages/packages.adb
https://downloads.openwrt.org/releases/25.12.6/targets/ramips/mt76x8/kmods/6.12.112-1-a846a534ded0ac8aee22713ce7931f3e/packages.adb
https://downloads.openwrt.org/releases/25.12.6/packages/mipsel_24kc/{base,packages,luci,routing,telephony}/packages.adb
```

`file-size` is the compressed apk (what grows the image); `installed-size` is the
uncompressed size on extroot. `block-mount` is **not** in the `mipsel_24kc` feeds — it is
in the target `ramips/mt76x8/packages/packages.adb` index. That index is easy to miss
when copying the method in `USB-MODES.md`.

## 0. Verdict in one paragraph

**Extroot on a USB stick works on the TR1200, and the PNY 64 GB USB 3.0 stick is far bigger
than needed; the bottleneck is RAM, not storage.** The extroot prerequisite set
(`kmod-usb-storage`, `kmod-fs-ext4`, `block-mount`, `e2fsprogs`, plus a partition tool and
`kmod-tun`) adds about **1.28 MiB compressed** (~2.8 MB installed) to the image — the image
goes from 7.6 MiB to about 8.9 MiB of the 15.5 MiB firmware partition, leaving roughly
6.5 MiB for the flash overlay — and every package is small except the two Go programs.
`tailscale` 1.106.4-r2 **exists** for `mipsel_24kc`: 10.8 MB apk / **33.35 MB installed**
(one musl-mipsel-sf ELF, plus symlink, init script and config) + `kmod-tun` 22 KB; it
installs and starts on paper, but a same-class MT7628/128 MB OpenWrt router was measured
at **72 MB RSS (issue #18013)**, while TR1200 has ~58 MB free — **marginal, likely to need
swap or a reduced binary, and must be live-measured**. `adguardhome` also **exists**
(11.86 MB apk / **38.89 MB installed** Go binary) but needs ~40–70 MB RSS and conflicts
with the shipped dnsmasq/DoH/blocklist stack; **Pi-hole has no package at all** in the
25.12.6 indexes. Honest product call: offer **USB storage + Tailscale** with an explicit
memory warning; keep the shipped dnsmasq blocklist as the ad-blocking answer; do not
fake AGH/Pi-hole. The standard extroot path has two sysupgrade subtleties (first boot
after OTA and stale apk DB in the USB upper) that need live verification; a data-only
mount + binaries on the stick is the fallback if those cannot be made seamless.

## 1. Packages and exact sizes (verified 2026-12-18)

### Extroot prerequisite — baked into the image

Incremental closure over the current unit-A manifest (7,930,131-byte sysupgrade image;
`docs/IMAGE-MANIFEST.md` says 7.6 MiB of 15.5 MiB, ~7.9 MiB left):

| Package | Version | apk size (B) | Installed (B) | Why |
|---|---|---:|---:|---|
| `block-mount` | 2026.05.23~16718b6e-r1 | 23,889 | 54,471 | **Mandatory**: fstools `mount_extroot()` execs `/sbin/block extroot`; installs `/sbin/block`, `/etc/init.d/fstab`, block hotplug |
| `e2fsprogs` | 1.47.3-r1 | 160,713 | 300,674 | `mke2fs`/`mkfs.ext4`/`e2fsck` (verified in package); pulls `libext2fs2`, `libe2p2`, `libss2`, `libcomerr0`, `libblkid1`, `libuuid1` |
| `kmod-usb-storage` | 6.12.112-r1 | 25,464 | 61,836 | USB mass-storage host; pulls `kmod-scsi-core` (87,081 / 191,776) |
| `kmod-fs-ext4` | 6.12.112-r1 | 281,383 | 611,492 | ext4 module; pulls `kmod-lib-crc16` (1,930 / 2,214) |
| `kmod-usb-storage-uas` | 6.12.112-r1 | 9,682 | 19,068 | Optional; UAS only matters on USB 3 (port is USB 2, BOT fallback works); cheap compatibility |
| `kmod-tun` | 6.12.112-r1 | 21,976 | 44,831 | Tailscale dependency; bake into ROM so extroot carries no kernel modules |
| `sfdisk` (or `parted`) | 2.41.5-r1 | 50,879 | 107,528 | Creates GPT/MBR partition; pulls `libfdisk1`, `libsmartcols1`, `libncurses6`, `terminfo` |
| **Total (core + sfdisk + uas + kmod-tun)** | | **~1,342,300 (1.28 MiB)** | **~2.78 MB** | |

With `parted` 3.6-r2 instead of `sfdisk`: 25,341 B + `libparted` 184,832 + `libreadline8`
119,728 + `libncurses6` 150,902 + `terminfo` 9,413 = 490,216 B extra over the core set
(0.47 MiB), i.e. total ~1.37 MiB. `sfdisk` is 0.09 MiB smaller and does GPT/MBR equally.
Core-only (no partition tool): **910,838 B (0.87 MiB compressed)**, 1.85 MB installed.
Current free flash overlay is 7.9 MB of 8.3 MB (`USB-MODES.md`); after baking, expect
~6.5 MB free. The image is still well inside the 15.5 MiB partition.

Notes verified from package files:

- `kmod-usb-storage`, `kmod-scsi-core`, `kmod-fs-ext4` install `/etc/modules-boot.d/*`
  entries (`usb-storage`, `40-scsi-core`, `30-fs-ext4`), so the modules are loaded during
  preinit and the USB stick can be seen by `block extroot` before `/overlay` exists.
- `block-mount` has no `blkid` dependency; `/sbin/block info /dev/sdX1` prints `.UUID`,
  `.LABEL` and filesystem type. `blkid` (95 KB installed) is not needed.
- `e2fsprogs` includes `mke2fs`, `mkfs.ext2/3/4`, `e2fsck`; it does not include
  `tune2fs`/`resize2fs` (separate packages, not needed for setup).

### Extras installed later, on the stick

| Package | Version | apk size (B) | Installed (B) | Deps not already in image |
|---|---|---:|---:|---|
| `tailscale` | 1.106.4-r2 | 10,818,925 | 33,354,692 | `kmod-tun` (baked), `ca-bundle` (already baked) |
| `adguardhome` | 1.0.1-r2 | 11,861,069 | 38,894,749 | `ca-bundle` (already baked), `libc` |
| `wireguard-tools` + `kmod-wireguard` | shipped | — | — | Already baked (~215 KB compressed); the native fallback |

All of these need an uplink to `downloads.openwrt.org` at install time: the release feed
is frozen, and the image contains no Tailscale/AGH package. `apk add` uses the image's
existing repositories (`/etc/apk/repositories.d/distfeeds.list`) and needs ONLINE.

## 2. How extroot works on OpenWrt 25.12.6 (verified in source)

Read from `fstools` `mount_root.c` / `libfstools/extroot.c` / the block-mount source
(openwrt-25.12 branch) and the 25.12.6 image's own `mount_root`/`libfstools.so`:

1. Preinit `mount_root` calls `mount_extroot()` **before** mounting `rootfs_data` as the
   overlay. It execs `/sbin/block extroot` (so `/sbin/block` must exist; a missing
   block-mount means extroot silently falls back).
2. `block extroot` loads `/etc/config/fstab` from the internal jffs2 `rootfs_data`
   (mounted temporarily at `/tmp/jffs_cfg`), or from rootfs squashfs as a last resort.
   A `config mount` with `option target '/overlay'` (or `/') and `enabled != 0` is the
   extroot. It matches by `option uuid`, `option label`, or `option device`. Supported
   filesystems: ext2/3/4, f2fs, btrfs, ntfs, ubifs; **FAT/exFAT cannot be an extroot**.
3. If the device is not found yet, it sleeps `global.delay_root` seconds and retries
   once (default is 0 if fstab has no `global`; `block detect` writes `5`). The wiki's
   common failure is USB enumeration not finished → set 10–15 if live testing shows it.
4. It mounts the stick at `/tmp/extroot/overlay` (or `/tmp/extroot/mnt` for target `/`)
   and hands it to `fopivot("/overlay", "/rom")`: overlayfs `upperdir=/overlay/upper`,
   `workdir=/overlay/work`, `lowerdir=/rom`. `/overlay/sysupgrade.tgz`, if present in the
   root of the USB partition, is moved into `upper/sysupgrade.tgz` by fopivot.
5. Setup recipe (what our script will do, only after an explicit confirm):
   - Choose the whole disk (`/dev/sdX`) from `/sys/block`, verify USB + removable, not
     `/dev/mtd*`, not mounted, size ≥ 1 GiB (the 64 GB PNY needs ~100 MB).
   - GPT (or MBR): one partition aligned 2048s, 1 MiB tail reservation:
     `sfdisk`/`parted` → `/dev/sdX1`; `mke2fs -t ext4 -L travelcat-extroot -m 1 -F /dev/sdX1`.
   - Write `fstab.extroot` into the **running** overlay (`/etc/config/fstab`): `type
     mount`, `uuid <fs UUID>`, `target /overlay`, `enabled 1`, `options noatime`
     (label as fallback); commit uci. Optionally add the original overlay as `/rwm` for
     the wiki's access-to-internal-overlay step.
   - Mount the new ext4 at `/mnt/usb-setup`; copy the current internal overlay contents:
     `cp -a /overlay/upper /mnt/usb-setup/upper` (equivalent to the wiki's
     `tar -C /overlay -cvf - . | tar -C /mnt -xf -`), create `/mnt/usb-setup/work`,
     `sync`, unmount; reboot.
   - Verify after reboot: `mount` shows `/dev/sdX1 /overlay ext4`,
     `overlayfs:/overlay /`; `df /overlay`; state.json reports active.
6. The image's first-boot `block-mount` uci-defaults normally runs `block detect >
   /etc/config/fstab`; if we ship a baked `/etc/config/fstab` it takes precedence.
   `anon_mount` defaults to `0` (unknown sticks are **not** auto-mounted), `auto_mount` 1
   (named fstab entries mount via hotplug), `auto_swap` 1, `delay_root 5` — keep
   `anon_mount 0` so a random stick is never auto-mounted or modified.

### Failure / removal / sysupgrade behaviour

- **Boot without the stick (configured extroot):** `block extroot` logs `cannot find
  device with UUID …` (after the `delay_root` wait), returns error; fstools mounts the
  internal `rootfs_data` and the router boots the normal image with the configuration
  snapshot stored there (taken when extroot was enabled, or restored by the last
  sysupgrade). Normal routing/PWA work; Tailscale/AGH are absent. PWA state reports
  `configured:true, active:false` and says "plug the stick back in and restart".
- **Stick inserted while running:** `block mount_device()` explicitly skips extroot
  entries (`if (m && m->extroot) return -1`), so hotplug does not attach it. A reboot is
  required; PWA offers "Restart Travel Cat".
- **Stick removed while running:** `/overlay` is the overlayfs upper. Yanking it causes
  I/O errors for any write/process still touching upper; `/etc` (uci, dropbear host keys)
  becomes unreadable while the running mount still points at the dead `/dev/sdX1`, so new
  ssh sessions die at kex and the PWA would otherwise serve stale cached reads. Product
  copy must say "keep the stick plugged in while Travel Cat is on"; never
  hot-format/auto-recover.
  - **Detection (`storage.degraded`):** read-only probe compares an active `/overlay`
    mount's backing whole disk (strip the partition number from `/proc/mounts`) against
    `/sys/block/<sdX>`; missing sysfs block device ⇒ `storage.degraded: true` (gated on
    extroot being configured: `storage_enabled` uci, fstab extroot entry, or
    `/etc/travelcat/storage-state.json`). It is a pure
    read (sysfs/proc) and does **not** depend on a write test succeeding on `/`, so the
    probe keeps reporting the half-dead state when uci/overlay writes fail. It never
    matches a configured device *letter*: after sda→sdb re-enumeration the old mount is
    still dead until a reboot, so the error stays true; a configured-but-inactive stick
    is matched by uuid/label for `reboot_required`/`missing` as before.
  - **Self-heal watchdog:** `tc-state` tracks continuous `storage.degraded` time. After
    `TC_OVERLAY_REBOOT_AFTER` (default **90 s**, a grace that also absorbs transient
    rename windows), with no live `storage.lock`/`extras.lock` and no format spawn in
    this pass (never during a deliberate format/eject), and only once the UI idle marker
    `tc-api` touches on each state read is quiet (`TC_OVERLAY_UI_IDLE`, default **900 s**,
    the same 15-minute law as `tc-ota`), it logs the loss and soft-reboots through
    `/rom` (squashfs, independent of the dead overlay; PATH `reboot`/sysrq fallback) so
    the cat lands on internal flash and re-pivots onto the reinserted travelcat-extroot
    stick by label/uuid. A user with the PWA open keeps the banner and the reboot waits
    for idle; brief glitches clear the timer without rebooting.
  - **PWA:** `storage.degraded:true` (also in `tc-api` defaults) shows a loud
    `role=alert` banner on every screen — "Travel Cat needs a restart", explaining the
    USB storage was removed while in use, with one **Restart Travel Cat** button calling
    `startReboot()`. The normal storage banner is suppressed while this is active.
  - **Remaining defense-in-depth item:** dropbear host keys still live in `/etc/dropbear`
    on the overlay; keeping them (and auth state) off the overlay needs an internal-flash
    mount design and is tracked separately after this watchdog fix.
- **`/etc/.extroot-default` UUID binding:** `block check_extroot()` only enforces
  `.extroot-uuid` if the stick contains `/etc/.extroot-default`. We do not create it
  (the wiki documents UUID mismatch after upgrades); we match by fs UUID plus label.
- **Keep-config sysupgrade:** base-files' `/lib/upgrade/keep.d/base-files` keeps
  `/etc/config/` (all configs) and apk changed conffiles; package keep lists keep
  `/etc/tailscale/` (Tailscale node key/state) and `/etc/adguardhome/adguardhome.yaml`.
  So configs and Tailscale state are in `sysupgrade.tgz`. **Chicken-and-egg on the new
  boot:** `sysupgrade` writes the new squashfs and stores `sysupgrade.tgz` via
  `mtd -j`; before preinit restores that tar, `block extroot` looks for fstab in the
  wiped `rootfs_data` or in `/etc/config/fstab` on the new squashfs. Without a baked
  fallback, the first boot falls back to the internal overlay, restores the tar
  (including `fstab`), and a **second** boot is needed to mount extroot. Two ways to
  solve: (a) bake `/etc/config/fstab` with an extroot entry matching
  `option label 'travelcat-extroot'` (and global `delay_root 5`), so first boot after
  OTA finds the labelled stick and mounts extroot directly — cost: every boot without
  a stick waits `delay_root` seconds; or (b) no baked entry and accept/animate one
  automatic reboot after OTA (a postboot/uci-defaults check sees `fstab.extroot` and
  `/overlay` not ext4). Recommend (a) with `delay_root 3–5` after live measurement;
  verify on the bench.
- **Stale upper layer after OTA:** the USB upper contains the old
  `/lib/apk/db/installed`, `/etc/apk/world`, `/lib/apk/packages/*` and any copied-up
  config/conffiles; they shadow the new squashfs lower. Packages baked into the new
  image as kernel modules are safe (kernel ABI matches the new ROM, and we bake
  `kmod-tun`), but the apk database can be stale/missing new baked packages. Mitigation:
  after an OTA with extroot active, refresh `/lib/apk/db` and `/etc/apk/world` from
  `/rom` (then `apk fix`/re-add the extras), or make extras userspace-only and verify
  `apk info` on the bench. This needs live verification before shipping automatic OTA to
  stick users.
- **Alternative — keep the 7.9 MB flash overlay and mount the stick only for large
  packages:** 25.12 uses **apk** (no opkg; `apk` has no opkg-style `dest` directory
  install that merges into `/`; `apk --root /mnt/usb` is a separate root and is not
  merged). You *can* mount the stick normally at `/mnt/storage` (fstab target, no pivot)
  and run self-contained Go binaries extracted from the apk with `apk extract
  --destination /mnt/storage/...` via a small flash init wrapper and symlinks, with state
  on the stick. Pros: no pivot, OTA/apk-DB/keep-config complexity disappears, boot
  unaffected when absent. Cons: bypasses apk dependency/update management, loses
  package-managed init/users/jails (AGH jail/user), and Tailscale/AGH need custom
  wrapper/firewall code. Viable fallback for Tailscale-only if extroot OTA proves
  painful; not the default recommendation.

## 3. Tailscale specifically

- **Package:** `tailscale` **1.106.4-r2**, arch `mipsel_24kc`, file-size **10,818,925 B**,
  installed-size **33,354,692 B**; deps `ca-bundle` (already in image), `kmod-tun`
  (22 KB apk, 45 KB installed), `libc`. Provides `tailscaled=1.106.4-r2`.
- **Contents/binary:** `/usr/sbin/tailscaled` (33,352,688 B) and symlink
  `/usr/sbin/tailscale -> tailscaled`; init `/etc/init.d/tailscale`; default config
  `/etc/config/tailscale` with `fw_mode 'nftables'`, `state_file
  /etc/tailscale/tailscaled.state`, `port 41641`; `lib/upgrade/keep.d/tailscale` keeps
  `/etc/tailscale/`. `file` on the extracted binary: **ELF 32-bit LSB MIPS, MIPS32 rel2,
  dynamically linked, interpreter `/lib/ld-musl-mipsel-sf.so.1`** — exactly the image's
  soft-float musl ABI (same interpreter as the image's libc). It is built by
  `openwrt/packages` `openwrt-25.12/net/tailscale/Makefile` (Go 1.27, `no-mips16`,
  feature tags include CLI and omit a few features).
- **Kernel:** `kmod-tun` module; no `tailscale-tun` package exists. Tailscale's
  nftables mode expects fw4; the official OpenWrt/Tailscale integration also needs an
  unmanaged `network.tailscale` interface on `tailscale0` plus a firewall4 zone
  (`tailscale`, masquerade + MSS clamp) and forwardings `tailscale -> lan` (and
  `lan -> tailscale`), because our hardened fw4 default drops (`61-travelcat-net`).
  tc-state is the single firewall/config writer; it should create/remove that zone and
  interface when Tailscale is enabled. Tailscale itself creates its own nft table; do
  not pass `--netfilter-mode=off` on this release.
- **RAM/CPU (the blocker):** `USB-MODES.md` measured ~58 MB available on unit A with
  baseline services. A Tailscale maintainer/user measurement on the closely related
  128 MB MT7628 **GL.iNet MT300N-V2 / OpenWrt 24.10** (`tailscale/tailscale` issue
  #18013, Nov 2025): **VmRSS 72,300 kB (56% of available RAM)** with a ~25 MB binary.
  Our package is 33.35 MB installed (the default OpenWrt build already drops some
  features, but the CLI and core stay). The MT7628 is a single 580 MHz MIPS core;
  Tailscale uses userspace wireguard-go, so throughput will be CPU-bound
  [INFERENCE: likely tens of Mbit/s, not line rate; no TR1200 measurement found].
  **Verdict: installable and real, but 128 MB is at/over the edge; not proven until
  measured in situ.** Mitigations: a 128–256 MB swap file on the ext4 stick (USB 2
  speed, slow and extra flash wear — opt-in/Advanced), `GOMEMLIMIT`/GC tuning in a
  wrapper, or a custom reduced-feature Tailscale build (issue #18013 comment shows
  ~16.6 MB binary / 32,336 kB VmRSS on a 256 MB MT7621 with many `ts_omit_*` tags —
  not the feed package, only relays without route features, and out of tree for now).
- **Fallback if RAM rejects Tailscale:** the shipped native WireGuard stack
  (`wireguard-tools` + `kmod-wireguard`, ~215 KB compressed, already in the image;
  Mullvad/Home `.conf` flows in `DESIGN §4`) needs no USB stick and has a much smaller
  footprint. It answers "VPN privacy/home access" for non-technical users; Tailscale
  is the optional mesh/remote-assist add-on, not a core feature.

## 4. AdGuard Home and Pi-hole

- **`adguardhome` 1.0.1-r2** exists in the `mipsel_24kc` `packages` feed: apk
  **11,861,069 B**, installed **38,894,749 B** (one `/usr/bin/AdGuardHome` ELF,
  38,886,448 B, same musl-mipsel-sf ABI), deps only `ca-bundle` + `libc`. It installs
  an init script, `user/group adguardhome=853`, config `/etc/adguardhome/
  adguardhome.yaml`, work dir `/var/lib/adguardhome`, a procd jail and a sysctl file
  (7.5 MB UDP buffers). Its service integrates with procd jail/capabilities; `uci` has
  `memlimit`/`gc`/`maxprocs`.
- **Feasibility via extroot:** storage fits easily on a 64 GB stick, but **RAM does
  not**: documented figures are ~66 MB RSS with 176k rules (Kharonte measurement,
  2 months ago) and OpenWrt forum guidance of "≥128 MB RAM, 256 MB better / about
  100 MB free". TR1200 has ~58 MB free *before* Tailscale. It also conflicts with the
  shipped DNS stack: AGH defaults to port 53 (dnsmasq owns it, including the pinned
  `travel.cat` record) and has its own DoH/blocklists, whereas `tc-state` owns
  dnsmasq/https-dns-proxy and the Hagezi blocklist. Replacing that stack with AGH as a
  product default would be a larger redesign, and Tailscale+AGH together will almost
  certainly OOM. **Recommendation: keep `adguardhome` out of the simple PWA offer;
  the shipped Hagezi/dnsmasq blocklist (~6 MB RSS, no extra storage) is the ad-blocking
  feature. If ever exposed, put it under Advanced/experimental with a memory warning
  and exclusive choice vs Tailscale.**
- **Pi-hole:** no `pihole`/`pi-hole` package exists in any 25.12.6 index (all seven
  feeds searched). It needs a full Linux userland/Docker/LAMP; no fit on 128 MB / 16 MB
  flash and no Docker in this image. Not practical.

## 5. Product UX design (non-technical, one USB 2.0 port)

Physical facts to reflect in copy and interactions:

- One **USB 2.0** port (480 Mbit PHY; ~20–30 MB/s is the realistic storage range
  [INFERENCE, same class as USB-MODES]). A USB 3.0 PNY Fit runs at USB 2 speeds and
  needs <1 W; VBUS is GPIO4, default on from boot. 64 GB is ~800× more than
  Tailscale+AGH (~80 MB) needs; the space is useful for logs/blocklists/data, not for
  speed.
- The port is **exclusive**: while a stick is the extroot, the same port cannot be a
  USB-tethered phone / LTE dongle / media stick (future USB modes). UI copy: "The USB
  stick uses Travel Cat's only USB port."
- Only the router's own extroot uses the stick; the PWA is a browser app — the user
  does not need to copy files to the stick.

### State, detection and presentation

`tc-state` probes `/sys/block/sd*` (USB/removable) and `/proc/mounts` every pass;
read-only probing never writes/mounts/partitions. Publish in `state.json`:

```json
"storage": {
  "present": true,
  "device": "sda",
  "model": "PNY USB 3.0 FD",
  "size": 64000000000,
  "degraded": false,           // active extroot backing block device is gone (dead /overlay)
  "extroot": {
    "configured": false,
    "active": false,
    "state": "none",           // none|offer|formatting|reboot_required|active|missing|error
    "label": "travelcat-extroot",
    "uuid": null,
    "free": 0,
    "error": null,
    "busy": null               // format|install|null
  },
  "extras": {
    "tailscale": { "installed": false, "connected": false },
    "adguardhome": { "installed": false, "running": false }
  }
}
```

`state`/copy rules:

- Not plugged, computer/unknown USB device, or no extroot configured → Settings
  group **Extra storage** has a quiet row; when a removable stick is present it shows
  the model/size and "Add features with this USB stick".
- Configured + active → row shows "Extra storage active · 63.9 GB free"; detail sheet
  lists extras, health, "Restart to apply"? and "Stop using this stick" (does not
  erase).
- Configured + missing → amber chip on Home/settings: "USB stick disconnected —
  extras are off. Plug it back in and restart Travel Cat." The router still works.
- Stick present but extroot not active (inserted after boot) → "Restart to turn on
  extras" with one Restart button.
- Active extroot backing device gone (`degraded:true`) → loud "Travel Cat needs a
  restart" banner on every screen with one Restart button; engine self-reboots after
  the 90 s grace once the user is idle (`overlay_watchdog`).
- Formatting/installing → progress in detail sheet; engine stays responsive (worker
  process, not main loop); failures are plain sentences ("That stick could not be
  formatted — try another USB stick" / "No internet — connect Travel Cat to Wi-Fi
  first to download Tailscale (10 MB)").

### Automatic vs explicit taps

**Automatic (no tap):** detect a plugged USB mass-storage device; read-only probe and
show the offer; never auto-mount/auto-format/auto-erase; probe extroot status, free
space, package/service health; start/reconnect a previously enabled Tailscale after a
clean boot; detect removal and pause state; detect stick-present-after-boot and offer
restart.

**Needs explicit confirm (never automatic):**

1. **Format & enable (destructive).** Tap the row → sheet shows the exact model and
   capacity with "Everything on this stick will be erased" → button **Erase & enable**.
   The server validates the body again (`device ^sd[a-z]$`, removable/USB, unmounted,
   size ≥ 1 GiB, `confirm:'erase'`, capacity matches) so a stale UI/race can never
   format a different disk. **Decision for owner:** optionally require the existing
   side-switch 60 s admin grant for `storage.enable` (like `ota.install`/`tier.set`),
   because the PWA is served on the open LAN and a guest could otherwise POST a format
   of the owner's inserted stick; a confirm sheet alone is friendlier for a
   non-technical user. Recommend the admin grant for the destructive format only
   (extras install/restart are non-destructive).
2. **Install / enable an extra** (Tailscale; AGH not offered): explicit tap, shows
   "Needs internet (downloads 10 MB)" and the memory caveat ("This uses a lot of
   Travel Cat's memory and may make it slow"), requires state ONLINE; runs
   `apk add tailscale` in a worker, enables the init script, configures firewall
   zone/interface, then "Connect Tailscale" starts the login flow (show the Tailscale
   login URL / QR; user approves in their browser; state flips to connected). Do not
   silently enable an extra just because a stick is present.
3. **Disable/stop using storage** or remove an extra: explicit confirm (no erase);
   writes/removes fstab entry, optional reboot.

Only a single ext4 partition, GPT (or MBR) with a 1 MiB tail; label
`travelcat-extroot`; `mke2fs -t ext4 -m 1`; `noatime`. Never mount unknown sticks with
`anon_mount`; keep `anon_mount=0`. Do not create `.extroot-default`.

### Boot/sysupgrade/removal UX details

- On first enable, screen says "Travel Cat will restart to finish" (reboot expected).
- If the stick is absent at boot: router normal; extras off; one amber note; plug in +
  Restart. If removed while running: read-only `storage.degraded` detection publishes
  immediately (even though writes to `/` fail), the PWA shows "Travel Cat needs a
  restart", and the engine soft-reboots after 90 s once no user is active to land on
  internal flash and re-pivot onto the reinserted label/uuid stick; ext4 journal
  recovery happens on that clean next mount. Never hot-format/auto-recover.
- OTA: with plan (a) baked label fstab the new image mounts extroot on its first boot;
  keep-config backup covers `/etc/config/` + `/etc/tailscale/`; user sees the normal
  OTA flow. Verify first boot, config, Tailscale node identity, and stale apk DB on the
  bench before shipping OTA to stick users. If two-boot is observed, the updater must
  perform it silently and judge health after the second boot.
- Keep Tailscale and WireGuard VPN mutually exclusive in the PWA (both own routes /
  firewall): enabling Tailscale asks to disconnect the WireGuard profile, or vice
  versa; don't run both kill-switch logic and tailscale0 together unmanaged.

## 6. Concrete implementation plan for this repo

### tools/build-image.sh (bake drivers/block-mount/partitioner — yes)

Add to `PACKAGES` (currently ends `wireguard-tools kmod-wireguard`):

```
kmod-usb-storage kmod-usb-storage-uas kmod-fs-ext4 block-mount e2fsprogs sfdisk kmod-tun
```

- `+1.28 MiB` compressed (image ~8.9 MiB of 15.5 MiB; ~6.5 MiB free rootfs_data). If
  flash margin matters later, drop `kmod-usb-storage-uas` (9.5 KiB, unnecessary on the
  USB-2-only port) first; `sfdisk` is needed for on-device GPT/MBR. Do **not** bake
  `tailscale`/`adguardhome`: 10.3/11.3 MiB apks cannot fit, and they belong on extroot.
- Bake `kmod-tun` so Tailscale never needs a kernel module on the stick.
- Option (a): ship a baked `files/etc/config/fstab` with `config global`
  (`anon_mount 0`, `anon_swap 0`, `auto_mount 1`, `auto_swap 1`, `delay_root 5`) and a
  `config mount 'extroot'` with `option label 'travelcat-extroot'`, `option target
  '/overlay'`, `option enabled '1'`. It makes first boot after OTA mount extroot
  directly; every stickless boot pays `delay_root` seconds. Option (b): no baked extroot
  entry, and a ROM boot/uci-defaults or tc-ota postboot hook performs one automatic
  second reboot when `fstab.extroot` is restored but `/overlay` is not ext4. Decide
  after live timing; document in the build script comment.
- No change to identity/overlay staging (`stage_overlay`); keep.d stays as is (base-files
  already keeps `/etc/config/`; add `files/lib/upgrade/keep.d/` entries only if a new
  `/etc/travelcat` storage file is introduced).

### On-device code (new + touched files)

- **`files/usr/bin/tc-storage`** (new; shell, or `files/usr/lib/travelcat/storage.sh`
  sourced by tc-state): subcommands `detect`, `format`, `status`, `install-extra`,
  `remove-extra`. Runs as a background worker invoked by tc-state with a lock; writes
  `/var/run/travelcat/storage.status` / `extras.status` and logs via logger.
  - `detect`: read `/sys/block/sd*/{removable,size,device/{model,vendor}}`, ignore
    if not USB; read `/proc/mounts`, `/etc/config/fstab`, `block info` read-only.
  - `format`: revalidate device (regex, removable, not mounted, size ≥1 GiB, body
    confirm), `umount` any partitions of that disk if mounted, `sfdisk`/GPT one
    partition, `mke2fs -t ext4 -L travelcat-extroot -m 1 -F /dev/sdX1`, mount temp,
    copy `/overlay/upper` → `<mnt>/upper`, mkdir `<mnt>/work`, write `fstab.extroot`
    (uuid/label/target/options) + optionally `fstab.rwm`, commit, sync, unmount, set
    reboot_required.
  - `install-extra tailscale`: verify ONLINE and extroot active; `apk update && apk
    add tailscale` (or direct package feed); enable `/etc/init.d/tailscale`; create
    netifd interface `tailscale` (proto none, device tailscale0) + firewall zone and
    forwardings in fstab/network/firewall (single writer) or delegate to a
    `tailscale.sh` helper like `vpn.sh`; persist `travelcat.config.tailscale '1'`;
    optionally `tailscale up --accept-dns=false` driver; publish auth URL/state.
    `remove-extra` stops service, removes uci config/zone, `apk del tailscale`.
  - `status`: read `/proc/mounts` fstype of `/overlay`, `statvfs`/`df` free bytes,
    apk/command presence, `/etc/init.d/tailscale running`; never write on probe.
- **`files/usr/bin/tc-state`**: publish `storage` object in `publish()` (defaults when
  script absent so sims/older images still yield a complete JSON); add ops
  `storage.enable`, `storage.disable`, `extras.install`, `extras.remove` to
  `drain_actions`; validate bodies there too (defence in depth, like vpn/wifi);
  run worker in background and publish busy/error; keep engine loop responsive;
  integrate `storage` with `vpn_enforce` (Tailscale vs WireGuard exclusivity) and
  restart/reconnect after boot.
- **`files/www/cgi-bin/tc-api`**: add `storage` to GET defaults; POST validation
  before enqueue: `storage.enable` body must have `device` matching `^sd[a-z]$`,
  `confirm` exactly `erase`, optional `extras` whitelist `["tailscale"]`; enforce
  admin grant if owner chooses; return `{"error":"storage",...}` immediately for bad
  input; forward `extras.install` with name whitelist.
- **`web/index.html` / `web/js/app.js`**: Settings → Extra storage row/screen (Simple
  tier; visible when stick present or storage configured), confirm sheet with exact
  model/size and destructive warning, progress/busy/error/status states, restart
  button when needed, Tailscale enable/connect sheet (login URL, memory caveat,
  ONLINE gate), missing-stick amber note, demo mock fallback entries mirroring
  `simulate-web.mjs` DEFAULTS. Keep existing `visualViewport` sheet engine and
  no-`prompt()` patterns.

### Tests / simulations

- **`tools/simulate-tcstate.sh`** new scenarios (extend shims with fake `block`,
  `sfdisk`, `mke2fs`, `mount`/`umount`, `df`, `reboot`, `apk`, and a fake `/sys/block`
  tree if the sandbox allows; or an env hook `TC_SIM_SYSFS`): (1) no stick → offer
  absent, no writes; (2) stick present, `storage.enable` without confirm/admin or
  wrong device → refused, no format; (3) successful enable → fake format + overlay
  copy + fstab uuid/label written (assert with image's uci), reboot requested, state
  transitions; (4) second boot active (fake `/overlay ext4`) → health/free bytes;
  (5) missing configured stick → fallback state; (6) unplug warning; (7) extras install
  requires ONLINE and whitelist; (8) Tailscale firewall zone/interface additions and
  exclusivity with WireGuard; (9) never auto-formats on hotplug.
- **`tools/simulate-firstboot.sh`**: assert baked packages in manifest/rootfs, no
  storage action at first boot, state.json contains the defaults.
- **`tools/simulate-web.mjs`**: mock storage states; row visibility, confirm sheet
  wording, POST bodies, refusal/progress/error rendering, missing-stick alert, 320px/
  iOS scroll reachability, no demo-chip confusion.
- **Real router e2e checklist with the PNY drives** (when unit A is out of OTA
  testing; do not flash now):
  1. Plug stick; `dmesg` shows EHCI enumeration + `usb-storage` + `/dev/sda`; check
     VBUS/current/no brown-out during sustained ext4 write; note BOT vs UAS; measure
     `dd` read rate (expect ~20–30 MB/s).
  2. Run format script on a disposable stick; verify GPT/MBR + one ext4 partition,
     label/UUID, `block info`; verify `delay_root` needed (boot with/without stick
     timing; repeat cold boots); verify `anon_mount=0`.
  3. Reboot into extroot; verify `mount` `/dev/sda1 /overlay ext4`, `overlayfs:/overlay
     /`, `df`, config/identity preserved (unit A/B, travelmate, PWA state), first-boot
     checks pass (`simulate-firstboot` equivalent on device).
  4. `apk update && apk add tailscale` while ONLINE; check `/etc/init.d/tailscale start`,
     `/dev/net/tun`, `tailscale version`, `tailscale up` auth URL/QR, firewall4 zone
     and forwarding, `tailscale up --accept-dns=false`, `ps` VmRSS/VmHWM vs free
     memory, OOM/kill behavior, CPU throughput, boot reconnect; leave running +
     blocklist for hours; record numbers. If OOM, test swapfile/GOMEMLIMIT and/or
     reduced binary before offering to users.
  5. `sysupgrade -b -` lists `/etc/config/fstab`, `/etc/tailscale/`; run a real OTA
     build (test channel) with stick inserted; observe first-boot extroot (baked
     label) vs two-boot fallback; verify travelcat config, Tailscale node key/state,
     apk DB/world refresh, version, rollback, `tc-ota` postboot health, and standby
     with the stick unplugged. Also test OTA with stick removed.
  6. Yank-while-running, boot-without-stick fallback, reinsert-while-running (reboot
     required), `e2fsck` recovery; PWA states on a real iPhone Safari.
  7. Only if pursued: AGH install on extroot, port 53/dnsmasq conflict, memory/OOM
     measurements; otherwise record as rejected.

## 7. Remaining unknowns (must be answered on hardware/bench)

1. **Tailscale RSS on TR1200** at 25.12.6/1.106.4-r2 with our baseline services +
   blocklist: one same-class measurement is 72 MB on 128 MB, while we have ~58 MB free.
   Does it OOM, need swap, or fit after recent Tailscale memory work? Exact test is
   listed above.
2. **Extroot after sysupgrade:** does a keep-config flash mount extroot on first boot
   with the baked label fstab, and is the stale USB upper (apk DB/world/configs) safe
   or does it need an explicit refresh/re-add step? Also `delay_root` value for the
   PNY stick on EHCI preinit, and the boot-time cost on stickless units.
3. **PNY 64 GB Fit 3.0 specifics:** BOT vs UAS, power draw/brownout, ext4 journal
   behavior on yank, write endurance over travel use; no data yet.
4. **`/dev/net/tun` and firewall4 zone integration** with Tailscale 1.106.4-r2's
   nftables mode inside our hardened `61-travelcat-net` firewall (forwarding rules,
   kill-switch interaction, `travel.cat` DNS/MagicDNS): needs a live run.
5. **Tailscale auth UX** for a non-technical user (auth URL/QR flow, token storage on
   the stick, whether to advertise the LAN subnet/exit node, and interaction with
   WireGuard profiles) needs a product decision after the RAM verdict.
6. **Whether the baked label-fstab option (a) or the two-boot OTA option (b)** is
   acceptable; owner decision after measuring boot delay.

*Package facts verified 2026-12-18 against the official 25.12.6 indexes and package
files; the USB stick hardware was not touched in this pass (unit A is in OTA testing).*

## 8. Engine implementation notes (feat/extroot-engine)

Shipped in this branch (simulator-proven; hardware items remain bench-pending):

- **Build**: `tools/build-image.sh` bakes `block-mount e2fsprogs kmod-usb-storage
  kmod-usb-storage-uas kmod-fs-ext4 kmod-tun sfdisk` (the ImageBuilder resolves
  `block-mount` from the target `ramips/mt76x8` index). `files/etc/config/fstab` ships
  **option (a)** with `anon_mount 0`, `anon_swap 0`, `auto_mount 1`, `auto_swap 1`,
  `delay_root 5`, and an extroot mount matched by label `travelcat-extroot`. Every
  stickless boot pays the `delay_root` wait; bench-measure and tune (3–5 s). Because
  that baked label entry exists on every unit, `tc-state` counts storage as
  *configured* only when `/etc/config/travelcat` has `storage_enabled '1'` (written by
  `tc-storage format`), or the extroot is already active (`/overlay` on `/dev/sd*`).
  A fresh unit therefore reports `configured:false, state:"none"` with no amber chip.
- **Engine files**: `files/usr/lib/travelcat/storage.sh` (read-only probe + jshn
  publisher + fstab writers), `files/usr/bin/tc-storage` (worker: `detect`, `status`,
  `format`, `install-extra`, `remove-extra`, `connect-extra`, `disconnect-extra`;
  locks `storage.lock`/`extras.lock`; status files `storage.status`/`extras.status`).
  `tc-state` publishes `state.storage` every pass and drains `storage.enable`,
  `storage.disable`, `extras.install`, `extras.connect`, `extras.disconnect`,
  `extras.remove`; `tc-api` validates bodies and enforces the 60 s admin grant on
  `storage.enable` only.
- **API details chosen where the design left them open**:
  - `storage.enable` body is `{device:"sdX", size:<bytes>, confirm:"erase",
    extras?:["tailscale"]}`. `size` is required and must equal the live probed
    capacity (guards a stale UI/race); `tc-api` and `tc-state` both validate device
    `^sd[a-z]$`, `confirm`, size, and the extras whitelist `["tailscale"]`.
  - `storage.disable {}` is non-destructive, no admin. When the extroot is active it
    writes the disable into the running overlay and (best effort) the internal
    `rootfs_data` fstab, and publishes `active:true, configured:false,
    state:"reboot_required"` (pending restart); after restarting to internal flash it
    reports `offer`/`none` again. Disabling never erases the stick. Caveat: the baked
    label entry is in ROM, so a factory reset with a still-labelled stick inserted
    would mount it again; a non-destructive disable leaves the label intact.
  - `extras.connect {name:"tailscale"}` / `extras.disconnect {name:"tailscale"}` were
    added (names nod to the existing `vpn.*` family). Connect starts the init script
    and runs `tailscale up --accept-dns=false`, publishing `needs_login` +
    `auth_url` until approved or timed out; disconnect runs `tailscale down` and
    clears `travelcat.config.tailscale`. Disconnect during an in-flight sign-in
    cancels the connect worker. Install is gated on ONLINE + active extroot +
    no active WireGuard/Bolt VPN; `vpn.connect` is refused while Tailscale is
    enabled; boot-time reconnect runs once when Tailscale was installed+enabled
    before the engine started (clean-boot automatic reconnect).
  - `storage.extras.tailscale` keeps the doc's `installed`/`connected` and adds
    `enabled`, `state` (`not_installed|installed|connecting|needs_login|connected|error`),
    `auth_url`, and `error` for the PWA; `storage.extras.adguardhome` stays present
    (not offered; installed/running are probed read-only).
  - `extras` selected in `storage.enable` are persisted as
    `travelcat.config.storage_extras` and auto-installed once the extroot is active
    and ONLINE (consumed once).
- **UI integration (`feat/extroot-ui` merged) and contract fixes**: the PWA posts
  `storage.enable` with `{device,size,confirm:"erase"}`, `storage.disable {}`,
  `extras.install/connect/disconnect/remove {name:"tailscale"}`, and `reboot {}`;
  it reads `storage.extras.tailscale.{installed,enabled,connected,state,auth_url,error}`.
  Real-engine mismatches found against the UI branch's mock and fixed:
  (1) install and connect are separate steps (engine publishes `installed` with
  `auth_url:null`; the UI now drops its optimistic pending spinner on that settled
  state and shows `Added` + `Connect Tailscale`, instead of locking it for 15 s);
  (2) the UI error text map now keeps Tailscale-specific failures (sign-in timeout,
  connect failure, busy, VPN conflict, stick-first) instead of collapsing every
  `tailscale` error to "didn’t install";
  (3) the UI's "turn off VPN & add/connect Tailscale" flow posts `vpn.disconnect`
  then `extras.install` immediately: `tc-state` now drains `vpn.disconnect` first
  in the spool and `act_vpn_disconnect` clears the cached VPN flags, so a
  same-second pair cannot refuse the extras action on a stale flag;
  (4) the UI's "turn off Tailscale & connect VPN" flow now waits for the engine's
  async `extras.remove` to report Tailscale gone before posting `vpn.connect`
  (previously the engine correctly refused `vpn.connect` while the worker still
  had Tailscale enabled).
- **Read-only probe, test hooks**: `TC_SIM_SYSFS` and `TC_SIM_MOUNTS` let
  `tools/simulate-tcstate.sh` supply a fake `/sys` block tree and `/proc/mounts`;
  the probe uses only reads, `readlink`, `df`, `block info`, and never mounts or
  writes. On the device those hooks are unset.
- **Simulator-proven** (`tools/simulate-tcstate.sh storage storage_safety extras`,
  plus `tools/simulate-firstboot.sh`): package/tool/module/fstab presence in the
  built squashfs; no stick / non-USB / non-removable ignored; offer; no auto-format;
  tc-api + tc-state refusals (admin, device, confirm, size, extras, mounted, <1 GiB);
  format worker's GPT script, ext4 label/`-m 1`, overlay copy, fstab uuid/label via
  image uci, formatting/reboot_required/missing/active/error/disabled transitions,
  free bytes; Tailscale install busy -> installed, login URL/needs_login, timeout,
  connect/disconnect, boot reconnect, firewall zone/forwardings/interface removal,
  VPN mutual exclusion, pending-extras auto-install.
- **Bench-pending (cannot run without hardware)**: a real USB format/mount/reboot
  into extroot on the TR1200; `block info` real output format and `block extroot`
  label/UUID matching; `delay_root` timing on stickless boots; disabling while
  active via the internal `rootfs_data` jffs2 mount path (simulator has no `/proc/mtd`
  and logs the best-effort skip); sysupgrade keep-config first boot into extroot and
  stale USB apk DB; Tailscale real RAM/RSS, `tailscale up` auth flow, fw4 zone
  behavior, and `/dev/net/tun` on the 128 MB box.
