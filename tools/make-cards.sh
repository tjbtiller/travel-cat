#!/usr/bin/env bash
# make-cards.sh — emit per-unit setup cards (A6 SVG + print-ready PDF) with
# WIFI + PWA QR codes. Layout contract: docs/setup-card.md.
# The APs are OPEN by default: the WIFI QR is the no-password ZXing/iOS form
# (WIFI:T:nopass;S:<ssid>;;) and the card carries no password.
# Reads identities/unit-{A,B}.json (gitignored; generated at flash time).
# Output goes to build/cards/ (gitignored) — real SSIDs never enter git.
# The card names no phone brand (any phone's camera joins the WIFI QR and opens the
# guide) and ends with who to ask: the identity's `support` contact, written by the
# owner (tools/gen-identity.sh --support-a), or "the person who gave you Travel Cat".
# Needs: qrencode, rsvg-convert, jq.
#
# Usage: tools/make-cards.sh [unit-A|unit-B|all]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=build/cards; mkdir -p "$OUT"
UNITS=${1:-all}

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }
# WIFI: QR spec escapes \ ; , : " (gen-identity already forbids them in SSIDs)
qr_escape() { sed -e 's/\\/\\\\/g' -e 's/;/\\;/g' -e 's/,/\\,/g' -e 's/:/\\:/g' -e 's/"/\\"/g'; }

qr_svg() { # qr_svg <payload> <qr.svg> <x> <y> <size_mm>
  local payload=$1 file=$2 x=$3 y=$4 size=$5 vb
  qrencode -t svg -l M -m 2 -o "$file" "$payload"
  vb=$(grep -o 'viewBox="[^"]*"' "$file" | head -n1 | sed 's/viewBox="//;s/"$//')
  printf '<svg x="%s" y="%s" width="%s" height="%s" viewBox="%s" preserveAspectRatio="xMidYMid meet">\n' \
         "$x" "$y" "$size" "$size" "$vb"
  sed -e '1,/<svg/d' -e '/<\/svg>/d' "$file"
  printf '</svg>\n'
}

# Fit a single line into max_mm at the given font size (sans-serif ~0.55em/char).
fit_size() { # fit_size <text> <desired_mm> <max_width_mm>
  awk -v n="${#1}" -v d="$2" -v w="$3" 'BEGIN{s=w/(n*0.55); if(s>d)s=d; printf "%.2f", s}'
}

card() {
  local id=$1
  local json="identities/unit-$id.json" svg="$OUT/unit-$id.svg" pdf="$OUT/unit-$id.pdf"
  local ssid catname accent support
  ssid=$(jq -r .ssid "$json"); catname=$(jq -r .cat_name "$json"); accent=$(jq -r .accent "$json")
  support=$(jq -r '.support // empty' "$json")
  [[ -n $ssid && $ssid != PLACEHOLDER* && -n $catname && $catname != PLACEHOLDER* ]] \
    || { echo "skip $id: identity not generated yet"; return; }
  local ssid_x cat_x
  ssid_x=$(printf '%s' "$ssid" | xml_escape)
  cat_x=$(printf '%s' "$catname" | xml_escape)
  contact_x=$(printf '%s' "Questions? ${support:-Ask the person who gave you Travel Cat.}" | xml_escape)

  local accent_hex="#E08A3C"
  [[ $accent == honey ]] && accent_hex="#E7B23C"

  local wifi_payload url_payload
  wifi_payload="WIFI:T:nopass;S:$(printf '%s' "$ssid" | qr_escape);;"
  url_payload="http://travel.cat"

  mkdir -p "$OUT/$id"
  local wifi_qr url_qr
  wifi_qr=$(qr_svg "$wifi_payload" "$OUT/$id/wifi.svg" 10 38 35)
  url_qr=$(qr_svg "$url_payload" "$OUT/$id/url.svg" 10 97 25)

  local ssid_size hint_size
  ssid_size=$(fit_size "$ssid" 5.2 48)
  hint_size=$(fit_size "plug in → join $ssid →" 4.0 84)
  contact_size=$(fit_size "$contact_x" 3.6 85)

  cat > "$svg" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" width="105mm" height="148mm" viewBox="0 0 105 148">
  <rect width="105" height="148" fill="#FAF6EF"/>
  <rect width="105" height="3" fill="$accent_hex"/>
  <text x="52.5" y="20" text-anchor="middle" font-size="14" font-family="DejaVu Sans, sans-serif" font-weight="700" fill="#26221B">$cat_x</text>
  <text x="52.5" y="27.5" text-anchor="middle" font-size="4.2" font-family="DejaVu Sans, sans-serif" fill="#8A8175">the travel cat — Wi-Fi everywhere you go</text>
  <line x1="10" y1="31.5" x2="95" y2="31.5" stroke="#E3DACB" stroke-width="0.3"/>

  <text x="10" y="35.5" font-size="4.8" font-family="DejaVu Sans, sans-serif" font-weight="700" fill="#26221B">1 · Join my wifi</text>
  $wifi_qr
  <g font-family="DejaVu Sans, sans-serif" fill="#26221B">
    <text x="49" y="46" font-size="4.2">Point your phone's</text>
    <text x="49" y="51.5" font-size="4.2">camera here.</text>
    <text x="49" y="59" font-size="4.0">It joins by itself.</text>
    <text x="49" y="68.5" font-size="3.2" fill="#8A8175">Network</text>
    <text x="49" y="75" font-size="$ssid_size" font-weight="700">$ssid_x</text>
    <text x="49" y="83" font-size="3.6" fill="#8A8175">open wifi · no password</text>
  </g>

  <text x="10" y="94" font-size="4.8" font-family="DejaVu Sans, sans-serif" font-weight="700" fill="#26221B">2 · Set me up</text>
  $url_qr
  <g font-family="DejaVu Sans, sans-serif" fill="#26221B">
    <text x="41" y="104" font-size="3.9">After joining, scan with</text>
    <text x="41" y="109.5" font-size="3.9">your camera: it opens the</text>
    <text x="41" y="115" font-size="3.9">setup guide.</text>
    <text x="41" y="122" font-size="4.6" font-weight="700">http://travel.cat</text>
  </g>

  <g font-family="DejaVu Sans, sans-serif" fill="#26221B" text-anchor="middle">
    <text x="52.5" y="128.5" font-size="$hint_size">plug in → join $ssid_x →</text>
    <text x="52.5" y="133.8" font-size="$hint_size">open http://travel.cat → add to home screen</text>
    <text x="52.5" y="139" font-size="$contact_size">$contact_x</text>
  </g>
  <text x="52.5" y="144" text-anchor="middle" font-size="2.7" font-family="DejaVu Sans, sans-serif" fill="#8A8175">works with any phone · battery-free · any USB-C charger powers it</text>
</svg>
EOF
  rsvg-convert -f pdf -o "$pdf" "$svg"
  echo "wrote $svg + $pdf"
}

case "$UNITS" in
  all) card A; card B ;;
  unit-A|A) card A ;;
  unit-B|B) card B ;;
  *) echo "usage: $0 [unit-A|unit-B|all]"; exit 2 ;;
esac
