# BUILD-PLAN — hardware lands ~Dec 16

Owner: Tyler. Target: both units **flashed, bench-verified, re-armed, cards printed**
by **Dec 23**. Gifted Dec 25. Everything below is owner-executed (sudo and physical
steps are owner's); this doc is the runbook.

## Pre-decision (BEFORE Dec 16 — owner, from the sofa)

1. **Bless identity:** SSID + cat-name pairs — proposal `Mochi express` /
   `Biscuit express` (see DESIGN §1). Alternates: `MochiNet`/`BiscuitNet`,
   `Toast`/`Taco`, or your own. Nothing exotic; giftee cards carry these.
2. Approve home-network seeding: **each unit gets your home SSID + PSK pre-seeded**
   as priority-1 `home` uplink (that's what makes "works at home as extender" true on
   day one). Decide whether both units get the same home creds (recommended: yes).
3. Approve DNS default (AdGuard) and the five-profile list (DESIGN §3).
4. Approve admin model (slider physical grant; root password on your private record).
5. Print supplies: A6 paper or card stock, color printer test page.

> **2026-12-18 owner ruling — APs ship OPEN:** `encryption=none`, no key,
> `ieee80211w=0`; no Wi-Fi PSK is generated or baked. Cards carry the SSID and
> `WIFI:T:nopass;S:<ssid>;;`, no password; giftees set their own password after
> Christmas (DESIGN §1; PWA password path is still a gap — owner decision).

## Phase 0 — host prep (Dec 15 evening, ~30 min)

> **Done ahead of schedule on Dec 14 (build pass):** ImageBuilder staged, identities generated, three images
> built and proven headless — `tools/build-image.sh all` is the only command, output in `images/`
> (`docs/IMAGE-MANIFEST.md`). The package list and commands in this phase are superseded: `adblock-fast`
> and `mod-alias` are not in the image (not in DESIGN / not an OpenWrt package), `tools/gen-identity.sh`
> takes no positional arguments, and there is one image *per unit* (not a per-unit `unit.json` copy).

- [ ] `pacman -S --needed qrencode librsvg` (card pipeline); confirm `curl`, `jq` present.
- [ ] Download from a laptop, not the router (16 MiB flash, no space):
      - Cudy intermediate: [cudy.com OpenWrt page](https://www.cudy.com/blogs/faq/openwrt-software-download) → "TR1200 V1.zip" → `TR1200-OpenWRT-Flash.bin`
      - OpenWrt 25.12.6 `cudy_tr1200-v1` **sysupgrade** image (URL in RESEARCH §2)
      - (optional but recommended) matching **initramfs** image for UART emergencies
- [ ] `sha256sum` everything; archive into `~/Projects/travel-cat/images/` (gitignored).
- [ ] ImageBuilder for `ramips/mt76x8` v25.12.6: download + unpack. **No full toolchain
      build** — ImageBuilder assembles our image from the official release in minutes.
- [ ] Build the custom image (this repo's `files/` + package list):
      ```
      make image PROFILE=cudy_tr1200-v1 \
        PACKAGES="travelmate https-dns-proxy adblock-fast luci -wpad-basic-mbedtls wpad-mbedtls uhttpd mod-alias" \
        FILES=../files
      ```
      Package list is finalized on the bench (first boot decides); budget ~200 KiB
      each, 16 MiB flash leaves plenty with LuCI included.
- [ ] Generate identities: `tools/gen-identity.sh` → writes `identities/unit-{A,B}.json`
      (SSIDs from the blessed names, no Wi-Fi PSK — APs open, random root-password
      suggestion). **Print the private record** (root passwords) or store in password
      manager; gift cards get only what gift-card.md specifies.
- [ ] Build per-unit images with identity baked in (second `make image` pass per unit,
      `FILES` overlay including that unit's `unit.json`).

## Phase 1 — flash unit A (Dec 16, ~30 min/unit)

> Bench card with every command, expected output and fallback: **`docs/FLASH-CHEAT.md`**. Notes against the
> steps below: hop 2 is `sysupgrade -n -F` (force once); the Travel Cat image is flashed with `sysupgrade -n`
> over ssh — keep-settings **must** be off, or the stock config comes back on top of the new image; the root
> password is set by hand right after first boot (`passwd`), nothing baked.

1. Stock web UI: connect laptop to stock wifi `Cudy-…` or LAN port; open
   `http://192.168.10.1` (password `admin`) → Upgrade Firmware → `TR1200-OpenWRT-Flash.bin`
   → wait 2 min. (Stock accepts only Cudy-signed images — that's what this is.)
2. Laptop → **Ethernet LAN port** (wifi off at this stage). LuCI at `http://192.168.1.1`
   → System → Flash Firmware → upload `openwrt-25.12.6-…-cudy_tr1200-v1-squashfs-sysupgrade.bin`
   → **check "Force upgrade"** → flash.
   *Why force is safe exactly once:* metadata mismatch `cudy,tr1200` vs `cudy,tr1200-v1`
   (RESEARCH §3). Later upgrades never need it.
3. Reboot → ssh root@192.168.1.1 → `ubus call system board` → verify `25.12.6`,
   target `ramips/mt76x8`, model `Cudy TR1200 v1`.
4. Immediately flash the **unit-A identity build**: LuCI → Flash Firmware →
   unit-A sysupgrade (keep-settings **off**; uci-defaults will apply identity on boot).
5. Verify: new open wifi `Mochi express` visible; join with no password; `http://travel.cat`
   resolves (dnsmasq address record); PWA loads with walkthrough.

## Phase 2 — bench verification (Dec 17–19, both units)

Run the **giftee walkthrough end-to-end** on unit A exactly as designed (DESIGN §6):

- [ ] Step 0: card QR joins on iPhone with zero typing
- [ ] Step 1–2: walkthrough opens, rename + skip works
- [ ] Step 3: DNS default = AdGuard; switch to each profile and confirm via
      `nslookup -type=txt o-o.myaddr.l.google.com ns1.google.com` style check or
      adblock canary (`doubleclick.net` resolves to 0.0.0.0 under AdGuard)
- [ ] Step 4: SSID picker shows bars; join a real hotel-portal-like AP
      (phone hotspot behind a captive portal is hard — simulate: assoc to open AP with
      DNS hijack = any AP + `iptables` redirect on the bench, or trust §2.2 logic and
      verify probe states via `tc-api?op=state`)
- [ ] State machine: verify LED behavior per DESIGN §2.3 table for all 4 states
- [ ] Portal dance: during PORTAL state confirm DHCP-DNS active; after ONLINE confirm
      DoH re-asserted (`logread | grep dnsmasq`, `nslookup` via router)
- [ ] Degraded-DoH: block outbound 443 to dns.adguard-dns.com → amber chip appears,
      internet stays up; unblock → chip clears
- [ ] Slider admin grant: flip → 60 s token in PWA; destructive action gated
- [ ] 10 s reset → factory wipe → device **re-arms** (SSID `Mochi express` returns,
      walkthrough fresh) ← validates the `backup`-partition identity trick
      (if `backup` write was skipped as unsafe, re-flash identity instead — note it)
- [ ] Update flow: fake-release check → chip → "Update now" → sysupgrade keeps settings
- [ ] Reboot persistence: SSID/open AP/known networks/DNS profile survive
- [ ] 30-minute soak: travelmate retry loop stable, RAM < 70 MB, no watchdog trips

Repeat the full walkthrough on unit B (`Biscuit express`).

**Two-units-together test (Dec 20):** power both side by side; iPhone sees both SSIDs;
join/leave each 3×; confirm zero confusion (distinct names do the work).

## Phase 3 — home-mode seeding (Dec 20)

- [ ] At home: walk each unit through joining the real home wifi (owner walkthrough).
      travelmate stores it as priority-1 `home`.
- [ ] Confirm home-mode firewall posture flips on (DESIGN §4) when uplink = home SSID.
- [ ] **Re-arm both units**: PWA → Settings → Advanced (slider grant) →
      "Reset to armed": clears walkthrough flag + non-home remembered networks,
      keeps home creds + identity. Verify: fresh walkthrough appears on next connect.

## Phase 4 — cards + boxing (Dec 21–22)

- [ ] `tools/make-cards.sh` with final identity files → `cards/unit-{A,B}.pdf`
- [ ] Print A6, run the gift-card.md quality gates (scan from paper, two phones)
- [ ] Box: unit + USB-C cable + card. (Open AP: card carries SSID + `WIFI:T:nopass;` QR, no password.)

## Phase 5 — buffer (Dec 23)

Contingency day. If either unit misbehaves irrecoverably: OEM TFTP recovery restores
stock (RESEARCH §4) and we redo Phase 1. A unit that can't pass the bench soak by
Dec 23 evening **stays home** — a half-working gift is worse than one gift.

## Risk register

| Risk | Likelihood | Mitigation |
|---|---|---|
| `backup`-partition identity write misfires | low | verify `/proc/mtd` mapping first; fallback = re-flash identity builds |
| Hotel-portal behavior differs on real portals | medium | state machine + user-initiated portal open is portal-agnostic; bench sim covers the logic, giftee's first real portal is the true test — call Tyler card line covers it |
| Cudy intermediate image link rots (Google Drive) | low | download Dec 15; if dead, TFTP+UART path is documented (RESEARCH §3) |
| ImageBuilder package set too big for 16 MiB | very low | LuCI+travelmate+DoH ≈ 4 MiB; plenty of headroom |
| Both units confused for each other | zero by design | distinct SSIDs; cards match units |
