# BUILD-PLAN — build, flash, and bench checklist

Target: per-unit images **built, flashed, bench-verified, re-armed, and setup cards printed**.
Everything below is operator-executed (sudo and physical steps are the operator's); this doc is
the runbook.

## Pre-decision

1. **Choose identity:** SSID + cat-name pairs — placeholder proposal `Cat-A express` /
   `Cat-B express` (see DESIGN §1). Alternates: `Cat-ANet`/`Cat-BNet`, `Toast`/`Taco`, or your
   own. Nothing exotic; setup cards carry these.
2. Approve uplink seeding: a unit can get a known home SSID pre-seeded as a priority-1 `home`
   uplink, or the user can join it in the walkthrough.
3. Approve DNS default (AdGuard) and the five-profile list (DESIGN §3).
4. Approve admin model (slider physical grant; root access is the owner SSH key — no root password, FLASH-CHEAT §4).
5. Print supplies: A6 paper or card stock, color printer test page.

> **APs ship OPEN:** `encryption=none`, no key, `ieee80211w=0`; no Wi-Fi PSK is generated or
> baked. Setup cards carry the SSID and `WIFI:T:nopass;S:<ssid>;;`, no password; users can set
> their own password later (DESIGN §1; the PWA password path is still a gap).

## Phase 0 — host prep

> **Build tooling:** `tools/build-image.sh all` assembles the images (output in `images/`,
> gitignored; see `docs/IMAGE-MANIFEST.md`). The package list and commands below supersede
> older drafts: `mod-alias` is not an OpenWrt package and `tools/gen-identity.sh` takes no
> positional arguments; there is one image *per unit* (not a per-unit `unit.json` copy).
> **Net-protect pass:** `tools/build-image.sh` also installs `wireguard-tools` +
> `kmod-wireguard` (pulls `ip-tiny` + chacha20/curve25519/udptunnel kmods; ~215 KB compressed;
> image ~7.8 MB) for the WireGuard/Mullvad VPN profiles. The DNS blocklist is handled by the
> in-tree `tc-blocklist` (no `adblock-fast` package); `adblock-fast` (31 KB) was evaluated and
> kept as the fallback option. Tailscale/AdGuard Home/Pi-hole do not fit the 16 MB flash
> (see DESIGN §3.3/§4, USB-MODES extroot note).

- [ ] `pacman -S --needed qrencode librsvg` (setup-card pipeline); confirm `curl`, `jq` present.
- [ ] Download from a laptop, not the router (16 MiB flash, no space):
      - Cudy intermediate: [cudy.com OpenWrt page](https://www.cudy.com/blogs/faq/openwrt-software-download) → "TR1200 V1.zip" → `TR1200-OpenWRT-Flash.bin`
      - OpenWrt 25.12.6 `cudy_tr1200-v1` **sysupgrade** image (URL in RESEARCH §2)
      - (optional but recommended) matching **initramfs** image for UART emergencies
- [ ] `sha256sum` everything; archive into the repository's `images/` dir (gitignored).
- [ ] ImageBuilder for `ramips/mt76x8` v25.12.6: download + unpack. **No full toolchain
      build** — ImageBuilder assembles our image from the official release in minutes.
- [ ] Build the custom image (this repo's `files/` + package list):
      ```
      make image PROFILE=cudy_tr1200-v1 \
        PACKAGES="travelmate https-dns-proxy jq curl uhttpd uhttpd-mod-ubus luci luci-app-travelmate luci-app-https-dns-proxy wireguard-tools kmod-wireguard" \
        FILES=../files
      ```
      Package list is finalized on the bench (first boot decides); budget ~200 KiB each,
      16 MiB flash leaves plenty with LuCI included.
- [ ] Generate identities: `tools/gen-identity.sh` → writes `identities/unit-{A,B}.json`
      (SSIDs from the chosen names, no Wi-Fi PSK — APs open; no root password exists).
      **Keep the owner SSH key safe** (`files/etc/travelcat/owner-ssh.pubkey` is its public half);
      setup cards get only what setup-card.md specifies.
- [ ] Build per-unit images with identity baked in (`tools/build-image.sh all`).

## Phase 1 — flash Unit A

> Bench card with every command, expected output and fallback: **`docs/FLASH-CHEAT.md`**.
> Notes against the steps below: hop 2 is `sysupgrade -n -F` (force once); the Travel Cat image
> is flashed with `sysupgrade -n` over ssh — keep-settings **must** be off, or the stock config
> comes back on top of the new image; root access is key-only from first boot on
> (`63-travelcat-root`) — nothing to set by hand.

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
4. Immediately flash the **Unit A identity build**: LuCI → Flash Firmware → unit-A sysupgrade
   (keep-settings **off**; uci-defaults will apply identity on boot).
5. Verify: new open wifi `Cat-A express` visible; join with no password; `http://travel.cat`
   resolves (dnsmasq address record); PWA loads with walkthrough.

## Phase 2 — bench verification (both units)

Run the **user walkthrough end-to-end** on Unit A exactly as designed (DESIGN §6):

- [ ] Step 0: card QR joins on iPhone with zero typing
- [ ] Step 1–2: walkthrough opens, rename + skip works
- [ ] Step 3: DNS default = AdGuard; switch to each profile and confirm via
      `nslookup -type=txt o-o.myaddr.l.google.com ns1.google.com` style check or
      blocklist canary (`doubleclick.net` resolves to 0.0.0.0 under AdGuard)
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
- [ ] 10 s reset → factory wipe → device **re-arms** (SSID `Cat-A express` returns,
      walkthrough fresh) ← validates per-unit ROM identity
- [ ] Update flow: fake-release check → chip → "Update now" → sysupgrade keeps settings
- [ ] Reboot persistence: SSID/open AP/known networks/DNS profile survive
- [ ] 30-minute soak: travelmate retry loop stable, RAM < 70 MB, no watchdog trips

**Net-protect checks (DESIGN §2.4/§3.3/§4)** — after the net-protect image rebuild:
- [ ] `uci show firewall`: `flow_offloading='1'`, `flow_offloading_hw='0'`, `drop_invalid='1'`,
  `lan_wan` enabled 1, `lan_vpn` enabled 0, `zone_vpn` exists, `dns_lock_tcp/udp` + `block_dot` exist,
  no `Allow-Ping`/`Allow-IGMP` rules; `nft list table inet fw4` shows the flowtable and DNS redirects
  (needs an uplink to see flow entries; see device bench notes)
- [ ] `crontab -l` shows `17 4 * * * apk update` and `37 4 * * * /usr/bin/tc-blocklist update`
- [ ] ONLINE on an untrusted network → `tc-api?op=state` shows `protection:"strict"`,
  `blocklist.active:true`, source `fallback` then `live` after download (entries ≈ 363k; dnsmasq RSS
  ≈ 6 MB measured offline on 300k entries 5.8 MB); `nslookup doubleclick.net 192.168.77.1` blocked
- [ ] Tap a saved network → Trusted (`network.trust.set {"ssid":"...","trusted":true}`) → state flips live
  to `protection:"lenient"`, `blocklist.source:"off"`; toggle back → strict (no reboot)
- [ ] Join a portal network while blocklist active → `protection:"paused"`, blocklist off; after sign-in
  ONLINE → strict returns
- [ ] VPN: import a home WireGuard `.conf` via `vpn.import`; connect → `vpn.connected:true`, wg handshake,
  `lan_wan.enabled=0` / `lan_vpn.enabled=1`; disconnect → restored. With profile active, PORTAL suspends
  the kill switch (`lan_wan=1`), ONLINE re-arms it. Mullvad: `vpn.mullvad.setup` with a real 16-digit
  account number (operator-only; never printed) or accept the simulator-verified flow; confirm profile
  endpoint/country and connect. `vpn.forget` removes keys/sections/zone membership.

Repeat the full walkthrough on Unit B (`Cat-B express`).

**Extras channel live check (after `tc-extras` is merged into the build; run from the unit):**
- [ ] Fetch and `usign`-verify the live channel manifest against the ROM key, then run the client check:
      `curl -fsS -o /tmp/extras-m.json https://store.tyler-browning.com/travelcat/extras/manifest.json`,
      `curl -fsS -o /tmp/extras-m.sig https://store.tyler-browning.com/travelcat/extras/manifest.json.sig`,
      `usign -V -p /etc/travelcat/ota.pubkey -m /tmp/extras-m.json -x /tmp/extras-m.sig` → `OK`,
      `tc-extras check` → `/var/run/travelcat/extras-channel.json` reports `outcome:"ok"`, `problem:null`.
      The host origin port `8797` (8799 was taken) is bench-debug only; the unit uses the https URL.

**Two-units-together test:** power both side by side; iPhone sees both SSIDs;
join/leave each 3×; confirm zero confusion (distinct names do the work).

## Phase 3 — home trust seeding

- [ ] At home: walk each unit through joining the real home wifi.
      travelmate stores the saved uplink (default untrusted).
- [ ] Tap the home saved network → Trusted (`network.trust.set`, DESIGN §4): state shows
      `protection:"lenient"` and blocklist paused; toggle back to Untrusted to verify strict.
- [ ] **Re-arm both units**: PWA → Settings → Advanced (slider grant) →
      "Reset to armed": clears walkthrough flag + non-home remembered networks,
      keeps home creds + identity. Verify: fresh walkthrough appears on next connect.

## Phase 4 — cards + boxing

- [ ] `tools/make-cards.sh` with final identity files → `cards/unit-{A,B}.pdf`
- [ ] Print A6, run the setup-card.md quality gates (scan from paper, two phones)
- [ ] Box: unit + USB-C cable + card. (Open AP: card carries SSID + `WIFI:T:nopass;` QR, no password.)

## Phase 5 — buffer

Contingency day. If either unit misbehaves irrecoverably: OEM TFTP recovery restores stock
(RESEARCH §4) and redo Phase 1. A unit that can't pass the bench soak **stays out of service**
— a half-working device is worse than none.

## Risk register

| Risk | Likelihood | Mitigation |
|---|---|---|
| `backup`-partition identity write misfires | low | verify `/proc/mtd` mapping first; fallback = re-flash identity builds |
| Hotel-portal behavior differs on real portals | medium | state machine + user-initiated portal open is portal-agnostic; bench sim covers the logic, the first real portal is the true test |
| Cudy intermediate image link rots (Google Drive) | low | download ahead of time; if dead, TFTP+UART path is documented (RESEARCH §3) |
| ImageBuilder package set too big for 16 MiB | very low | LuCI+travelmate+DoH+WireGuard ≈ 4.2 MiB compressed; built generic image 7.8 MB of 15.5 MB partition, ~7.9 MB overlay free |
| Blocklist breaks a site / slow download | low | Hagezi PRO is the "balanced" recommended tier; trusted home turns it off; fallback list while downloading; cron runs in background; `allow`/disable via LuCI if needed |
| VPN kill switch or Mullvad API fails | medium | kill switch suspended during PORTAL; `vpn.disconnect`/`vpn.forget` restore LAN→WAN; `.conf` import works offline; Mullvad setup errors surface in `vpn.error` |
| Tailscale / Pi-hole / AdGuard Home requested | confirmed impossible onboard | sizes documented (DESIGN §3.3/§4, USB-MODES); only USB extroot path |
| Both units confused for each other | zero by design | distinct SSIDs; cards match units |
