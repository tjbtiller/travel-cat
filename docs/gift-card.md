# Gift card spec — per unit

One A6 (105×148 mm) card per unit, printed at home (owner has a color printer; card
stock optional). Two units → two cards. The card is the giftee's entire onboarding:
**the box contains router + USB cable + card, nothing else.**

## Layout

**Front** (landscape A6):
```
┌─────────────────────────────────────────────┐
│  (marmalade gradient wash, cream paper)     │
│                                             │
│        ╭──────╮                             │
│        │ ◕  ◕ │   Mochi                     │
│        ╰─  ω ─╯   the travel cat             │
│                                             │
│  "Wi-Fi everywhere you go. 🐾"              │
│  (tiny footer: travel.cat — OpenWrt inside) │
└─────────────────────────────────────────────┘
```

**Back** (portrait, the working side):
```
┌─────────────────────────────────────────────┐
│  1 · Join my wifi                           │
│  ┌─────────┐  Point your iPhone camera      │
│  │ ▉▉ WIFI │  here. It joins by itself.     │
│  │ ▉▉  QR  │                                │
│  └─────────┘  Mochi express                 │
│               password: moss-lantern-fable-71  ← also printed as
│                                                  plain text fallback
│  2 · Set me up                              │
│  ┌─────────┐  After joining, open camera    │
│  │ ▉▉ http │  and scan: it opens the        │
│  │ ▉▉  QR  │  setup guide in Safari.        │
│  └─────────┘                                │
│               travel.cat                    │
│                                             │
│  ── tiny: works with iPhone · battery-free ·│
│     any USB-C charger powers it ──          │
└─────────────────────────────────────────────┘
```

## QR content (exact)

1. **Wi-Fi QR** (iOS camera joins natively — ZXing `WIFI:` format):
   `WIFI:T:WPA;S:Mochi express;P:<psk>;;`
   - Escape rule: `\`, `;`, `,`, `"`, `:` inside S/P must be backslash-escaped.
     SSIDs/PSKs are generated to avoid all of them (see identity generator), so the
     shipped pipeline never exercises escaping.
   - `T:WPA` covers WPA2/WPA3-mixed for iOS; Android reads it as WPA/WPA2.
2. **PWA QR:** `http://travel.cat` (plain URL — iPhone camera renders the link chip).
   Scheme is printed because iOS renders http links with the full URL; keep it.

## Pipeline

`tools/make-cards.sh` (scaffolded today, finalized after flash when PSKs exist):
reads `identities/unit-A.json` → emits `cards/unit-A.svg` (this layout, brand tokens)
→ `rsvg-convert -f pdf` for the print shop or direct A6 print at 300 dpi PNG.
QR codes: `qrencode -t SVG -o -` composited into the SVG (owner has `qrencote`?
— check at build time; `qrencode` is in Arch `community`).

## Print quality gates (Dec 22)

- Scan both QRs from the **printed** card with two different phones at 60 cm.
- Wi-Fi QR must join with zero typing. URL QR must land on the walkthrough.
- The PSK fallback text must be readable at arm's length (≥ 2.0 mm cap height).
- Laminated? No — matte paper only; gloss kills camera scanning.

## Identity → card mapping

| Card field | Source (`unit-A.json`) |
|---|---|
| Mascot name line | `cat_name` |
| SSID under Wi-Fi QR | `ssid` |
| PSK fallback text | `psk` (flash-time generation, never in git) |
| Unit color wash | `accent` (Mochi marmalade / Biscuit honey) |
