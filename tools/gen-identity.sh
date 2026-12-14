#!/usr/bin/env bash
# gen-identity.sh — generate per-unit identity files (Run AFTER owner blesses names).
# Output: identities/unit-{A,B}.json + the KEY=VALUE twin unit-{A,B}.conf that the
# router-side scripts source. NEVER committed (.gitignore covers it).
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

# 256 common, easy-to-say words, 3-7 letters, no two one edit apart (the PSK is
# also typed from the card). Passphrase = 4 distinct words + 4 digits:
# log2(256*255*254*253) + log2(10^4) = 31.97 + 13.29 = 45.26 bits, past DESIGN
# §1.1's 40-bit bar with margin. Every draw comes from /dev/urandom (not $RANDOM).
# Worst-case length 4*7 + 4 hyphens + 4 digits = 36 chars, under the cap.
WORDS=(maple otter lamp fence mango harbor pebble tulip clover fable dune marina toast taco waffle noodle
       pumpkin ribbon quilt bolt cabin meadow flint grove heron juniper kestrel beagle corgi paper finch pigeon
       badger ferret tiger panda koala lemur llama camel zebra bison moose sparrow lemon grape berry apple
       plum fig kiwi olive basil thyme sage mint cocoa mocha latte cider donut fudge taffy bagel
       cookie muffin pickle radish carrot pepper ginger nutmeg garden forest canyon valley island lagoon reef beach
       bay cliff brook creek pond lake river delta oasis hammock orchard pasture field prairie glacier swan
       dove crane stork anchor ladder compass wagon kettle teapot bucket basket candle blanket button thimble needle
       spool marble torch kite puzzle domino jigsaw crayon palette canvas mural daisy poppy lilac iris lotus
       fern moss birch aspen willow bamboo acorn pine spruce oak amber coral ivory jade ruby pearl
       opal onyx indigo saffron velvet tuxedo picnic caravan sleigh kayak canoe paddle piano harp viola cello
       flute banjo tuba organ trumpet fiddle melody rhythm maracas ukulele breeze thunder drizzle sleet cloud rainbow
       dew frost haze dolphin seal orca whale shark squid scallop oyster clam urchin scarf bonnet mitten
       slipper sweater lantern comet planet orbit meteor eclipse zephyr harvest blossom petal almond pecan walnut raisin
       jelly syrup mole lynx fox wolf owl hawk elk deer shrew weasel gecko newt falcon osprey
       toucan pelican narwhal lobster mantis cicada ladybug quartz palace bridge tunnel rocket sundae pretzel churro sorbet
       gelato scone tahini hummus wombat jaguar cougar alpaca marmot iguana condor temple jungle summit pancake mirror)
die() { echo "ERROR: $*" >&2; exit 1; }

# The entropy figure above is only true for a 256-word list of this shape.
[[ ${#WORDS[@]} -eq 256 && "$(printf '%s\n' "${WORDS[@]}" | sort -u | wc -l)" -eq 256 ]] \
  || die "WORDS must hold exactly 256 unique words"
for w in "${WORDS[@]}"; do [[ $w =~ ^[a-z]{3,7}$ ]] || die "bad word in WORDS: $w"; done

urand() { # uniform integer in [0, $1) from /dev/urandom; bias < 2^-24 for n <= 2^8
  local r
  read -r r < <(od -An -N4 -tu4 /dev/urandom)
  echo $(( r * $1 / 4294967296 ))
}

draw_words() {
  local n=$1 out=() i w
  for ((i=0; i<n; i++)); do
    w=${WORDS[$(urand ${#WORDS[@]})]}
    [[ " ${out[*]} " == *" $w "* ]] && ((i--)) && continue
    out+=("$w")
  done
  printf '%s\n' "${out[*]}"
}

gen_passphrase() { # word-word-word-word-NNNN (escape-free: no ; , : " \ in charset)
  printf '%s-%s-%s-%s-%04d' $(draw_words 4) $(( $(urand 10000) ))
}
gen_root_pw() {
  printf '%s-%s-%02d%s' $(draw_words 2) $(( $(urand 100) )) "$(head -c4 /dev/urandom | md5sum | cut -c1-2)"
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
  [[ ${#psk} -le 40 ]] || die "psk too long"
  [[ ${#ssid} -le 32 ]] || die "ssid too long"
  jq -n --arg unit "$unit" --arg cat "$cat_name" --arg ssid "$ssid" --arg host "$hostname" \
        --arg accent "$accent" --arg psk "$psk" --arg root "$root_pw" \
        '{travelcat_unit_v1_marker: true, unit: $unit, cat_name: $cat, ssid: $ssid,
          hostname: $host, accent: $accent, psk: $psk, root_password: $root}' > "$out"
  # KEY=VALUE twin for on-device shell consumption (board.d + uci-defaults source
  # this; JSON parsing on the router is avoided by design)
  { echo "TC_UNIT=$unit"; echo "TC_CAT_NAME='$cat_name'"; echo "TC_SSID='$ssid'";
    echo "TC_HOSTNAME='$hostname'"; echo "TC_PSK='$psk'"; } > "${out%.json}.conf"
  chmod 600 "$out" "${out%.json}.conf"
  echo "wrote $out (+.conf)  ssid=$ssid psk=<hidden>"
}

umask 077
write_unit A "Mochi"   "$SSID_A" "mochi"   marmalade
write_unit B "Biscuit" "$SSID_B" "biscuit" honey
echo
echo "NEXT: bless the SSIDs above, then print the private record or store it in"
echo "your password manager. Cards get SSID+PSK only."
echo "Root password is NOT baked into the image: set it per unit on the bench"
echo "(docs/FLASH-CHEAT.md). The root_password field above is a suggestion only."
