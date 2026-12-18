# Travel Cat — gift card

Version 1.1 · 2026-12-18 · layout contract for `tools/make-cards.sh`

> **2026-12-18 owner ruling — APs ship OPEN.** The WIFI QR is the no-password form
> `WIFI:T:nopass;S:<ssid>;;` (ZXing/iOS) and the card carries **no password line**;
> the real identity files carry no PSK any more either. Giftees set their own
> password after Christmas (DESIGN §1; PWA path still a gap — owner decision).

One A6 card per unit, printed at flash time (the generator renders this exact layout
with the unit's real identity + QR payloads). Two QR codes, one per side of the fold:

## Front (the card the giftee sees first)

```
┌─────────────────────────────────────────────┐
│  1 · Join my wifi                           │
│  ┌─────────┐  Point your iPhone camera      │
│  │ ▉▉ WIFI │  here. It joins by itself.     │
│  │ ▉▉  QR  │                                │
│  └─────────┘  Mochi express                 │
│               open wifi · no password       ← QR payload is
│                                                  WIFI:T:nopass;S:<ssid>;;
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

**No Wi-Fi password exists on the card or in the identity files** (owner ruling
2026-12-18: open AP). The WIFI QR payload spec is `WIFI:T:nopass;S:<ssid>;;`; the
layout contract here has no password field. `identities/unit-*.json` is gitignored and
holds only SSID/hostname/accent (+ an unbaked root_password suggestion).
