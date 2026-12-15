#!/usr/bin/env bash
# make-cards.sh — emit per-unit gift cards (A6 SVG + print-ready PDF) with
# WIFI + PWA QR codes. Layout contract: docs/gift-card.md.
# Reads identities/unit-{A,B}.json (gitignored; generated at flash time).
# Needs: qrencode, rsvg-convert, jq.
#
# Usage: tools/make-cards.sh [unit-A|unit-B|all]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=cards; mkdir -p "$OUT"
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
  local ssid psk catname accent
  ssid=$(jq -r .ssid "$json"); psk=$(jq -r .psk "$json")
  catname=$(jq -r .cat_name "$json"); accent=$(jq -r .accent "$json")
  [[ -n $ssid && $ssid != PLACEHOLDER* && -n $psk && $psk != PLACEHOLDER* ]] \
    || { echo "skip $id: identity not generated yet"; return; }
  local ssid_x psk_x cat_x
  ssid_x=$(printf '%s' "$ssid" | xml_escape)
  psk_x=$(printf '%s' "$psk" | xml_escape)
  cat_x=$(printf '%s' "$catname" | xml_escape)

  local accent_hex="#E08A3C"
  [[ $accent == honey ]] && accent_hex="#E7B23C"

  local wifi_payload url_payload
  wifi_payload="WIFI:T:WPA;S:$(printf '%s' "$ssid" | qr_escape);P:$(printf '%s' "$psk" | qr_escape);;"
  url_payload="http://travel.cat"

  mkdir -p "$OUT/$id"
  local wifi_qr url_qr
  wifi_qr=$(qr_svg "$wifi_payload" "$OUT/$id/wifi.svg" 10 38 35)
  url_qr=$(qr_svg "$url_payload" "$OUT/$id/url.svg" 10 97 25)

  local ssid_size psk_size hint_size
  ssid_size=$(fit_size "$ssid" 5.2 48)
  psk_size=$(awk -v n="${#psk}" 'BEGIN{s=80/(n*0.62); if(s>4.2)s=4.2; printf "%.2f", s}')
  hint_size=$(fit_size "plug in → join $ssid →" 4.0 84)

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
    <text x="49" y="46" font-size="4.2">Point your iPhone</text>
    <text x="49" y="51.5" font-size="4.2">camera here.</text>
    <text x="49" y="59" font-size="4.0">It joins by itself.</text>
    <text x="49" y="68.5" font-size="3.2" fill="#8A8175">Network</text>
    <text x="49" y="75" font-size="$ssid_size" font-weight="700">$ssid_x</text>
  </g>

  <rect x="10" y="77" width="85" height="11" rx="2.5" fill="#FFFFFF" stroke="#E3DACB" stroke-width="0.3"/>
  <text x="52.5" y="81.2" text-anchor="middle" font-size="3.0" font-family="DejaVu Sans, sans-serif" fill="#8A8175">password</text>
  <text x="52.5" y="86" text-anchor="middle" font-size="$psk_size" font-family="DejaVu Sans Mono, monospace" fill="#26221B">$psk_x</text>

  <text x="10" y="94" font-size="4.8" font-family="DejaVu Sans, sans-serif" font-weight="700" fill="#26221B">2 · Set me up</text>
  $url_qr
  <g font-family="DejaVu Sans, sans-serif" fill="#26221B">
    <text x="41" y="104" font-size="3.9">After joining, scan this code</text>
    <text x="41" y="109.5" font-size="3.9">with the camera — the setup</text>
    <text x="41" y="115" font-size="3.9">guide opens in Safari.</text>
    <text x="41" y="122" font-size="4.6" font-weight="700">http://travel.cat</text>
  </g>

  <g font-family="DejaVu Sans, sans-serif" fill="#26221B" text-anchor="middle">
    <text x="52.5" y="130" font-size="$hint_size">plug in → join $ssid_x →</text>
    <text x="52.5" y="136" font-size="$hint_size">open http://travel.cat → add to home screen</text>
  </g>
  <text x="52.5" y="144" text-anchor="middle" font-size="2.7" font-family="DejaVu Sans, sans-serif" fill="#8A8175">works with iPhone · battery-free · any USB-C charger powers it</text>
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
