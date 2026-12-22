# Travel Cat 🐾

A cat-themed OpenWrt travel-router firmware for **Cudy TR1200 v1** pocket routers, built for
non-technical users. Plug the router in, scan the card, and follow a five-minute on-screen
guide in the web app: no terminal, no IP addresses, no settings wall.

Travel Cat turns a hotel or café Wi-Fi connection into something a phone can simply use. It
keeps a simple three-part experience — join the Wi-Fi, pick an uplink, finish any captive-portal
sign-in — and quietly does the networking work underneath. Cat personality lives in the icon,
mascot, and microcopy; everything else stays quiet.

## Features

- **OpenWrt 25.12.6 image builder tooling** — one recipe builds the firmware for the TR1200 v1
  (target `ramips/mt76x8`, profile `cudy_tr1200-v1`) with a reproducible package list and
  in-tree overlay.
- **Identity baked at flash time** — a per-unit identity (SSID, hostname, display name) is
  compiled into the image's read-only root filesystem, so the router keeps its identity and
  re-arms itself after a factory reset. Example identities are placeholders only; Wi-Fi APs
  ship open by default and no PSK is stored in the repository.
- **`tc-state` network engine** — a single-writer state machine (`OFFLINE` → `ASSOCIATED` →
  `ONLINE`, plus `PORTAL`) that drives the PWA state, the white status LED, DNS profiles,
  uplink joins, and the action spool behind every PWA button.
- **Captive-portal hand-off** — probes the same endpoint iOS uses; when a hotel sign-in page is
  detected the PWA offers a "Finish sign-in" button and re-checks automatically after sign-in.
- **Progressive web app** — vanilla HTML/CSS/JS, no build step, served by `uhttpd` at
  `http://travel.cat/` on the router's LAN. Includes the first-boot walkthrough and
  Add-to-Home-Screen / PWA install support on iOS and desktop.
- **Encrypted DNS with five one-click profiles** — AdGuard (default), Cloudflare, Google,
  Quad9, or the router's own DHCP-learned DNS, with a portal-safe DNS dance and a visible
  degraded fallback if the encrypted endpoint is unreachable.
- **DNS blocklist** — `tc-blocklist` downloads Hagezi Multi PRO + TIF Mini into RAM and feeds
  them to `dnsmasq`; a bundled flash fallback protects while offline or while the live list
  downloads, and the full list refreshes daily.
- **Network trust profiles** — every saved uplink is marked trusted or untrusted: strict
  filtering on untrusted networks, lenient on trusted home networks, paused while offline or
  during portal sign-in.
- **Wi-Fi password control** — users can set, change, or remove the router's own Wi-Fi
  password (WPA2-PSK on both bands) from Settings, with reconnect guidance after the link drops.
- **Physical admin gate** — the side mode switch grants a 60-second admin token for updates
  and Advanced tier; the PWA surfaces the countdown and expiry plainly.
- **Handing a Travel Cat to someone else** — Settings → Advanced → "Set up again" (after the
  side switch) prepares the cat for a new home: the first-run guide opens again with your
  choices filled in, and the saved Wi-Fi network is forgotten so the one thing the recipient
  does is join their own Wi-Fi. Everything else stays — the cat's name and Wi-Fi name, the
  extras and Live TV, the Library on its USB stick, and the automatic updates. While setup is
  pending and no network is joined, a phone that joins the cat's Wi-Fi gets the system's
  "sign in to network" prompt, and tapping it opens the setup guide by itself.
- **WireGuard VPN** — import a standard `.conf` (Home VPN) or set up Mullvad with only a
  16-digit account number; keys stay on the router and a kill switch prevents leaks when the
  tunnel drops.
- **Performance tuning** — software flow offloading, tuned dnsmasq cache, and sensible 2.4/5 GHz
  radio settings for the small single-core SoC.
- **Signed OTA updates** — the router checks a signed release channel at a quiet hour, runs
  five verification gates before flashing, keeps all user configuration, verifies health after
  reboot, and rolls back automatically if the new image is unhealthy.
- **Status LED** — `tc-state` drives the white status LED in userspace to match each
  connectivity state.

## Hardware support

Supported device: **Cudy TR1200 v1** only.

| Component | Detail |
|---|---|
| SoC | MediaTek MT7628AN, MIPS 580 MHz |
| RAM / flash | 128 MiB / 16 MiB SPI NOR |
| Wi-Fi | 2.4 GHz 802.11b/g/n (MT7628) + 5 GHz 802.11a/n/ac (MT7613BEN), `mt76` driver |
| Ethernet | 2 × 100 Mbit (WAN + LAN) |
| USB | 1 × USB 2.0 host port, VBUS switchable via GPIO4 (powered from boot in this image) |
| Other | 2 controllable LEDs (`white:status` used by Travel Cat, `red:power` untouched), reset button, side mode slider, 3.3 V serial header |

The shipped image includes USB core support only; USB Ethernet dongles, phone tethering, LTE
dongles, and storage/NAS modes are not baked in. What the single USB port can support, with
verified OpenWrt 25.12.6 package names and throughput expectations, is documented in
[`docs/USB-MODES.md`](docs/USB-MODES.md).

## Repository layout

| Path | Contents |
|---|---|
| `docs/` | Product design, hardware research, image manifest, OTA design, USB-mode research |
| `web/` | The PWA: HTML, CSS, vanilla JS, service worker, manifest, icons, screenshots |
| `files/` | OpenWrt image overlay: board/identity hooks, uci-defaults, init scripts, `tc-state`, `tc-ota`, `tc-blocklist`, VPN helpers, CGI bridge |
| `tools/` | Identity generator, ImageBuilder wrapper, headless simulators, OTA signing/publishing helpers, card generator, upstream watcher |
| `identities/` | Placeholder identity examples only; real generated identities are gitignored |
| `keys/` | Public OTA release key (`keys/ota.pubkey`) and fingerprint |
| `VERSION` | Product version shown to users |

Key documents:

- [`docs/DESIGN.md`](docs/DESIGN.md) — full product design and network/security architecture
- [`docs/RESEARCH.md`](docs/RESEARCH.md) — TR1200 v1 hardware and OpenWrt support research
- [`docs/IMAGE-MANIFEST.md`](docs/IMAGE-MANIFEST.md) — how images are built and what was proven
- [`docs/OTA.md`](docs/OTA.md) — signed update channel, gates, rollback, and host tooling
- [`docs/FLASH-CHEAT.md`](docs/FLASH-CHEAT.md) — flash and first-boot checklist
- [`docs/setup-card.md`](docs/setup-card.md) — printable setup-card layout contract
- [`docs/USB-MODES.md`](docs/USB-MODES.md) — USB port capabilities and package research

## Build and test

**Development loops live in [`docs/DEV-LOOP.md`](docs/DEV-LOOP.md)** (agent lanes: `AGENTS.md`
is binding). The short form — verify what changed, prove the artifact once:

```sh
tools/dev/push.sh web/js/app.js     # edit -> unit B over SSH, smoke-checked, in seconds
tools/dev/land.sh                   # rebase -> tiered verify -> fast-forward feat/open-wifi + main -> lan
tools/dev/release.sh --dry-run      # build -> full proof ONCE (build/proof/<id>.json) -> publish
                                    # (consumes the receipt) -> GitHub snapshot -> flash B then A by API
```

Router access goes through `tools/dev/cat.sh <A|B> <op>` (unit lease, SSID + identity
assertion, fails closed). Hot-push is unit B only; unit A sees released, proven images.

Prerequisites: `bash`, `make`, `curl`, `tar`, `zstd`, `jq`, `sha256sum`, `bwrap`,
`qemu-mipsel-static`, `unsquashfs`, and Node.js + headless Chrome for the PWA simulator.
Building needs network access for the official OpenWrt ImageBuilder and package indexes.
Direct build and simulators (what the release proof runs, once, on the built images):

```sh
# 1. Generate placeholders for the per-unit identity files (gitignored)
tools/gen-identity.sh

# 2. Build images (writes build/proof/<build-id>.json — the full matrix runs here, once)
tools/build-image.sh all

# 3. The tiered simulators stand alone for a single surface
tools/simulate-firstboot.sh all   # image first-boot, factory resets, HTTP serving, validator
tools/simulate-tcstate.sh         # state engine on the image's own userland
tools/simulate-ota.sh             # signed-updater scenarios against a local mock channel
node tools/simulate-web.mjs       # PWA onboarding, protection, VPN flows (headless Chrome)

# Optional: print per-unit setup cards
tools/make-cards.sh all
```

Release helpers: `tools/bump-version.sh`, `tools/ota-keygen.sh`, `tools/publish-ota.sh`
(refuses to publish without a green `build/proof/<build-id>.json`; it never re-runs suites),
`tools/promote-ota.sh`, and `tools/watch-upstream.sh` (systemd units in `tools/systemd/`).

## Identity and configuration

- Real identity files are generated locally into `identities/unit-*.json` / `.conf` and are
  ignored by git; only placeholder examples are tracked.
- `tools/build-image.sh` copies the selected identity into the image's read-only overlay. On
  first boot — and again after a factory reset — the board hook and uci-defaults scripts apply
  hostname, LAN address (`192.168.77.1/24`), the local `travel.cat` name, and open AP SSIDs.
- **No secrets in git:** no Wi-Fi PSK is generated or baked, and no root password exists. Root
  access is key-only: dropbear has password auth off, and `/etc/dropbear/authorized_keys` is
  exactly the owner public key(s) tracked in `files/etc/travelcat/owner-ssh.pubkey`. The image
  re-establishes that itself on first boot, after a factory reset and after every keep-settings
  upgrade (`files/etc/uci-defaults/63-travelcat-root`; docs/FLASH-CHEAT.md §4). The image's
  dropbear verifies RSA keys only, so that list must hold an RSA key — the first-boot simulator
  fails a build whose list has none.
- The default regulatory country is `US`; adjust the board hook and rebuild if a different
  country is required.

## Flashing

The TR1200 v1 installs through Cudy's stock intermediate firmware, then the official OpenWrt
25.12.6 sysupgrade, then the Travel Cat image. Follow the step-by-step bench card in
[`docs/FLASH-CHEAT.md`](docs/FLASH-CHEAT.md); device support, install path, and recovery notes
are in [`docs/RESEARCH.md`](docs/RESEARCH.md). An identity-less generic image and identity
tarballs are also built as a fallback path.

## OTA updates

- Devices check a signed release channel built on **GitHub Releases** for this repository
  (tags `v<build_id>` for releases, `stable`/`beta` channel pointers).
- Manifests are signed with OpenWrt `usign` (Ed25519). The device trusts only the public key
  baked into its image (`keys/ota.pubkey`, fingerprint `80c43204c820806d`); the secret signing
  key lives outside the repository and is never committed.
- Before flashing, the updater verifies signature, build ordering, board, image size/sha256,
  and the image's own `sysupgrade -T` validator. Upgrades keep configuration, and post-boot
  health checks trigger automatic rollback of a bad build.
- Details, channel layout, manifest schema, and release rules: [`docs/OTA.md`](docs/OTA.md).

## Status (2026-12-21)

- **Images built (build `202612220515`, commit `a4c0534`):** OpenWrt 25.12.6 (`ramips/mt76x8`,
  `cudy_tr1200-v1`, kernel 6.12.112), three sysupgrade artifacts per build (one per identity plus
  generic fallback), 10.75 MiB each (11,272,467 B); checksums and package list are recorded in
  [`docs/IMAGE-MANIFEST.md`](docs/IMAGE-MANIFEST.md). The channel image is the generic one, release
  `v202612220515`, sha256 `8c1b8d145cd1dc1a604a76b493d524846da073740697dd42bba7858ea6faea10`.
- **Headless proofs green on build `202612220515` (`a4c0534`), every suite on its first attempt:**
  `simulate-firstboot.sh all` GREEN (894), `simulate-tcstate.sh` 930/930, `simulate-ota.sh` 308/308,
  `simulate-web.mjs` 392/0, `tools/e2e/selftest-abort.sh` 58/0.
- **Bench-verified on TR1200 v1 hardware:** flashing and first-boot flow, factory-reset
  identity re-arm, first-boot `travel.cat` DNS behaviour (fixed by restarting dnsmasq), open-AP
  behaviour, firewall/flow-offload configuration, and blocklist memory usage measurements.
- **Bench-only / remaining:** live GitHub OTA channel end-to-end install and rollback run,
  real radio/uplink soak tests, iPhone captive-portal and Wi-Fi-password reconnect behaviour on
  real hardware, and the admin slider's electrical check (that GPIO38 moves when it is flipped —
  its kernel-to-handler half is read out of the built image by `tools/slider-binding.py` and the
  sims dispatch through it). These are tracked in the docs and simulators rather than assumed.

## License

Travel Cat is licensed under the GNU General Public License, version 2 only
(`GPL-2.0-only`), the same license as OpenWrt. See [`LICENSE`](LICENSE) for the full license
text.

Travel Cat builds on and distributes OpenWrt, whose code is licensed under `GPL-2.0-only`.
OpenWrt and other third-party packages included in the firmware retain their own licenses and
copyright notices.

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
See the GNU General Public License for more details.
