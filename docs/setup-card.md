# Travel Cat — setup card

Version 1.2 · layout contract for `tools/make-cards.sh`

> **APs ship OPEN.** The WIFI QR is the no-password form `WIFI:T:nopass;S:<ssid>;;`
> (ZXing/iOS) and the card carries **no password line**; the real identity files carry no
> PSK either. The recipient can set their own Wi-Fi password in the app itself:
> Settings → Wi-Fi password (DESIGN §1; implemented 2026-12-18). The card discloses the
> open network in one phrase ("open wifi · no password"); the walkthrough's last step
> says what that means and where to add a password, for as long as the Wi-Fi is open.

One A6 card per unit, printed at flash time (the generator renders this exact layout
with the unit's real identity + QR payloads). Two QR codes, one per side of the fold:

## Front (the card the user sees first)

```
┌─────────────────────────────────────────────┐
│  1 · Join my wifi                           │
│  ┌─────────┐  Point your phone's            │
│  │ ▉▉ WIFI │  camera here.                  │
│  │ ▉▉  QR  │  It joins by itself.           │
│  └─────────┘  <cat> express                 │
│               open wifi · no password       ← QR payload is
│                                                  WIFI:T:nopass;S:<ssid>;;
│  2 · Set me up                              │
│  ┌─────────┐  After joining, scan with      │
│  │ ▉▉ http │  your camera: it opens the     │
│  │ ▉▉  QR  │  setup guide.                  │
│  └─────────┘                                │
│               travel.cat                    │
│                                             │
│  ── tiny: plug in → join <ssid> →           │
│     open http://travel.cat → add to home    │
│     screen                                  │
│     Questions? <support contact>            │
│     works with any phone · battery-free ·   │
│     any USB-C charger powers it ──          │
└─────────────────────────────────────────────┘
```

**No Wi-Fi password exists on the card or in the identity files** (APs are open).
The WIFI QR payload spec is `WIFI:T:nopass;S:<ssid>;;`; the layout contract here has
no password field. `identities/unit-*.json` is gitignored and holds only
SSID/hostname/accent/support (no PSK and no root_password).

## What the card says, and where it comes from

| Text | Source |
|---|---|
| `<cat>`, `<ssid>`, accent bar | the identity's `cat_name`, `ssid`, `accent` |
| "Point your phone's camera here" / "works with any phone" | fixed: no phone brand, because any phone's camera joins the WIFI QR and opens the guide |
| "Questions? …" | the identity's `support` contact — the owner's text, given once at `tools/gen-identity.sh --support-a "<who to ask, and how>"`. With none it reads "Questions? Ask the person who gave you Travel Cat." The same text is Settings → About this Travel Cat and the updater's dead ends (DESIGN §5) |

The `support` text is plain text of at most 48 characters without apostrophes (it
travels in a sourced `KEY=VALUE` file and onto one line here); the generator shrinks
that line to fit. It is never a tracked file's content: a public-identity build
carries no contact at all (`tools/build-image.sh`).
