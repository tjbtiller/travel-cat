# Travel Cat 🐾

Cat-themed, gift-ready travel-router firmware for two Cudy TR1200 v1 pocket routers,
built on OpenWrt. Designed for non-technical iPhone users: plug in, scan the gift
card, walk a 5-minute on-screen guide, done.

Two units exist:

| Unit | Cat name | SSID (proposal) | Purpose |
|------|----------|-----------------|---------|
| A | **Mochi** | `Mochi express` | cousin + wife |
| B | **Biscuit** | `Biscuit express` | aunt + uncle |

**Hard dates:** hardware lands ~Dec 16 → flash + bench + re-arm by **Dec 23** → gifted Dec 25.

## Layout

```
docs/
  RESEARCH.md     Hardware + OpenWrt support research (cited)
  DESIGN.md       Full product design — the source of truth
  gift-card.md    QR gift-card spec (wifi + PWA QR per unit)
  BUILD-PLAN.md   Dec 16 execution plan, bench checklist, owner decisions
  IMAGE-MANIFEST.md  What was built, from what, and what is proven vs bench-only
  FLASH-CHEAT.md  The Dec 16 bench card: flash, first boot, checks, re-arm, fallbacks
  USB-MODES.md    What the one USB port can do: ethernet uplink, phone tether, LTE, media stick — verified 25.12.6 package names + realistic throughput
web/              The PWA (vanilla JS, no build toolchain, uhttpd-served)
files/            OpenWrt image overlay: board.d identity hook, uci-defaults, init scripts, the
                  state engine (tc-state), CGI bridge
identities/       Per-unit identity templates + generator (APs open, no PSK; identities gitignored)
tools/            Off-device helpers (identity generator, image builder, headless first-boot
                  simulator, headless state-engine simulator, card QR/SVG pipeline)
```

## Status (2026-12-18)

Design + scaffold, plus **ready-to-flash images** (OpenWrt 25.12.6, one per unit,
identity proven headless — `docs/IMAGE-MANIFEST.md`), plus the **router-side engine**
(`tc-state`: state machine, status LED, DNS profiles, the action spool behind the PWA —
proven headless inside the image's own userland by `tools/simulate-tcstate.sh`).
**Net-protect pass (2026-12-18):** hardened firewall (travelmate wan posture, DNS lock,
DoT block, software flow offloading), Hagezi Multi PRO + TIF Mini DNS blocklist with a
flash fallback and daily RAM-only update, saved-network trusted/untrusted toggle
(strict/lenient/paused), and WireGuard profiles (`.conf` import + Mullvad account
number setup) with a portal-aware kill switch. Tailscale, AdGuard Home and Pi-hole
exceed the 16 MB flash and are documented as USB-extroot-only, not shipped. Specs in
`docs/DESIGN.md` §2.4/§3.3/§4, checks in `docs/BUILD-PLAN.md` and
`docs/BENCH-DAY-RUNBOOK.org`; ceilings measured on unit A.

## Constraints the whole repo obeys

- The giftees never see a terminal, an IP address, or a settings wall.
- No secrets in git: the APs ship open (no Wi-Fi PSK is generated); the root password is set by hand on the bench.
- No blind auto-flash, ever. Updates are one-click, in the PWA, with the user watching.
- Cat personality lives in the icon, mascot, and microcopy. Everything else stays quiet.
