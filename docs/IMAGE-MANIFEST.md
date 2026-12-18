# Travel Cat firmware — image manifest

Built 2026-12-14, no hardware. Everything listed here is gitignored and regenerates in about 75 s with
`tools/build-image.sh all` (network needed for the ImageBuilder's package index). Rebuilt 2026-12-14
after the engine landed on main; **rebuilt 2026-12-18 for the open-Wi-Fi default** (APs
`encryption=none`, no key, `ieee80211w=0`; no PSK generated or shipped; QR
`WIFI:T:nopass;S:<ssid>;;` — DESIGN §1), then through the same-day UX, iOS-overlay, onboarding/uplink
reliability, net-protect/net-contract, OTA and Wi-Fi-password/admin-gate passes. **Final 2026-12-18
final gift candidate build (`feat/extroot-engine` @ `2fbc667` = `126d24b` + merge of `fix/ota-health`
@ `762bde0`: design doc `2bd0151`, engine `55b24ba`, build+sim `06709fd`, UI merge `c42c274` of
`feat/extroot-ui` @ `81b8817`, contract fixes `126d24b`, OTA AP-health/harness `4c639ef`;
`VERSION 1.0.0`, build_id `202612182019`, image stamp commit `2fbc667`; this manifest's own refresh
is committed one commit after the stamp, so images do not embed the manifest commit) merges
everything:** net-protect hardening + Hagezi DNS blocklist/saved-network trust
+ Mullvad/WireGuard VPN, net-contract status/timeout/import request-id fields, Protection/VPN/trust
PWA screens, AP Wi-Fi password set/clear with the physical admin gate, the autonomous signed OTA
updater with channel URL `tjbtiller/travel-cat`, and USB extroot + Tailscale: baked extroot
prerequisites (`block-mount`, `e2fsprogs`, `kmod-usb-storage`, `kmod-usb-storage-uas`, `kmod-fs-ext4`,
`kmod-tun`, `sfdisk`), `/etc/config/fstab` option (a), `tc-storage`/`storage.sh`, `storage.*`/`extras.*`
engine ops + tc-api validation, and the PWA Extra storage / Tailscale screens. The combined build
also includes the license/OTA fixes: `tc-ota health` now judges AP health from the real netifd
`network.wireless status` shape (radio `up` plus an enabled `config.mode == "ap"` interface; no
nonexistent interface `up`), and the bench harness compares pre-install/post-install facts, probes
portably and recognises an in-flight flash.

**Sanitized source:** public docs and code carry neutral strings (the PWA fallback name is
"Travel Cat", identity examples use placeholders). The gift units' real names come only from the
untracked `identities/unit-{A,B}.{conf,json}` files at build time and are not reproduced here; the
built unit-A/unit-B images bake those configured identities, while the PWA's fallback and the web
manifest labels stay generic. Sim proofs on this build: firstboot **237 pass**, tcstate **479 checks /
22 scenarios**, OTA **150 pass**, web **163/163**, e2e selftest **50/0**. Re-run with `tools/simulate-firstboot.sh all`
(≈40 s), `tools/simulate-tcstate.sh` (≈5 min), `tools/simulate-ota.sh` (≈4 min) and
`node tools/simulate-web.mjs` (≈60 s). Bench card: `FLASH-CHEAT.md`.

## 1. Artifacts (`images/`)

| File | Bytes | sha256 | What it is |
|---|---|---|---|
| `travelcat-25.12.6-unit-A-sysupgrade.bin` | 8978707 | `d703df0d10b22b3305ebbc3e852065223fcbba94b4019cf2e3c58cd6c6d444c3` | **Unit A** — configured per-unit identity in ROM (untracked `identities/unit-A`), open AP, OTA key + version stamp, extroot/Tailscale engine + PWA + OTA AP-health fix, re-arms after any reset |
| `travelcat-25.12.6-unit-B-sysupgrade.bin` | 8978707 | `26042ac88443826825af155b0fbfa9b9b0cfd3372187b111d019f8e79382cc05` | **Unit B** — configured per-unit identity in ROM (`identities/unit-B`), same |
| `travelcat-25.12.6-unit-generic-sysupgrade.bin` | 8978707 | `12cd3986d03c5ffd78612602fc16c55adf6698369e6eebb27834513d64a49292` | No identity (stock behaviour). Fallback only (still carries OTA key + version stamp + stock net config) |
| `travelcat-identity-A.tar.gz` | 281 | `334338b43adb54673299dd83312908cb16a9b60d37c778532311f3bd246e7aa4` | Identity for `sysupgrade -f` onto the generic image (no PSK, no root_password) |
| `travelcat-identity-B.tar.gz` | 278 | `3d1079003cc1da1fb558d9d7dfa65db64488aa7bd1cdcba2d52d67d3bb34208c` | same |
| `travelcat-25.12.6-unit-{A,B,generic}-sysupgrade.manifest` | 6032 | `8e45b85fc965ede4eaa3f3faf57f456d66561d9441c48306898ba1d361a6d266` | Full package list, 192 packages, identical for all three |
| `SHA256SUMS` | 851 | | machine-checkable copy of the above |

Baked OTA stamp and key (unit A; B identical, generic carries the same key + stamp but no identity):
`/etc/travelcat/version.json` = `{"product":"travel-cat","version":"1.0.0","build_id":202612182019,
"commit":"2fbc667","openwrt":"25.12.6","target":"ramips/mt76x8","profile":"cudy_tr1200-v1",
"date":"2026-12-18T20:19:31Z"}` (221 B); `/etc/travelcat/ota.pubkey` byte-identical to
`keys/ota.pubkey` (sha256 `777c144c35e119f95d23ad6e06c80dde848d94fb67fc80bc198291a568332eaa`,
fingerprint `80c43204c820806d`); `/etc/config/travelcat` `ota_url` =
`https://github.com/tjbtiller/travel-cat/releases/download` (matches `tc-ota` `DEFAULT_URL`).
`unit.json` is the root_password-stripped 152-byte identity; neither `root_password` nor `psk`
appears anywhere in the image's `/etc/travelcat` or `/etc/config/travelcat`.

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

Image layout (all three): kernel 2,124,003 bytes, squashfs 6,808,144 bytes at byte 2,124,003, padding to
0x890000, then the JSON metadata (`"version":"25.12.6"`, `"revision":"r33311-981c978eff"`,
`"board":"cudy_tr1200-v1"`). 8.56 MiB (8,978,707 B) of a 15.5 MiB firmware partition — about 6.9 MiB left for settings and packages.

## 2. Recipe

- OpenWrt 25.12.6, target `ramips/mt76x8`, profile **`cudy_tr1200-v1`**, kernel 6.12.112, `apk` package manager.
- Packages added over the default set:
  `travelmate https-dns-proxy jq curl uhttpd uhttpd-mod-ubus luci luci-app-travelmate luci-app-https-dns-proxy wireguard-tools kmod-wireguard block-mount e2fsprogs kmod-usb-storage kmod-usb-storage-uas kmod-fs-ext4 kmod-tun sfdisk`
  (extroot + Tailscale prerequisites; the target `ramips/mt76x8` index supplies `block-mount`; closure brings the manifest to 192 packages)
- Overlay staged by `tools/build-image.sh`: `files/`, plus `web/` as `/www/travelcat/`, `keys/ota.pubkey`
  as `/etc/travelcat/ota.pubkey`, and a build stamp `/etc/travelcat/version.json` (VERSION, UTC
  build_id, commit; `TC_BUILD_ID` overrides) for every image; per-unit also `identities/unit-<X>.conf`
  as `/etc/travelcat/unit.conf` and `unit.json` with `root_password` stripped (152 B), mode 0600.

Decisions against the brief, each read from the 25.12.6 package index or the official image, not assumed:

| Item | Decision | Why |
|---|---|---|
| `jq` | **added** | `tc-api` and the identity code need it; it was in no package list |
| `uhttpd`, `uhttpd-mod-ubus` | explicit | required by the PWA and by LuCI; were only transitive |
| `luci` | full (`luci-light` + `luci-mod-admin-full` + package manager) | DESIGN §5 Advanced: "everything else … remains available under LuCI for advanced users" |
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
  -rwxr-xr-x  root/root    1625  /etc/board.d/90-travelcat-identity
  -rwxr-xr-x  root/root    1447  /etc/hotplug.d/ieee80211/20-travelcat-identity
  -rwxr-xr-x  root/root     732  /etc/init.d/travelcat-identity
  lrwxrwxrwx  root/root      28  /etc/rc.d/S10travelcat-identity -> ../init.d/travelcat-identity
  -rwxr-xr-x  root/root     895  /etc/init.d/tc-ota
  lrwxrwxrwx  root/root      17  /etc/rc.d/S11tc-ota -> ../init.d/tc-ota
  lrwxrwxrwx  root/root      25  /etc/rc.d/S20https-dns-proxy -> ../init.d/https-dns-proxy
  lrwxrwxrwx  root/root      20  /etc/rc.d/S25travelmate -> ../init.d/travelmate
  lrwxrwxrwx  root/root      16  /etc/rc.d/S50uhttpd -> ../init.d/uhttpd
  -rw-r--r--  root/root      62  /etc/crontabs/root
  -rwxr-xr-x  root/root     592  /etc/hotplug.d/ntp/30-travelcat-ota
  -rwxr-xr-x  root/root     615  /etc/rc.button/mode
  -rw-r--r--  root/root    1317  /etc/config/travelcat
  -rw-r--r--  root/root     826  /etc/config/fstab
  -rwxr-xr-x  root/root    1282  /etc/uci-defaults/60-travelcat-identity
  -rwxr-xr-x  root/root    5189  /etc/uci-defaults/61-travelcat-net
  -rwxr-xr-x  root/root    1167  /etc/uci-defaults/70-travelcat-migrate
  -rwxr-xr-x  root/root    5547  /usr/bin/tc-blocklist
  -rwxr-xr-x  root/root   23431  /usr/bin/tc-ota
  -rwxr-xr-x  root/root   55516  /usr/bin/tc-state
  -rwxr-xr-x  root/root   16048  /usr/bin/tc-storage
  -rwxr-xr-x  root/root   28172  /usr/lib/travelcat/vpn.sh
  -rwxr-xr-x  root/root   17825  /usr/lib/travelcat/storage.sh
  -rw-r--r--  root/root     594  /lib/upgrade/keep.d/travelcat
  -rw-r--r--  root/root   81533  /etc/travelcat/blocklist-fallback.domains.gz
  -rw-r--r--  root/root     110  /etc/travelcat/ota.pubkey
  -rw-r--r--  root/root     221  /etc/travelcat/version.json
  -rw-------  root/root      74  /etc/travelcat/unit.conf
  -rw-------  root/root     152  /etc/travelcat/unit.json
  -rw-r--r--  root/root     182  /www/index.html
  -rwxr-xr-x  root/root     732  /etc/init.d/tc-state
  lrwxrwxrwx root/root       18  /etc/rc.d/S97tc-state -> ../init.d/tc-state
  -rwxr-xr-x  root/root    9866  /www/cgi-bin/tc-api
  lrwxrwxrwx root/root      12  /www/luci -> cgi-bin/luci
  -rw-r--r--  root/root   25308  /www/travelcat/index.html
  -rw-r--r--  root/root    1596  /www/travelcat/manifest.webmanifest
  -rw-r--r--  root/root    2106  /www/travelcat/sw.js
  -rw-r--r--  root/root   30263  /www/travelcat/css/app.css
  -rw-r--r--  root/root  154417  /www/travelcat/js/app.js
  -rw-r--r--  root/root   16650  /www/travelcat/icons/icon-512.png
  -rw-r--r--  root/root    6097  /www/travelcat/icons/icon-192.png
  -rw-r--r--  root/root    6057  /www/travelcat/icons/apple-touch-icon.png
  -rw-r--r--  root/root    1607  /www/travelcat/icons/icon.svg
  -rw-r--r--  root/root    5442  /www/travelcat/icons/maskable-192.png
  -rw-r--r--  root/root   14756  /www/travelcat/icons/maskable-512.png
  -rw-r--r--  root/root  116644  /www/travelcat/screenshots/home-phone.png
  -rw-r--r--  root/root   95777  /www/travelcat/screenshots/home-wide.png
  -rw-r--r--  root/root  150619  /www/travelcat/screenshots/walkthrough-phone.png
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

## 5. Proven headless — `tools/simulate-firstboot.sh all`: **237 pass, 0 fail**

The image's squashfs is extracted into a bubblewrap sandbox and its own MIPS binaries run under qemu-user:
`board_detect` → `config_generate`, the real `wifi-detect.uc` + `mac80211.uc` with a canned radio inventory,
the real `hotplug-call` chain, `uci_apply_defaults` lifted verbatim from the image's `/etc/init.d/boot`, and
`tc-api` as CGI. Every first boot starts from the pristine ROM rootfs — the exact state after a factory reset.

| Case | Result |
|---|---|
| unit-A first boot | 59/59 — configured Unit-A identity from untracked `identities/unit-A` applied (hostname + SSID as baked; not listed in public docs), LAN `192.168.77.1/24`, both APs `none` / no key option / enabled / `ieee80211w=0` / country `US`, travel.cat record, dropbear on lan, uhttpd http only, applier consumed, firewall offload/DNS-lock/VPN-zone/61-net hardened, dnsmasq cache 4096, DTIM 3, 70 schema stamp `1`, extroot tools/kmods/fstab baked + storage defaults (no stick → `configured:false,state:none`) |
| unit-B first boot | 59/59 — same with configured Unit-B identity |
| generic first boot | 50/50 — stays stock: board.json untouched, APs `OpenWrt`/`none`/**disabled**, `192.168.1.1/24`, no travel.cat, dropbear unbound, net hardening + 70 migrator consumed, extroot packages/fstab present |
| generic + identity-A tar (`sysupgrade -f`) | 59/59 — identity from the overlay, same result as unit-A |
| unit-A second boot (fresh tmpfs) | 6/6 — durable `walkthrough_done` in `/etc/config/travelcat`, one engine boot pass publishes `state.json`, `tc-api` reads it true, appliers consumed/nothing left to do |
| sysupgrade validator | 4/4 — the **official 25.12.6** `/usr/libexec/validate_firmware_image` (board `cudy,tr1200-v1`): `valid/forceable = true/true` for unit-A, unit-B, generic, and the official image as control. Hop 3 needs no force |
| http, image's own uhttpd | `/` 200 → `/travelcat/`, `/travelcat/` 200 (25,308 B, iOS meta present), `js/app.js` 200, icon 200, `cgi-bin/tc-api?op=state` 200 (complete state JSON whose `cat` is the baked Unit-A identity's cat name), `/luci/` 200. PWA in the image: manifest pins `start_url`/`scope` `/travelcat/` with generic "Travel Cat" labels, maskable 192/512 icons, 3 screenshots; `js/app.js` carries `visualViewport`, `tc-wt-pending`, `failed_id`/`request_id`/`vpn.import`/`network.trust.set`/`blocklist.update`, `wifi.password.set`/`clear`, `admin.request`, and the Extra storage/Tailscale screens (`storage.enable`/`disable`, `extras.install`/`connect`/`disconnect`/`remove`); `tc-state` carries `joining`/`dns_worker`/`dnsmasq restart`/trust-blocklist-VPN/OTA hooks/Wi-Fi password + physical admin gate + storage probe/worker ops; `tc-api` is the one-jq cached-state reader with storage defaults/validation |

Also proven by the same run:

- **Walkthrough persistence:** `POST ?op=walkthrough.done` → one file in the action spool →
  `tc-state drain` does `uci set travelcat.config.walkthrough_done=1` + commit (the CGI runs unprivileged)
  → lives in `/etc/config/travelcat`. A second sandbox session (new tmpfs) still reports
  `walkthrough_done:true`; no file under `/var/run` is involved. A factory reset starts from the ROM default
  `'0'`, which is the first-boot check `walkthrough_done=false`.
  *Deviation from the original design text:* the option is `travelcat.config.walkthrough_done`, not `travelcat.core.…` —
  the skeleton's section is `config` and the CGI already reads its other options from there.
- **Open Wi-Fi:** both APs ship `encryption=none`, no `key` option,
  `ieee80211w=0`; `tools/gen-identity.sh` no longer generates a PSK (`unit.json`/`unit.conf` carry
  none); the setup-card WIFI QR is `WIFI:T:nopass;S:<ssid>;;`. The simulator asserts `board.json`
  has `encryption=none` and no key, both APs are `none` with zero key options, and `ieee80211w=0`
  on both. CNA trade-off on a fresh open-SSID join (no uplink: dnsmasq has no upstream,
  `captive.apple.com` does not resolve, no portal response; expect an iOS "no internet" notice,
  not a CNA sign-in sheet) is documented in DESIGN §1 and needs the iPhone bench test (§7).
- **Root password** is in no image: `board.json` carries no `credentials` (asserted), by design — set by
  hand on the bench (`FLASH-CHEAT.md` §4). A factory reset blanks it again, as on stock OpenWrt.
- **Onboarding/uplink reliability (2026-12-18 build):** `network.join` is a direct single-station
  activation (pauses travelmate from procd triggers during the attempt, idempotent duplicates, 40 s
  timeout fallback, `joining` published 1 s tick); forget applies active station removal via `wifi
  reload`. `tc-state` runs a 2 s tick (1 s while joining), publishes before the separate `dns_worker`
  applies DoH/dnsmasq changes, and `tc-api` answers `GET state` with one jq over cached files (~0.15 s
  on unit A). Walkthrough persistence stays durable in uci (`walkthrough_done=1`) while the PWA keeps
  a `tc-wt-pending` localStorage marker and retries until the state confirms; the first-boot simulator's
  reboot case now runs one engine pass before reading `tc-api` because the API serves cached
  `state.json` only. `node tools/simulate-web.mjs`: **163/163** on the combined build (113 in that
  pass + 48 storage/Tailscale UI + 2 real-engine contract-state checks; onboarding bounce/lag, join retry,
  1.5 s foreground poll, Online ~2.5 s, Protection/blocklist trust, VPN import/failed_id/mullvad
  sheets, Wi-Fi password set/clear/link-drop pending, admin grant/Advanced/update gating,
  a11y/overflow/320x300).
- **Feature integration (merged extroot + OTA-health branches; carried into the combined build above):**
  net-protect (`tc-blocklist`, `/usr/lib/travelcat/vpn.sh`, `61-travelcat-net` hardening, Hagezi
  fallback 81,533 B, saved-network trust, Mullvad/WireGuard profiles + kill switch), net-contract
  status fields (`blocklist updated/busy/error`, VPN `failed_id`/404 error, `vpn.import`
  request_id/action), Protection/VPN/trust UI, AP Wi-Fi password set/clear + physical admin gate
  (`/etc/rc.button/mode`, `state.admin`), and autonomous signed OTA (`/usr/bin/tc-ota`,
  `/etc/init.d/tc-ota` at `S11tc-ota`, NTP hotplug, crontab line, `keys/ota.pubkey` fingerprint
  `80c43204c820806d`, schema-1 migrator, `ota_url` = `tjbtiller/travel-cat` releases).
  `simulate-ota.sh` **150 pass, 0 fail** on a local mock channel; the live GitHub channel must be
  public for devices (docs/OTA.md §6–8). Sanitized source means public code/docs hold no gift-unit
  names; the PWA fallback is "Travel Cat" and the web manifest labels are generic, while the
  built unit-A/unit-B images display their configured cat name from the untracked identity state.
  `tools/simulate-tcstate.sh` and `tools/simulate-ota.sh` read the baked identity from the image,
  so the same suites pass for any gitignored identity set.
- **USB extroot + Tailscale (merged `feat/extroot-engine` @ `126d24b`, UI `feat/extroot-ui` @ `81b8817`):**
  baked `block-mount`, `e2fsprogs`, `kmod-usb-storage`, `kmod-usb-storage-uas`, `kmod-fs-ext4`,
  `kmod-tun`, `sfdisk` (manifest 192 packages); `/sbin/block`, `/usr/sbin/{mke2fs,e2fsck,sfdisk}`,
  `lib/modules/6.12.112/{usb-storage,uas,ext4,tun}.ko` and `/etc/config/fstab` option (a)
  (`anon_mount 0`, `delay_root 5`, `travelcat-extroot` label fallback) verified in the squashfs;
  `tc-storage` + `storage.sh` probe/format/extras worker with locks/status; `tc-state` publishes
  `state.storage` (none/offer/formatting/reboot_required/active/missing/error, busy, free) and drains
  `storage.enable/disable`, `extras.install/connect/disconnect/remove`; `tc-api` defaults + POST
  validation (admin grant + `device ^sd[a-z]$` + required matching `size` + `confirm:'erase'` +
  extras whitelist); Tailscale firewall zone/interface/forwardings + WireGuard mutual exclusion and
  boot reconnect. Cross-layer fixes: same-tick `vpn.disconnect` before `extras.install`, PWA waits
  for async `extras.remove` before `vpn.connect`, install-vs-connect state settlement, Tailscale
  error-text mapping. Contract details and bench-pending items: `docs/EXTROOT-TAILSCALE.md` §8.
  `tools/simulate-tcstate.sh`: **479 checks / 22 scenarios, 0 fail** (`storage` 40, `storage_safety`
  13, `extras` 39); `node tools/simulate-web.mjs`: **163/163**; `tools/simulate-firstboot.sh all`:
  **237 pass**.
- **OTA handoff fix (`3c34405` + `e7cae02`, tree `e7cae02`):** a non-zero `sysupgrade -v` exit is
  not a refusal — procd takes a hand-off by stopping services (ubusd included, killing the call)
  and exec'ing `/sbin/upgraded` as pid 1. `tc-ota flash()` now asks the box after a non-zero
  exit (`handoff()`): pid 1 running `upgraded` = taken (keep image, marker and flag for stage2);
  procd still answering `ubus call system board` = refused (show failure at once); neither for
  `TC_OTA_HANDOFF_WAIT` (60 s) = nothing started (failure, no marker left holding the nightly
  pass). `simulate-ota.sh` adds the `handoff` scenario and the real-netifd AP-health cases (**150
  pass, 0 fail**); bench E2E harness self-test `tools/e2e/selftest-abort.sh` **50/0**. An image built
  before this needs a cable flash of this build before OTA can update itself (docs/OTA.md §6/§9).
- **OTA AP health + harness fix (`4c639ef`, merged via `2fbc667`, final build_id `202612182019`):** real
  hardware OTA booted the new build but post-boot health failed on `ok ap` because `network.wireless
  status` in netifd 25.12.6 has no `up` key on interfaces (only the radio is `up`). `tc-ota health`
  now checks a radio `up` plus an enabled `config.mode == "ap"` interface (not disabled, and interface
  `up` not false when present), handling the array (real) and keyed-object (older) radio shapes.
  `simulate-ota.sh` uses the real fixture with radio-down, disabled-AP and no-interface regression
  cases. E2E harness fixes: pre-install baseline facts compared after the flash, portable
  `reachable()` (`nc`, HTTP/curl fallback, not `/dev/tcp` alone), reboot confirmed via ssh/uptime,
  install recognises a flash already landed or under way, and the unreachable message's got/want order
  is fixed; `health.sh` and `reflash.sh` ported into `tools/e2e/`. Combined final build verified:
  `simulate-ota.sh` **150/0**, `tools/e2e/selftest-abort.sh` **50/0** against the final staged
  baseline (202612182019) / candidate (202612182020).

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
   bench-validated (FLASH-CHEAT 7).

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
   (not a CNA sheet) and confirm the `http://travel.cat` QR still opens Safari. Bench-test on the
   phone (DESIGN §1).
9. USB extroot + Tailscale on real hardware: the disposable-stick format/reboot path, `block extroot`
   label/UUID matching, `delay_root 5` stickless boot timing, active-disable sync to `rootfs_data`,
   sysupgrade first-boot extroot/stale USB apk DB, and Tailscale RSS/auth/fw4 behavior on 128 MB —
   checklist in `docs/EXTROOT-TAILSCALE.md` §7–§8.

## 8. The engine in this image, and what is still missing

`tc-state` ships in these images (DESIGN §2.3, §3): the internet state machine and `state.json`, the
white status LED, the five DNS profiles with the portal dance and the degraded fallback, net-protect
hardening with the Hagezi DNS blocklist/saved-network trust, the WireGuard/Mullvad VPN state machine
and kill switch, and the action spool behind every PWA button — dns.set, network.join / forget / scan,
network.trust.set, blocklist.update, vpn.import / mullvad.setup / connect / disconnect / forget,
portal.check, update.check / update.install, ota.check / ota.install / ota.auto, wifi.password.set /
wifi.password.clear, reboot, the walkthrough flag, rename, tier, night mode. `/etc/rc.button/mode`
turns the physical side slider into the 60 s `admin.token` grant (`state.admin`); `update.install`,
manual `ota.install` and Advanced tier require it. On first boot it retires the stock `https-dns-proxy` instances and
disables that service; `travelmate` is still set up by the first `network.join`. Proven headless by
`tools/simulate-tcstate.sh` (**479 checks, 22 scenarios, 0 fail**) on this very image (§7 and
`docs/EXTROOT-TAILSCALE.md` §8 list what only the bench can show). Storage/extras are in the same
engine loop (`storage.enable/disable`, `extras.install/connect/disconnect/remove`, read-only USB
probe, worker status/locks, Tailscale↔WireGuard exclusivity). The merged **UX pass / net-contract
PWA + Extra storage/Tailscale PWA** ships in this image: `Install app`
row + iOS A2HS over plain http, manifest `start_url`/`scope` `/travelcat/` with maskable icons +
screenshots, bottom-sheet password prompt with validation, Protection/VPN/trust screens with blocklist
updated/busy/error, VPN `failed_id`/404 error text and import request-id correlation, honest HTTPS
fallback for native Chrome install (§7/DESIGN §7). `node tools/simulate-web.mjs`: **163/163** (onboarding
reliability, Protection/VPN sheets, trust, Wi-Fi password set/clear/link-drop pending, admin
slider grant/Advanced/update gating, Extra storage offer/format/missing/active/stop/error sheets,
Tailscale install/connect/login-URL/remove/conflict flows, engine-state contract checks,
a11y/overflow/320x300 fits, CSP/no-JS-errors). The OTA
updater `/usr/bin/tc-ota` + `/etc/init.d/tc-ota` (`S11tc-ota`), `tc-blocklist`, `vpn.sh`, and the
  `61-travelcat-net` hardening uci-defaults all ship; `tools/simulate-ota.sh`: **150 pass, 0 fail**
(local mock channel; signed manifests, keep-config sysupgrade, healthy/rollback paths, API ops).

Still not in it: the speed chip, a PWA reset from the UI (the `reset.armed` scaffold was removed;
hardware reset still re-arms), the franchise seed list and home-mode, and a wired uplink (the stock
`wan` interface works, but the PWA reports OFFLINE because the engine only watches travelmate's
interface). Settings → Wi-Fi password sets/clears the AP's own WPA2 password on both radios
(link-drop-safe pending + rejoin hint), and `/etc/rc.button/mode` + `state.admin` implement the
physical side-switch grant that gates `update.install`, manual `ota.install`, and Advanced tier.
Bench-only for OTA: the live GitHub channel (`tjbtiller/travel-cat` must be public) and a real signed
release/rollback run (`docs/OTA.md` §7–8; `FLASH-CHEAT.md`).

## 9. Reproduce

```sh
tools/gen-identity.sh            # once; SSIDs/hostnames only (no PSK; gitignored)
tools/build-image.sh all         # ImageBuilder (downloaded + sha256-checked on first run), three images
tools/simulate-firstboot.sh all  # the proof in §5: 237 pass
tools/simulate-tcstate.sh        # the engine + extroot/Tailscale, on the image's own userland: 479 checks / 22 scenarios
tools/simulate-ota.sh            # updater on the image's own userland against a mock channel: 150 pass
tools/e2e/selftest-abort.sh      # OTA bench harness self-test (no hardware): 50 pass
node tools/simulate-web.mjs      # PWA onboarding/protection/VPN/admin/AP password/storage/Tailscale (headless Chrome + CDP): 163 checks
```
