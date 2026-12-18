# USB modes — what the one port can and can't do

The TR1200 has **one USB 2.0 port** (480 Mbit PHY, ~300 Mbit real bus), with VBUS on
GPIO4 exposed to userspace as `usb`. Everything below is about that port: which
OpenWrt 25.12.6 packages are actually needed, what throughput is realistic on a
580 MHz single-core MIPS, and whether it belongs in the gift.

Verified 2026-12-14 against the real 25.12.6 indexes (`mipsel_24kc` + the `mt76x8`
target's kmods for kernel `6.12.112`), not against wiki prose — see
[How package names were verified](#how-package-names-were-verified).

## Hardware facts that bound every answer

| Fact | Value | Source |
|---|---|---|
| USB | 1× USB 2.0 (480 Mbit), host mode | [Techdata TR1200 v1](https://openwrt.org/toh/hwdata/cudy/cudy_tr1200_v1) |
| VBUS control | GPIO4, `gpio-export,name = "usb"`, **default output 1 (ON at boot)** | [DTS](https://github.com/openwrt/openwrt/blob/main/target/linux/ramips/dts/mt7628an_cudy_tr1200-v1.dts) |
| Wired ports | 2× 100 Mbit (no GbE, no 2.5G) | Techdata |
| Firmware partition | `0x50000` + `0xf80000` = **15.5 MB** (16 MB flash total) | DTS `partition@50000` |
| Current image | **7.2 MB** sysupgrade → ~8 MB free for baked packages | `images/travelcat-25.12.6-*-sysupgrade.bin` |
| Already in image | `kmod-usb-core`, `kmod-usb2`, `kmod-usb-ehci`, `kmod-usb-ohci`, `kmod-usb-ledtrig-usbport` | `build/out-generic/*.manifest` |
| Not in image | `usbutils`, every `kmod-usb-net-*`, `kmod-usb-storage` | same |

## No hardware NAT, on any mode

MT7628 has no PPE/QDMA engine; the kernel says so directly —
`MT7628_CAPS = (MTK_SHARED_INT | MTK_SOC_MT7628)` (`drivers/net/ethernet/mediatek/mtk_eth_soc.h`,
Linux 6.12), i.e. **no `MTK_PPE`, no `MTK_QDMA`**. Hardware flow offload is an
MT7621/MT7622+/MT798x feature. MT7628 gets **software flow offload** (nf_flowtable via
firewall4, `option flow_offloading '1'`) and nothing more.

That single fact decides the whole document: every USB mode below is CPU-limited,
not bus-limited.

Measured floor on this SoC (no USB involved, 100 Mbit phys, 8-stream flent:
[jeff's comparative benchmark](https://forum.openwrt.org/t/comparative-throughput-testing-including-nat-sqm-wireguard-and-openvpn/44724),
row `ramips / 580 / 1 core / MT7628N`):

| | 8 down | 8 up | RRUL (both ways) | with SQM |
|---|---|---|---|---|
| MT7628N, no flow offload | **94** | **94** | **157** | 81 / 78 / 75 |

Read that as: the core already forwards at wire rate for two 100 Mbit ports. There is
CPU left over for a USB NIC, but not a lot.

## The modes

Legend for the last three columns: **gift** = ship in the Dec 25 image as reserved by
the current "Simple" posture; **owner variant** = a second image the owner can build;
**tier** = when.

| # | Mode | Packages (exact, verified for 25.12.6) | Realistic throughput | Gift | Owner variant | Tier |
|---|---|---|---|---|---|---|
| 1 | **USB Ethernet** — wired uplink for a home extender | `kmod-usb-net-rtl8152` (RTL8152/8153; pulls `r8152-firmware`) **and/or** `kmod-usb-net-asix-ax88179` (AX88179) or `kmod-usb-net-asix` (AX8817x). ~80 KB for both families. | Built-in wire ceiling is **94 Mbit** (measured, above). USB-GbE should clear that: on a stronger dual-core A20 the same class of adapter did **326 Mbit** LAN / **157 Mbit** reverse ([measured](http://314256.blogspot.com/2014/11/banana-pi-usb-20-gigabit-ethernet.html)). **120–160 Mbit is the honest MT7628 estimate** — *[INFERENCE]*, no MT7628+USB-NIC measurement found. | no | yes | **v1.1** |
| 2a | **iPhone USB tether → WAN** | `kmod-usb-net-ipheth`, `usbmuxd` (pulls `libimobiledevice`, `libusbmuxd`, `libusb-1.0-0`, `libopenssl3`, `usbutils`) — **~2.1 MB**, because `libopenssl3` (1.75 MB) is not in the image. | **40–45 Mbit** measured on *this exact SoC* (GL-MT300N-V2 Mango, MT7628NN, vanilla OpenWrt, LAN client), **matching the phone's own 60 Mbit** once flow offload is on ([thread, Nov 2026](https://forum.openwrt.org/t/cpu-requirements-for-iphone-tethering/255397)). | no | yes | **v1.1** |
| 2b | **Android USB tether → WAN** (RNDIS) | `kmod-usb-net-rndis` (+ `kmod-usb-net-cdc-ether`, pulled) — **~22 KB**, nothing else. | Same class: the same thread reports **>80 Mbit** with a tethered Android on comparable single-core hardware (unattributed report, treat as optimistic). | no | yes | **v1.1** |
| 3 | **LTE dongle → WAN** | `modemmanager` (941 KB + `glib2` 1.06 MB + `dbus` + `libqmi` 726 KB + `libmbim`), `uqmi`, `usb-modeswitch`, `kmod-usb-serial-option`, `kmod-usb-serial-wwan`, `kmod-usb-net-qmi-wwan` / `kmod-usb-net-cdc-mbim` | Radio-limited (20–60 Mbit typical), CPU easily keeps up; nothing measured here. Also needs a *supported* dongle — the long tail is the problem, not the software. | no | no | **v2** |
| 4a | **Media stick → DLNA** | `kmod-usb-storage` (+ `kmod-usb-storage-uas`), `kmod-fs-vfat` / `kmod-fs-exfat` / `kmod-fs-ext4`, `block-mount`, `minidlna` — **and pin `libffmpeg-mini`** (0.85 MB; `libffmpeg-full` is 6.6 MB and would blow the flash) | USB-2 storage read on this class of SoC ~20–30 MB/s; the **network** side is the limit: 100 Mbit port = **~11.8 MB/s** ceiling, 5 GHz Wi-Fi 8–14 MB/s. Any 1080p stream (10–20 Mbit) fits. | no | yes | **v1.1** |
| 4b | **Media stick → plain HTTP** | **none** — `uhttpd` is already in the image; drop files in `/www/media` | Same wire ceiling as 4a with zero packages, and works on *anything with a browser* (iPhone, TV, laptop). DLNA only works where a DLNA client exists. | no | yes | **v1.1** |
| 4c | **NAS → SMB** | `ksmbd-server` + `kmod-fs-ksmbd` (pulled) — **230 KB total**; **do not use `samba4-server`** (`samba4-libs` = 8.3 MB compressed / 26.5 MB installed, more than the whole firmware partition) | ksmbd on a single 800 MHz core measured **~160 Mbit write / ~350 Mbit read** on SATA ([bench table](https://forum.openwrt.org/t/slow-samba4-write-performances/54431)); the 100 Mbit port caps you at **~11.8 MB/s** long before that. | no | yes | **v1.1** |
| 5a | **Print server** | `p910nd` (+ `luci-app-p910nd` optional) — 12 KB | Drivers are on the client; the router only pipes. Printers that need host-side drivers (GDI/winprinters) will not work. | no | no | v2 |
| 5b | **Webcam** | `kmod-video-uvc`, `kmod-video-core`, `ustreamer` (**`mjpg-streamer` does not exist in 25.12 repos** — removed upstream; `ustreamer` is the replacement) — ~300 KB | 640×480@15 MJPEG is the realistic target on 580 MHz; 1080p is out. *[INFERENCE]* | no | no | v2 |
| 5c | **Serial console** | **none on the router.** 115200 8N1, 3.3 V pads; adapter-side (`kmod-usb-serial-ch341` etc.) lives on your laptop | n/a | — (bench tool, always available) | — | — |

### Why nothing ships in the gift

The gift image answers one question: "hotel Wi-Fi won't work, what do I do?" That is
`travelmate` + `https-dns-proxy` + the PWA, all shipped. USB modes each need a *dongle
the giftee does not own* and an owner decision at the moment of use. Shipping the
drivers costs <100 KB, but shipping them without any UI is dead weight, and the gifts
must not grow a settings wall.

### Why modes 2 and 4 are the v1.1 candidates

They are the two that make the gift *better in a hotel*, using hardware people already
carry:

```text
Tethering variant  (+~2.1 MB)   kmod-usb-net-rndis kmod-usb-net-cdc-ether \
                                kmod-usb-net-ipheth usbmuxd
Media variant      (+~2.1 MB)   kmod-usb-storage block-mount ksmbd-server \
                                kmod-fs-ext4 minidlna libffmpeg-mini
```

`kmod-usb-net-rndis` alone (22 KB) already covers most Android phones; the iPhone path
is the expensive one because `usbmuxd` drags `libopenssl3` in. Both fit: the firmware
partition is 15.5 MB and today's image is 7.2 MB. Neither should be baked into a gift
image without a UI path (an `auto` WAN candidate in `network` config plus one PWA card)
and a real phone on the bench — the iPhone path in particular is unvalidated on this
hardware (see `docs/DESIGN.md` §roadmap).

### USB power (GPIO4)

The DTS exports GPIO4 as `gpio-export,name = "usb"` with **output 1**, so the port is
powered from boot in the current image — no repo code touches it. With no USB class
drivers in the image, a plugged device gets power and nothing else. If the owner wants
the port dark when unused, that is one `uci-defaults` line writing `0` to
`/sys/class/gpio/usb/value`; doing nothing is also fine (a few mW, no driver binds).

### Flow offload is the one setting that matters

For any USB-WAN mode, enable software flow offload (LuCI → Firewall → General, or
`option flow_offloading '1'` in `/etc/config/firewall`). On MT7628 it is the difference
between the tether being the bottleneck (40–45 Mbit) and not (60 Mbit, phone-limited).
It is mutually exclusive with SQM — irrelevant here, nobody is shaping hotel Wi-Fi.

## How package names were verified

Raw apk indexes for `25.12.6` were downloaded and decoded with the ImageBuilder's host
`apk adbdump` (apk-tools 3.0.5):

```text
https://downloads.openwrt.org/releases/25.12.6/packages/mipsel_24kc/{base,packages,luci,routing,telephony}/packages.adb
https://downloads.openwrt.org/releases/25.12.6/targets/ramips/mt76x8/kmods/6.12.112-1-a846a534ded0ac8aee22713ce7931f3e/packages.adb
~/Projects/travel-cat/imagebuilder/ib/staging_dir/host/bin/apk adbdump <index> | grep "^  - name: <pkg>$"
```

Every name in the tables above was found this way, with version and size; nothing was
copied from a wiki page. Two corrections to hand-me-down knowledge:

- **`kmod-usb-net-asix` is not the AX88179 driver** in 25.12 — AX88179 is its own
  package, `kmod-usb-net-asix-ax88179`; `kmod-usb-net-asix` is the older AX8817x.
- **`mjpg-streamer` is gone** from the 25.12 package feed; `ustreamer` is present.
- `samba36-server` no longer exists (it is `samba4-server`, unusable at 8.3 MB);
  `ksmbd-server` + `kmod-fs-ksmbd` is the only sane SMB server for 16 MB flash.

## Claims that could not be sourced

- **Any MT7628 + USB-Ethernet NIC measurement.** The 120–160 Mbit figure is inferred
  from (a) the 326 Mbit USB-2.0-GbE ceiling measured on a faster SoC, (b) the measured
  94/157 Mbit software-NAT floor on MT7628, (c) no hardware offload. Marked
  *[INFERENCE]* wherever it appears.
- **MT7628 USB mass-storage raw speed** (20–30 MB/s is the usual figure for this class;
  no citation found specific to this SoC).
- **The ">80 Mbit Android tether" number** is a third-party claim inside the iPhone
  thread, not a measurement anyone published.
- **5 GHz throughput of the TR1200 itself** (MT7613BE). A sibling MT7613 device on a
  faster MT7621 SoC measured ~290 Mbit at 80 MHz; nothing published for MT7628+MT7613.

## USB extroot — the only path to Tailscale / AdGuard Home / Pi-hole (2026-12-18)

Measured package sizes from the 25.12.6 `mipsel_24kc` + `mt76x8` kmods indexes (2026-12-18)
and the unit-A overlay (`7.9 MB free of 8.3 MB`, 128 MB RAM, ~58 MB available):

| Software | Installed size (compressed apk) | Onboard 16 MB flash? | Notes |
|---|---|---|---|
| **Tailscale** `tailscale-1.106.4-r2` | **33.3 MB** (10.8 MB apk) + `kmod-tun` 45 KB | **No** — apk alone > free overlay | Needs USB extroot + ≥64 MB stick; Go runtime RSS adds ~40–70 MB on a 128 MB box — tight, not shipped/faked |
| **AdGuard Home** (Go binary, community/static build) | ~30 MB binary + 5–15 MB data | **No** | Extroot USB stick; RAM ~40–70 MB, very tight alongside travelmate/DoH; dnsmasq blocklist is the shipped answer (DESIGN §3.3) |
| **Pi-hole** | needs full Linux userland (LAMP/Docker); no OpenWrt MIPS package | **No** | Not practical on 128 MB/580 MHz; no Docker in this image |
| **WireGuard** `wireguard-tools` + `kmod-wireguard` | **~215 KB compressed** total with ip-tiny + chacha20poly1305/curve25519/udptunnel4/6 | **Yes — shipped** | Native netifd proto; home `.conf` import + Mullvad account setup (DESIGN §4) |
| **Hagezi PRO + TIF Mini blocklist** | ~10 MB raw text in `/tmp` (RAM), **0 flash**; flash fallback 81 KB gz | **Yes — shipped** | `tc-blocklist` cron + tc-state link/restart (DESIGN §3.3); ~6 MB dnsmasq RSS measured |

Extroot recipe (owner-only, not shipped): USB stick ≥1 GB (ext4; 64 MB is too small once
Tailscale/AGH logs/cache grow) → install `kmod-usb-storage`, `kmod-fs-ext4`, `block-mount`,
`e2fsprogs` → copy overlay to `/tmp/overlay` on the stick → `uci set fstab.@mount[0].enabled=1`
with `option target '/overlay'` → reboot and verify `df -h /overlay`. With extroot,
`apk add tailscale` / a static AdGuard Home binary become possible but remain
unsupported/untested on this box; nothing in the shipped image depends on it.

## Rebuild note

Owner variant image = `tools/build-image.sh all` after adding packages to the package
list in the build script + `PACKAGES=` line; 75 s; re-run simulate-firstboot.
Net-protect (2026-12-18) already adds `wireguard-tools kmod-wireguard` to the stock
package list; the DNS blocklist needs no extra package (`tc-blocklist` in files/).
