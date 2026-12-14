# FLASH-CHEAT — Dec 16 bench card

One unit at a time, about 16 minutes each: flash (~10) + first-boot checks + re-arm proof.
Substitute `B` for `A` on the second unit. **Nothing here prints a PSK or a password into chat.**
How the images were built and proven: `docs/IMAGE-MANIFEST.md`.

## 0. On the laptop before the first cable (2 min)

```sh
cd ~/Projects/travel-cat
(cd images && sha256sum -c SHA256SUMS --quiet && echo "travelcat images OK")
(cd images/upstream && sha256sum -c upstream-sha256sums --ignore-missing --quiet && echo "official images OK")
```

| File | Role |
|---|---|
| `images/upstream/cudy/TR1200-OpenWRT-Flash.bin` | hop 1 — Cudy's signed intermediate (stock UI accepts only Cudy-signed files) |
| `images/upstream/openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-squashfs-sysupgrade.bin` | hop 2 — official 25.12.6 |
| `images/travelcat-25.12.6-unit-A-sysupgrade.bin` · `…-unit-B-…` | hop 3 — **the product images**, identity in ROM (Mochi / Biscuit) |
| `images/travelcat-25.12.6-unit-generic-sysupgrade.bin` + `images/travelcat-identity-{A,B}.tar.gz` | fallback only (see §9) |
| `images/upstream/openwrt-25.12.6-ramips-mt76x8-cudy_tr1200-v1-initramfs-kernel.bin` | UART emergency boot |

- Label the units now: **A = Mochi**, **B = Biscuit**. The two product images differ only by identity — never flash from memory.
- Laptop on the router's **LAN** port by cable (wifi is off until the Travel Cat image boots).
- PSK for a manual join: `jq -r .psk identities/unit-A.json` (local only).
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

## 4. First boot — set the root password before anything else

The laptop's cable gets `192.168.77.x`; the router is `192.168.77.1`, also `travel.cat`.

```sh
ssh root@192.168.77.1       # empty password — for the next 30 seconds only
passwd                      # YOUR password, per unit, straight into the password manager
```

Nothing in the image knows this password (not baked, by ruling). A factory reset blanks it again —
§7 has the step.

## 5. First-boot checks

```sh
ubus call system board                                  # hostname "mochi", 25.12.6, board cudy,tr1200-v1
uci get system.@system[0].hostname                      # mochi
uci get wireless.default_radio0.ssid; uci get wireless.default_radio1.ssid   # Mochi express, twice
uci get wireless.default_radio0.encryption              # sae-mixed
uci get wireless.default_radio0.ieee80211w              # 1
wifi status                                             # both radios up, both APs up
uci get network.lan.ipaddr                              # 192.168.77.1/24
nslookup travel.cat 127.0.0.1                           # 192.168.77.1
ls /etc/uci-defaults                                    # 60-travelcat-identity is gone (it ran)
ls /etc/travelcat /www/travelcat                        # identity + the PWA
curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state'      # JSON: walkthrough_done:false, cat "Mochi"
crontab -l                                              # 17 4 * * * apk update
ls /sys/class/leds                                      # expect red:power and white:status (names per DTS)
```

Retired-idea probe, safe (an RW *open* never writes): `n=$(sed -n 's/^mtd\([0-9]*\):.*"backup"$/\1/p' /proc/mtd); sh -c "exec 3<>/dev/mtd$n" && echo WRITABLE || echo read-only`
→ `read-only` / `Permission denied` is the expected answer. `backup` cannot hold the identity on 25.12.6.

## 6. Walkthrough smoke — what this image can and cannot do yet

| Step | Today |
|---|---|
| 0 — join wifi | ✓ join `Mochi express` by hand (QR needs §8). `http://travel.cat` loads the PWA |
| 1–2 — intro, rename | ✓ overlay appears once; after "done" it stays gone across reboots (`tc-api?op=state` → `walkthrough_done:true`) |
| 3 — DNS picker | buttons enqueue only: the DNS engine (`tc-state`, BUILD-PLAN phase 4) is not in this image |
| 4 — pick a network | not in the PWA yet. To get an uplink today: LuCI → Services → Travelmate → **Interface Wizard** (or `/etc/init.d/travelmate setup`), then add the uplink there |
| 5 — online | follows from 4 |

`[INFERENCE]` the DoH package's stock instance (Cloudflare, forces LAN DNS through it) is live on boot
until `tc-state` replaces it with the AdGuard default and the portal dance. If it gets in the way of a
portal test: `/etc/init.d/https-dns-proxy stop`.

LuCI (Advanced tier): `http://travel.cat/luci/`, root + the password from §4.

## 7. Re-arm proof (the product promise, ~4 min)

Hold the reset button 10 s (or `factoryreset -y && reboot`). The unit must come back **as itself**:

```sh
ssh root@192.168.77.1                 # empty password again — run passwd, then:
curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state' | grep -o '"walkthrough_done":[a-z]*'   # false: the walkthrough is fresh
uci get wireless.default_radio0.ssid  # Mochi express, same PSK as the card
```

This works because the identity lives in the image's ROM (DESIGN §1.1 Layer 1). The `backup`-partition
mechanism is retired — read-only partition, see `IMAGE-MANIFEST.md` §Findings.

## 8. Cards

```sh
tools/make-cards.sh all      # cards/unit-A.svg + cards/unit-B.svg (needs qrencode, jq; rsvg-convert for PDF)
```

Print A6, then the `docs/gift-card.md` quality gates (scan from paper, two phones).

## 9. If it goes wrong

- **Still answers at 192.168.1.1 after hop 3** → hop 3 didn't take; watch `sysupgrade -v` output, redo §3 with `-n`.
- **No 192.168.77.x on the cable** → wait one more minute, replug in the **LAN** port, check `ip addr`; try `ping 192.168.1.1`.
- **Flashed B's image onto A** (or the reverse) → flash the right one: §3 again from `192.168.77.1`.
- **Needs the generic image** (re-identity without rebuilding, testing): flash it with its identity in one go —
  `scp` both files, then `sysupgrade -n -v -f /tmp/travelcat-identity-A.tar.gz /tmp/travelcat-25.12.6-unit-generic-sysupgrade.bin`.
  Armed on first boot, **not reset-proof**: a factory reset returns it to generic OpenWrt (no wifi, 192.168.1.1, empty password).
- **Bricked** → OEM u-boot TFTP recovery restores stock (RESEARCH §4; needs Cudy's stock firmware — download it to
  `images/upstream/cudy/` before bench day). No case opening.

## 10. Decisions to confirm today

1. **Regulatory country** is baked as `US` on both radios. Not US? change `ucidef_set_country` in
   `files/etc/board.d/90-travelcat-identity`, rebuild (`tools/build-image.sh all`, 75 s), re-flash §3.
2. **Names** are still the proposal `Mochi express` / `Biscuit express`. Changing them means
   `tools/gen-identity.sh --force --ssid-a "…" --ssid-b "…"` (regenerates the PSKs) and a rebuild.
3. **Root password** is whatever you type in §4 — one per unit.

After ANY rebuild: re-run `tools/simulate-firstboot.sh all` (2 min) and
`tools/simulate-tcstate.sh` (2 min, the engine on the image's own userland), and refresh the
shas in `docs/IMAGE-MANIFEST.md` §1 — a rebuild silently invalidates both.
