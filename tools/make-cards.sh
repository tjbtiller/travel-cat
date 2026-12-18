#!/usr/bin/env bash
# make-cards.sh — emit per-unit gift-card SVG (A6) with WIFI + PWA QR codes.
# The APs are OPEN (owner ruling 2026-12-18): the WIFI QR is the no-password
# ZXing/iOS form (WIFI:T:nopass;S:<ssid>;;) and the card carries no password.
# Needs: qrencode, rsvg-convert, jq; layout contract in docs/gift-card.md.
#
# Usage: tools/make-cards.sh [unit-A|unit-B|all]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=cards; mkdir -p "$OUT"
UNITS=${1:-all}

card() {
  local id=$1
  local json="identities/unit-$id.json" svg="$OUT/unit-$id.svg"
  local ssid catname
  ssid=$(jq -r .ssid "$json"); catname=$(jq -r .cat_name "$json")
  [[ -n $ssid && $ssid != PLACEHOLDER* ]] || { echo "skip $id: identity not generated yet"; return; }
  local wifi_qr="WIFI:T:nopass;S:$ssid;;"
  mkdir -p "$OUT/$id"
  qrencode -t svg -m 2 -o "$OUT/$id/wifi.svg" "$wifi_qr"
  qrencode -t svg -m 2 -o "$OUT/$id/url.svg"  "http://travel.cat"
  # Full layout assembled here (front + back plates); refined on Dec 21 print pass.
  cat > "$svg" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" width="105mm" height="148mm" viewBox="0 0 105 148">
  <rect width="105" height="148" fill="#FAF6EF"/>
  <text x="52.5" y="26" text-anchor="middle" font-size="14" font-family="sans-serif" font-weight="700" fill="#26221B">$catname</text>
  <text x="52.5" y="34" text-anchor="middle" font-size="6" font-family="sans-serif" fill="#8A8175">the travel cat — Wi-Fi everywhere you go</text>
  <g transform="translate(14 44)"><text x="0" y="-3" font-size="6" font-family="sans-serif" fill="#26221B">1 · Join my wifi</text>
    $(sed -e '/<?xml/d' -e '/<svg/d' -e '/<\/svg>/d' "$OUT/$id/wifi.svg")</g>
  <g transform="translate(60 44)"><text x="0" y="-3" font-size="6" font-family="sans-serif" fill="#26221B">2 · Set me up</text>
    $(sed -e '/<?xml/d' -e '/<svg/d' -e '/<\/svg>/d' "$OUT/$id/url.svg")</g>
  <text x="52.5" y="112" text-anchor="middle" font-size="6" font-family="sans-serif" fill="#26221B">$ssid</text>
  <text x="52.5" y="120" text-anchor="middle" font-size="6" font-family="sans-serif" fill="#8A8175">open wifi · no password</text>
  <text x="52.5" y="140" text-anchor="middle" font-size="4.5" font-family="sans-serif" fill="#8A8175">travel.cat · works with iPhone · any USB-C charger powers it</text>
</svg>
EOF
  echo "wrote $svg"
}

case "$UNITS" in
  all) card A; card B ;;
  unit-A|A) card A ;;
  unit-B|B) card B ;;
  *) echo "usage: $0 [unit-A|unit-B|all]"; exit 2 ;;
esac
