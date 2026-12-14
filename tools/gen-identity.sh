#!/usr/bin/env bash
# gen-identity.sh — generate per-unit identity files (Run AFTER owner blesses names).
# Output: identities/unit-{A,B}.json  — NEVER committed (.gitignore covers it).
# The psk/root_password fields are generated here, at flash time. Repo carries
# placeholders only (see *.json.example). No secret ever reaches git or chat.
#
# Usage: tools/gen-identity.sh [--force] [--ssid-a "Mochi express" --ssid-b "Biscuit express"]
set -euo pipefail
cd "$(dirname "$0")/.."

FORCE=0; SSID_A="Mochi express"; SSID_B="Biscuit express"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1 ;;
    --ssid-a) SSID_A="$2"; shift ;;
    --ssid-b) SSID_B="$2"; shift; shift ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done

# ~50 common, easy-to-say words (giftee may type the PSK once). Passphrase =
# 4 words + 3 digits: log2(50^4) + log2(10^3) ≈ 23 + 10 ≈ 43 bits ≥ the
# documented 40-bit bar (DESIGN §1.1), all QR-safe chars, ≤ 40 chars.
WORDS=(maple otter lamp fence cobalt mango harbor pebble tulip clover
       ember wicket fern puzzle saddle cognac lantern fable dune marina
       biscuit mochi toast taco waffle pickles noodle pumpkin smudge ziggy
       sail quilt bolt cabin meadow flint grove heron juniper kestrel
       beagle corgi paper ribbon socket wander gather nap purr loaf)
die() { echo "ERROR: $*" >&2; exit 1; }

draw_words() {
  local n=$1 out=() i w
  for ((i=0; i<n; i++)); do
    w=${WORDS[$((RANDOM % ${#WORDS[@]}))]}
    [[ " ${out[*]} " == *" $w "* ]] && ((i--)) && continue
    out+=("$w")
  done
  printf '%s\n' "${out[*]}"
}

gen_passphrase() { # word-word-word-word-NNN (escape-free: no ; , : " \ in charset)
  printf '%s-%s-%s-%s-%03d' $(draw_words 4) $((RANDOM % 1000))
}
gen_root_pw() {
  printf '%s-%s-%02d%s' $(draw_words 2) $((RANDOM % 100)) "$(head -c4 /dev/urandom | md5sum | cut -c1-2)"
}

check_no_qr_breakers() { # WIFI: QR spec forbids unescaped ; , : " \
  case "$1" in *[\;,:\"\\]*) die "SSID '$1' contains QR-hostile chars";; esac
}
check_no_qr_breakers "$SSID_A"; check_no_qr_breakers "$SSID_B"

write_unit() {
  local unit=$1 cat_name=$2 ssid=$3 hostname=$4 accent=$5
  local out="identities/unit-$unit.json"
  if [[ -f $out && $FORCE -ne 1 ]]; then die "$out exists (use --force to regenerate)"; fi
  local psk root_pw
  psk=$(gen_passphrase); root_pw=$(gen_root_pw)
  # 40-char PSK cap (802.11), ssid 32-char cap
  [[ ${#psk} -le 40 ]] || die "psk too long"
  [[ ${#ssid} -le 32 ]] || die "ssid too long"
  jq -n --arg unit "$unit" --arg cat "$cat_name" --arg ssid "$ssid" --arg host "$hostname" \
        --arg accent "$accent" --arg psk "$psk" --arg root "$root_pw" \
        '{travelcat_unit_v1_marker: true, unit: $unit, cat_name: $cat, ssid: $ssid,
          hostname: $host, accent: $accent, psk: $psk, root_password: $root}' > "$out"
  # KEY=VALUE twin for on-device shell consumption (uci-defaults sources this;
  # JSON parsing on the router is avoided by design)
  { echo "TC_UNIT=$unit"; echo "TC_CAT_NAME='$cat_name'"; echo "TC_SSID='$ssid'";
    echo "TC_HOSTNAME='$hostname'"; echo "TC_PSK='$psk'"; } > "${out%.json}.conf"
  echo "wrote $out (+.conf)  ssid=$ssid psk=<hidden>"
}

write_unit A "Mochi"   "$SSID_A" "mochi"   marmalade
write_unit B "Biscuit" "$SSID_B" "biscuit" honey
echo
echo "NEXT: bless the SSIDs above, then print the private record"
echo "(root passwords) or store in your password manager. Cards get SSID+PSK only."
