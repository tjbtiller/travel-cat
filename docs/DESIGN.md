# Travel Cat — product design

Version 1.1 · adds network hardening, performance tuning, DNS blocklist,
saved-network trust, WireGuard/Mullvad VPN (bench measurements on unit A)
Hardware basis: Cudy TR1200 v1, OpenWrt 25.12.6 (see RESEARCH.md).
Audience: non-technical iPhone users, zero support calls allowed.

---

## 0. Product thesis

> "It should set up wifi on your phone." The router behaves like an iOS app:
> one obvious status, one obvious next action, everything else reachable but quiet.

Non-negotiables:
1. The user never sees a terminal, an IP address, or a settings wall.
2. The user's entry point is a **setup card with two QR codes** (join wifi → open `travel.cat`).
3. The cat **updates itself** ("it just has to work. no fuss" —
   supersedes "cannot silently reflash itself"). One signed channel; five checks before a
   flash; the quiet hour; every setting kept; judged after the reboot and rolled back when
   not well. Nobody clicks, nobody configures — `docs/OTA.md`.
4. Cat personality in icon/mascot/microcopy; restraint everywhere else. Linear-clean.
5. **Operator credentials are never embedded.** Nothing that leaves the build contains a password to the maintainer's own networks — not baked at build, not hidden in a partition, not shipped in a seed list. A lost or stolen router must be worthless against the operator's home.

---

## 1. Per-unit identity

One firmware image for both units; identity is **baked at flash time** from a per-unit
identity file. The two identities are chosen so SSIDs can never collide,
even traveling together.

| Field | Unit A (proposal) | Unit B (proposal) |
|---|---|---|
| Cat name (display) | Cat-A | Cat-B |
| SSID (2.4 + 5 GHz, same name) | `Cat-A express` | `Cat-B express` |
| Hostname | `cat-a` | `cat-b` |
| mDNS/PWA name | travel.cat (both) | travel.cat (both) |
| Wi-Fi security | **open** — no password (users can set their own later) | same |
| Who to ask (`support`) | the owner's own text ("<name> · call or text <number>"), or empty | same |

### 1.1 Identity-injection mechanism

> **Superseded (image build pass).**
> Layer 2 is retired: `backup` is `read-only` in the 25.12.6 device tree
> (`target/linux/ramips/dts/mt7628an_cudy_tr1200-v1.dts`); `drivers/mtd/parsers/ofpart_core.c` turns that
> into `!MTD_WRITEABLE` and `mtdchar_open` refuses an RW open with `EACCES` — nothing can `mtd write` there,
> and what Cudy keeps in it is unknown. The armed guarantee is Layer 1 alone: `tools/build-image.sh` builds
> one image per unit with the identity in ROM, so first boot *and every factory reset* regenerate it (proven
> headless in `docs/IMAGE-MANIFEST.md`; one recipe, three images). Layer 1 is applied by
> `/etc/board.d/90-travelcat-identity` (identity → `board.json`, so the stock `config_generate` and
> `wifi config` write hostname, LAN address and AP SSID as the config is born) plus
> `files/etc/uci-defaults/60-travelcat-identity` (travel.cat record, LAN-only dropbear, http-only uhttpd).
> The identity-less generic image can be armed at flash with `sysupgrade -f travelcat-identity-<unit>.tar.gz`,
> but is not reset-proof.

Two layers, deliberately boring:

**Layer 1 — at image build (ImageBuilder):** `identities/unit-A.json` (or B) is copied
into the image as `/etc/travelcat/unit.json`, and `files/etc/board.d/90-travelcat-identity`
(plus the ieee80211 hotplug script and `files/etc/uci-defaults/60-travelcat-identity`)
applies it on first boot: `system.@system[0].hostname`, both radio SSIDs
(`wireless.default_radioXX.ssid`), open AP encryption (`encryption=none`, no key,
`ieee80211w=0`), and the PWA display name. uci-defaults scripts run once and delete
themselves — this is the OpenWrt-native pattern.

**Layer 2 — survives factory reset (the "armed" guarantee):** the TR1200 flash layout
has three small OEM partitions OpenWrt never touches (`debug`, `backup`, `bdinfo`, 64 KiB
each — see flash layout in RESEARCH.md). At flash time we also write `unit.json` into
the **`backup` partition**. An init script (`files/etc/init.d/travelcat-identity`) copies
it back to `/etc/travelcat/unit.json` on every boot if missing. Consequence: any factory
reset (10 s hardware reset, failsafe, PWA reset) wipes configuration but the unit
re-arms itself with its own SSID (open AP) — the user's experience always starts
at the walkthrough, never at a blank OpenWrt.

**Bench verification required:** confirm the partition index of `backup` via
`cat /proc/mtd` before writing (BUILD-PLAN step 3.4). Write with `mtd write`, read via
`dd if=/dev/mtd<N>ro`. 64 KiB is 100× more than needed.

**Wi-Fi security — design default (supersedes the PSK plan):** the router's APs
ship **open** (`encryption=none`, no key, `ieee80211w=0`), not WPA. Users can set a
Wi-Fi password later. No PSK is generated, stored, or shipped:
`tools/gen-identity.sh` emits only unit/cat/SSID/
hostname/accent (no PSK and no root_password), the repo carries
`identities/unit-A.json.example` placeholders only, and the setup card's WIFI QR is the
no-password ZXing/iOS form `WIFI:T:nopass;S:<ssid>;;` with no password text (see
setup-card.md).

*Trade-off — the CNA probe on an unconfigured unit (documented, not a reversal):*
§6 Step 0 originally chose WPA so iOS would not run its captive check on join
("WPA, not portal"). On an **open** SSID a freshly joined iPhone runs its CNA probe
(`http://captive.apple.com/hotspot-detect.html`, the same endpoint §2.2 uses) before
any uplink exists. What this image actually does: `/etc/config/dhcp` carries only the
local record `dhcp.@dnsmasq[0].address='/travel.cat/192.168.77.1'` — no
`captive.apple.com` override, no uhttpd redirect/hijack. `tc-state` enforces the
§3.1 dance by calling `dnsmasq_apply '' ''` in every non-ONLINE state, so dnsmasq
keeps only `/tmp/resolv.conf.d/resolv.conf.auto`, which has no nameservers when no
uplink is configured. `captive.apple.com` therefore does **not resolve** (no
address returned; dnsmasq has no upstream server), and the HTTP probe gets no
response at all — not a redirect and not a fake "Success". A CNA sign-in sheet is
not expected from our config, but iOS may show its "no internet" warning/behaviour
until an uplink is picked; `http://travel.cat` still resolves locally from the
dnsmasq record and loads the PWA. Once an uplink is configured (and during hotel
portals) the normal §2.2 dance applies. Bench test: join the open SSID on an iPhone
*before* configuring an uplink, watch for the iOS prompt, then scan the
`travel.cat` QR (test this on the phone).

*Setting a Wi-Fi password (implemented 2026-12-18):* Settings has a
**Wi-Fi password** row (all tiers, no admin grant needed) → in-page sheet with
show/hide + 8–63 character validation + confirmation wording that this phone will
disconnect and how to reconnect with the new password (or no password). The engine
ops `wifi.password.set` (`{password}`; 8–63 printable chars validated at tc-api and
again in `tc-state`) and `wifi.password.clear` write `encryption=psk2`,
`key=<8..63>`, `ieee80211w=0` (or `encryption=none`, no key) on every AP-mode
`wireless` section, commit wireless, bump `travelcat.config.wifi_password_rev` and
run `wifi reload`. `state.json` publishes `wifi_password_set` and
`wifi_password_rev` (never the key). Because the PWA is served over the AP, the
change is stored in `localStorage` (`tc-wifi-pw-pending`) and retried; the banner,
settings note and wait sheet tell the user to reconnect to the router's Wi-Fi with the
new password (or none) and reopen `travel.cat`; the revision clears pending only
after the engine truth lands. `20-travelcat-identity` preserves a valid user-set
`psk2` + key across hotplug/reboot/OTA instead of forcing it back to open.

*Who to ask (implemented 2026-12-20):* the identity carries a **support contact** — one line of the
owner's text, given once at `tools/gen-identity.sh --support-a "…"` in the form `<name> · call or
text <number>` — the tool refuses an instruction or a bare number, because every surface shows the
contact after *Ask* — and living only in the gitignored
identity files (`support` in `unit.json`, `TC_SUPPORT` in `unit.conf`). Every dead end names it: the
card's `Questions?` line, Settings → About this Travel Cat (§5), and the updater's three sentences
that need a person (§4.1). With no contact the app says "the person who gave you Travel Cat" — true
of every cat, and the default a public-identity image always carries, because that image is
uploaded and who to ask is the owner's own name and number.

### 1.2 QR setup-card pipeline (summary — full spec in setup-card.md)

`tools/make-cards.sh` consumes the identity files and emits, per unit: an open-network
`WIFI:` QR (`WIFI:T:nopass;S:<ssid>;;` — iOS camera joins natively, ZXing format,
RESEARCH §5), a `http://travel.cat` QR, and
an A6-printable SVG card (front: cat + names; back: QRs + one-line help). Pixel polish
comes after the hardware lands; the layout and pipeline exist today. The card names no phone
brand (any phone's camera joins and opens the guide) and ends with `Questions? <support contact>`
(§1.1, who to ask).

### 1.3 The `travel.cat` name (no IP typing)

dnsmasq carries a pinned address record on the LAN:
`uci add_list dhcp.@dnsmasq[0].address='/travel.cat/192.168.77.1'`.
The user types (or scans) `travel.cat` — resolvable only on the unit's LAN, no port,
no IP, works identically on both units. LAN subnet is **192.168.77.0/24** (rare in the
wild, avoiding the 192.168.1.x and 192.168.0.x home-router collisions that break
repeater-mode NAT loops).

---

## 2. Network engine

### 2.1 WISP/repeater via travelmate

**travelmate** owns the uplink side ([doc](https://openwrt.org/docs/guide-user/network/wifi/travelmate)):
station interfaces, prioritized uplink list, auto-retry/re-association loop, wpa-cli
wiring. Our configuration on top:

- `uplink` sections = **the known-network store**. Priority semantics:
  1. `home` (the user's own home network — learned at their first-run walkthrough via a 'this is home' action on the PWA, priority 1 thereafter; NEVER the operator's credentials — see Non-negotiable 5. Remembering any other network is a deliberate post-flash, PWA-revocable opt-in entered on the device, never provisioned at the bench)
  2. remembered hotel/other networks — priority 10+
  3. **franchise seed list** — well-known chain SSIDs (`Hilton Honors`, `Marriott Bonvoy`,
     `Holiday Inn Resort`, `Best Western`, `Hampton Inn`, `Comfort Inn`, `Quality Inn`,
     `Fairfield Inn & Suites`, `Courtyard`, `Residence Inn`, `Hyatt`, `Omni Hotels`,
     `Drury Hotels`, `Embassy Suites`) ship as auto-connect candidates in the image;
     on first association they are **promoted into the remembered list** (they stop
     being generic). Exact-match only; no substring matching.
- `travelmate` retries the list forever with backoff; the LED/PWA state machine (§2.3)
  exposes what it is doing. The user never configures travelmate directly.
- **Band discipline:** both AP radios serve `Cat-A express`. When the uplink runs on
  5 GHz, the AP leans 2.4 GHz (and vice versa) to avoid same-band half-duplex halving.
  Default: both bands on; the picker and help text steer preference (§3.4).

### 2.2 Captive portal detection + hand-off

After association (and every 60 s thereafter while not ONLINE), the engine probes
`http://captive.apple.com/hotspot-detect.html` — the exact endpoint iOS itself uses —
expecting body `Success` with no redirect:

- `Success` → **ONLINE**
- redirect / non-200 / other body → **PORTAL**, and the redirect `Location` (or the
  request URL) is captured as `portal_url` into the state file.
- no association → **OFFLINE**; associated but probe unreachable → **ASSOCIATED**.

*Implementation (2026-12-18, `tc-state`):* the engine runs a 2 s pass (1 s while a join is in
flight) and probes again on every pass while PORTAL and on `portal.check` (so the card flips
within seconds of signing in), and every 60 s
while ONLINE too — a redirect after a portal session expires is PORTAL again, a lost lease is
ASSOCIATED. A probe that does not complete (timeout, no DNS) is believed on the second
consecutive miss only; no path skips ASSOCIATED.

*A wired uplink (2026-12-20):* the stock `wan` interface, up with a default route — the hotel's
network cable in the WAN port — stands in for a station that has no lease: link and lease are
there, and the same probe judges it (ONLINE, PORTAL with that network's own sign-in page, or
ASSOCIATED with no internet). No Wi-Fi network is named (`uplink_ssid` is null) and the app says
"by cable". A leased station still decides whenever one exists. Before this the internet worked
while the app said "Not connected".

The PWA shows a **"Finish sign-in"** card in PORTAL state that opens `portal_url` in a
new tab (hotel portals need their own page; iOS may open its CNA mini-browser during
join — the card covers the cases where it doesn't or was dismissed). After sign-in the
user returns to the PWA; the probe re-runs within seconds and the card flips to the
ONLINE celebration. Never automatic-redirect (portals hijacking iframes are the classic
failure); always user-initiated, always one obvious button.

### 2.3 The internet state machine (single truth)

```
        ┌──────────────► OFFLINE ──(associated)──► ASSOCIATED ──(probe ok)──► ONLINE
        │ (lost wifi)      │                        │  ▲                        │
        └──────────────────┘                        │  └──(probe redirected)──► PORTAL
                                                    └──────(lost ipv4)──────────┘
```

- Engine: `tc-state` (BUILD-PLAN phase 4) writes the state + metadata to
  `/var/run/travelcat/state.json` every 2 s pass (1 s while joining) and on transitions:
  `{"state":"PORTAL","uplink_ssid":"Hilton Honors","portal_url":"https://…",
    "dns_profile":"adguard","dns_degraded":false,"uptime":…,"cat":"cat-a",
    "joining":null,"tier":"basic","led_night":false,"family_name":null,
    "walkthrough_done":true}`
- **Consumers:** the CGI bridge (`/cgi-bin/tc-api`) serves it to the PWA; the LED
  renderer reads it; diagnostics read it. One file, one writer, many readers.
- **Publish first, DNS second:** `https-dns-proxy`/`dnsmasq` init scripts can take 15-20 s,
  so DNS is asserted by a separate worker process that writes `dns.degraded`; the main loop
  keeps draining PWA actions and publishing connectivity state while DNS/DoH changes apply.
- **Fast user join:** `network.join` is idempotent: already online on that SSID is a no-op; a
  repeated tap while joining is a no-op unless the key changed. Otherwise the engine pauses
  travelmate (`stop` + `disable`, so its procd interface/config triggers cannot restart it
  mid-join), configures one target station on the radio the SSID was heard on, sets
  `joining`, and runs `wifi reload` in the background. When the station is associated with a
  lease the engine clears `joining` and hands back to travelmate (re-enable + start in the
  background so ONLINE publishes immediately); after `JOIN_TIMEOUT` (40 s) it clears
  `joining` and falls back to travelmate.
- **LED mapping** (white `led_1`; red power LED untouched):

| State | White LED | PWA home card |
|---|---|---|
| OFFLINE | slow double-blink (every 3 s) | sleeping cat — "pick a network" |
| ASSOCIATED | breathing (slow pulse) | cat at window — "connected, but no internet yet" |
| PORTAL | quick double-blink (every 2 s) | cat at door — "Finish sign-in" button |
| ONLINE | solid | happy cat — speed + signal chip |
| update in progress | rapid blink | progress card |

  Implemented in userspace by `tc-state`: this kernel has no pattern trigger and BusyBox on the
  image sleeps in whole seconds only, so the double-blinks run as a background ucode process that
  never blocks the engine loop; the stock trigger is detached (`trigger = none`). One line per
  state in the script holds each pattern.
  **Night mode** (Basic tier) turns the LED off entirely; state remains visible in the PWA.

---

### 2.4 Performance defaults (2026-12-18)

- **Flow offloading:** `firewall.@defaults[0].flow_offloading='1'`,
  `flow_offloading_hw='0'`. MT7628 has no HNAT/PPE (USB-MODES: no hardware NAT), so
  only software nftables flow offload exists; `kmod-nft-offload` + `kmod-nf-flow`
  already ship. Bench on unit A 2026-12-18 (offline): enabling it made fw4 create
  `flowtable ft { devices = { "br-lan", "eth0.2" } }` (0 entries, no routed traffic
  without uplink); devices come from zone physdevs. Throughput delta is still
  [UNVERIFIED] until a unit has an uplink; with 100 Mbit ports one MT7628 core
  already forwards ~94 Mbit without offload (USB-MODES), and offload frees CPU for
  USB tether / 5 GHz uplink.
- **SQM/cake:** deliberately NOT enabled. `kmod-sched-cake` on a 580 MHz single core
  costs throughput (published ~75-81 Mbit vs 94 on MT7628N, USB-MODES) and conflicts
  with flow offloading; hotel wifi is not shaped.
- **dnsmasq:** `cachesize=4096` (from 1000), query logging off (default),
  `ednspacket_max=1232` (default); one upstream DoH proxy; no `all-servers`.
- **Wi-fi (25.12 mac80211/hostapd):** 2.4 GHz `HT20` (40 MHz in 2.4 is harmful),
  5 GHz `VHT80` (unit A bench: phy1 MT7613 5 GHz ch36 VHT80 23 dBm; phy0 2.4 GHz ch1
  HT20 24 dBm; country US, no DFS). `legacy_rates='0'`, `cell_density='0'` (802.11b
  rates off, 6/12/24 basic rates; 25.12 already defaulted legacy_rates 0, set
  explicitly); WMM on by default; AP `dtim_period='3'`; beacon 100 default.
- **Unused daemons:** none beyond the stack needed (uhttpd, dnsmasq, firewall4,
  travelmate, https-dns-proxy, tc-state, cron, dropbear, odhcpd); no UPnP, no splash,
  syslog is a RAM ring buffer.

---

## 3. DNS one-click selector

Five profiles, nothing exotic:

| Profile | DoH endpoint | Plain fallback | Blurb (PWA) |
|---|---|---|---|
| **AdGuard** *(default)* | `https://dns.adguard-dns.com/dns-query` | 94.140.14.14 / 94.140.15.15 | Blocks ads & trackers |
| Cloudflare | `https://cloudflare-dns.com/dns-query` | 1.1.1.1 / 1.0.0.1 | Fast, privacy-focused |
| Google | `https://dns.google/dns-query` | 8.8.8.8 / 8.8.4.4 | Reliable, big network |
| Quad9 | `https://dns.quad9.net/dns-query` | 9.9.9.9 / 149.112.112.112 | Blocks malware sites |
| **Router's own** | — (uses DHCP-learned DNS) | — | Whatever the network gives us |

**Implementation (`tc-state`, since 2026-12-22):** the resolver on :53 (the stock dnsmasq:
travel.cat, the trusted https name, the probe pins, the cache, DHCP) is **never restarted
after its boot start** — until then every forwarder change, probe-pin flip and blocklist
change restarted it, six starts in the first four and a half minutes on a booted cat, each
one seconds without the cat's own names. It is only reloaded (SIGHUP: the listener stays
bound) when a file it serves changes, and it forwards to exactly one place, one line in its
servers file: the **blocker** while a blocklist protects, else the **selector**. Behind it,
on loopback only, `/etc/init.d/tc-dns` runs four processes with one job each:
- **forwarder** (`:5302`) — the network's own DNS: netifd's `resolv.conf.auto`, which
  dnsmasq follows by itself. Engine or no engine, public names answer from the first moment
  an uplink is up.
- **selector** (`:5301`) — one forwarder from its servers file, re-read on SIGHUP:
  `https-dns-proxy` on `127.0.0.1:5353` while a profile is active (plain fallback IPs ride
  **inside** the DoH client's bootstrap), else the forwarder ("Router's own", §3.1's
  portal dance, §3.2's degraded fallback). The engine swaps the line whole — one reload,
  never a moment without an upstream — and switches the proxy in only once it is listening.
- **blocker** (`:5300`) — the blocklist, a conf-dir (§3.3). dnsmasq reads a conf-dir at
  start only, so a new list restarts *this* process while the resolver goes round it: public
  names keep resolving, unblocked for those seconds.
- **doh** (`:5353`) — `https-dns-proxy` itself, **one instance, the active profile**, its
  endpoint in `/var/run/travelcat/dns-doh.conf`, there only while the cat is ONLINE. The
  package's own init script never runs: it rewrites `dhcp.@dnsmasq[0]` and restarts dnsmasq
  whenever it runs (start, stop, reload, its interface trigger), the second writer §9
  forbids — `61-travelcat-net` takes its boot link away and empties its configuration.
An encrypted profile is only switched in after its endpoint has answered a real RFC 8484
query (sent straight at the plain IP); the §3.2 watchdog asks that same question every 60 s,
and once more on the next pass after any change. The first-run probe pins are an additional
hosts file (`/tmp/hosts/travelcat-signpost`). Nothing here is written to uci at runtime: a
change to the resolver's uci section changes its anonymous section id, which under procd is a
restart. In the log the resolver is `daemon.info dnsmasq`, the helpers `local1.info dnsmasq`.

**The cache follows the path.** The resolver forgets what it has learned whenever where
public names go next changes: the selector's line (DoH and the network's DNS trade places,
§3.1, §3.2) or a new state (another network's answers, or no uplink). A captive portal's DNS
answers with its own page until the user has signed in; cached for its TTL, that answer would
keep sending the LAN to the portal after the cat is online again. Another endpoint behind the
same line (a new DoH profile) changes nothing the resolver learned from, and costs it nothing.

**So the resolver is reloaded only for a cause, one reload a cause, and never without one.**
Three causes, each one line in the engine's log beside the reload it explains:
- a **forget** — once a worker pass that changed the state, the path, or both (PORTAL to
  ONLINE changes both and is still one): `the resolver forgets the answers of the path it
  left`. A reload that same pass makes for its own file is that forget: the next two.
- a **signpost flip** — the pins go up or down (`portal signpost on|off`).
- a **route flip** — the resolver is sent round the blocker while it loads a list, and back
  through it when it answers; a list replaced in place is two.

Why one reload, not two, for a transition that moves both the state and the selector: it is
one cache, emptied once. Why a route flip is its own reload: a file the resolver reads
changed, and it must read it again. The simulator holds the engine to this as an identity
over a whole scenario — reloads = forgets + signpost flips + route flips — with no baseline
to race.

**An engine that comes back adopts what it finds.** After a restart the helpers, the
selector's line and the proxy behind it are what the last engine left; the new one raises
what is down (`tc-dns start` at its start) and re-asserts nothing that is already right.

**The cat's own names are answered in both families, by the resolver itself.** `travel.cat`
and the trusted https name are `address=` records with `address_as_local`, so the stock
init writes a `local=` line beside each: the A record is served by the resolver, the AAAA
question gets a local NODATA, and nothing is forwarded for them. Forwarded, that question
was answered only while an uplink answered, and refused or left waiting when none does —
and the image's own resolver library fails a whole lookup on such an answer, A record or
not. A cat with no uplink is the family's main case. The option is the image's boot
configuration (§3's "nothing here is written to uci at runtime"); an engine that finds a
resolver configured by an earlier release puts it right once, as it does the forwarders.

### 3.1 The portal-vs-privacy dance

Encrypted DNS can hide a captive portal's hostname resolution from itself — the classic
"connected but nothing loads" trap. Rule: **during PORTAL (and while ASSOCIATED), DNS is
always DHCP-learned and the DoH proxy is stopped; on transition to ONLINE the chosen
profile is re-asserted.** State transitions trigger this; the profile choice itself is
stored in `/etc/config/travelcat` and is never lost.

### 3.2 Fail-closed-ish default

A watchdog probes the active DoH endpoint every 60 s (single small query). Two
consecutive failures → the selector sends public names to the forwarder (the network's
DNS) instead of the proxy **and sets
`dns_degraded:true`** in state.json. The PWA shows a persistent amber chip:
"Private DNS unreachable — using the network's DNS until it recovers." When the DoH
endpoint recovers, the proxy is re-asserted and the chip clears. The user sees a
notice, never a dead internet.

### 3.3 DNS blocklist — Hagezi Multi PRO + TIF Mini

Goal: an auto-updating blocklist that protects from spyware,
malware, ads, and theft. Feasibility on TR1200 (128 MB RAM, 16 MB flash, ~7.9 MB overlay
free, 580 MHz single core; measured on unit A):

- **AdGuard Home** (33.3 MB installed Go binary + data) and **Pi-hole** (LAMP/Docker
  stack) cannot ship onboard. AGH's compressed package alone is 10.8 MB on a 15.5 MB
  firmware partition where ~7.9 MB overlay is free; Pi-hole has no OpenWrt MIPS fit.
  They are possible only on a **USB extroot** (USB stick + block-mount; USB-MODES). Not
  shipped; nothing fakes them.
- OpenWrt 25.12 candidates from the real mipsel_24kc index: `adblock` 31 KB apk but
  pulls gawk/coreutils-sort/rpcd; `adblock-fast` 31 KB apk (deps curl/ucode already
  present); `banip` 39 KB (IP lists, gawk/rpcd). We chose a thin in-tree manager
  (`/usr/bin/tc-blocklist`, shell+curl+awk, no extra package) so one controller
  (`tc-state`) manages the dnsmasq link, restarts, trust gating and fallback;
  `adblock-fast` remains the compatible fallback if upstream feeds are wanted later.
- **Lists chosen:** HaGeZi Multi PRO (236,496 domains: ads, trackers, telemetry,
  phishing, malware, scams, fakes, cryptojacking) + HaGeZi Threat Intelligence Feeds
  mini (126,367 domains: live malware/phishing/C2 feeds), both in ready-made dnsmasq
  `local=/domain/` format. ~363k entries ⇒ ~6 MB dnsmasq RSS measured (baseline
  1,232 kB; 50k = 3,908 kB; 150k = 5,660 kB; 300k = 5,816 kB VmRSS on the box).
- **Memory/storage:** live list is downloaded to `/var/run` (= /tmp, RAM) — no flash
  wear; daily cron `37 4 * * * /usr/bin/tc-blocklist update` (`--compressed`, ~10 MB
  raw / ~2-3 MB wire) plus on-demand when first ONLINE without a live list. Bundled
  flash fallback `etc/travelcat/blocklist-fallback.domains.gz` (81 KB, 9,927 sampled
  threat domains from PRO + TIF Mini, materialized into RAM) protects while offline /
  while the full download completes.
- **Gating (trust):** blocklist active only when ONLINE on an **untrusted** uplink
  (`protection: strict`). Paused (`paused`) in OFFLINE/ASSOCIATED/PORTAL so captive
  portals can never be blocked; off (`lenient`) on a **trusted** saved network (home)
  for max speed. `tc-state` owns the `/var/run/travelcat/dns-block.d/travelcat-block`
  link and restarts the blocker (/etc/init.d/tc-dns) behind the resolver's back — the
  resolver on :53 is never restarted for it; while the blocker loads, public names still
  resolve, unblocked. `/usr/bin/tc-blocklist` fetches and validates (checks ≥50k
  PRO entries, ≥30k TIF entries, every upstream line `local=/[A-Za-z0-9._-]+/` or `#`/blank)
  and rewrites each line into the blocker's form, `address=/domain/0.0.0.0`: **a blocked
  name answers 0.0.0.0 from the cat's resolver, a plain name answers normally** — one
  lookup shows a loaded list. (Until 2026-12-22 the link went to `/tmp/dnsmasq.d`, a
  directory the stock init never names — it generates `conf-dir=/tmp/dnsmasq.<section>.d`
  — so the list never loaded on any image.)
- **The route follows what is up; the worker never waits on the blocker.** The resolver is sent
  through the blocker only on a pass that finds it listening (a listener the restart itself did
  not leave behind: a new socket), never because it was asked for — so a blocker that does not
  start leaves public names answering, unblocked, instead of pointing the resolver at nothing.
  A start is issued and the next passes look (`BLOCK_WAIT` = 240 s before it is given up): the
  worker stays free to swap the selector for a portal or restart the proxy meanwhile. A blocker
  that did not come up is not restarted again inside `BLOCK_RETRY` (60 s) — and neither is one
  that fell within moments of coming up (the same backoff); one that served a while and died is
  restarted at once. A list that does not load leaves the cat unblocked on that path until the
  next list or the next ask.
- Live state in state.json: `blocklist: {active, source: live|fallback|off, entries}`.

---

## 4. Security posture (untrusted by default; trusted home = lenient)

- **Trust model:** every saved uplink (travelmate SSID) has
  a persisted `trusted` flag in `/etc/config/travelcat` (`config saved`), default
  **untrusted** for new networks; `network.join` keeps an existing choice;
  `network.forget` removes it. `GET state` exposes `saved_networks[]`
  (ssid/trusted/current) and marks each scan row `saved`/`trusted`; `POST
  network.trust.set {ssid,trusted}` changes it live (no reboot). Effect on the
  connected uplink:

  | uplink | protection | DNS blocklist | DNS lock / firewall |
  |---|---|---|---|
  | untrusted (default) | strict | Hagezi PRO + TIF Mini ON | armed |
  | trusted (home) | lenient | OFF (max speed, fewer false positives) | armed |
  | not ONLINE (offline/associated/portal) | paused | OFF (portal safety) | baseline |

  The firewall baseline never weakens on trusted networks; trust only relaxes
  filtering. The earlier "home-mode stricter posture" idea is superseded: home is the
  *lenient* network, every other network is the hostile one. `uplink_trusted` in
  state.json is true/false/null.
- **Firewall hardening (61-travelcat-net, idempotent; also runs after a keep-settings
  upgrade so an old firewall config is migrated):** wan/wwan zone input REJECT
  (established/related only; travelmate adds `trm_wwan` to wan), forward DROP, masq;
  inbound rules only DHCP renew/reply, MLD and essential ICMPv6 (no echo-request);
  Allow-Ping, Allow-IGMP, Allow-ICMPv6-Forward and IPSec/ISAKMP removed. Defaults:
  `syn_flood=1`, `drop_invalid=1`, `tcp_syncookies=1`, software `flow_offloading=1`
  (§2.4). No UPnP (package absent). Admin + PWA stay LAN-only: uhttpd listens on
  0.0.0.0:80 but the wan zone input REJECTs; dropbear is bound to `lan` and is key-only — password
  auth off, no root password exists, `/etc/dropbear/authorized_keys` is exactly the owner key list
  the image bakes (`63-travelcat-root`, re-asserted after every first boot and keep-settings
  upgrade; FLASH-CHEAT §4).
- **DNS lock:** `dns_lock_tcp`/`dns_lock_udp` redirects DNAT all LAN port-53 traffic
  to the router's dnsmasq (nft redirect, both families); `block_dot` rejects LAN
  TCP/UDP 853 (DNS-over-TLS) to any destination. DNS-over-HTTPS on 443 cannot be
  blocked without breaking HTTPS; the blocklist covers known DoH domains and the
  router's own DNS is encrypted (DoH) regardless. Documented limit, not hidden.
- **VPN WireGuard + kill switch (2026-12-18):**
  - **Tailscale**: OpenWrt `tailscale` 1.106.4-r2 (mipsel_24kc) is 10.8 MB apk /
    **33.3 MB installed** (+ `kmod-tun`) vs ~7.9 MB free overlay — **cannot fit
    onboard**; only on USB extroot with a ≥64 MB stick (USB-MODES). Not shipped, not
    faked.
  - **WireGuard**: native kernel `kmod-wireguard` + `wireguard-tools` fits (~215 KB
    compressed with ip-tiny + chacha20poly1305/curve25519/udptunnel4/6; image grows to
    ~7.8 MB). Profiles are netifd `wireguard` interfaces (`wg_<id>`, metric 10,
    auto 0) + metadata in `travelcat` (`config vpn`); keys live only in
    `/etc/config/network` (0600). Two non-tech flows: import a standard `.conf`
    (`vpn.import`, home router/app or a downloaded Mullvad file) and Mullvad with
    only the 16-digit account number (`vpn.mullvad.setup`: router generates keypair,
    POSTs account+pubkey to `https://api.mullvad.net/wg` → tunnel address, picks a
    relay from `api.mullvad.net/public/relays/wireguard/v1/`, auto country
    us/ca/gb/de/nl/se/fr/jp/au). Account number and key are never logged or stored in
    travelcat.
  - **Kill switch:** while a profile is active AND ONLINE, firewall forwarding
    `lan_wan` is disabled and `lan_vpn` enabled (zone `vpn`, masq=1). Disconnect/forget
    restores `lan_wan`. During PORTAL the kill switch is suspended so the captive
    portal sign-in page loads; it re-arms on ONLINE. netifd never auto-brings a wg
    interface; tc-state brings it up only when ONLINE and reconnects the saved active
    profile after boot. VPN state lives in state.json (`vpn` object).
  - Router DNS queries ride the tunnel when the default route (metric 10 < trm_wwan
    100) points into wg; a provider-pushed DNS address in an imported .conf is
    ignored (router keeps its own DoH profiles/blocklist).
- **Admin model — "physical presence":** the TR1200's side **mode slider** (EV_SW
  `BTN_0`, see DTS in RESEARCH.md) is the admin grant: `files/etc/rc.button/BTN_0`
  (the file name is the binding: the image's button driver reports a button by the name its
  table gives the code — `BTN_0` — never by the DT label `mode`, and procd execs
  `/etc/rc.button/%BUTTON%`; `tools/slider-binding.py` reads the name out of the built image)
  creates/touches `/var/run/travelcat/admin.token` on `pressed` (60 s TTL by mtime)
  and removes it on `released` — unless the slider was only flipped (pressed and
  released inside 2 s): a flip is a tap, and keeps its whole 60 s. `tc-state` and `tc-api` treat a fresh
  token as the grant; `state.admin` publishes `{unlocked, seconds_left}` (PWA shows
  "Admin unlocked by switch — 60 s"). Admin-gated ops are `tier.set` to `advanced`
  and the destructive `storage.enable` / `library.enable`; both `tc-api` (immediate
  refusal) and `tc-state` (defence in depth) enforce it. No install is gated: a manual
  `update.install` / `ota.install` and an `extras.install` from the signed channel need
  no grant, because each installs only what the release key signed (usign; apk's own
  package signatures) — the signature is the security boundary, not the switch. Every
  admin sheet (Advanced, USB storage, Library) waits for the switch the same way:
  `admin.request` polled every 300 ms, so a flip is caught as it happens, with no
  deadline of its own (after 8 s it says how to re-arm a slider left on; after 5 min
  it asks for one more tap). Queued is not applied — the engine takes an action a tick
  later and drops it without a word when the slider went back first — so Advanced is
  announced only once the cat's own state says so, and a format the engine never
  started is said out loud, with the same button to try again. Rationale:
  non-technical users get zero passwords;
  a guest on the LAN still cannot damage the router without **physical** access;
  holding the slider on and sliding back cancels early. The reset button keeps its 10 s factory-reset
  semantics (re-arming identity per §1.1).
  *Emergency support path:* root login password, set at first boot, stored on the
  **operator's private record only** (never the setup card), for maintainer-driven
  remote-assist via travel.cat → "call support" flow (roadmap: Tailscale, v2).
- **No UPnP** (miniupnpd absent from the image), **guest isolation off** — one family
  SSID; `isolate=0`, client-to-client allowed (AirPlay across rooms is a feature).
- **Station MAC policy:** per-network **stable-random MAC** — seeded by SSID hash
  (`macaddr` override per uplink). Known nets keep a stable identity (portal sessions,
  hotel billing sticks); brand-new networks get a fresh random identity per network,
  never a global static (privacy across hotels), never per-connection random (breaks
  portal sessions). iOS-privacy-equivalent, without the session breakage.
- **ntp + timezone:** sysntpd client enabled, DHCP time info accepted; timezone is set
  **from the user's browser** during the walkthrough (`Intl.DateTimeFormat().resolvedOptions().timeZone`
  → `system.@system[0].zonename`/`timezone` mapping table) — no geo-IP needed, works
  in airplane mode. Until that step exists the image sets a zone of its own (2026-12-20):
  `70-travelcat-migrate` (schema 3) replaces the stock `GMT0` (and drops the stock
  `zonename 'UTC'`, which a later image with zoneinfo aboard would follow instead) with US Mountain time as a POSIX
  rule, `MST7MDT,M3.2.0,M11.1.0` — the image carries no zoneinfo package, so there is no
  `zonename` — once, at the first boot of a new ROM, and never touches a zone set afterwards.
  Before it the "quiet hour" and every cron line ran on UTC: 03:00 UTC is the evening in the
  United States (docs/OTA.md §3.1).

### 4.1 Update policy — "it updates itself, and never makes things worse"

*Supersedes the earlier policy ("never blind, never mid-trip", one-click updates).
Full design, schema, contract and procedures: `docs/OTA.md`.*

- **One signed channel carries everything.** Upstream OpenWrt point releases are rebuilt into
  the Travel Cat image and published there; every Travel Cat change rides the same rebuild.
  A device asks "is there a newer Travel Cat" — a `build_id` in a usign-signed manifest answers.
  `apk` package upgrades are not a path: a release's feed is frozen, fixes come as the next
  point release, i.e. as an image.
- **Nothing flashes unverified.** Signature against the key in ROM; build newer than the
  running one, never one this cat rolled back from; the board matches; size and sha256 as
  signed; `sysupgrade -T` (the image's own validator). `sysupgrade` then runs **keeping the
  configuration** — never `-n`, never `-F`: cat name, joined networks and their keys, every
  setting survive (the keep list in `files/lib/upgrade/keep.d/travelcat` is the cat's
  own state — `/etc/config/travelcat`, `/etc/travelcat/ota-state.json`, the per-unit
  identity `/etc/travelcat/unit.conf` and `/etc/travelcat/unit.json`,
  `/etc/travelcat/storage-state.json`, `/etc/travelcat/extras-state.json` and
  `/etc/travelcat/library.auth`; `version.json`, `ota.pubkey` and the blocklist
  fallback must come from the new ROM).
- **Never mid-trip, never surprising.** The nightly pass waits for a synced clock, runs in the
  quiet hour (default 03:00 local, a minute of its own plus 0–9 random minutes), and skips a
  cat whose walkthrough is unfinished, one whose user is in a captive portal or has the app
  open, one with an update already in flight, or one with no uplink (it tries again next night).
- **Judged after the reboot.** Within 15 minutes the new image must come up healthy by itself
  (engine writing its state, app served, `travel.cat` resolved, an AP up — the uplink is never
  judged). If it does not, or it keeps rebooting, the updater goes back to the previous
  release from the channel and withdraws the bad build for that cat. The hardware has one
  firmware partition and no dual boot, so an image that does not boot at all is the one case
  software cannot undo: that is Cudy's u-boot TFTP recovery (RESEARCH §4).
- **The PWA shows, never nags:** "Up to date · checked <when>", "Update available" with a
  *Check now* link, an *Update now* button (the same verified step, now) and an *Auto-update*
  switch (on). A failure is one calm sentence, never a modal (§5, `docs/OTA.md` §5).
- Nobody operates it: an hourly timer on the build host rebuilds for a new 25.12.x, runs all
  three simulators, publishes to `beta` and promotes to `stable` after a soak
  (`tools/watch-upstream.sh`).

---

## 5. Settings tiers

Hidden, not deleted. Tier stored in `/etc/config/travelcat`; switching tiers is a
single toggle in Settings (Simple↔Basic free; Advanced requires the slider admin grant
and shows a "you can always come back" note).

**Simple (default)** — the whole app for 95% of users (UX pass 2026-12-18):
- Home: internet status card (state machine §2.3), install row (`Install app` where the
  browser can really install, else `Add to Home screen`; hidden once standalone),
  connection banner + automatic recovery
- Connect to a network (the picker, §3.4 wireframe; in-page password sheet with
  show/hide + validation, no `prompt()`)
- Settings: Experience level picker, Internet helper (5 DNS profiles), Forget current
  network (when connected), Restart Cat-A
- Saved network trust (every saved-network entry and scan row carries a Home/Strict
  trust chip; tap it or the row → Home/Public sheet; `network.trust.set`; §4) and the
  plain-language VPN screen (Home WireGuard `.conf` import + Mullvad
  account number setup, connect/disconnect, `vpn.*` ops; §4)
- **Protection & VPN UI (2026-12-18):** Home rows **Protection** and **VPN** open plain-language
  screens. Protection shows Strict ON / Home · lighter / Paused, live-or-fallback blocklist
  entries, an explainer (spyware & malware, phishing & scams, ads & trackers) and
  "Update blocklist now" (`blocklist.update`); onboarding stays short with no protection setup
  — untrusted networks are protected automatically and trusted home networks are lighter.
  Saved networks list on the Wi-Fi picker (tap to toggle Home vs Public in a confirmation
  sheet); saved scan rows carry a `Home`/`Strict` chip. VPN lists saved profiles (provider,
  name, Connected/Connecting/Off, Connect/Disconnect, Forget); adding Mullvad asks only for
  the 16-digit account number and optional country, and Home VPN accepts a pasted or uploaded
  WireGuard `.conf`. The kill-switch note is in plain words, and Tailscale is an honest
  "needs a USB stick" disclosure (not a toggle). All sheets share the visualViewport-scroll
  engine, plain error/loading states, and 320×300 scroll reachability. Net-contract pass:
  Protection shows the last successful blocklist update (`blocklist.updated`), disables
  Update with "Updating…" while `blocklist.busy`, and surfaces `blocklist.error` in plain
  words. VPN surfaces terminal connect failure (`vpn.state:error`, `failed_id`) as
  "Couldn’t connect" with the failed profile marked "Didn’t connect" and a "Try again"
  action, and Home VPN correlates `vpn.import` via the returned `request_id` /
  `vpn.action` busy → done/error instead of guessing from profile lists.
- Show me around again (walkthrough replay)
- **About this Travel Cat** (2026-12-20), the last group of Settings on every tier: the version
  (by name, then when it was built, in the phone's time zone) and **who to ask** — the identity's
  support contact, or "the person who gave you Travel Cat"; with a contact, *Given by* shows it too
- **A next step where a recipient used to be stuck** (2026-12-20): a picker that opens empty looks
  for networks by itself — at most once a minute, remembered on the phone, and never from behind
  the walkthrough, where its warning would be out of sight — and says the phone may
  reconnect briefly, because the scan knocks it off the cat's Wi-Fi; the button is *Look again*. A
  cat that cannot be reached gets "Make sure your phone is connected to <cat>'s Wi-Fi" after about
  ten seconds; *Connected, but quiet* offers *Pick a network* after about twenty; a join that fails
  says it may be the password, or a sign-in or security type the cat cannot use

**Simple** also shows Settings → **Wi-Fi password** (open → WPA2-PSK on both bands,
validate, confirm, change, or revert to open) with link-drop-safe pending + rejoin
hint (§1; ops `wifi.password.set` / `wifi.password.clear`). This lives in Settings
for every tier so a non-technical user can set their own router password.

**Basic** (+):
- Status light switch (right/on = light on, left/off = Night off, iOS UISwitch
  convention; optimistic single-tap guarded against stale polls; `led.set`)
- Software update: "Up to date · checked <when>" / "Update available", *Check now*, *Update now*,
  the auto-update switch (`ota.check` / `ota.install` / `ota.auto`; neither a manual
  `ota.install` nor the cat's automatic nightly update needs an admin grant — the signed
  manifest is the gate).
  *(UI piece pending — `docs/OTA.md` §5 has the contract; it belongs in Simple: a user never
  opens Basic to learn the cat is current. The old package-list ops `update.check` /
  `update.install` are superseded and go with it.)*
- **Still to build from the design:** AP channel / bandwidth, band toggles, timezone
  override, hotel-network tips card, speed chip.

**Advanced** (+):
- No LuCI link: the image ships LuCI's files but no interpreter that runs them, so the PWA offers no
  way in and `/luci/` is absent (`tools/simulate-firstboot.sh http` asserts both)
- **Needs the physical side switch** (`admin.request`): flip the side mode slider, the
  `/etc/rc.button/BTN_0` handler writes the 60 s admin token, `state.admin.unlocked` shows
  the countdown, and `tier.set` to `advanced` is accepted only while the grant is live.
- **Still to build from the design:** firewall zone summary, MAC-policy override,
  identity re-arm / reset from the PWA (the PWA reset scaffold was removed in the UX
  pass rather than posted to an absent action), travelmate log download.

Everything else (vlan, packages, DDNS, etc.) is simply absent from the PWA. There is no LuCI to
fall back to: the image carries its files without the uhttpd interpreter that runs them.

---

## 6. UX: the user's first five minutes (walkthrough script)

Walkthrough runs ONCE per "armed" device (flag in `/etc/travelcat/state`; cleared by
re-arm §1.1). *(2026-12-14: the flag is the uci option `travelcat.config.walkthrough_done`,
set by `tc-api ?op=walkthrough.done` and committed — a factory reset drops it with the rest of
`/etc/config`.)* *(2026-12-21: handing a configured cat to a new home is the admin-gated
`walkthrough.restart` op: it sets `travelcat.config.walkthrough_show=1` — the engine then
publishes `walkthrough_done=false`, so the PWA and the first-run signpost show setup again
pre-filled — and forgets the saved uplink. The flag itself stays 1 so the updater's
"unfinished walkthrough" gate never skips the nightly pass on a cat waiting for its person;
`walkthrough.done` clears the signpost.)* It is a full-screen overlay in the PWA; every step has a cat mascot
moment and exactly one primary action. Skippable where marked.

```
BEFORE THE BOX IS OPENED (bench side, BUILD-PLAN §6)
  device flashed → identity armed → walkthrough done on bench → re-arm
  → card printed → boxed.

STEP 0 — physical: plug in USB-C power, open camera, scan big QR on card
        ┌──────────────────────────────┐
        │   (card back)                │
        │  ▄▄▄▄▄  ← wifi QR (Cat-A)    │
        │  ▀▀▀▀▀                       │
        │  ▄▄▄▄▄  ← travel.cat QR      │
        │  ▀▀▀▀▀                       │
        └──────────────────────────────┘
  iPhone joins `Cat-A express` natively from the open WIFI QR (no password). With no
  uplink configured yet, iOS's CNA probe to captive.apple.com cannot resolve (no
  upstream) and this router serves no portal redirect or fake Success, so expect at
  most an iOS "no internet" note, not a sign-in sheet — see
  §1 trade-off; bench-test on the iPhone. Second QR opens Safari on travel.cat (local
  dnsmasq record works without an uplink).

STEP 1 — "Hi. I'm Cat-A."  (auto-opens; walkthrough banner)
        ┌──────────────────────────────┐
        │        ╭──────╮              │
        │        │ ◕  ◕ │  ← mascot    │
        │        ╰─  ω ─╯              │
        │   Hi! I'm Cat-A, your        │
        │   travel cat. 2 min?         │
        │                              │
        │   [  Let's go  ]             │
        │   (skip for now)             │
        └──────────────────────────────┘

STEP 2 — rename (optional, skip-able)
        ┌──────────────────────────────┐
        │  What should I call you?     │
        │  ┌────────────────────────┐  │
        │  │ Family name…           │  │  ← greeting personalization only;
        │  └────────────────────────┘  │     SSID unchanged (cards match!)
        │  [ Continue ]  (skip)        │
        └──────────────────────────────┘

STEP 3 — pick your internet helper (DNS; default pre-selected)
        ┌──────────────────────────────┐
        │  Choose how I filter the     │
        │  internet:                   │
        │  ◉ AdGuard   blocks ads      │
        │  ○ Cloudflare  fast+private  │
        │  ○ Google    reliable       │
        │  ○ Quad9     blocks malware  │
        │  ○ Router's own  no filter   │
        │  [ That's fine ]             │
        └──────────────────────────────┘

STEP 4 — connect somewhere (the picker; can be done at home NOW)
        ┌──────────────────────────────┐
        │  Pick a wifi network:        │
        │  ▂▄▆ HomeNetwork      ▸ ✓   │  ← saved home network
        │  ▂▄▆ CoffeeShop_Free  ▸      │
        │  ▂▄_ Airport_WiFi     ▸ 🔒   │
        │  …signal bars = 4 levels     │
        │  [ Scan again ]              │
        │  ─────────────────────────   │
        │  (no internet yet? that's ok)│
        └──────────────────────────────┘
        → PSK prompt if needed → portal card if PORTAL (§2.2)

STEP 5 — celebrate
        ┌──────────────────────────────┐
        │        ╭──────╮              │
        │        │ ^  ^ │              │
        │        ╰─ ω ─╯  +confetti    │
        │   You're online! 🎉          │
        │   Add me to your home screen:│
        │   Share ⎋ → "Add to Home"    │
        │   [  Done  ]                 │
        └──────────────────────────────┘
        (Install step: iOS Safari get Share → Add to Home Screen (the classic A2HS
         card) — a full-screen app even on plain http. Chrome/Android gets a one-tap
         Install via beforeinstallprompt only on a secure origin; on the router's plain
         http it gets the honest Create-shortcut path, which opens in a Chrome tab (§7).
         The icon appears — Travel Cat logo. After this, everything lives in the PWA;
         `#row-install` hides once standalone/installed.)
```

(2026-12-20) STEP 5 also says, for as long as the cat's own Wi-Fi is open — and never again
once a password is on: "Travel Cat's Wi-Fi has no password, so anyone nearby can use it. To add
one later: Settings → Wi-Fi password." The walkthrough never said so before.

**Failure-path wireframe (no networks found / wrong PSK / portal):** same card layout,
single amber note + one retry button; never a red wall of error text. The cat looks
"concerned" (ear tilt) — personality carries the error, not stack language.

---

## 7. PWA

- **The trusted origin (HTTPS pass 2026-12-19):** the router also serves the PWA on
  **https://travelcat.tyler-browning.com** — the fix for everything the http origin cannot
  have (service worker, Chrome's real one-tap install, zero-warning standalone). The name
  is a public DNS A record → `192.168.77.1`, DNS-only (a private IP in public DNS on
  purpose: it resolves only where the PWA is reachable). The cert is a real Let's Encrypt
  one, issued OFF-BOX by ACME DNS-01 through the existing Cloudflare API token
  (`tools/tls-cert.sh`; acme.sh user-space on the laptop; no port ever opens on the cat).
  The cat's dnsmasq pins the name to itself (`61-travelcat-net`), so phones on its own
  LAN resolve it and the cert matches with no uplink; over Tailscale the same record
  routes to the cat. uhttpd listens on :443 while the cat holds the pair (`tc-tls`, run
  by `64-travelcat-tls`; firewall allows LAN 443; `redirect_https=0` — **no redirect**:
  `http://travel.cat` stays the always-working fallback and the PWA is identical on both
  origins). The install surfaces keep telling the truth per origin: where the browser
  cannot install (Android/desktop on http) they point at the trusted address — "Best
  experience: open travelcat.tyler-browning.com/travelcat/", a plain link; iOS gets no
  hint (its Add to Home Screen is already full-screen on either address).
  **Key handling:** ONE pair for every cat (each is 192.168.77.1 on its own LAN), kept in
  `~/.config/travel-cat/tls/` like the unit identities and never committed. Its halves do
  not travel alike. The **key** is baked only into a real-identity image (`A`, `B`), which
  is flashed by cable and never uploaded: it re-arms after a factory reset like the
  identity, and `tools/ota-lib.sh` refuses it at the one upload choke point, whatever name
  it wears. The **cert** is public and rides in every image, the channel's included. A cat
  keeps its pair across an upgrade (keep.d), so: a cable-flashed cat has https from its
  first boot; a cat on the channel image has it once the owner pushes the pair
  (`tools/tls-push.sh`, one command over SSH — LAN or tailnet); anyone else's build has
  http only, which is inherent, because nobody else may hold this key. **Renewal:** LE
  certs last 90 days. The key never changes, so a renewal is only a new cert in the next
  release: at the first boot of a new ROM `tc-tls` takes the ROM's cert over the kept one
  when it is for this cat's key and strictly newer with time left — judged on the cat with
  BusyBox awk, there being no openssl there — and leaves anything else alone (a rotated key
  that was never pushed to this cat above all). `tools/tls-cert.sh` renews below 30 days
  and makes acme.sh keep the key (read from its source, not its help: `--issue --force` and
  `--signcsr` both MINT A NEW key; only `--renew` keeps one). `tools/publish-ota.sh`
  refuses a release whose cert has less than that left. Rotating the key is a different
  operation with an order of its own: push the new pair to every cat *before* publishing.
- **Stack:** vanilla HTML/CSS/JS, no build toolchain (complexity budget: 128 MB RAM
  class hardware; RESEARCH verdict). Served by uhttpd from `/www/travelcat/`; the only
  dynamic bit is `/cgi-bin/tc-api` (shell CGI returning state JSON / accepting actions).
- **Install as app (UX pass 2026-12-18):** `web/manifest.webmanifest` now pins
  `id`/`start_url`/`scope` to `/travelcat/` (the path uhttpd actually serves; `/` only
  redirects), `display: standalone` + `display_override`, maskable 192/512 icons
  alongside the any icons, and three screenshots (two narrow, one wide). The home
  screen has an install row (`#row-install`, hidden once standalone/installed); the
  walkthrough finish step includes the install guidance. **iOS Safari on plain
  http://travel.cat:** Share → "Add to Home Screen" works right now — the
  `apple-mobile-web-app-*` meta tags, opaque `apple-touch-icon` and title give it a
  standalone full-screen app with the Travel Cat icon, no app store. **Chrome/Android
  over plain http cannot install an app — at all.** Verified 2026-12-19 in Chrome 159
  (`tools/simulate-web.mjs` §P) and in Chromium's source: Chrome parses this manifest
  with zero errors, and its install check reports exactly one blocker on a plain-http
  non-localhost origin — `not-from-secure-origin`. No service worker is required for
  install (Chrome dropped that rule in 108/112) and none can exist there anyway,
  since service workers need a secure context. The only thing "Add to home screen →
  Create shortcut" makes on such an origin is a shortcut, and Chromium forces every
  shortcut to `display: browser` ("Shortcuts always open in a browser tab") — no
  manifest member, viewport meta or `apple-mobile-web-app-capable` changes that. So
  the row and the walkthrough tell each platform the truth: on iPhone "Install app —
  opens full screen, like an app"; on Android over http "Add to Home screen —
  shortcut, opens in Chrome" with the current Chrome menu path. The one-tap "Install
  app" copy appears only once Chrome has really fired `beforeinstallprompt` (a secure
  origin). `sw.js` (`travelcat-shell-v4-<build_id>`) caches the static shell
  network-first for navigations, cache-first for assets, and bypasses `/cgi-bin/`
  (live state); `build-image.sh` stamps `?v=<build_id>` on `css/app.css` and
  `js/app.js` in index.html and the SW shell list so a phone's heuristic HTTP cache
  (uhttpd sends no Cache-Control and squashfs mtimes are fixed) cannot keep an old
  app.js across reflashes; `sw.js` registers only when `isSecureContext` and is
  therefore inert on-device until fronted by TLS (the router is the server —
  offline shell cache is a future-TLS nicety; documented, not an oversight).
  `go()` updates history and calls `route()` synchronously, never relying only on
  the hashchange event to open Protection/VPN/Library. v1 remains iPhone-first.
- **Android install-as-app needs HTTPS — built 2026-12-19 as B below (the trusted origin,
  above).** The one change that makes Chrome offer the real install on a phone is a
  certificate the phone already trusts. Two ways were weighed, both keeping plain http on
  :80 as the always-working entry:
  - **A. Per-unit private CA minted at first boot.** Add `uhttpd-https` (the image
    already carries `libustream-mbedtls`; `listen_https`/`cert`/`key` are already in
    uhttpd's default config), generate a Travel Cat CA and a leaf with SANs `travel.cat`
    + LAN IP, serve :443, open 443 on the lan zone; the PWA then coaches the phone
    through installing the CA. Phone-side cost: Android requires a screen lock and its
    own installer, then shows a permanent "Network may be monitored" notice and a
    boot-time warning for as long as the user CA exists; iOS needs a profile plus "full
    trust". Flash: a few tens of KB if `px5g-mbedtls` can do CA→leaf (to verify);
    `openssl-util` with `libopenssl` is far larger — check the image budget first. With
    the CA trusted the origin is secure, so the service worker, `beforeinstallprompt`
    and "Install app" all apply. Bench work ≈ 1 day plus an owner phone test.
  - **B. Publicly trusted cert via a domain the owner controls.** `travel.cat` is a
    local dnsmasq name, not a registrable one, so the HTTPS hostname changes (e.g.
    `<unit>.travelcat.<owner-domain>`). A wildcard cert is renewed off-device by DNS-01
    and delivered to units as a signed bundle over the existing OTA/extras https
    channel (no ACME client and no DNS credential on the unit). Nothing to install on
    any phone, no warnings, works for iOS too. Cost: a public DNS record, a renewal job
    on the owner's server, a unit-side install hook, and an expiry state so the PWA
    only offers https while the cert is valid. Bench work ≈ 2 days.
  - **Before building either:** on the Pixel, `chrome://flags/#unsafely-treat-insecure-
    origin-as-secure` + `http://192.168.77.1` (dev-only, per phone) should make Chrome
    offer "Install app", flip the row to "One tap — right here", and run the real
    install on a tap. That proves the in-app wiring and the LAN-host install on real
    hardware before any router-side work.
- **The Library's files, per origin (2026-12-20):** media is served by tc-media's lighttpd on
  another port of the address the page itself was opened at (`MEDIA_PORT` in `app.js`): `:8081`
  over http — `http://travel.cat:8081`, or the LAN address when that carried the page — and
  `:8082` over TLS for the app on its trusted https address, because a secure page never loads
  plain-http media and the cat's certificate answers for that name alone. lighttpd reads the same
  pair uhttpd does (`ssl.pemfile` + `ssl.privkey`, where they lie, before it drops to `http`: no
  copy of the key), through `lighttpd-mod-mbedtls` (18 KB; its three mbedtls libraries were
  already in the image — of lighttpd's TLS modules the only one that brings no library of its
  own). `tc-tls configure` — a pushed pair, a renewal — has a running lighttpd take it up. The
  listener is written only for a pair `tc-tls verify` has matched — both files there, and the
  certificate made for this key — and should lighttpd still go down on a pair (1.4.85 exits on
  one it cannot load), `tc-media` writes the config once more without the listener and starts it
  again: that pair gets none until it changes, and the plain listener on `:8081` never dies with it.
  The CSP lists exactly those three origins for `img-src`, `media-src`, `frame-src` and `connect-src`.
  Hidden files on the stick — `.travelcat/` with its staged uploads and database, any dot-path — are refused
  with 403 on both listeners. The rule's pattern is written without a backslash (`(^|/)[.]`): lighttpd 1.4.85's
  parser does not fold a doubled one, so the earlier pattern reached the regex engine as a literal backslash and
  never matched — the simulator now asks the image's own lighttpd for those paths on both listeners.
  Before this the app asked its own origin, where nothing serves media, so photos, tracks and
  videos worked only at `http://travel.cat`; the simulator never saw it because it ran on
  localhost, and the frame that previews a text file was CSP-blocked on every origin.
- **iOS overlays & keyboard (2026-12-18 fix):** walkthrough and bottom-sheet overlays are
  pinned to `window.visualViewport` height/offsetTop via a live CSSOM `:root` rule
  (`--tc-vvh`/`--tc-vvo`, no inline styles), synced on resize/orientation/visualViewport
  resize+scroll; they use growing scroll flow (no vertical-centering inside a scroller),
  touch devices skip autofocus on open, and field focus scrolls the input into view.
  This keeps the walkthrough name prompt and sheets reachable when the iPhone keyboard
  opens (clipping fixed in `feat/ux-pass` `8da198e`; verified by the overlay/flow/a11y
  suites and checked in the image's `/www/travelcat/js/app.js`).
- **API bridge** (`web/js/app.js` ↔ `/cgi-bin/tc-api`): `GET tc-api?op=state` (state
  JSON), `POST tc-api?op=<action>` (dns.set, network.join, network.forget, network.scan,
  portal.check, reboot, update.check, update.install, walkthrough.done, rename, tier.set,
  led.set, admin.request, network.trust.set, vpn.import, vpn.mullvad.setup,
  vpn.connect, vpn.disconnect, vpn.forget, **blocklist.update**, **wifi.password.set**,
  **wifi.password.clear**, ota.check, ota.install, ota.auto). `ota.*` drive `/usr/bin/tc-ota`
  (`docs/OTA.md`); `GET state` carries its status as the top-level `ota` object. `state.json`
  also carries `wifi_password_set`, `wifi_password_rev` and `admin: {unlocked, seconds_left}`
  (never the Wi-Fi key or token path); `tc-api` additionally validates `wifi.password.set`
  (8–63 printable chars) and returns `{"error":"password","hint":"…"}` before queuing.
  The UX pass (2026-12-18) added `joining`, `tier`, `led_night`, `family_name`,
  `walkthrough_done` and `ota` to the state answer, made `GET state` a single jq over cached
  files (~0.15 s on unit A, down from ~0.33 s), and made the PWA durable across a lost or
  lagging network: a pending `walkthrough.done` is kept in localStorage (`tc-wt-pending`) and
  retried, a lost `network.join` POST is retried while the UI keeps the Connecting… card, and
  a stale state answer can no longer bounce the user back to setup. Foreground polling is
  1.5 s (1 s while joining/pending).
  The state answer also carries `support`, the identity's support contact (§1.1), `null` when the
  owner wrote none (2026-12-20; tc-api reads it from `unit.json`).
  *Net-protect additions (2026-12-18):* state.json gains `uplink_trusted`,
  `protection` (strict|lenient|paused), `saved_networks[]` ({ssid,trusted,current}),
  `blocklist` ({active,source,entries}), `vpn` ({connected,busy,error,active,
  profiles[{id,provider,name,active,connected,endpoint,country}]}); each scan row in
  `networks[]` gains `saved`/`trusted`. Ops are enqueued exactly like the existing
  ones; tc-state validates ssids against travelmate uplinks / profiles. `vpn.import`
  carries a WireGuard config (private key) in the action spool file (umask 077,
  consumed and deleted by tc-state; never logged); `vpn.mullvad.setup` carries only
  the 16-digit account number and performs the API call from a background job.
  `blocklist.update` bypasses the 10-minute tc-blocklist cron throttle for the PWA's
  manual "Update blocklist now". DNS/profile work still runs in the `dns_worker`
  process; the main loop signals blocklist changes through `dns.dirty`.
  Full contract and plain-language UI spec are implemented in `web/`.
  *Net-contract follow-up (2026-12-18):* `blocklist` now also carries `updated` (epoch
  of the last successful live download, 0 = never), `busy` (update running) and
  `error` (last failure's plain message or null), written by `tc-blocklist` to
  `/var/run/travelcat/blocklist.status` (`mark-busy` sets `busy` before the manual op's
  background child starts). `vpn` now carries `state` (`off|connecting|connected|
  error`), `failed_id` (profile whose connect timed out, else null) and `action`
  (`{id,type:"import",status:"busy|done|error",profile_id,error}`): `vpn.import` is
  two-phase (action writes busy + pending files, the next tick commits and publishes
  done with `profile_id` or error with a plain reason), and the POST response includes
  `request_id` matching `vpn.action.id` (the spool file also carries top-level `id`).
  A connect that stays ONLINE without a handshake for `TC_VPN_TIMEOUT` seconds
  (default 45) becomes a terminal error: active flag cleared, `ifdown`, kill switch
  released, `vpn.error` plain reason + `failed_id` set; retry via `vpn.connect` clears
  it, `vpn.disconnect`/`vpn.forget` reset it (the countdown pauses while not ONLINE).
  *Implementation (2026-12-14):* the CGI runs unprivileged and changes nothing itself — each
  POST is one file in `/var/run/travelcat/cmd/` (`<ts>-<pid>-<op>.json`, written hidden and
  renamed whole) and `tc-state` is the single consumer that validates and applies it. The
  state answer is the engine's `state.json` plus unit info, the `travelcat` settings and the
  picker's last scan (`networks[]`, `current` marking the uplink). The UX pass removed the
  `speedtest` and `reset.armed` scaffolds from the PWA; the slider admin token handler is
  implemented (`/etc/rc.button/BTN_0` + `state.admin`), so update install/OTA install and
  Advanced unlock work after flipping the physical side switch. The scaffold ships a **mock fallback** only
  when the CGI is absent (e.g. `python3 -m http.server` on the laptop; never on
  `travel.cat`) — the app renders demo data with a subtle "demo" chip; a lost connection
  to the real router shows a reconnect banner instead of pretending to be demo.
- **Design tokens** (`web/css/app.css`): warm palette — cream `#FAF6EF` day / `#191612`
  night (auto via `prefers-color-scheme`), ink `#26221B`, marmalade accent `#E8853D`,
  success green `#3E9B5F`, caution amber `#D9A03C`, status-pill typography: SF system
  stack. Radii 14 px, one elevation level, zero drop-shadow noise. Mascot: **Cat-A the
  cat** — round head, one ear black-tipped, closed-happy eyes; appears only at status
  scale ≥ 64 px and in walkthrough/empty states (icon, mascot SVG, microcopy — nowhere else).

---

## 8. Gap-filling extras (capped, as asked)

| Extra | Tier | Why | When |
|---|---|---|---|
| **Speed-test chip** (DNS+downlink quick meter) | Home card | the #1 user question "is the hotel wifi slow or is my router broken?" — one glance answers it | **v1** (cheap: router-side `curl` timing, no third-party JS) |
| **LED night mode** | Basic | bedside device; 20 lines of code | **v1** |
| **Factory reset from PWA, identity re-armed** | Settings | user-recoverable without calling anyone | **v1** |
| USB-tether-to-phone (hotel with no wifi) | — | killer feature for dead zones; needs `usbmuxd`+`ipheth` and **a real iPhone on the bench** to validate — cannot validate in time for v1 | roadmap v1.1 |
| "Share my wifi" guest card (one-tap printable re-share of the unit's SSID/open-network QR) | — | users' own guests | roadmap v1.2 |
| Remote-assist call-home (Tailscale) | — | maintainer-support without screen-sharing | roadmap v2 |

v1 = core spec + speed chip + night mode + PWA reset. Nothing else ships.

---

## 9. Risks & open questions

| Risk | Mitigation |
|---|---|
| `backup`-partition identity persistence (§1.1) | Retired: the partition is read-only on 25.12.6. Identity lives in the per-unit image's ROM instead — reset-proof by construction, proven headless (`IMAGE-MANIFEST.md`); re-arm confirmed on the bench |
| travelmate + franchise seed list matching | exact-match only; bench test with a spoofed SSID |
| iOS CNA swallows portal (sign-in inside mini-browser) | card + LED + PWA all reflect PORTAL until probe passes; user can always reopen via PWA |
| Open AP first join before uplink | iOS CNA probes captive.apple.com; with no uplink dnsmasq has no upstream so the lookup fails and no portal/fake Success is served. Expected: iOS "no internet" notice, not a CNA sheet; travel.cat still resolves locally. Bench-test on iPhone before configuring an uplink; §1 |
| 100 Mbit ethernet + Wi-Fi 5 ceiling | expectation set in help text ("up to ~90 Mbit through the LAN port; wifi uplink usually faster"); speed chip shows reality |
| DNS profile switch races portal dance | single writer (`tc-state`) owns dnsmasq mutations; PWA actions enqueue, never write uci directly |
| Blocklist download fails/slow on hotel wifi | bundled flash fallback (9,927 threat domains) is active immediately while `tc-blocklist update` retries; previous live list in RAM survives transient failures; fallback validated (≥50k/≥30k entries, line whitelist) |
| Kill switch breaks captive portal sign-in | kill switch is suspended while not ONLINE (PORTAL/ASSOCIATED/OFFLINE) and re-armed on ONLINE |
| VPN throughput on 580 MHz | WireGuard is kernel-space but CPU-bound on a single core; expected well below line rate on 5 GHz [UNVERIFIED — measure on unit A with uplink] |
| Tailscale/AdGuard Home requested | both exceed the 16 MB flash (~33 MB / ~30 MB installed); only USB extroot path, documented in USB-MODES, not shipped/faked |
| DoH bypasses DNS lock | port 443 cannot be blocked without breaking HTTPS; blocklist blocks known DoH domains, router DNS itself is DoH; documented limit |
| Android "install as app" over plain LAN http | Not possible in Chrome by design: the origin is not secure, so only "Create shortcut" is offered and it opens in a Chrome tab. The row and walkthrough say so. Real install needs https — §7 (per-unit CA or owner-domain cert; owner decision) |
