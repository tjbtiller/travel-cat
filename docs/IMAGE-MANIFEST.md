# Travel Cat firmware — image manifest

Built 2026-12-14, no hardware. Everything listed here is gitignored and regenerates in about 75 s with
`tools/build-image.sh all` (network needed for the ImageBuilder's package index). Rebuilt 2026-12-14
after the engine landed on main; **rebuilt 2026-12-18 for the open-Wi-Fi default** (APs
`encryption=none`, no key, `ieee80211w=0`; no PSK generated or shipped; QR
`WIFI:T:nopass;S:<ssid>;;` — DESIGN §1), then through the same-day UX, iOS-overlay, onboarding/uplink
reliability, net-protect/net-contract, OTA and Wi-Fi-password/admin-gate passes. **Gift-final rebuild
2026-12-19 (`feat/open-wifi` @ `c491ba3`: the `feat/music-polish` merge + the public-identity generic build;
`0baab02` merge of `feat/ux-pass` @ `f50d819`; cherry-picked
tc-extras client `578071d` + store-URL/https/uci fix `6562c59` + mode fix `748f0b7`; on top of the
`3bd0c40` library/offline-scan/lock/Mullvad candidate and scrubbed identities `9962a6a`; `VERSION
1.0.0`, build_id `202612190453`, image stamp commit `c491ba3`) merges everything:** net-protect hardening + Hagezi DNS
blocklist/saved-network trust + Mullvad/WireGuard VPN, net-contract status/timeout/import request-id
fields, Protection/VPN/trust PWA screens, AP Wi-Fi password set/clear with the physical admin gate,
the autonomous signed OTA updater with channel URL `tjbtiller/travel-cat` (`tc-ota health` on real
netifd wireless shape), USB extroot + Tailscale (`block-mount`, `e2fsprogs`, `kmod-usb-storage`,
`kmod-usb-storage-uas`, `kmod-fs-ext4`, `kmod-tun`, `sfdisk`, `/etc/config/fstab` option (a),
`tc-storage`/`storage.sh` with atomic cmdline-checked locks + requeue, `storage.*`/`extras.*` ops,
PWA Extra storage/Tailscale screens), the Library MVP (baked SMB/WebDAV/DLNA services
`ksmbd-server` + `kmod-fs-ksmbd`, `wsdd2`, `lighttpd` + `lighttpd-mod-auth` + `lighttpd-mod-authn_file` + `lighttpd-mod-webdav_min`, `minidlna` +
`libffmpeg-mini`; `tc-media`/`media.sh`, `library.*` state+ops, `/srv/media` + `travelcat-media`
fstab, PWA Library tab), the offline on-demand Wi-Fi scan model (no periodic picker scans), the
mt7615e 5 GHz VHT20 cap, the **stale-shell/UX fix** (build-stamped asset URLs/SW cache, synchronous
`pushState` navigation, per-saved-network trust chips, right=on LED switch with single-tap guard),
the **extras channel client** (`tc-extras`, `extras.*` ops, init/hotplug/cron, baked
`travelcat.extras.url` `https://store.tyler-browning.com/travelcat/extras`, https pinned,
manifest no-cache, version-named immutable payloads; live-channel unit check in BUILD-PLAN), and
the identity scrub (unit-A owner gift identity; unit-B generic public identity; no `root_password`
field in either identity). The gift-weekend final build 2026-12-19
(`feat/open-wifi` @ `6f42c56`: the root posture `429736f0` (SSH is key-only, root has no password,
the boot checks stop firing early) and the generic extras runtime hooks `772a85d`, plus the **RSA
owner key** `6f42c56` (dropbear verifies RSA only) and the **install-row honesty fix** `b73dbaf`);
`VERSION 1.0.0`, build_id `202612191204`, image stamp commit `6f42c56`. **Previous build: 2026-12-19
`feat/open-wifi` @ `369fcae`, build_id `202612191923`, image stamp commit `369fcae`** — adds the
shared-TLS pair design (`d302e24`, keyless public builds, kept per-unit identity, owner-push flow),
side-switch robustness (`63cbbbe`), signed update installs needing no admin grant (`0729596`), the
publicly trusted cert origin for install surfaces (`010c633`), generic-identity OTA publish
(`1983575`, `38cffb2`), and the **extra page hook + Software update row on every tier** (`369fcae`,
`web` 304 pass / 0 fail); this manifest refresh is committed after the build stamp, so images do not
embed it. It replaced final rebuild `202612190956` (`772a85d`). **Unit B was rebuilt 2026-12-19
21:44Z** on the same `369fcae` tree with build_id `202612191923`: its ROM now carries the unit-B
real gift identity and its identity tar was regenerated — both are **local-only, never public**
(cable flash from this box only; never a GitHub release asset, OTA channel, extras origin or any
public URL). The public channel carries the generic image only.

**Current build: 2026-12-21 `feat/open-wifi` @ `a4c0534`, build_id `202612220515`, image stamp
commit `a4c0534`** (release `v202612220515`, generic image only; its sha256 as built is
`8c1b8d145cd1dc1a604a76b493d524846da073740697dd42bba7858ea6faea10`, 11,272,467 B). Brings the
hand-over onto the public line: at a new home the first-run guide shows again and the saved uplink is
forgotten (`walkthrough.restart` — "Set up again" in Settings, behind the side-slider grant), a
WPA3-only home Wi-Fi joins, and on a new network the sign-in page opens by itself: the OS probe paths
are answered by a page under the one CGI prefix `/cgi-bin`. (Release `v202612212208`, published and
withdrawn from stable on 2026-12-21, put a second prefix on uhttpd's command line instead, and no CGI
ran on a real cat; `v202612211747`, published the same day, preceded it.) With it: a missing job flag
means no job is running, so a restart and "Set up again" work in the first half hour after power-on;
and there is no LuCI row and no `/luci/` (the dispatcher's source was served there). Proofs on
`a4c0534`, on these images, every suite on its first attempt: firstboot **894/0** (uhttpd started
through the image's own init script), tcstate **930/0** (34 scenarios), OTA **308/0**, web **392/0**,
e2e selftest **58/0**. The unit images and identity tars are **local-only, never public**; this
manifest refresh is committed after the build stamp, so images do not embed it.

**Previous build: 2026-12-20 `feat/open-wifi` @ `5252f0d`, build_id `202612210036`, image stamp
commit `5252f0d`** (release `v202612210036`, generic image only). Brings the recipient-experience
audit onto the public line: the cat's clock runs on US Mountain time (`70-travelcat-migrate` schema 3,
so the quiet hour and every cron line fall at a real local hour — docs/OTA.md §3.1), a wired `wan`
uplink with a default route is judged by `tc-state`, the Library's files reach the app on its https
address through a TLS listener on lighttpd (`lighttpd-mod-mbedtls` joins `PACKAGES`: 224 packages now;
all three images are 11,272,467 B, the generic included, with its metadata at `0xac0000` — 65,536 B more
than build `202612202009` gave the generic; the boundary is recomputed from the artifact for every build, §1), the
Library's hidden files are refused on both listeners, the identity carries a support contact and
every dead end names a person, and the PWA carries the audit's copy and next-step fixes (DESIGN §5).
Proofs on `5252f0d`, on these images: firstboot GREEN, tcstate **824/824** (one LED timing miss in
the full run under load; the scenario is green alone), OTA **257/257**, web **377/0**, e2e selftest
**58/0** (bench as staged for baseline `202612202009` / candidate `202612202010`). The unit images
and identity tars are **local-only, never public**; this manifest refresh is committed after the build
stamp, so images do not embed it.

**Build before that: 2026-12-20 `feat/open-wifi` @ `4afcb8e`, build_id `202612202009`, image stamp
commit `4afcb8e`** (release `v202612202009`, generic image only). Adds the overlay guard that
refuses a build whose owner key list has no `ssh-rsa` line (`fea11a5`), and a `tc-extras` that lists
a bundle with `tar -tvzf` and refuses any member that is not a regular file or directory before it
extracts anything (`45a9c0d`). Every bundle the extras store serves was listed before this build:
regular files and directories only, so the guard refuses none of them. Proofs on `4afcb8e`: firstboot
GREEN, tcstate **781/781**, OTA **242/242**, web **330/0**, e2e selftest **58/0** (restaged:
baseline `202612202009` / candidate `202612202010`, `BASE_COMMIT` `4afcb8e`, baseline A sha
`875609f0beb5c749…`, candidate A size 11,272,467). The unit images and identity tars are
**local-only, never public**; this manifest refresh is committed after the build stamp, so images do
not embed it.

**Earlier build: 2026-12-20 `feat/open-wifi` @ `7d50061`, build_id `202612200106`, image stamp
commit `7d50061`** — the first public OTA release (`v202612200106`, generic image only). Adds the
slider's shipped BTN_0 handler and the bench probe that fails a build when a board button has no
handler (`d1d8b8d`, `91299de`, `80ebc3a`), the extras-channel offers on Home with one-tap
Install/Update (`1f619e2`, test fix `cca4d6a`), the user's own Live TV sources kept across an
update (`7d50061`: `/etc/travelcat/tv-providers.json` in `keep.d`), and ungated signed
installs/OTA fixes (`b9df174`, `3c73ebb`: the publish default is the public generic image, the
real-identity images are local-only). Sims on `7d50061`: firstboot GREEN, tcstate **781/781**, OTA
**242/242**, web **330/0**. Both unit images and their identity tars are **local-only, never
public**; this manifest refresh is committed after the build stamp, so images do not embed it.

**Sanitized source:** public docs and code carry neutral strings (the PWA fallback name is
"Travel Cat", identity examples use placeholders). The gift units' real names come only from the
untracked `identities/unit-{A,B}.{conf,json}` files at build time and are not reproduced here; the
built unit-A/unit-B images bake those configured gift identities (both local-only, never published),
while the PWA's fallback and the web manifest labels stay generic. Sim
proofs on this build: web **304 pass, 0 fail** (`369fcae`); firstboot **407 pass, 0 fail**, tcstate
**776 checks / 29 scenarios**, web **276/276** and OTA **165 pass, 0 fail** (`keep_identity` included)
were last run on build `202612191204` (`6f42c56`); the e2e selftest was not re-run for this build (last
**50/0** on build `202612190956`: restaged baseline `202612190956` / candidate `202612190957`,
`BASE_COMMIT` `772a85d`, baseline A sha `62cf06cd02c33581…`, candidate A sha `f450510a92a75ef0…`, size
11,206,931). Re-run with
`tools/simulate-firstboot.sh all` (≈2 min), `tools/simulate-tcstate.sh`
(≈13 min), `tools/simulate-ota.sh` (≈4 min) and `node tools/simulate-web.mjs` (≈60 s). Bench card:
`FLASH-CHEAT.md`.

## 1. Artifacts (`images/`)

| File | Bytes | sha256 | What it is |
|---|---|---|---|
| `travelcat-25.12.6-unit-A-sysupgrade.bin` | 11272467 | `a2074e637490a75e4f51407f4b76b255aafb5912ae1171bc326c0802f3e706f3` | **Unit A** — owner gift identity in ROM (untracked `identities/unit-A`), open AP, OTA key + version stamp, key-only root posture (RSA owner SSH key, no password), extroot/Tailscale + Library + music + offline-scan/VHT20 + ux fix + extras client + extras runtime hooks + storage resume/yank self-heal + OTA AP-health fix + `keep_identity` + PWA install-row honesty + shared TLS + extra page hook + Software update row on every tier + extras offers + BTN_0 slider handler + recipient-experience fixes (Mountain clock, wired uplink, TLS media listener, hidden files refused, support contact), re-arms after any reset; **local-only, never public** — cable flash only |
| `travelcat-25.12.6-unit-B-sysupgrade.bin` | 11272467 | `5d6d1f09eeec3c4ef6d2fc1007e97d8c4284da7f0ce809900923aaf6b800f352` | **Unit B** — owner gift identity in ROM (untracked `identities/unit-B`), open AP, OTA key + version stamp, key-only root posture (RSA owner SSH key, no password), same feature set as Unit A; **local-only, never public** — cable flash only |
| `travelcat-25.12.6-unit-generic-sysupgrade.bin` | 11272467 | `8c1b8d145cd1dc1a604a76b493d524846da073740697dd42bba7858ea6faea10` | **Channel image** (`v202612220515` release asset) — generic public identity in ROM (`Travel Cat` / `Unit A express` / `unit-a` as `unit.conf` + `identity-override.conf`); a kept or flashed `unit.conf` wins over it, so a cat adopting it by OTA keeps its name; OTA key + version stamp |
| `travelcat-identity-A.tar.gz` | 281 | `334338b43adb54673299dd83312908cb16a9b60d37c778532311f3bd246e7aa4` | Identity for `sysupgrade -f` onto the generic image (no PSK, no root_password) |
| `travelcat-identity-B.tar.gz` | 278 | `3d1079003cc1da1fb558d9d7dfa65db64488aa7bd1cdcba2d52d67d3bb34208c` | same (owner gift identity for unit B) — **local-only, never public** |
| `travelcat-25.12.6-unit-{A,B,generic}-sysupgrade.manifest` | 6899 | `bc661b2463b50651692accc4b10257d206e3cdccf1eae20835e7f0afc93ecf02` | Full package list, 224 packages, identical for all three |
| `SHA256SUMS` | 851 | `a414ee46df1529c99a05ee87e8fad8c1d3f387cc3d20eeb4b7226c78fe4c7c40` | machine-checkable copy of the above (all 8 entries `OK` under `sha256sum -c`) |

Baked OTA stamp and key (unit A; B/generic carry the same build_id/commit but no shared identity):
`/etc/travelcat/version.json` = `{"product":"travel-cat","version":"1.0.0","build_id":202612220515,
"commit":"a4c0534","openwrt":"25.12.6","target":"ramips/mt76x8","profile":"cudy_tr1200-v1",
"date":"2026-12-22T05:15:05Z"}` (220 B; B stamp date `05:15:38Z`, generic `05:16:09Z`);
`/etc/travelcat/ota.pubkey` byte-identical to
`keys/ota.pubkey` (sha256 `777c144c35e119f95d23ad6e06c80dde848d94fb67fc80bc198291a568332eaa`,
fingerprint `80c43204c820806d`); `/etc/config/travelcat` `ota_url` =
`https://github.com/tjbtiller/travel-cat/releases/download` (matches `tc-ota` `DEFAULT_URL`).
`unit.json` is the identity with no `root_password` field (legacy field stripped defensively); neither `root_password` nor `psk`
appears anywhere in the image's `/etc/travelcat` or `/etc/config/travelcat`. `/etc/travelcat/owner-ssh.pubkey`
(670 B; first line `ssh-rsa`, the owner's RSA-3072 key — then an `ssh-ed25519` line this dropbear cannot
verify) is the owner's SSH key list — the only way in as root (§4, root posture).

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

Image layout (all three): kernel 2,124,003 bytes, squashfs at byte 2,124,003 — **9,102,216** (A),
**9,102,224** (B), **9,102,076** (generic) bytes, each read from its own superblock's `bytes_used` —
then `0xff` padding up to a boundary, and the JSON metadata (275 B: `"version":"25.12.6"`,
`"revision":"r33311-981c978eff"`, `"board":"cudy_tr1200-v1"`).

**The boundary is a rule, not a number, and it moves with each build's sizes.** The metadata starts
(`de ad c0 de`) at the first 64 KiB boundary at or above the end of the rootfs — so each image pads to
the next such boundary, and the images of one build can land on different ones. Recompute it per
build from the artifact, never copy it from a previous one: the size is boundary + 275. This build:
A ends at 11,226,219, B at 11,226,227, the generic at 11,226,079 — all past `0xab0000`, all padded
to **`0xac0000`** (11,272,192) → 11,272,467 B each (sha256 in the table above; the offset read with
`dd skip=11272192 bs=1`). 10.75 MiB of a 15.5 MiB firmware partition — about
4.8 MiB left for settings and packages.

## 2. Recipe

- OpenWrt 25.12.6, target `ramips/mt76x8`, profile **`cudy_tr1200-v1`**, kernel 6.12.112, `apk` package manager.
- Packages added over the default set. This is `PACKAGES` in `tools/build-image.sh`, verbatim — the line to
  compare it with is `sed -n 's/^PACKAGES="\(.*\)"$/\1/p' tools/build-image.sh`; never re-type it by hand:
  `travelmate https-dns-proxy jq curl uhttpd uhttpd-mod-ubus luci luci-app-travelmate luci-app-https-dns-proxy wireguard-tools kmod-wireguard block-mount e2fsprogs kmod-usb-storage kmod-usb-storage-uas kmod-fs-ext4 kmod-tun sfdisk ksmbd-server kmod-fs-ksmbd wsdd2 lighttpd lighttpd-mod-auth lighttpd-mod-authn_file lighttpd-mod-mbedtls lighttpd-mod-webdav_min minidlna libffmpeg-mini-any`
  (extroot + Tailscale prerequisites plus Library MVP SMB/WebDAV/DLNA services, and `lighttpd-mod-mbedtls` for
  the Library's TLS listener; the target `ramips/mt76x8` index supplies `block-mount`; the closure brings the
  manifest to 224 packages — the line count of any `images/*.manifest`)
- Overlay staged by `tools/build-image.sh`: `files/`, plus `web/` as `/www/travelcat/`, `keys/ota.pubkey`
  as `/etc/travelcat/ota.pubkey`, and a build stamp `/etc/travelcat/version.json` (VERSION, UTC
  build_id, commit; `TC_BUILD_ID` overrides) for every image; per-unit also `identities/unit-<X>.conf`
  as `/etc/travelcat/unit.conf` and `unit.json` (no `root_password` field), mode 0600. The root posture
  ships as `/etc/uci-defaults/63-travelcat-root` + `/etc/travelcat/owner-ssh.pubkey` (§4).

Decisions against the brief, each read from the 25.12.6 package index or the official image, not assumed:

| Item | Decision | Why |
|---|---|---|
| `jq` | **added** | `tc-api` and the identity code need it; it was in no package list |
| `uhttpd`, `uhttpd-mod-ubus` | explicit | required by the PWA; were only transitive |
| `luci` | full (`luci-light` + `luci-mod-admin-full` + package manager) — **inert** | shipped, but nothing runs it: no `uhttpd-mod-ucode`/`-lua`, and the `lua_prefix` in `uhttpd.main` names a file the image lacks (`/cgi-bin/luci` is 403). The PWA has no LuCI row and `/luci/` is absent |
| `dnsmasq-full` | **not needed** | travelmate depends on `ca-bundle curl iwinfo jshn jsonfilter libc rpcd rpcd-mod-rpcsys`; https-dns-proxy on `ca-bundle jsonfilter libc libcares libcurl4 libev resolveip` |
| `coreutils-nohup` | not needed | nothing in the index depends on it |
| `mod-alias` | does not exist in OpenWrt | no `/www/luci` symlink is shipped: 25.12's LuCI creates none, and the overlay's own was dropped — it only served the dispatcher's source as a file |
| `kmod-ledtrig-timer` | does not exist | the `timer` trigger is built into the kernel (`CONFIG_LEDS_TRIGGER_TIMER=y`) |
| `adblock-fast` | left out | not in DESIGN; AdGuard DoH is the ad-blocker (BUILD-PLAN's draft list had it) |
| `kmod-usb-net*` | left out | USB tethering is roadmap v1.1 (DESIGN §8) |
| `wpad` | default `wpad-basic-mbedtls` | APs are open (`none`); personal WPA2 uplinks need no EAP |
| `wsdd`, `uhttpd-https` | absent (`wsdd2` baked for Library SMB discovery) | PWA is http by design; Library uses the OpenWrt `wsdd2` package |
| `curl` | explicit | the probe and speed chip are our own callers, not only travelmate's |

## 3. Overlay in the image

`unsquashfs -ll -o 2124003 <image>`, unit A (unit B is identical apart from the two identity files; the
generic image has none):

```
  -rwxr-xr-x  root/root    1951  /etc/board.d/90-travelcat-identity
  -rw-r--r--  root/root     954  /etc/config/fstab
  -rw-r--r--  root/root    2044  /etc/config/travelcat
  -rw-r--r--  root/root      98  /etc/crontabs/root
  -rwxr-xr-x  root/root    1495  /etc/hotplug.d/ieee80211/20-travelcat-identity
  -rwxr-xr-x  root/root     592  /etc/hotplug.d/ntp/30-travelcat-ota
  -rwxr-xr-x  root/root     953  /etc/hotplug.d/ntp/35-travelcat-extras
  -rwxr-xr-x  root/root     681  /etc/init.d/tc-extras
  lrwxrwxrwx root/root       19  /etc/rc.d/S12tc-extras -> ../init.d/tc-extras
  -rwxr-xr-x  root/root     420  /etc/init.d/tc-media
  -rwxr-xr-x  root/root     895  /etc/init.d/tc-ota
  lrwxrwxrwx root/root       17  /etc/rc.d/S11tc-ota -> ../init.d/tc-ota
  -rwxr-xr-x  root/root     732  /etc/init.d/tc-state
  lrwxrwxrwx root/root       18  /etc/rc.d/S97tc-state -> ../init.d/tc-state
  -rwxr-xr-x  root/root     732  /etc/init.d/travelcat-identity
  lrwxrwxrwx root/root       28  /etc/rc.d/S10travelcat-identity -> ../init.d/travelcat-identity
  -rwxr-xr-x  root/root     615  /etc/rc.button/mode
  -rw-r--r--  root/root   81533  /etc/travelcat/blocklist-fallback.domains.gz
  -rw-r--r--  root/root     110  /etc/travelcat/ota.pubkey
  -rw-r--r--  root/root     670  /etc/travelcat/owner-ssh.pubkey
  -rw-------  root/root      74  /etc/travelcat/unit.conf
  -rw-------  root/root     152  /etc/travelcat/unit.json
  -rw-r--r--  root/root     221  /etc/travelcat/version.json
  -rwxr-xr-x  root/root    1622  /etc/uci-defaults/60-travelcat-identity
  -rwxr-xr-x  root/root    5794  /etc/uci-defaults/61-travelcat-net
  -rwxr-xr-x  root/root     468  /etc/uci-defaults/62-travelcat-library
  -rwxr-xr-x  root/root    2450  /etc/uci-defaults/63-travelcat-root
  -rwxr-xr-x  root/root    2584  /etc/uci-defaults/65-travelcat-portal
  -rwxr-xr-x  root/root    1885  /etc/uci-defaults/70-travelcat-migrate
  -rw-r--r--  root/root    1660  /lib/upgrade/keep.d/travelcat
  -rwxr-xr-x  root/root    5547  /usr/bin/tc-blocklist
  -rwxr-xr-x  root/root    21294  /usr/bin/tc-extras
  -rwxr-xr-x  root/root   33034  /usr/bin/tc-media
  -rwxr-xr-x  root/root   23431  /usr/bin/tc-ota
  -rwxr-xr-x  root/root   75083  /usr/bin/tc-state
  -rwxr-xr-x  root/root   17434  /usr/bin/tc-storage
  -rwxr-xr-x  root/root    3420  /usr/lib/travelcat/extras-hook.sh
  -rwxr-xr-x  root/root   15273  /usr/lib/travelcat/media.sh
  -rwxr-xr-x  root/root   23804  /usr/lib/travelcat/storage.sh
  -rwxr-xr-x  root/root   28182  /usr/lib/travelcat/vpn.sh
  -rw-r--r--  root/root     402  /usr/lib/travelcat/portal.html
  -rwxr-xr-x  root/root   23968  /www/cgi-bin/tc-api
  -rw-r--r--  root/root     182  /www/index.html
  lrwxrwxrwx root/root       25  /www/generate_204 -> /var/run/travelcat/portal   (likewise gen_204, hotspot-detect.html, connecttest.txt, ncsi.txt, success.txt, canonical.html: the OS probes' paths, each a link to the tmpfs directory tc-state fills while the signpost pins are up — §6.10)
  lrwxrwxrwx root/root       25  /etc/rc.d/S20https-dns-proxy -> ../init.d/https-dns-proxy
  lrwxrwxrwx root/root       20  /etc/rc.d/S25travelmate -> ../init.d/travelmate
  lrwxrwxrwx root/root       16  /etc/rc.d/S50uhttpd -> ../init.d/uhttpd
  -rw-r--r--  root/root   42057  /www/travelcat/css/app.css
  -rw-r--r--  root/root  232752  /www/travelcat/js/app.js
  -rw-r--r--  root/root   25566  /www/travelcat/icons/qr-shared.svg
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

Baked package init scripts for the Library live in `/etc/init.d/{ksmbd,lighttpd,minidlna,wsdd2}`
(package-created; their `/etc/rc.d` boot links are removed on first boot by
`62-travelcat-library`, and `tc-media` owns starting/stopping them only when `/srv/media` is
mounted). `/srv/media` is created empty by `stage_overlay`. `/etc/init.d/tc-extras` is enabled at
S12 for the extras channel's status/cron; `/usr/bin/tc-extras` fetches only https (pinned curl
protocol/redirect) and verifies the signed manifest before any action. `/usr/lib/travelcat/extras-hook.sh`
is the runtime hook surface an installed extras bundle gets (§8). Unit B's identity files are
81 B (`unit.conf`) / 155 B (`unit.json`, generic `Unit B express` / Travel Cat / `unit-b`); neither
carries `root_password`.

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
The identity files carry no PSK and no `root_password`: `unit.conf` is unit/cat/SSID/hostname only and `unit.json` adds the
accent (both 0600).

Generic (channel) image: the generic public identity is baked (`unit.conf` + `identity-override.conf`), so the unit
boots as `Travel Cat` / `Unit A express` / `unit-a` (open AP, `192.168.77.1`). A real `unit.conf` (kept over an
OTA, or armed at flash with `sysupgrade -n -f`) always wins over it (keep_identity).

**Reset boundary (bench 2026-12-19):** a real identity survives OTA and sysupgrade-keep only. A true factory reset
(`firstboot`/`jffs2reset`) wipes the overlay — keep.d applies to sysupgrade, not to a reset — so a unit that adopted
the public-identity image over OTA comes back **generic** (`Unit A express`). "The real identity survives a factory
reset" holds only while the ROM carries it. `simulate-ota.sh keep_identity` proves the keep path (it lays the kept
files back by hand and never wipes `/etc/travelcat`), not a reset (docs/OTA.md §4).

**Root posture (`429736f0`, in every image):** the AP is open, so root access is by the owner's SSH
key only and no root password exists. `/etc/uci-defaults/63-travelcat-root` runs on every first boot
(fresh overlay, factory reset) and again after a keep-settings upgrade or OTA — `/etc/shadow`,
`/etc/config/dropbear` and `/etc/dropbear/authorized_keys` are kept files, so a blank password and a
password-enabled dropbear can arrive with the backup. It sets `PasswordAuth off` and
`RootPasswordAuth off` on every dropbear section, turns a **blank** root password into the lock token
`*travelcat-key-only` (blank is the one dangerous state: with password auth on, dropbear logs in an
empty password, and the console asks for none), leaves a root password the owner set by hand
alone (it opens the console, never SSH), and makes `/etc/dropbear/authorized_keys` exactly
`/etc/travelcat/owner-ssh.pubkey` (0600; not a merge — a kept or hand-added key that is not the
image's goes, so the next image rotates the keys). `board.json` carries no `credentials` (asserted).
The same commit stops the boot checks firing early (`tc-extras`/`tc-media` NTP-hotplug and boot
paths no longer act before the network/time they need is up).

## 5. Proven headless — `tools/simulate-firstboot.sh all`: **568 pass, 0 fail**

The image's squashfs is extracted into a bubblewrap sandbox and its own MIPS binaries run under qemu-user:
`board_detect` → `config_generate`, the real `wifi-detect.uc` + `mac80211.uc` with a canned radio inventory,
the real `hotplug-call` chain, `uci_apply_defaults` lifted verbatim from the image's `/etc/init.d/boot`, and
`tc-api` as CGI. Every first boot starts from the pristine ROM rootfs — the exact state after a factory reset.

| Case | Result |
|---|---|
| unit-A first boot | 74/74 — owner gift identity from untracked `identities/unit-A` applied (hostname + SSID as baked; not listed in public docs), LAN `192.168.77.1/24`, both APs `none` / no key option / enabled / `ieee80211w=0` / country `US`, travel.cat record, dropbear on lan, uhttpd http only, applier consumed, firewall offload/DNS-lock/VPN-zone/61-net hardened, dnsmasq cache 4096, DTIM 3, 70 schema stamp `2`, extroot tools/kmods/fstab + storage defaults, library media fstab `travelcat-media → /srv/media`, services baked with boot links removed, clean stickless `/srv/media`, tc-extras init S12 + `travelcat.extras.url` baked, keep list library.auth + extras-state + `storage-state.json` + `unit.conf` + `unit.json`; root posture: no credentials baked, `63-travelcat-root` + owner key list ship, `63-travelcat-root` consumed, blank root password became the lock token, dropbear offers no password auth, root ssh is the image's owner key list exactly (0600), and an RSA key is among them |
| unit-B first boot | 74/74 — same with owner gift identity from untracked `identities/unit-B` (hostname + SSID as baked; not listed in public docs) |
| generic (channel) first boot | 76/76 — public identity from ROM: hostname `unit-a`, both APs `Unit A express` open, `192.168.77.1/24`, travel.cat record, `identity-override.conf` agrees with the ROM `unit.conf` |
| generic + identity-A tar (`sysupgrade -f`) | 74/74 — the tar's `unit.conf` wins: boots the real unit-A identity |
| generic with its identity files removed | 65/65 — stays stock: board.json untouched, APs `OpenWrt`/`none`/**disabled**, `192.168.1.1/24`, no travel.cat, dropbear unbound, net hardening + 70 migrator consumed; the root posture still applies (63 consumed, lock token, key-only, RSA key in the list) |

| unit-A second boot (fresh tmpfs) | 7/7 — durable `walkthrough_done` in `/etc/config/travelcat`, one engine boot pass publishes `state.json`, `tc-api` reads it true, appliers consumed/nothing left to do, root stays locked (token in `/etc/shadow`, not tmpfs) |
| sysupgrade validator | 4/4 — the **official 25.12.6** `/usr/libexec/validate_firmware_image` (board `cudy,tr1200-v1`): `valid/forceable = true/true` for unit-A, unit-B, generic, and the official image as control. Hop 3 needs no force |
| ownerlogin, image's own dropbear | 15/15 — each image's own dropbear runs key-only (`-s -g`) and its own dbclient logs in per baked key type: every line of `owner-ssh.pubkey` is a public key; `ssh-rsa` logs in (`Pubkey auth succeeded for 'root' with ssh-rsa key`); a key not in the owner list is refused; at least one baked type is verified. The `ssh-ed25519` line is reported inert (`Unknown key type 'ed25519'`), not failed |
| http, the image's own uhttpd — started by the image's own init script on the command its `/etc/config/uhttpd` builds, with ubusd and rpcd up and only the `-p`/`-s` operands rewritten (asserted argument by argument; §6.10) | `/` 200 → `/travelcat/`, `/travelcat/` 200 (30,178 B, iOS meta present; shell assets stamped `?v=202612191204`, SW cache `travelcat-shell-v4-202612191204`), `js/app.js` 200, icon 200, `cgi-bin/tc-api?op=state` 200 and the state JSON — executed, never the script's source —, `cgi-bin/luci` executed — LuCI's dispatcher answers its login form (403, HTML) —, the seven OS-probe paths 302 → 200 only while the signpost pins are up and 404 once the cat is online, `/luci/` 404 (no link is shipped); and once more from a kept config carrying release 202612212208's eight `list cgi_prefix` lines, whose first boot turns them into the one option so that `/cgi-bin` executes. PWA in the image: manifest pins `start_url`/`scope` `/travelcat/` with generic "Travel Cat" labels, maskable 192/512 icons, 3 screenshots; `js/app.js` carries `visualViewport`, `tc-wt-pending`, `failed_id`/`request_id`/`vpn.import`/`network.trust.set`/`blocklist.update`, `wifi.password.set`/`clear`, `admin.request`, Extra storage/Tailscale screens (`storage.enable`/`disable`, `extras.install`/`connect`/`disconnect`/`remove`), Library screens (`library.*` ops, Shared QR), and stale-shell/navigation/trust-chip/LED fixes; `tc-state` carries `joining`/`dns_worker`/`dnsmasq restart`/trust-blocklist-VPN/OTA hooks/Wi-Fi password + physical admin gate + storage probe/worker ops + library/media ops + `extras_channel`; `tc-api` is the one-jq cached-state reader with storage/library defaults/validation and `extras_channel` |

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
- **Root posture** (§4): no root password is in any image and none is needed — `board.json` carries no
  `credentials` (asserted), `/etc/uci-defaults/63-travelcat-root` turns the blank field into a lock token,
  switches dropbear to key-only (`PasswordAuth off`, `RootPasswordAuth off`) and installs the image's
  owner key list as root's only `authorized_keys`. A factory reset re-applies all of it from ROM
  (`FLASH-CHEAT.md` §4).
- **The owner can actually get in (`6f42c56`):** this image's dropbear (2025.89) verifies RSA only, so the
  owner list's first line is the owner's RSA key (RSA-3072). Every boot case asserts an RSA key is in
  `authorized_keys` (+1 per case), and `ownerlogin` (part of `all`) runs each image's own dropbear
  key-only and logs into it with each key type the list bakes, through the image's own dbclient:
  `ssh-rsa` succeeds, a key that is not in the list is refused by auth, and the ed25519 line is said to
  be inert — 5/5 per image, 15/15. Through `202612190956` the list was ed25519-only: nothing this
  dropbear can verify (`FLASH-CHEAT.md` §4).
- **Onboarding/uplink reliability (2026-12-18 build):** `network.join` is a direct single-station
  activation (pauses travelmate from procd triggers during the attempt, idempotent duplicates, 40 s
  timeout fallback, `joining` published 1 s tick); forget applies active station removal via `wifi
  reload`. `tc-state` runs a 2 s tick (1 s while joining), publishes before the separate `dns_worker`
  applies DoH/dnsmasq changes, and `tc-api` answers `GET state` with one jq over cached files (~0.15 s
  on unit A). Walkthrough persistence stays durable in uci (`walkthrough_done=1`) while the PWA keeps
  a `tc-wt-pending` localStorage marker and retries until the state confirms; the first-boot simulator's
  reboot case now runs one engine pass before reading `tc-api` because the API serves cached
  `state.json` only. `node tools/simulate-web.mjs`: **276/276** on the gift-weekend final build (previous 247 +
  29 install-row checks — real Chrome on a secure origin and on a plain-http non-localhost origin: iPhone gets Add to Home Screen, Android over http the Create-shortcut path, no one-tap install before `beforeinstallprompt`; before that 227 +
  11 stale-shell asset-stamp/cache, pushState nav, saved-network trust-chip and LED-switch checks; onboarding bounce/lag, join retry,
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
  `simulate-ota.sh` **165 pass, 0 fail** on a local mock channel; the live GitHub channel must be
  public for devices (docs/OTA.md §6–8). Sanitized source means public code/docs hold no gift-unit
  names; the PWA fallback is "Travel Cat" and the web manifest labels are generic, while the
  built unit-A/unit-B images display their configured cat name from the untracked identity state.
  `tools/simulate-tcstate.sh` and `tools/simulate-ota.sh` read the baked identity from the image,
  so the same suites pass for any gitignored identity set.
- **USB extroot + Tailscale (merged `feat/extroot-engine` @ `126d24b`, UI `feat/extroot-ui` @ `81b8817`):**
  baked `block-mount`, `e2fsprogs`, `kmod-usb-storage`, `kmod-usb-storage-uas`, `kmod-fs-ext4`,
  `kmod-tun`, `sfdisk` (manifest 224 packages with Library); `/sbin/block`, `/usr/sbin/{mke2fs,e2fsck,sfdisk}`,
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
  `tools/simulate-tcstate.sh`: **776 checks / 29 scenarios, 0 fail** (`storage` 45, `storage_safety` 13, `extras` 39, `extras_channel` 73, `extras_hooks` 48, `library` 92, `storage_race` 12, `storage_lock` 28, `storage_resume` 13,
  `storage_yank` 21); `node tools/simulate-web.mjs`: **276/276**; `tools/simulate-firstboot.sh all`:
  **407 pass**.
- **OTA handoff fix (`3c34405` + `e7cae02`, tree `e7cae02`):** a non-zero `sysupgrade -v` exit is
  not a refusal — procd takes a hand-off by stopping services (ubusd included, killing the call)
  and exec'ing `/sbin/upgraded` as pid 1. `tc-ota flash()` now asks the box after a non-zero
  exit (`handoff()`): pid 1 running `upgraded` = taken (keep image, marker and flag for stage2);
  procd still answering `ubus call system board` = refused (show failure at once); neither for
  `TC_OTA_HANDOFF_WAIT` (60 s) = nothing started (failure, no marker left holding the nightly
  pass). `simulate-ota.sh` adds the `handoff` scenario and the real-netifd AP-health cases (**150
  pass, 0 fail**); bench E2E harness self-test `tools/e2e/selftest-abort.sh` **50/0**. An image built
  before this needs a cable flash of this build before OTA can update itself (docs/OTA.md §6/§9).
- **OTA AP health + harness fix (`4c639ef`, merged via `2fbc667`, build_id `202612182019`, carried into final `202612190038`):** real
  hardware OTA booted the new build but post-boot health failed on `ok ap` because `network.wireless
  status` in netifd 25.12.6 has no `up` key on interfaces (only the radio is `up`). `tc-ota health`
  now checks a radio `up` plus an enabled `config.mode == "ap"` interface (not disabled, and interface
  `up` not false when present), handling the array (real) and keyed-object (older) radio shapes.
  `simulate-ota.sh` uses the real fixture with radio-down, disabled-AP and no-interface regression
  cases. E2E harness fixes: pre-install baseline facts compared after the flash, portable
  `reachable()` (`nc`, HTTP/curl fallback, not `/dev/tcp` alone), reboot confirmed via ssh/uptime,
  install recognises a flash already landed or under way, and the unreachable message's got/want order
  is fixed; `health.sh` and `reflash.sh` ported into `tools/e2e/`. Combined final build verified:
  `simulate-ota.sh` **151/0** (cron 4, lock 5, check 26, install 21, handoff 21, gates 14, postboot 24,
  health 10, keep 13, api 13); earlier OTA-health-stage `tools/e2e/selftest-abort.sh` was **50/0**
  against baseline 202612182019 / candidate 202612182020, and was restaged against baseline
  202612182232 / candidate 202612182233 below.
- **Gift-candidate integration (`feat/open-wifi` @ `3bd0c40`, build_id `202612182232`, rolled into final `202612190038`):**
  - `fix/offline-scan` (`f333e35`, merged `ef3d828`): on-demand picker scan model — `tc-state`
    drops the periodic OFFLINE scan (and enter-state scan) entirely; only an explicit `network.scan`
    request runs `scan_now`, with `SCAN_CACHE` (60 s default, `TC_SCAN_CACHE` in tests) reusing
    fresh results; `scan_at=0` at engine start so the first request scans. Sim covers request-only
    scan, cache reuse and no scan on state transitions. Also caps mt7615e 5 GHz radios to `VHT20`
    in `61-travelcat-net` (only radars/paths whose driver is `mt7615e`, channels ≥32; fixes the
    VHT80 data-plane stall documented in `FLASH-CHEAT.md`).
  - `feat/library-mvp` (`3a0edd5c`, merged `3bd0c40`): baked `ksmbd-server`, `kmod-fs-ksmbd`,
    `wsdd2`, `lighttpd`, `lighttpd-mod-auth`, `lighttpd-mod-authn_file`, `lighttpd-mod-mbedtls`, `lighttpd-mod-webdav_min`, `minidlna`, `libffmpeg-mini` (224-package
    manifest); `media.sh`/`tc-media` (format/eject/sync/upload commit/index/playlists), Library
    state + `library.*` ops in `tc-state`/`tc-api`, `/etc/config/fstab` `travelcat-media → /srv/media`,
    `62-travelcat-library` removing package boot links (tc-media owns services), schema 2 migrator
    (keeps `/etc/travelcat/library.auth`), crontab rescan, PWA Library tab (photos/music/videos/
    files/Shared QR). Firstboot asserts services/fstab/clean `/srv/media`; tcstate `library` 81/81;
    web 247/247 on the final build.
  - Also carried: `fix/mullvad-curl` (`8dc84f1`; `--data-urlencode "account@..."`) and the
    storage lock lifecycle fix (`256fef9`/`e955e81`: atomic pid-visible lock under flock guard,
    `/proc/<pid>/cmdline` liveness, same-pass/lock-held `storage.enable` requeue, EXIT-only traps
    with signal ignored through format; `vpn` 36 + `vpn_timeout` 14 = 50/50).
  - E2E harness selftest restaged against this baseline (`STATE.env`: `BASE=202612182232`,
    `CAND=202612182233`, `BASE_COMMIT=3bd0c40`; baseline A sha `afa693941be4e888…`, candidate A sha
    `2c6f748da523a7ce…`, size 11,206,931): `tools/e2e/selftest-abort.sh` **50 pass / 0 fail**,
    covering the offline-scan `reachable()` bounded `/dev/tcp` fallback, reflash `-n` message handling,
    dead-man cron, nightly crond PATH, and install recognising a flash already landed. (Restage
    against baseline `202612190038` remains pending.)
- **Gift-final build 2026-12-19 (`feat/open-wifi` @ `748f0b7`, build_id `202612190038`):**
  - `feat/ux-pass` (`f50d819`, merge `0baab02`): build-stamped shell asset URLs (`?v=202612190038`)
    and SW cache `travelcat-shell-v4-202612190038`, synchronous `pushState` routing, per-saved-network
    Home/Strict trust chips, right=on/left=off LED switch with single-tap pending guard; web **238/238**.
  - tc-extras client (`578071d` + `6562c59`): `/usr/bin/tc-extras`, init S12 + NTP hotplug + nightly
    cron, `extras.*` state/ops/API, `travelcat.extras.url = https://store.tyler-browning.com/travelcat/extras`,
    https-pinned curl/no-cache manifest fetch, version-named immutable payloads
    (`<name>-<version>.tar.gz`), publisher `rsync --ignore-existing` for payloads; tcstate
    `extras_channel` **63/63**; live-channel unit check in `docs/BUILD-PLAN.md` and private runbook.
  - identities (`9962a6a`): unit-A owner gift identity without `root_password`; unit-B generic
    `Unit B express` / Travel Cat / `unit-b`; both images verified zero `root_password`/zero `psk`;
    `travelcat-identity-B.tar.gz` 288 B sha `ab8fcb10…` (superseded for unit-B by the 2026-12-19
    21:44Z gift rebuild: 278 B sha `3d107900…`, local-only — never public). OTA keep list carries `/etc/travelcat/extras-state.json`
  and library.auth; `simulate-ota.sh` **151/0** (cron 4, keep 13).
- **Gift-final rebuild 2026-12-19 (`feat/open-wifi` ` @ `c491ba3`, build_id `202612190453`):** the
  `feat/music-polish` merge on top of the storage/identity follow-ups — all of it in the images above:
  - identity (`b56d27a`, `0e8c37a`): `build-image.sh --public-identity` bakes the generic public
    identity (`Travel Cat` / `Unit A|B express` / `unit-a|b`, accent preserved) plus a plain
    `identity-override.conf`. `c491ba3`: the generic (channel) image bakes it always —
    owner-approved — with no flag; the unit-A/unit-B builds keep their real identities. The identity hooks prefer a kept `unit.conf`, so a public-identity
    build adopting an OTA keeps the cat's name (**`keep_identity`**). OTA keep list now carries
    `/etc/travelcat/storage-state.json`, `unit.conf` and `unit.json` (`77b89c05…`, 1,660 B in ROM);
    the first-boot sim asserts the keep list in every boot case.
  - storage (`1383787`, `276b231`, `741bed3`): yanked-USB-extroot detection with idle-gated
    self-heal (**yank self-heal**, `state.storage.degraded`, PWA blocked), `storage-state.json`
    resume of the desired flags after a pivot (**storage resume**), internal-flash disable path,
    probe errors and eject order; tcstate `storage_resume` 13 + `storage_yank` 21 + `storage` 45.
  - library/music (`67a4dc9`, `300b5d9`, `741bed3`): playlist list/load ops in `tc-media`/`tc-api`,
    PWA album play/queue actions, playlist picker and persisted mini-player (**music**, 6 web
    checks), WebDAV truth check; tcstate `library` 90.
  - tc-extras client carried unchanged (`extras_channel` 63). Setup cards render as SVG + print-ready
    PDF (`112dd54`).
  - Proofs on this build: `simulate-firstboot.sh all` **356 pass / 0 fail** (unit A boots
    the baked owner gift identity (hostname + SSID as baked; not listed here), unit B `Unit B express` / `unit-b`, generic (channel) boots the public identity `Travel Cat` / `Unit A express` / `unit-a`,
    public-identity stage boots `Unit A express` / `unit-a`), `simulate-tcstate.sh` **716 / 28    scenarios**, `simulate-web.mjs` **247/247**, `simulate-ota.sh` **160/0** (keep-identity scenarios included), e2e selftest **50/0**.
- **Final rebuild 2026-12-19 (`feat/open-wifi` @ `772a85d`, build_id `202612190956`):** the gift-final
  tree plus the two commits that landed after it — in the images above:
  - root posture + boot order (`429736f0`): SSH is key-only and root has no password. New
    `/etc/uci-defaults/63-travelcat-root` (2,314 B) + `/etc/travelcat/owner-ssh.pubkey` (101 B) in ROM;
    dropbear `PasswordAuth`/`RootPasswordAuth` off, blank root password → lock token, `authorized_keys`
    = the image's owner key list exactly (§4). The extras/media boot checks stop firing early (NTP
    hotplug and boot paths no longer act before the network/time they need is up). Firstboot asserts
    six posture checks in every boot case (the five keep-list checks stay green); OTA `keep` grows to
    19 (a kept `/etc/shadow`, dropbear config or `authorized_keys` from an older image is corrected
    on the next boot).
  - extras runtime hooks (`772a85d`): `/usr/lib/travelcat/extras-hook.sh` (3,420 B), sourced by
    `tc-api` and `tc-state`, is what an installed extras bundle may hook into, all of it by name and
    none of it by what the bundle is: `POST ?op=<name>.<op>` queued for the engine and handed to the
    bundle's `<id>_engine_action`, `extras/<name>/cgi/<script>[/path]` dispatch (the script is exec'd
    and writes the whole response), `engine.sh` sourced at every engine start and on every
    install/remove/restore, and the optional `admin-ops` list that keeps a bundle's ops behind the
    60 s side-switch grant (docs/OTA.md §5.1). The firmware's own ops always win.
  - Proofs on this build: `simulate-firstboot.sh all` **387 pass / 0 fail**,
    `simulate-tcstate.sh` **776 / 29 scenarios** (`extras_hooks` 48, `extras_channel` 73, `library` 92),
    `simulate-web.mjs` **247/247**, `simulate-ota.sh` **165/0** (cron 4, lock 5, check 26, install 21,
    handoff 21, gates 14, postboot 24, health 10, keep 19, keep_identity 8, api 13). The e2e selftest
    was not re-run for this build.
- **Gift-weekend final build 2026-12-19 (`feat/open-wifi` @ `6f42c56`, build_id `202612191204`):** the
  final rebuild above plus the two commits that landed after it — in the images at the top:
  - RSA owner key (`6f42c56`): this image's dropbear (2025.89, OpenWrt 25.12.6) verifies RSA only, so
    the ed25519-only owner list through `202612190956` left every flashed cat without root SSH.
    `/etc/travelcat/owner-ssh.pubkey` (670 B) now starts with the owner's RSA key; the ed25519 line
    stays and is inert here, and `63-travelcat-root` (2,450 B) says so. Firstboot asserts an RSA line
    in `authorized_keys` in every boot case (+1 each) and its new `ownerlogin` scenario (part of
    `all`) logs into each image's own dropbear per baked key type (§5, 15/15).
  - install-row honesty (`b73dbaf`): Chrome cannot install an app over plain LAN http, so the row
    label, subtitle, coach sheet and walkthrough finish follow the platform — iPhone gets the
    full-screen Add to Home Screen app, Android over http the Create-shortcut path and is told it
    opens in Chrome, and one-tap "Install app" copy appears only once `beforeinstallprompt` has
    really fired; no manifest change. Web section P drives real Chrome on a secure origin and on a
    plain-http non-localhost origin (+29 → **276/276**). DESIGN §7 records the verified limits and
    the HTTPS options that were not built (owner decision).
  - Read from the squashfs of all three images: `owner-ssh.pubkey` byte-identical to `files/` (first
    line `ssh-rsa`); `/usr/bin/tc-extras` present and byte-identical to `files/`; `travelcat.extras.url`
    `https://store.tyler-browning.com/travelcat/extras` in `/etc/config/travelcat` and as tc-extras'
    baked `DEFAULT_URL`, curl pinned to https for protocol and redirects; `/usr/lib/lighttpd/mod_auth.so`
    + `mod_authn_file.so` (+ `mod_webdav_min.so`); shell assets `?v=202612191204` and SW cache
    `travelcat-shell-v4-202612191204`, no `__BUILD_ID__` left anywhere; no `root_password` and no
    `psk` under `/etc/travelcat` or `/etc/config/travelcat`; each gift unit's cat name is in exactly
    that unit's two identity files (unit A in the unit-A image, unit B in the unit-B image, rebuilt
    local-only) and in no file of the generic image (nor in the tracked source or the staged generic
    overlay).
  - Proofs on this build: `simulate-firstboot.sh all` **407 pass / 0 fail**, `simulate-tcstate.sh`
    **776 / 29 scenarios** (same per-scenario counts as the rebuild above; one full run missed a
    single 1-second poll in `extras_channel` — 775/1 — and a clean re-run was green, the scenario
    alone 73/0), `simulate-web.mjs` **276/276**, `simulate-ota.sh` **165/0** (cron 4, lock 5,
    check 26, install 21, handoff 21, gates 14, postboot 24, health 10, keep 19, keep_identity 8,
    api 13). The e2e selftest was not re-run for this build.
- **Public OTA release 2026-12-20 (`feat/open-wifi` @ `7d50061`, build_id `202612200106`, release
  `v202612200106`):** the slider's handler is filed as BTN_0 with docs and a bench probe, and
  `tools/slider-binding.py` fails when a board button has no shipped handler (`d1d8b8d`, `91299de`,
  `80ebc3a`); "Update now" is the nightly pass on demand. Home offers extras-channel extras with
  one-tap Install/Update (`1f619e2`; its web check waits for the POST, `cca4d6a`). `/etc/travelcat/
  tv-providers.json` is in `keep.d`, so Live TV sources a user added survive an update (`7d50061`).
  Signed installs need no admin grant and the publish default is the public generic image —
  real-identity images are local-only (`3c73ebb`, `b9df174`). Proofs on this build: firstboot
  GREEN, `simulate-tcstate.sh` **781/781**, `simulate-ota.sh` **242/242**, `simulate-web.mjs`
  **330/0**. The e2e selftest was not re-run for this build.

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
   bench-validated (FLASH-CHEAT 7). (2026-12-22: that restart, and every other, is gone — the
   resolver is never restarted after its boot start; DESIGN §3, §7.13.)
10. **uhttpd runs CGI under ONE prefix — and a simulator that starts it with a command line of its own proves
    nothing about the one the image builds (release 202612212208 → fixed):** the hand-over feature's
    uci-defaults rebuilt `cgi_prefix` as a *list* of eight paths (the OS captive-portal probes).
    `/etc/init.d/uhttpd` reads the option with `config_get` and hands procd one `uhttpd -x <value>`, so
    the list became ONE argument, `-x "/cgi-bin /generate_204 …"`: no URL began with it, and the router
    served the *source* of `tc-api` and of LuCI's script under `/cgi-bin`. Five suites were green on
    that image because the first-boot suite's http stage started uhttpd with a command line of its own
    (still `-x /cgi-bin`, and no `-u`), and judged `tc-api` by its status code — a 200 of source text
    passed. Now: `65-travelcat-portal` keeps the record the one option `/cgi-bin` on every image and
    turns a kept list back into it (sysupgrade keeps `/etc/config`, so the list rode the first unit's
    own rollback); the probes are answered by one static page at their paths — each a symlink to
    `/var/run/travelcat/portal`, a tmpfs directory `tc-state` fills while the DNS pins are up, so the
    paths are 404 the moment the cat is online or setup is done; and the http stage starts uhttpd with
    the command the image's own init script builds from the root's own config, with ubusd and rpcd up,
    only the `-p`/`-s` operands rewritten (asserted argument by argument), and requires execution: the
    state JSON, LuCI's own page.

## 7. Bench-only — not provable without the hardware

1. Real radio inventory: the simulation feeds `wifi config` a canned one (paths, bands); the bench confirms
   `wifi status` shows both radios up.
2. procd/netifd bring-up, dropbear and uhttpd started by their init scripts (the run starts uhttpd by hand).
3. Hop 1 (stock web UI) and hop 2 (forced sysupgrade) themselves; LED colours and timing during flash.
4. iPhone join by QR, iOS captive-portal behaviour, and the mode slider's **electrical** half: that
   GPIO38 really moves when it is flipped. Every build up to `202612191923` filed the slider's handler
   as `/etc/rc.button/mode` — a name the kernel never reports (the image's button driver names a
   button by its code's entry in its own table, `BTN_0`, and procd execs `/etc/rc.button/%BUTTON%`),
   so the slider was inert on them: three flips on a real unit, no grant. The handler is
   `/etc/rc.button/BTN_0` from here on; `tools/slider-binding.py` proves the kernel → procd → handler
   half from the built image and `tools/simulate-tcstate.sh admin` dispatches through it. Bench probe
   over SSH (`FLASH-CHEAT.md` §5): `grep -i gpio /proc/interrupts` before and after a flip, then
   `logread | grep travelcat-admin`.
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
10. Library MVP on real hardware: disposable media-stick format/reboot and `/srv/media` automount,
    ksmbd/SMB + wsdd2 discovery, lighttpd WebDAV/Range uploads (including iOS Files), minidlna
    discovery/playback, SMB/WebDAV family-password rotation, missing-stick service stop/restore, and
    the `tc-media` rescan/limits behavior (design `docs/EXTRAS-STORAGE-MUSIC.md`).
11. mt7615e 5 GHz `VHT20` data-plane confirmation + on-demand Wi-Fi scan behavior on unit A's real
    radios/iPhone (no periodic deauth; first picker tap scans; cache freshness), per `FLASH-CHEAT.md`.
12. Extras channel live check from the unit: fetch `manifest.json` + `manifest.json.sig` over https
    from `https://store.tyler-browning.com/travelcat/extras/`, verify with `usign -V -p
    /etc/travelcat/ota.pubkey`, then `tc-extras check` → `outcome:"ok"`, `problem:null`
     (`docs/BUILD-PLAN.md` Phase 2). Host origin port `8797` (8799 was taken) is bench-debug only.
13. **The resolver's first minutes after a boot, on a real unit** (DESIGN §3): the simulator runs the
    image's own dnsmasq and https-dns-proxy under qemu (`tools/simulate-tcstate.sh resolver settle
    settle_ota`), but the device's own speed, memory and procd are only the device's. Measure, don't
    guess: `tools/dev/resolver-timeline.sh` (read-only, not in the image, started by nothing) is
    copied to the cat and run there as root from `/tmp` right after a boot —
    `sh /tmp/resolver-timeline.sh 600` — and prints one line a second (the resolver's pid@start, who
    listens on 53/5300/5301/5302/5353, whether the cat's own names and a public name answer,
    MemAvailable, the resolver's RSS) plus the ubus and logread events that name each reload or
    restart. What it must show: resolver restarts 0; own names answered from the first seconds and at
    every probe, with no uplink too and in both families (by hand as well: `nslookup -type=AAAA
    travel.cat 127.0.0.1` prints `Non-authoritative answer:` and no error line); public names from the
    first moment the uplink is up; and, by hand, a name on the
    blocklist answering `0.0.0.0` from `127.0.0.1` while a plain name answers normally — the image's
    small `nslookup` prints each address as `Address: <ip>` (and no address line for a miss). Also watch the
    first load of the 365k-line list (the blocker's start time and RSS) on the 580 MHz core.

## 8. The engine in this image, and what is still missing

`tc-state` ships in these images (DESIGN §2.3, §3): the internet state machine and `state.json`, the
white status LED, the five DNS profiles with the portal dance and the degraded fallback, net-protect
hardening with the Hagezi DNS blocklist/saved-network trust, the WireGuard/Mullvad VPN state machine
and kill switch, and the action spool behind every PWA button — dns.set, network.join / forget / scan
(on demand only; no periodic picker scan), network.trust.set, blocklist.update, vpn.import /
mullvad.setup / connect / disconnect / forget, portal.check, update.check / update.install, ota.check /
ota.install / ota.auto, wifi.password.set / wifi.password.clear, storage.enable / disable,
extras.install / connect / disconnect / remove, extras.check (channel), library.enable / disable /
password / dlna / scan / upload / mkdir / rename / move / delete / playlist.save / playlist.delete / playlist.list / playlist.load,
reboot, the walkthrough
flag, rename, tier, night mode. `/etc/rc.button/mode` (so filed by these builds; the kernel reports
the slider as `BTN_0`, so it never ran — §7.4)
turns the physical side slider into the 60 s `admin.token` grant (`state.admin`); `update.install`,
manual `ota.install` and Advanced tier require it. On first boot it retires the stock `https-dns-proxy` instances and
disables that service; `travelmate` is still set up by the first `network.join`. Proven headless by
`tools/simulate-tcstate.sh` (**776 checks, 29 scenarios, 0 fail**) on this very image (§7,
`docs/EXTROOT-TAILSCALE.md` §8 and `docs/EXTRAS-STORAGE-MUSIC.md` list what only the bench can show).
Storage/extras are in the same engine loop (`storage.enable/disable`, `extras.install/connect/
disconnect/remove`, read-only USB probe, worker status/locks, Tailscale↔WireGuard exclusivity, atomic
cmdline-checked lock lifecycle with requeue). The Library MVP is in the same engine loop:
`tc-media`/`media.sh`, `library.*` state+ops, `travelcat-media → /srv/media`, baked SMB/WebDAV/DLNA
services started only through `tc-media`, schema 2 migrator. The private extras channel client
`tc-extras` (+ `extras.*`, init S12/hotplug/cron) verifies the signed manifest against
`/etc/travelcat/ota.pubkey`, pins https (loopback http only for the bench), sends no-cache for
manifest/sig, requires version-named immutable payloads, and keeps only `/etc/travelcat/extras-state.json`
across firmware updates; address `travelcat.extras.url` defaults to
`https://store.tyler-browning.com/travelcat/extras` and can be flipped via uci. Installed extras bundles hook the firmware only through
`/usr/lib/travelcat/extras-hook.sh` (sourced by `tc-api` and `tc-state`: `<name>.<op>` POST ops,
`extras/<name>/cgi/<script>` dispatch, `engine.sh`, the `admin-ops` grant list; tcstate
`extras_hooks` 48). The merged **UX pass /
net-contract PWA + Extra storage/Tailscale + Library PWA** ships in this image: `Install app`
row + iOS A2HS over plain http, manifest `start_url`/`scope` `/travelcat/` with maskable icons +
screenshots, bottom-sheet password prompt with validation, Protection/VPN/trust screens with blocklist
updated/busy/error, VPN `failed_id`/404 error text and import request-id correlation, honest HTTPS
fallback for native Chrome install (§7/DESIGN §7), an install row that follows the platform (`b73dbaf`:
iPhone gets Add to Home Screen over plain http; Android over http is sent to Create shortcut and told
it opens in Chrome), build-stamped shell URLs/SW cache (`?v=202612191204`,
`travelcat-shell-v4-202612191204`), `pushState` sync navigation, saved-network trust chips, USB
extroot yank self-heal + storage resume, the music tab (album/queue play, playlist picker,
mini-player) and `keep_identity`, and the
right=on LED switch. `node tools/simulate-web.mjs`: **276/276** (onboarding
reliability, Protection/VPN sheets, trust, Wi-Fi password set/clear/link-drop pending, admin
slider grant/Advanced/update gating, Extra storage offer/format/missing/active/stop/error sheets,
Tailscale install/connect/login-URL/remove/conflict flows, engine-state contract checks, Library
tab photos/music/videos/files/Shared QR + upload/rename/move/delete/playlist sheets, stale-shell
cache-bust/nav/chip/LED regressions, install-row platform honesty in real Chrome on secure and
plain-http origins, a11y/overflow/320x300 fits, CSP/no-JS-errors). The OTA
updater `/usr/bin/tc-ota` + `/etc/init.d/tc-ota` (`S11tc-ota`), `tc-blocklist`, `vpn.sh`, and the
  `61-travelcat-net` hardening uci-defaults all ship; `tools/simulate-ota.sh`: **165 pass, 0 fail**
(local mock channel; signed manifests, keep-config sysupgrade, healthy/rollback paths, API ops).

Still not in it: the speed chip, a PWA reset from the UI (the `reset.armed` scaffold was removed;
hardware reset still re-arms), the franchise seed list and home-mode, and a wired uplink (the stock
`wan` interface works, but the PWA reports OFFLINE because the engine only watches travelmate's
interface). Settings → Wi-Fi password sets/clears the AP's own WPA2 password on both radios
(link-drop-safe pending + rejoin hint), and `/etc/rc.button/mode` + `state.admin` implement the
physical side-switch grant that gates `update.install`, manual `ota.install`, and Advanced tier.
Bench-only for OTA: the live GitHub channel (`tjbtiller/travel-cat` must be public) and a real signed
release/rollback run (`docs/OTA.md` §7–8; `FLASH-CHEAT.md`).

Changed in the **source** since build `202612210036`, and so in none of the images above yet:
`tc-media`'s WebDAV liveness probe states `Depth: 0` (`webdav_answers`). lighttpd 1.4.85 answers a
`PROPFIND` without a `Depth` header with 403 on any folder and with 207 given one, so a serving WebDAV
was marked down at every sync and the app showed `webdav: false` (seen on a real cat on this build, and
reproduced against the image's own lighttpd). The first-boot media flow now asks the image's real lighttpd
with `tc-media`'s own probe function; a probe without the header fails that check. This paragraph goes
when the next build is recorded here.

## 9. Reproduce

```sh
tools/gen-identity.sh            # once; SSIDs/hostnames only (no PSK; gitignored)
tools/build-image.sh all         # ImageBuilder (downloaded + sha256-checked on first run), three images
tools/simulate-firstboot.sh all  # the proof in §5: 568 pass
tools/simulate-tcstate.sh        # the engine + extroot/Tailscale/Library/extras channel + extras hooks, on the image's own userland: 824 checks
tools/simulate-ota.sh            # updater on the image's own userland against a mock channel: 257 pass
tools/e2e/selftest-abort.sh      # OTA bench harness self-test (no hardware): 58 pass (baseline 202612202009 / candidate 202612202010; needs a clean worktree, TC_E2E_WORKTREE)
node tools/simulate-web.mjs      # PWA onboarding/protection/VPN/admin/AP password/storage/Tailscale/Library/music/ux fixes + install-row platform honesty + extras offers + recipient-experience fixes (headless Chrome + CDP): 377 checks
```
