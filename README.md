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
web/              The PWA (vanilla JS, no build toolchain, uhttpd-served)
files/            OpenWrt image overlay: uci-defaults, init scripts, CGI bridge
identities/       Per-unit identity templates + generator (PSKs at flash time, never in git)
tools/            Off-device helpers (identity generator, card QR/SVG pipeline)
```

## Status (2026-12-14)

Design + scaffold phase — **no hardware in hand yet**. Firmware images, the
router-side state engine, and printed cards land Dec 16–23 per `docs/BUILD-PLAN.md`.

## Constraints the whole repo obeys

- The giftees never see a terminal, an IP address, or a settings wall.
- No secrets in git: PSKs are generated at flash time by `tools/gen-identity.sh`.
- No blind auto-flash, ever. Updates are one-click, in the PWA, with the user watching.
- Cat personality lives in the icon, mascot, and microcopy. Everything else stays quiet.
