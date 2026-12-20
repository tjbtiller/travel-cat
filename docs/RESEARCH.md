# TR1200 / OpenWrt support research

Researched 2026-12-14, no hardware in hand. Every claim below carries a citation.
**Bottom line: OpenWrt support is solid and current — plan against OpenWrt 25.12.6.**

## 1. The device

Cudy TR1200 v1 — AC1200 (Wi-Fi 5) pocket travel router, USB-C powered (5 V/2 A).

| Fact | Value | Source |
|------|-------|--------|
| SoC | MediaTek MT7628AN, MIPS 580 MHz | [Techdata](https://openwrt.org/toh/hwdata/cudy/cudy_tr1200_v1) |
| RAM / Flash | 128 MiB / 16 MiB SPI (XMC 25QH128) | Techdata + [device page flash layout](https://openwrt.org/toh/cudy/tr1200#flash_layout) |
| WLAN | 2.4 GHz b/g/n (MT7628) + 5 GHz a/n/ac (MT7613BEN), driver `mt76` | Techdata |
| Ethernet | 2× 100 Mbit (WAN + LAN) | Techdata |
| USB | 1× USB 2.0, power switchable via GPIO4 | Techdata + [DTS](https://github.com/openwrt/openwrt/blob/main/target/linux/ramips/dts/mt7628an_cudy_tr1200-v1.dts) |
| LEDs | 2× controllable GPIO LEDs: `led_0` RED "power" (GPIO44), `led_1` WHITE "status" (GPIO43) | [DTS](https://github.com/openwrt/openwrt/blob/main/target/linux/ramips/dts/mt7628an_cudy_tr1200-v1.dts) |
| Buttons | `reset` (GPIO11, KEY_RESTART) + `mode` **slider switch** (GPIO38, EV_SW `BTN_0`) | DTS |
| Serial | 115200 8N1, 3.3 V header (case-off, 4 screws) | Techdata + [device page](https://openwrt.org/toh/cudy/tr1200) |

OpenWrt target/subtarget: **`ramips/mt76x8`**, package arch `mipsel_24kc`.

**Variant check:** OpenWrt tracks exactly one hardware revision, **v1** (supported
since 23.05.4; WikiDevi notes "Rev 1.1" boards under the same model and no divergent
support exists). No v2 with a different SoC is documented anywhere as of 2026-12.
Contingency: on arrival, read the label sticker — if either unit is *not* TR1200 v1/1.0,
STOP and re-check the [table of hardware](https://openwrt.org/toh/cudy/tr1200) before flashing.

## 2. Support status

- **Supported since release:** 23.05.4 (commit [`f1091ef`](https://git.openwrt.org/?p=openwrt/openwrt.git;a=commit;h=f1091ef7ac3596f1e401b918a36273672acbe389), PR [#15875](https://github.com/openwrt/openwrt/pull/15875), merged 2024-07).
- **Current stable (as of 2026-12-14):** the 25.12 series; latest service release **25.12.6** (2026-10-18), listed as "Supported Current Rel" on [techdata](https://openwrt.org/toh/hwdata/cudy/cudy_tr1200_v1). The prior 24.10 series is still maintained (24.10.8) but gives us nothing we need.
- **Images present for 25.12.6** (verified in the [download index](https://downloads.openwrt.org/releases/25.12.6/targets/ramips/mt76x8/)):
  - `openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-squashfs-sysupgrade.bin`
  - `openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-initramfs-kernel.bin`
- **Not snapshot-only.** No "Experimental Versions" are listed on the device page. A stable release with LuCI is the correct pin; snapshots lack LuCI entirely ([device page](https://openwrt.org/toh/cudy/tr1200#oem_easy_installation)).
- **Known limitation:** no DFS channels on the MT7613 5 GHz radio ([unsupported/DFS](https://openwrt.org/unsupported/dfs), techdata "WLAN Comments"). Non-issue for travel use — hotel uplinks are non-DFS bands; we simply don't offer DFS channels on the AP side.

## 3. Install path from stock firmware

The stock firmware only accepts Cudy-signed images, so the install is a **two-hop dance**:

1. **Stock → "intermediate firmware"** — Cudy publishes a signed, OpenWrt-based
   *intermediate* image ("TR1200 V1.zip" → `TR1200-OpenWRT-Flash.bin`), installed
   through the stock web UI at `http://192.168.10.1` (default password `admin`),
   "Upgrade Firmware" → wait 2 min. Download page: [cudy.com OpenWrt software](https://www.cudy.com/blogs/faq/openwrt-software-download) (Google-Drive folder linked from the [device page](https://openwrt.org/toh/cudy/tr1200#oem_easy_installation)).
2. **Intermediate → official OpenWrt** — after the intermediate boot, the router is a
   small OpenWrt; connect by *Ethernet cable* (Wi-Fi is off at first install), open
   LuCI at `http://192.168.1.1`, System → Flash Firmware → upload the official
   **sysupgrade** image for `cudy_tr1200-v1`.

**Known quirk on hop 2 (must not surprise us on the bench):** Cudy's intermediate
image predates a DTS-compatible rename; it self-identifies as `cudy,tr1200` while
official images announce `cudy,tr1200-v1` (rename commit [`d780d530`](https://github.com/openwrt/openwrt/commit/d780d530dd89d135fffc6fb6598e6f7b28cd3921)). The first
sysupgrade therefore fails its metadata check with *"Device cudy,tr1200 not supported
by this image — Supported devices: cudy,tr1200-v1"* and needs **"Force upgrade"**
(sysupgrade `-F`) exactly once. This is documented as safe by the device-support
author ([forum thread 218754](https://forum.openwrt.org/t/cudy-tr1200-installation-device-is-not-supported-by-image/218754))
and reproduced in [issue #22640](https://github.com/openwrt/openwrt/issues/22640)
(still open: they want Cudy to ship a fixed intermediate image). It is a one-time
hop only; later sysupgrades between official releases match device metadata normally.

The alternative TFTP+UART install path (unlock u-boot via Cudy beta firmware, serial
console, disassembly) exists on the device page but we do **not** plan to use it —
it's strictly the fallback if a unit arrives behaving oddly.

## 4. Recovery / debrick (risk assessment)

- **Soft brick / bad config:** hold `reset` 10 s after boot → factory reset; or
  failsafe mode. [Debricking section](https://openwrt.org/toh/cudy/tr1200#debricking).
- **Bad OpenWrt flash:** the stock Cudy u-boot is never replaced by this install
  path; it retains a **TFTP recovery that accepts OEM (signed Cudy) firmware** via
  the reset button at boot. Confirmed in [forum thread 220292](https://forum.openwrt.org/t/cudy-tr1200-recovery/220292):
  *"OEM bootloader is not changed, you can use it as if OpenWrt was never there."*
- **Consequence model:** worst case on any flash mistake = router returns to stock
  via button+TFTP (no case opening, no UART), and we redo the two-hop install.
  **No known unrecoverable state exists on this device short of hardware failure** —
  the only true-hard-brick path requires a corrupted u-boot, which the OEM-easy
  install never touches.

## 5. Component research for the design

- **Travelmate** ([package doc](https://openwrt.org/docs/guide-user/network/wifi/travelmate)):
  manages station/uplink connections with a prioritized uplink list and automatic
  re-association — exactly the WISP/repeater roaming engine the spec needs.
- **https-dns-proxy** ([doc](https://openwrt.org/docs/guide-user/services/dns/doh_https_dns_proxy)):
  DoH forwarder daemon; dnsmasq points at it; multiple instances/profiles supported.
- **iPhone USB tethering** ([iPhone page](https://openwrt.org/docs/guide-user/network/wan/wwan.apple.iphone),
  [smartphone tethering overview](https://openwrt.org/docs/guide-user/network/wan/smartphone.usb.tethering)):
  works via `usbmuxd` + `kmod-usb-net-ipheth`; needs an actual iPhone on the bench
  to validate → roadmap, not v1.
- **Hardware buttons** ([doc](https://openwrt.org/docs/guide-user/hardware/hardware.button)):
  reset (press/hold semantics) and the mode **slider** (EV_SW) can both carry
  hotplug scripts — the slider is our physical admin-grant switch.
  **The handler's file name is the binding.** The image ships one button driver,
  `gpio-button-hotplug.ko` (no evdev). For each `gpio-keys` DT child it sends
  `SUBSYSTEM=button ACTION=pressed|released BUTTON=<name> TYPE=switch SEEN=<s>`, where `<name>` is
  the `linux,code`'s entry in the module's own table (`BTN_0` → `BTN_0`, `KEY_RESTART` → `reset`);
  the DT `label` (`mode`) is only the GPIO line's consumer name and is never reported. procd's
  `/etc/hotplug.json` execs `/etc/rc.button/%BUTTON%`, so the handler must be
  `/etc/rc.button/BTN_0`. (It was filed as `mode` until 2026-12-19: the kernel never exec'd it, and
  three flips on a real unit produced no grant.) The module reports a switch's resting position once,
  as it loads: `gpio-button-hotplug` is in `/etc/modules-boot.d/`, which `/sbin/init` loads before
  preinit's hotplug (`/etc/hotplug-preinit.json`) starts, and that rule file routes buttons to
  `/etc/rc.button/failsafe` only — so a named handler sees the slider only when somebody moves it.
  The vendor's own kernel carries the same node (`cudy,tr1200`: GPIO38, EV_SW, `BTN_0`).
  `tools/slider-binding.py` reads the whole chain out of a built image — DTB, module table, rule.
- **Captive-portal probe:** iOS detects portals by fetching
  `http://captive.apple.com/hotspot-detect.html` and expecting exactly `Success`;
  a redirect or other body means a portal. We reuse the same probe server-side so
  PWA state matches what the iPhone itself experiences.
- **QR wifi format:** open network = `WIFI:T:nopass;S:<ssid>;;` (current default); secured form `WIFI:T:WPA;S:<ssid>;P:<psk>;;` (ZXing spec, [Bar-Codes wiki](https://github.com/zxing/zxing/wiki/Bar-Codes#wifi-network-config)) — iOS camera joins natively either way.
- **iOS Add to Home Screen on plain http:** Safari grants icon + standalone display
  from `apple-mobile-web-app-*` meta tags without requiring a secure context;
  **service workers do require a secure context** — design implication recorded in
  [DESIGN.md §7](DESIGN.md#7-pwa).

## 6. Verdict

**Support confidence: HIGH.** First-class stable support (25.12.6), both needed
images published, active device maintainer, documented recovery that doesn't need
the case opened. **Install risk: LOW-MODERATE and fully understood** — the single
sharp edge is the documented one-time "force" on the first sysupgrade after Cudy's
intermediate image (§3). Bench budget: ~15 min/unit for flash, plus walkthrough time.
