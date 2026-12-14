# Travel Cat — gift card

Version 1.0 · 2026-12-14 · layout contract for `tools/make-cards.sh`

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
│               password: xxxx-xxxx-word-42   ← SAMPLE ONLY — the real
│                                                  password generates at
│                                                  flash time and is also
│                                                  printed as plain text
│                                                  fallback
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

**Never commit a real or realistic-looking PSK.** This file is the layout contract;
every password field here stays an obvious `xxxx-…` placeholder. Real passphrases
exist only inside `identities/unit-*.json` (gitignored) at flash time.
