# FLASH-CHEAT — bench card

One unit at a time, about 16 minutes each: flash (~10) + first-boot checks + re-arm proof.
Substitute `B` for `A` on the second unit. **Nothing here prints a password into chat.**
How the images were built and proven: `docs/IMAGE-MANIFEST.md`.

> **APs are OPEN.** Both product images are built with `encryption=none`, no Wi-Fi key,
> `ieee80211w=0`; no PSK is generated or baked. Users can set/change/clear their own WPA2
> password in Settings → Wi-Fi password (both radios, 8–63 chars; link-drop pending +
> rejoin hint; DESIGN §1/§5). The card's WIFI QR is
> `WIFI:T:nopass;S:<ssid>;;`.
> **Bench caveat:** before an uplink is configured and before the walkthrough is done, a phone
> joining the open SSID gets the OS sign-in prompt: tc-state pins the probe hostnames
> (captive.apple.com, the Android/Windows/Firefox checks) to the cat for that window, and the
> /www CGI stubs answer them with a 302 to `http://travel.cat/`. The pins lift the moment the
> cat is online or setup is done — after setup nothing is intercepted, and a phone that joins
> mid-setup with an uplink already sees plain internet. Test the sign-in sheet on the phone
> before picking an uplink (DESIGN §1 trade-off).
>
> **The PWA's trusted address is `https://travelcat.tyler-browning.com`** — same router,
> same files, a publicly trusted Let's Encrypt cert; dnsmasq pins the name to the router
> on its own LAN, so it works with no uplink (over Tailscale the public A record →
> 192.168.77.1 routes to the cat). Open THAT on a phone for the real experience: Android
> gets Chrome's one-tap install, iPhone gets a zero-warning standalone. `http://travel.cat`
> remains the always-working fallback; no redirect.
>
> **The private key is in the product images and in nothing public.** `unit-A` and
> `unit-B` carry the pair — https from the first boot, back after a factory reset, like the
> identity — so they are flashed by cable and never uploaded: `tools/ota-lib.sh` refuses
> any image with a key in it. The `generic` image carries the cert only. A cat flashed with
> it serves http until the owner pushes the pair: `tools/tls-push.sh [host]` (its LAN
> address, or a tailnet name; one command, no reboot). A cat updated over the channel
> keeps the pair it has.
>
> **Cert upkeep (owner, on the laptop):** the pair lives in `~/.config/travel-cat/tls/` —
> 0600, never committed. Back the whole directory up: it holds the key and acme.sh's
> renewal state. `tools/tls-cert.sh` issues once and renews when 30 days are left, always
> for the SAME key; then `tools/publish-ota.sh` — the new cert rides every image, and each
> cat takes it at its first boot after the update. Publishing refuses a cert with less than
> 30 days left; a build with a missing, expired or mismatched pair refuses to build.
> Rotating the key (`tools/tls-cert.sh --rotate-key`) is deliberate and ordered: push the
> new pair to every cat BEFORE publishing an image made for it.

## 0. On the laptop before the first cable (2 min)

```sh
cd <this repository>
(cd images && sha256sum -c SHA256SUMS --quiet && echo "travelcat images OK")
(cd images/upstream && sha256sum -c upstream-sha256sums --ignore-missing --quiet && echo "official images OK")
```

| File | Role |
|---|---|
| `images/upstream/cudy/TR1200-OpenWRT-Flash.bin` | hop 1 — Cudy's signed intermediate (stock UI accepts only Cudy-signed files) |
| `images/upstream/openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-squashfs-sysupgrade.bin` | hop 2 — official 25.12.6 |
| `images/travelcat-25.12.6-unit-A-sysupgrade.bin` · `…-unit-B-…` | hop 3 — **the product images**, identity + TLS key in ROM. Local only: flash by cable, never upload |
| `images/travelcat-25.12.6-unit-generic-sysupgrade.bin` + `images/travelcat-identity-{A,B}.tar.gz` | the channel image — cert, no key; a cable fallback (see §9). https on it comes from `tools/tls-push.sh` |
| `images/upstream/openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-initramfs-kernel.bin` | UART emergency boot |

- Label the units now: **A** and **B**. The two product images differ only by identity — never flash from memory.
- Laptop on the router's **LAN** port by cable (wifi is off until the Travel Cat image boots).
- The APs are **open**: no Wi-Fi password to fetch; join `Cat-A express` / `Cat-B express` directly.
- Check the label on each router says **TR1200 v1**. Anything else: stop.

## 1. Hop 1 — stock → Cudy intermediate (~3 min)

Browser → `http://192.168.10.1`, password `admin` → Firmware Upgrade → pick `TR1200-OpenWRT-Flash.bin` → wait.
It comes back as plain OpenWrt 23.05.3 at `192.168.1.1`: `ssh root@192.168.1.1`, **empty password**.
`[INFERENCE]` stock-UI details come from the cited device page; the intermediate's facts were read from the image itself.

## 2. Hop 2 — intermediate → official 25.12.6, forced exactly once (~4 min)

```sh
scp images/upstream/openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-squashfs-sysupgrade.bin root@192.168.1.1:/tmp/
ssh root@192.168.1.1
  cat /proc/mtd          # u-boot, u-boot-env, factory, firmware, debug, backup, bdinfo (+ split kernel/rootfs entries)
  ubus call system board # 23.05.3, board_name "cudy,tr1200"  <- the old name, hence the force
  sysupgrade -n -F -v /tmp/openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-squashfs-sysupgrade.bin
```

Expected: `Device cudy,tr1200 not supported by this image` then `Image check failed but --force given`.
Comes back as official 25.12.6 at `192.168.1.1`, still `root` / empty password, wifi still off.

*Why official first:* it is the forum-verified path exactly as documented, and it gives a known-good
baseline. Our image then flashes **without** force — which is itself the proof that the board name and
metadata are right. Shortcut (second unit only, if time is short): `sysupgrade -n -F -v` the Travel Cat
image straight from the intermediate; same single force, one flash fewer.

## 3. Hop 3 — official → Travel Cat product image (~4 min)

```sh
scp images/travelcat-25.12.6-unit-A-sysupgrade.bin root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'sysupgrade -n -v /tmp/travelcat-25.12.6-unit-A-sysupgrade.bin'
```

No force here. **`-n` is not optional:** keeping settings would restore the stock `/etc/config/{system,network,wireless}`
on top of the new image and the unit would boot as generic OpenWrt. Identity is written when the config is
first generated, which only happens on a clean overlay.

## 4. First boot — the owner key is the way in (there is no root password)

The laptop's cable gets `192.168.77.x`; the router is `192.168.77.1`, also `travel.cat`.

```sh
ssh -i ~/.ssh/id_rsa_tc root@192.168.77.1     # the owner RSA key: nothing to type (not an OpenSSH default identity — `-i` is not optional)
# over the open Wi-Fi (not LAN cable): ssh -o IPQoS=none -i ~/.ssh/id_rsa_tc root@192.168.77.1  (known OpenSSH IP_TOS quirk)
```

**Root access posture** — `files/etc/uci-defaults/63-travelcat-root`, established by the image:

- **SSH is key-only.** dropbear runs with `PasswordAuth off` and `RootPasswordAuth off`. The
  authorized keys are the owner public keys baked at `files/etc/travelcat/owner-ssh.pubkey` (one per
  line; another key or a rotation is an edit there and a rebuild). `/etc/dropbear/authorized_keys`
  becomes *exactly* that list whenever the script runs — a key a bench session added by hand does
  not outlive the next flash or factory reset.
- **The list must hold an RSA key.** This image's dropbear (2025.89) verifies RSA only — it offers
  `rsa-sha2-256` and has no ed25519 or ECDSA at all — so the first line is the owner's RSA key
  (`~/.ssh/id_rsa_tc`; its private half lives on the build laptop). The ed25519 line stays in the
  list for a build that can use it; on this one it is inert, and a plain `ssh root@192.168.77.1`
  (OpenSSH's default `id_ed25519`) is refused. OpenSSH signs RSA keys with `rsa-sha2` by default
  (8.8 and later), which is what this dropbear takes: no algorithm setting is needed. Through
  build `202612190956` the list was ed25519-only: every cat flashed with it had no root SSH (unit A,
  2026-12-19). `tools/simulate-firstboot.sh ownerlogin` logs into the image's own dropbear with a
  key of every type the list bakes, before anything is flashed.
- **No root password exists.** The blank field of a stock image is replaced by a lock token
  (`root:*travelcat-key-only:…`). A password the owner sets by hand is left alone.
- **Why:** the APs are open, and stock OpenWrt hands out root with an *empty* password — over ssh
  and over LuCI. Through build `202612190453` that was every cat: `ssh root@192.168.77.1` from any
  phone in Wi-Fi range was a root shell (bench: `Auth succeeded with blank password for 'root'`).
  A giftee never opens a terminal, so "set a password" was never going to happen; and the flash
  restored a blank `/etc/shadow` from the unit's own backup, so a bench `passwd` did not stick.
- **Re-established by the image, never by hand:** the script runs on every first boot (fresh
  overlay, factory reset) and again after a keep-settings upgrade or OTA — *after* preinit has
  restored the kept `/etc/shadow`, `/etc/config/dropbear` and `authorized_keys`, so a blank
  password or a password-enabled dropbear that rides over from an older image is caught as well
  (`tools/simulate-ota.sh keep`).
- **LuCI** (`http://travel.cat/luci/`) needs a root password, so it stays closed until the owner
  sets one on purpose (`ssh root@travel.cat passwd`). That opens LuCI and the console only; SSH
  stays key-only.
- **Bench and flash tooling use the owner key** from this build on: the ssh calls in `tools/e2e/`
  and on this card authenticate with it and ask for no password. They offer every key of the list
  whose private half is in `~/.ssh`, and `e2e/run-e2e.sh owner-login` proves on the cat that a
  baked key really logs in (`after` and `reflash.sh` run the same proof). A key that is not in the
  image stops working the moment a unit adopts the build.

## 5. First-boot checks

```sh
ubus call system board                                  # hostname "unit-a", 25.12.6, board cudy,tr1200-v1
uci get system.@system[0].hostname                      # unit-a
uci get wireless.default_radio0.ssid; uci get wireless.default_radio1.ssid   # Cat-A express, twice
uci get wireless.default_radio0.encryption              # none (open AP)
uci get wireless.default_radio0.ieee80211w              # 0
uci show wireless | grep -c '\.key='                    # 0 (no Wi-Fi key option)
wifi status                                             # both radios up, both APs up
uci get network.lan.ipaddr                              # 192.168.77.1/24
nslookup travel.cat 127.0.0.1                           # 192.168.77.1 (first boot, no manual dnsmasq restart)
ls /etc/uci-defaults                                    # 60-travelcat-identity is gone (it ran), and so is 63-travelcat-root
grep '^root:' /etc/shadow | cut -d: -f2                 # *travelcat-key-only — no root password exists
uci get dropbear.@dropbear[0].PasswordAuth; uci get dropbear.@dropbear[0].RootPasswordAuth   # off / off: ssh is key-only
cat /etc/dropbear/authorized_keys                       # exactly files/etc/travelcat/owner-ssh.pubkey: an ssh-rsa line first
logread | grep travelcat-root                           # root access is key-only …
ls /etc/travelcat /www/travelcat                        # identity + the PWA
curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state'      # JSON: walkthrough_done:false, cat, protection, saved_networks, blocklist, vpn
crontab -l                                              # 17 4 * * * apk update  AND  37 4 * * * /usr/bin/tc-blocklist update
uci show firewall | grep -E 'flow_offloading|lan_wan|lan_vpn|dns_lock|block_dot'   # hardened net-protect defaults
ls /sys/class/leds                                      # expect red:power and white:status (names per DTS)
ls /etc/rc.button                                       # BTN_0 beside the stock failsafe power reboot reset rfkill wps: the side slider's grant handler
grep -i gpio /proc/interrupts                            # side slider probe 1/3: note the counts, flip the slider, run it again — one rose (GPIO38 answers the flip)
logread | grep travelcat-admin                           # side slider probe 2/3: "side switch on: admin grant for 60 s" on a flip; the PWA shows the 60 s countdown
curl -s -X POST 'http://127.0.0.1/cgi-bin/tc-api?op=admin.request'   # side slider probe 3/3, within 60 s of a flip: {"granted":true}
```
Net-protect image also includes `/usr/bin/tc-blocklist`,
`/usr/lib/travelcat/vpn.sh`, `/etc/travelcat/blocklist-fallback.domains.gz` and
`wireguard-tools` + `kmod-wireguard`; `61-travelcat-net` is consumed from
`/etc/uci-defaults` after first boot. Full checks: BUILD-PLAN Phase 2 net-protect list.

Retired-idea probe, safe (an RW *open* never writes): `n=$(sed -n 's/^mtd\([0-9]*\):.*"backup"$/\1/p' /proc/mtd); sh -c "exec 3<>/dev/mtd$n" && echo WRITABLE || echo read-only`
→ `read-only` / `Permission denied` is the expected answer. `backup` cannot hold the identity on 25.12.6.

## 6. Walkthrough smoke — what this image can and cannot do yet

| Step | Today |
|---|---|
| 0 — join wifi | ✓ join open `Cat-A express` (no password; QR needs §8). Before an uplink exists iOS's CNA probe to captive.apple.com gets no DNS answer and no portal response — expect at most an iOS "no internet" note, not a sign-in sheet; `http://travel.cat` still loads the PWA (DESIGN §1 trade-off; bench-test on iPhone) |
| 1–2 — intro, rename | ✓ overlay appears once; after "done" it stays gone across reboots (`tc-api?op=state` → `walkthrough_done:true`) |
| 3 — DNS picker | buttons enqueue only until the `tc-state` DNS engine runs |
| 4 — pick a network | the PWA picker scans/joins; fallback: LuCI → Services → Travelmate → **Interface Wizard** (or `/etc/init.d/travelmate setup`) |
| 5 — online | follows from 4 |

`[INFERENCE]` the DoH package's stock instance (Cloudflare, forces LAN DNS through it) is live on boot
until `tc-state` replaces it with the AdGuard default and the portal dance. If it gets in the way of a
portal test: `/etc/init.d/https-dns-proxy stop`.

LuCI (Advanced tier): `http://travel.cat/luci/`, root + a password — there is none until the
owner sets one (§4).

## 7. Re-arm proof (the product promise, ~4 min)

Hold the reset button 10 s (or `factoryreset -y && reboot`). The unit must come back **as itself**:

```sh
ssh -i ~/.ssh/id_rsa_tc root@192.168.77.1     # the owner key again: no password, key-only, re-established by the image
curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state' | grep -o '"walkthrough_done":[a-z]*'   # false: the walkthrough is fresh
uci get wireless.default_radio0.ssid  # Cat-A express, open AP (no key)
uci get wireless.default_radio0.encryption # none
```

This works because the identity lives in the image's ROM (DESIGN §1.1 Layer 1). The `backup`-partition
mechanism is retired — read-only partition, see `IMAGE-MANIFEST.md` §Findings.

*First-boot `travel.cat` note:* the first flash boot once answered
`REFUSED` for `travel.cat` until `/etc/init.d/dnsmasq restart` was run manually (the
address record was already in `/etc/config/dhcp`; dnsmasq was left on its pre-address
runtime config). `tc-state` now **restarts** dnsmasq after committing its DNS changes
(instead of reload), so first boot serves `travel.cat` with no manual step.

## 8. Cards

```sh
tools/make-cards.sh all      # cards/unit-A.svg + cards/unit-B.svg (needs qrencode, jq; rsvg-convert for PDF)
```

Print A6, then run the `docs/setup-card.md` quality gates (scan from paper, two phones).

## 9. If it goes wrong

- **Still answers at 192.168.1.1 after hop 3** → hop 3 didn't take; watch `sysupgrade -v` output, redo §3 with `-n`.
- **No 192.168.77.x on the cable** → wait one more minute, replug in the **LAN** port, check `ip addr`; try `ping 192.168.1.1`.
- **SSH over the open Wi-Fi hangs/times out** → known OpenSSH `IP_TOS` quirk: use `ssh -o IPQoS=none root@192.168.77.1`.
- **Flashed B's image onto A** (or the reverse) → flash the right one: §3 again from `192.168.77.1`.
- **Needs the generic image** (re-identity without rebuilding, testing): flash it with its identity in one go —
  `scp` both files, then `sysupgrade -n -v -f /tmp/travelcat-identity-A.tar.gz /tmp/travelcat-25.12.6-unit-generic-sysupgrade.bin`.
  Armed on first boot, **not reset-proof**: a factory reset returns it to generic OpenWrt (no wifi, 192.168.1.1, key-only ssh).
- **`Permission denied (publickey)`** → the key in use is not the image's, or it is an ed25519 key
  (this image's dropbear cannot verify those: the list's ed25519 line is inert). Use the owner RSA
  identity: `ssh -i ~/.ssh/id_rsa_tc root@192.168.77.1`. To authorize another key, add its public
  half to `files/etc/travelcat/owner-ssh.pubkey` — an RSA one — and re-flash §3. There is no
  password to fall back on, by design (§4).
- **User wants the Wi-Fi password set** → Settings → Wi-Fi password: enter 8–63 chars, confirm,
  reconnect to the SSID with the new password and reopen `travel.cat`; Remove password returns to
  open Wi-Fi. LuCI Wireless still works for troubleshooting.
- **Bricked** → OEM u-boot TFTP recovery restores stock (RESEARCH §4; needs Cudy's stock firmware — download it to
  `images/upstream/cudy/` before the bench). No case opening.
- **After an OTA update** (`docs/OTA.md`): the cat is back on its previous version by itself and says so → it rolled
  back, nothing to do. It is up but the app reports a support-needed message → `logread | grep -E 'tc-ota|upgrade'`,
  `cat /etc/travelcat/ota-state.json`, then re-flash by cable (§3). It does not come up at all → TFTP recovery (above).
- **5 GHz crawls (few KB/s, big jitter, 30-75% packet loss) but associates at full rate** → this TR1200's
  MT7613/mt7615e 5 GHz silicon stalls its data plane in VHT80 (bench 2026-12-18, unit A: association at
  433 Mbps / -29 dBm, then 8 MB in 111 s ≈ 74 KB/s; channel survey clean, `tx failed 0`; VHT40 jittery,
  VHT20 loss-free at ~1.8 MB/s). `61-travelcat-net` caps affected radios to `VHT20` on first boot — keep
  it. Evidence checklist if revisited: `iw dev phy1-ap0 station dump` (bitrate vs throughput),
  `iw dev phy1-ap0 survey dump` (busy %), `iw reg get`, per-mode `dd if=/dev/zero bs=64k | ssh` timings.

## 10. Decisions to confirm today

1. **Regulatory country** is baked as `US` on both radios. Not US? change `ucidef_set_country` in
   `files/etc/board.d/90-travelcat-identity`, rebuild (`tools/build-image.sh all`, 75 s), re-flash §3.
2. **Names** are the placeholder proposal `Cat-A express` / `Cat-B express`. Changing them means
   `tools/gen-identity.sh --force --ssid-a "…" --ssid-b "…"` (no Wi-Fi password is regenerated — APs stay open) and a rebuild.
3. **Root access** is the owner SSH key in `files/etc/travelcat/owner-ssh.pubkey`; no root password
   exists (§4). Another key, or a rotation: edit that file and rebuild — and keep an RSA key in it
   (`ssh-rsa` line): this image's dropbear verifies nothing else. The owner's is `~/.ssh/id_rsa_tc`.

After ANY rebuild: re-run `tools/simulate-firstboot.sh all` (2 min),
`tools/simulate-tcstate.sh` (2 min, the engine on the image's own userland) and
`tools/simulate-ota.sh` (3 min, the updater against a local mock channel), and refresh the
shas in `docs/IMAGE-MANIFEST.md` §1 — a rebuild silently invalidates both.
