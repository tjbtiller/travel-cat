# Travel Cat firmware — image manifest

Built 2026-12-14, no hardware. Everything listed here is gitignored and regenerates in about 75 s with
`tools/build-image.sh all` (network needed for the ImageBuilder's package index). Rebuilt 2026-12-14
after the engine landed on main; **rebuilt 2026-12-18 for the owner's open-Wi-Fi ruling** (APs
`encryption=none`, no key, `ieee80211w=0`; no PSK generated or shipped; card QR
`WIFI:T:nopass;S:<ssid>;;` — DESIGN §1), then again the same day with the **UX pass merged**
(`feat/ux-pass`: install-as-app PWA, manifest scope `/travelcat/`, maskable icons + screenshots)
and `tc-state`'s first-boot dnsmasq `restart` fix (§6.9); rebuilt again with the **iOS overlay fix**
(walkthrough/sheets follow `window.visualViewport`; DESIGN §7), then with the **onboarding/uplink
reliability fix** (`feat/ux-pass` 5a189cd: direct single-station join, 2 s tick / 1 s while joining,
separate `dns_worker`, one-jq cached `tc-api`, durable `walkthrough_done` + `tc-wt-pending`
localStorage, 70-travelcat-migrate schema stamp). Re-run the proofs with `tools/simulate-firstboot.sh all`
(≈35 s) and `tools/simulate-tcstate.sh` (≈2 min), both unprivileged. Bench card: `FLASH-CHEAT.md`.

## 1. Artifacts (`images/`)

| File | Bytes | sha256 | What it is |
|---|---|---|---|
| `travelcat-25.12.6-unit-A-sysupgrade.bin` | 7602451 | `06b37fc32d7c06235cf48ba6d3b6553ad18b857c4d0c1fb6d1f955f0156f0c16` | **Unit A (Mochi express)** — identity in ROM, open AP, re-arms after any reset |
| `travelcat-25.12.6-unit-B-sysupgrade.bin` | 7602451 | `01c1da230c595247313c677533d97d39fa3b1c1eef792eb0840ade09ec48ec65` | **Unit B (Biscuit express)** — same |
| `travelcat-25.12.6-unit-generic-sysupgrade.bin` | 7602451 | `f4a2fbb63b7869d8c30c21c6ba69976302a9dbd54f0fd28bee2ff7db8c30f80b` | No identity (stock behaviour). Fallback only |
| `travelcat-identity-A.tar.gz` | 304 | `aa9b3baea6ac51e28e63962286c345f1fcc0d47e81b71decb65d0b9882a5b717` | Identity for `sysupgrade -f` onto the generic image (no PSK) |
| `travelcat-identity-B.tar.gz` | 303 | `cb3bb7f292dcd8c95336c150f0a1cbf4fb7cdd237004cd4b2f92549e647207b1` | same |
| `travelcat-25.12.6-unit-{A,B,generic}-sysupgrade.manifest` | 5187 | `5eaa407b798fedfbfd346ffe5a4c8fd326327f8216cc6ebd36bdf1c226e8133f` | Full package list, 161 packages, identical for all three |
| `SHA256SUMS` | | | machine-checkable copy of the above |

Reference files used to build and to flash (`images/upstream/`):

| File | Bytes | sha256 | Source |
|---|---|---|---|
| `openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-squashfs-sysupgrade.bin` | 6619411 | `781629dff9de1d36e869fdb0b93a1fbe62b22ac5b199e1bed0a59b3301f9eb83` | downloads.openwrt.org, verified against the release `sha256sums` — hop 2 |
| `openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-initramfs-kernel.bin` | 6526605 | `c4d6ae0707ebde82af9acadaf1619bad3591baa90015dc17f69eafe32bcd0903` | same — UART emergency boot |
| `cudy/TR1200-OpenWRT-Flash.bin` (from `TR1200 V1.zip`) | 6357147 | `cef2a4bfced0cbf87b761ebea706f83ee5251e6fb1b613a4ff0bd4f9d6d95b08` | Cudy's Google Drive folder, linked from their OpenWrt download page — hop 1. **No vendor checksum exists**; the zip's sha256 is `2208375f901c4987e1f4fa3ee0b1260ab3faa2fe54e1eda5a7eab13235a55887` |
| ImageBuilder `openwrt-imagebuilder-25.12.6-ramips-mt76x8.Linux-x86_64.tar.zst` (in `imagebuilder/dl/`) | | `7f26c50440cadd83362c444778f80f4a214ee76f3c192ef85ef074f2c56d89ec` | verified against the release `sha256sums` |

There is **no factory image** for this device: the ImageBuilder emits only `squashfs-sysupgrade`
(`make info`: profile `cudy_tr1200-v1`, SupportedDevices `cudy,tr1200-v1 R46`). Stock firmware accepts only
Cudy-signed files, hence Cudy's own intermediate image for hop 1.

Image layout (all three): kernel 2,124,003 bytes, squashfs 5,432,284 bytes at byte 2,124,003, padding to
0x740000, then the JSON metadata (`"version":"25.12.6"`, `"revision":"r33311-981c978eff"`,
`"board":"cudy_tr1200-v1"`). 7.3 MiB of a 15.5 MiB firmware partition — about 8.2 MiB left for settings and packages.

## 2. Recipe

- OpenWrt 25.12.6, target `ramips/mt76x8`, profile **`cudy_tr1200-v1`**, kernel 6.12.112, `apk` package manager.
- Packages added over the default set:
  `travelmate https-dns-proxy jq curl uhttpd uhttpd-mod-ubus luci luci-app-travelmate luci-app-https-dns-proxy`
- Overlay staged by `tools/build-image.sh`: `files/`, plus `web/` as `/www/travelcat/`, plus (per-unit only)
  `identities/unit-<X>.conf`/`.json` as `/etc/travelcat/unit.conf`/`unit.json`, mode 0600.

Decisions against the brief, each read from the 25.12.6 package index or the official image, not assumed:

| Item | Decision | Why |
|---|---|---|
| `jq` | **added** | `tc-api` and the identity code need it; it was in no package list |
| `uhttpd`, `uhttpd-mod-ubus` | explicit | required by the PWA and by LuCI; were only transitive |
| `luci` | full (`luci-light` + `luci-mod-admin-full` + package manager) | DESIGN §5 Advanced: "everything else … remains available under LuCI for the owner" |
| `dnsmasq-full` | **not needed** | travelmate depends on `ca-bundle curl iwinfo jshn jsonfilter libc rpcd rpcd-mod-rpcsys`; https-dns-proxy on `ca-bundle jsonfilter libc libcares libcurl4 libev resolveip` |
| `coreutils-nohup` | not needed | nothing in the index depends on it |
| `mod-alias` | does not exist in OpenWrt | `/luci/` is a shipped symlink `/www/luci -> cgi-bin/luci` (25.12's LuCI no longer creates one) |
| `kmod-ledtrig-timer` | does not exist | the `timer` trigger is built into the kernel (`CONFIG_LEDS_TRIGGER_TIMER=y`) |
| `adblock-fast` | left out | not in DESIGN; AdGuard DoH is the ad-blocker (BUILD-PLAN's draft list had it) |
| `kmod-usb-net*` | left out | USB tethering is roadmap v1.1 (DESIGN §8) |
| `wpad` | default `wpad-basic-mbedtls` | APs are open (`none`); personal WPA2 uplinks need no EAP |
| `wsdd`, `uhttpd-https` | absent | PWA is http by design |
| `curl` | explicit | the probe and speed chip are our own callers, not only travelmate's |

## 3. Overlay in the image

`unsquashfs -ll -o 2124003 <image>`, unit A (unit B is identical apart from the two identity files; the
generic image has none):

```
  -rwxr-xr-x  root/root    1656  /etc/board.d/90-travelcat-identity
  -rwxr-xr-x  root/root    1120  /etc/hotplug.d/ieee80211/20-travelcat-identity
  -rwxr-xr-x  root/root     649  /etc/init.d/travelcat-identity
  lrwxrwxrwx  root/root      28  /etc/rc.d/S10travelcat-identity -> ../init.d/travelcat-identity
  lrwxrwxrwx  root/root      25  /etc/rc.d/S20https-dns-proxy -> ../init.d/https-dns-proxy
  lrwxrwxrwx  root/root      20  /etc/rc.d/S25travelmate -> ../init.d/travelmate
  lrwxrwxrwx  root/root      16  /etc/rc.d/S50uhttpd -> ../init.d/uhttpd
  -rw-------  root/root      74  /etc/travelcat/unit.conf
  -rw-------  root/root     193  /etc/travelcat/unit.json
  -rw-r--r--  root/root     911  /etc/config/travelcat
  -rwxr-xr-x  root/root    1187  /etc/uci-defaults/60-travelcat-identity
  -rwxr-xr-x  root/root     351  /etc/uci-defaults/70-travelcat-migrate
  -rw-r--r--  root/root      15  /lib/upgrade/keep.d/travelcat
  -rw-r--r--  root/root     182  /www/index.html
  -rwxr-xr-x  root/root     732  /etc/init.d/tc-state
  lrwxrwxrwx root/root       18  /etc/rc.d/S97tc-state -> ../init.d/tc-state
  -rwxr-xr-x  root/root   33310  /usr/bin/tc-state
  -rwxr-xr-x  root/root    4088  /www/cgi-bin/tc-api
  lrwxrwxrwx  root/root      12  /www/luci -> cgi-bin/luci
  -rw-r--r--  root/root   17651  /www/travelcat/index.html
  -rw-r--r--  root/root    1586  /www/travelcat/manifest.webmanifest
  -rw-r--r--  root/root    2106  /www/travelcat/sw.js
  -rw-r--r--  root/root   21040  /www/travelcat/css/app.css
  -rw-r--r--  root/root   59447  /www/travelcat/js/app.js
  -rw-r--r--  root/root   16650  /www/travelcat/icons/icon-512.png
  -rw-r--r--  root/root    6097  /www/travelcat/icons/icon-192.png
  -rw-r--r--  root/root    6057  /www/travelcat/icons/apple-touch-icon.png
  -rw-r--r--  root/root    1602  /www/travelcat/icons/icon.svg
  -rw-r--r--  root/root    5442  /www/travelcat/icons/maskable-192.png
  -rw-r--r--  root/root   14756  /www/travelcat/icons/maskable-512.png
  -rw-r--r--  root/root  104863  /www/travelcat/screenshots/home-phone.png
  -rw-r--r--  root/root   89653  /www/travelcat/screenshots/home-wide.png
  -rw-r--r--  root/root  148915  /www/travelcat/screenshots/walkthrough-phone.png
```

## 4. How identity lands (per-unit = no injection step at flash)

`/etc/board.d/90-travelcat-identity` runs in preinit whenever `/etc/board.json` is missing — first boot and
again after every factory reset — and feeds the unit's identity into `board.json` through the stock helpers
(`ucidef_set_hostname`, `ucidef_set_interface lan ipaddr`, `ucidef_set_country`, `ucidef_set_wireless all`).
The stock generators then write it as the configuration is born: `config_generate` (hostname, LAN
`192.168.77.1/24`) and `wifi config` (both APs: SSID, `none` encryption, no key, enabled). No flash partition other
than the firmware is touched, and nothing depends on boot ordering.

Then `/etc/hotplug.d/ieee80211/20-travelcat-identity` enforces the open AP on those sections right after the
stock `10-wifi-detect` creates them — `encryption=none`, any `key` option deleted, `ieee80211w=0` —
and `/etc/uci-defaults/60-travelcat-identity` applies the uci-only parts
once (`/travel.cat/` → `192.168.77.1` in dnsmasq, dropbear on LAN only, uhttpd http only) and deletes itself.
The identity files carry no PSK: `unit.conf` is unit/cat/SSID/hostname only and `unit.json` adds the
accent plus an unbaked `root_password` suggestion (both 0600).

Generic image: no `/etc/travelcat/unit.conf`, so the board.d hook leaves `board.json` alone and the unit
boots as stock 25.12 (APs disabled, `192.168.1.1`). Armed at flash with its identity tar: `sysupgrade -n -f`.

## 5. Proven headless — `tools/simulate-firstboot.sh all`: **173 pass, 0 fail**

The image's squashfs is extracted into a bubblewrap sandbox and its own MIPS binaries run under qemu-user:
`board_detect` → `config_generate`, the real `wifi-detect.uc` + `mac80211.uc` with a canned radio inventory,
the real `hotplug-call` chain, `uci_apply_defaults` lifted verbatim from the image's `/etc/init.d/boot`, and
`tc-api` as CGI. Every first boot starts from the pristine ROM rootfs — the exact state after a factory reset.

| Case | Result |
|---|---|
| unit-A first boot | 43/43 — hostname `mochi`, LAN `192.168.77.1/24`, both APs `Mochi express` / `none` / no key option / enabled / `ieee80211w=0` / country `US`, travel.cat record, dropbear on lan, uhttpd http only, applier consumed (+70 schema stamp `1`) |
| unit-B first boot | 43/43 — same with Biscuit |
| generic first boot | 34/34 — stays stock: board.json untouched, APs `OpenWrt`/`none`/**disabled**, `192.168.1.1/24`, no travel.cat, dropbear unbound, 70 migrator consumed |
| generic + identity-A tar (`sysupgrade -f`) | 43/43 — identity from the overlay, same result as unit-A |
| unit-A second boot (fresh tmpfs) | 6/6 — durable `walkthrough_done` in `/etc/config/travelcat`, one engine boot pass publishes `state.json`, `tc-api` reads it true, appliers consumed/nothing left to do |
| sysupgrade validator | 4/4 — the **official 25.12.6** `/usr/libexec/validate_firmware_image` (board `cudy,tr1200-v1`): `valid/forceable = true/true` for unit-A, unit-B, generic, and the official image as control. Hop 3 needs no force |
| http, image's own uhttpd | `/` 200 → `/travelcat/`, `/travelcat/` 200 (17,651 B, iOS meta present), `js/app.js` 200, icon 200, `cgi-bin/tc-api?op=state` 200 `{"walkthrough_done":true,"cat":"Mochi"}`, `/luci/` 200. UX/reliability files present in the image: manifest pins `start_url`/`scope` `/travelcat/`, maskable 192/512 icons, 3 screenshots; `js/app.js` binds `window.visualViewport` resize/scroll and carries `tc-wt-pending` localStorage retry; `tc-state` carries `joining`/`dns_worker`/2 s tick; `tc-api` is the one-jq cached-state reader |

Also proven by the same run:

- **Walkthrough persistence** (ruling b): `POST ?op=walkthrough.done` → one file in the action spool →
  `tc-state drain` does `uci set travelcat.config.walkthrough_done=1` + commit (the CGI runs unprivileged)
  → lives in `/etc/config/travelcat`. A second sandbox session (new tmpfs) still reports
  `walkthrough_done:true`; no file under `/var/run` is involved. A factory reset starts from the ROM default
  `'0'`, which is the first-boot check `walkthrough_done=false`.
  *Deviation from the ruling text:* the option is `travelcat.config.walkthrough_done`, not `travelcat.core.…` —
  the skeleton's section is `config` and the CGI already reads its other options from there.
- **Open Wi-Fi (owner ruling 2026-12-18):** both APs ship `encryption=none`, no `key` option,
  `ieee80211w=0`; `tools/gen-identity.sh` no longer generates a PSK (`unit.json`/`unit.conf` carry
  none); the gift-card WIFI QR is `WIFI:T:nopass;S:<ssid>;;`. The simulator asserts `board.json`
  has `encryption=none` and no key, both APs are `none` with zero key options, and `ieee80211w=0`
  on both. CNA trade-off on a fresh open-SSID join (no uplink: dnsmasq has no upstream,
  `captive.apple.com` does not resolve, no portal response; expect an iOS "no internet" notice,
  not a CNA sign-in sheet) is documented in DESIGN §1 and needs the iPhone bench test (§7).
- **Root password** is in no image: `board.json` carries no `credentials` (asserted), by ruling — set by
  hand on the bench (`FLASH-CHEAT.md` §4). A factory reset blanks it again, as on stock OpenWrt.
- **Onboarding/uplink reliability (2026-12-18 build):** `network.join` is a direct single-station
  activation (pauses travelmate from procd triggers during the attempt, idempotent duplicates, 40 s
  timeout fallback, `joining` published 1 s tick); forget applies active station removal via `wifi
  reload`. `tc-state` runs a 2 s tick (1 s while joining), publishes before the separate `dns_worker`
  applies DoH/dnsmasq changes, and `tc-api` answers `GET state` with one jq over cached files (~0.15 s
  on unit A). Walkthrough persistence stays durable in uci (`walkthrough_done=1`) while the PWA keeps
  a `tc-wt-pending` localStorage marker and retries until the state confirms; the first-boot simulator's
  reboot case now runs one engine pass before reading `tc-api` because the API serves cached
  `state.json` only. `node tools/simulate-web.mjs`: **20/20** (setup bounce/lag, join failure retry,
  1.5 s foreground poll, ~2.5 s Online). The additive `ota.*` action handlers/state are present for
  the ota lane, but `/usr/bin/tc-ota` is not part of this image yet.

## 6. Findings that changed the design

1. **`backup` partition is read-only → Layer 2 retired.** `partition@fe0000 { label = "backup"; read-only; }`
   in the v25.12.6 DTS; `ofpart_core.c` maps `read-only` to `!MTD_WRITEABLE`, `mtdchar_open` returns `EACCES`
   for an RW open. `mtd write` of an identity is impossible on official firmware, and what Cudy keeps there is
   unknown. Per-unit images with identity in ROM are the mechanism (DESIGN §1.1 note).
2. **The original applier would have produced a device with no wifi.** Stock 25.12 generates each radio's
   default AP with `disabled=1` (`/lib/wifi/mac80211.uc`) and only from an asynchronous ieee80211 hotplug
   event — after `uci_apply_defaults` has already run. The simulation shows the generic image in exactly that
   state. Identity now goes in through `board.json`, the stock hook for board-specific defaults.
3. **`wifi config` requires a country** for defaults on anything but 2.4 GHz (`if (!country && band_name != '2g') defaults = null`).
   `US` is baked on both radios; confirm on the bench (`FLASH-CHEAT.md` §10).
4. **25.12 is `apk`, not `opkg`.** The nightly refresh is `apk update`; `opkg` does not exist in the image.
5. **LAN address must be a CIDR list** (`list ipaddr '192.168.77.1/24'`, the shape `config_generate` writes);
   the old overlay set a bare `option ipaddr`.
6. **Hop 3 must be `sysupgrade -n`.** Keeping settings restores the stock `/etc/config/{system,network,wireless}`
   on top of the new image and the unit boots as generic OpenWrt.
7. **Cudy's intermediate, read from the file itself:** OpenWrt 23.05.3 `r23809-234f1a2efa` with LuCI, board
   name `cudy,tr1200` (old name), root with empty password, `REQUIRE_IMAGE_METADATA=1`, no `ucert`. So the
   first sysupgrade fails the device check and `-F` is required exactly once — as RESEARCH §3 says.
8. **LED triggers available** (kernel config): `timer`, `default-on`, `heartbeat`, `netdev` — no `pattern`
   or `oneshot`. The state machine's double-blink and breathing need userspace timing. Sysfs names per the
   DTS: `red:power` (boot/running/upgrade — leave alone) and `white:status` (ours).
9. **First-boot `travel.cat` DNS race (bench 2026-12-18 → fixed):** the first boot after flashing
   answered `REFUSED` for `travel.cat` until `/etc/init.d/dnsmasq restart` was run by hand, even though
   the `address=/travel.cat/192.168.77.1` record was already in `/etc/config/dhcp`; second boot resolved
   immediately. `tc-state`'s `dnsmasq_apply` now **restarts** dnsmasq after `uci commit dhcp` (instead
   of reload) so the regenerated runtime config is re-exec'd and committed records take effect on
   first boot. Simulator proves the engine issues `dnsmasq restart`; the first-boot live check is
   bench-validated (FLASH-CHEAT 7, BENCH-DAY-RUNBOOK Part 1/2).

## 7. Bench-only — not provable without the hardware

1. Real radio inventory: the simulation feeds `wifi config` a canned one (paths, bands); the bench confirms
   `wifi status` shows both radios up.
2. procd/netifd bring-up, dropbear and uhttpd started by their init scripts (the run starts uhttpd by hand).
3. Hop 1 (stock web UI) and hop 2 (forced sysupgrade) themselves; LED colours and timing during flash.
4. iPhone join by QR, iOS captive-portal behaviour, the mode slider's `BTN_0` events.
5. `apk update` writes nothing to flash (expected: indexes stay in tmpfs).
6. `country` and the travelmate plumbing on real hardware.
7. `tc-state` against the real thing (`tools/simulate-tcstate.sh` invents all of this): travelmate's
   behaviour on a join/forget, the `ubus`/`iwinfo` answers, LED brightness and blink timing, uhttpd
   handing the CGI to `nobody`, `apk` against real repositories, procd's respawn and boot order.
8. Open-SSID first join on an iPhone **before** an uplink is configured: iOS's CNA probe to
   `http://captive.apple.com/hotspot-detect.html` cannot resolve (dnsmasq has no upstream in
   non-ONLINE states) and no portal response is served. Watch for an iOS "no internet" prompt
   (not a CNA sheet) and confirm the `http://travel.cat` QR still opens Safari. Device lane:
   ask the owner to try on the bench phone (DESIGN §1).

## 8. The engine in this image, and what is still missing

`tc-state` ships in these images (DESIGN §2.3, §3): the internet state machine and `state.json`, the
white status LED, the five DNS profiles with the portal dance and the degraded fallback, and the action
spool behind every PWA button — dns.set, network.join / forget / scan, portal.check, update.check /
update.install, reboot, the walkthrough flag, rename, tier, night mode. On first boot it retires the
stock `https-dns-proxy` instances and disables that service; `travelmate` is still set up by the first
`network.join`. Proven headless by `tools/simulate-tcstate.sh` (**266 checks, 14 scenarios, 0 fail**) on
this very image; §7 lists what only the bench can show. The merged **UX pass** PWA ships in this image:
`Install app` row + iOS A2HS over plain http, manifest `start_url`/`scope` `/travelcat/` with maskable
icons + screenshots, bottom-sheet password prompt with validation, and honest HTTPS fallback for native
Chrome install (§7/DESIGN §7). Its `api/report` contract check still passes (every field `app.js` reads
and every op it posts is served by `tc-api`). The iOS overlay fix (2026-12-18) pins walkthrough/sheet
overlays to `window.visualViewport` (`--tc-vvh`/`--tc-vvo` CSSOM rule, resize/orientation/scroll
listeners), uses growing scroll flow instead of vertical centering, skips touch autofocus, and calls
`scrollIntoView` on field focus so the keyboard can't clip the walkthrough name step; verified by the
UX lane's overlay/flow/audit/demo suites and grepped in this image's `/www/travelcat/js/app.js`.

Still not in it: the slider admin token (so `update.install` and anything else admin-gated — including
the Advanced tier unlock — is refused until that handler exists), the speed chip, a PWA reset from the
UI (the UX pass removed the `reset.armed` scaffold rather than post to an absent action; hardware reset
still re-arms), no PWA control to set the AP's own Wi-Fi password (open AP by owner ruling; LuCI only
today — DESIGN §1/§5 gap), the franchise seed list and home-mode, and a wired uplink (the stock `wan`
interface works, but the PWA reports OFFLINE because the engine only watches travelmate's interface).

## 9. Reproduce

```sh
tools/gen-identity.sh            # once; SSIDs/hostnames only (no PSK; gitignored)
tools/build-image.sh all         # ImageBuilder (downloaded + sha256-checked on first run), three images
tools/simulate-firstboot.sh all  # the proof in §5
tools/simulate-tcstate.sh        # the engine, on the image's own userland: 266 checks
node tools/simulate-web.mjs      # PWA onboarding/uplink reliability (headless Chrome + CDP): 20 checks
```
