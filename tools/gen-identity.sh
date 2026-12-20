#!/usr/bin/env bash
# gen-identity.sh — generate per-unit identity files (run after choosing names).
# Output: identities/unit-{A,B}.json + the KEY=VALUE twin unit-{A,B}.conf that the
# router-side scripts source. NEVER committed (.gitignore covers it).
# APs ship OPEN by default: no Wi-Fi PSK and no root_password are generated or
# shipped. No root password exists: root access is the owner SSH key every image
# bakes (files/etc/travelcat/owner-ssh.pubkey, docs/FLASH-CHEAT.md §4).
# Repo carries placeholders only (see *.json.example).
# With --force, an existing unit-A identity (the owner's gift identity) keeps
# its cat_name/ssid/hostname/accent; only unit B is regenerated from defaults.
#
# Usage: tools/gen-identity.sh [--force] [--ssid-a "Unit A express" --ssid-b "Unit B express"]
set -euo pipefail
cd "$(dirname "$0")/.."

FORCE=0; SSID_A="Unit A express"; SSID_B="Unit B express"; SSID_A_SET=0; SSID_B_SET=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1 ;;
    --ssid-a) SSID_A="$2"; SSID_A_SET=1; shift ;;
    --ssid-b) SSID_B="$2"; SSID_B_SET=1; shift ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
  shift
done
die() { echo "ERROR: $*" >&2; exit 1; }

check_no_qr_breakers() { # WIFI: QR spec forbids unescaped ; , : " \
  case "$1" in *[\;,:\"\\]*) die "SSID '$1' contains QR-hostile chars";; esac
}

write_unit() {
  local unit=$1 cat_name=$2 ssid=$3 hostname=$4 accent=$5
  local out="identities/unit-$unit.json"
  if [[ -f $out && $FORCE -ne 1 ]]; then die "$out exists (use --force to regenerate)"; fi
  [[ ${#ssid} -le 32 ]] || die "ssid too long"
  jq -n --arg unit "$unit" --arg cat "$cat_name" --arg ssid "$ssid" --arg host "$hostname" \
        --arg accent "$accent" \
        '{travelcat_unit_v1_marker: true, unit: $unit, cat_name: $cat, ssid: $ssid,
          hostname: $host, accent: $accent}' > "$out"
  # KEY=VALUE twin for on-device shell consumption (board.d + uci-defaults source
  # this; JSON parsing on the router is avoided by design)
  { echo "TC_UNIT=$unit"; echo "TC_CAT_NAME='$cat_name'"; echo "TC_SSID='$ssid'";
    echo "TC_HOSTNAME='$hostname'"; } > "${out%.json}.conf"
  chmod 600 "$out" "${out%.json}.conf"
  echo "wrote $out (+.conf)  ssid=$ssid  (open AP, no PSK, no root_password)"
}

# Preserve the existing unit-A gift identity on --force (do not clobber A while
# regenerating B); an explicit --ssid-a still overrides the SSID.
CAT_A="Travel Cat"; HOST_A="unit-a"; ACCENT_A="marmalade"
if [[ -f identities/unit-A.json && $FORCE -eq 1 ]]; then
  old_cat=$(jq -r '.cat_name // empty' identities/unit-A.json)
  old_ssid=$(jq -r '.ssid // empty' identities/unit-A.json)
  old_host=$(jq -r '.hostname // empty' identities/unit-A.json)
  old_accent=$(jq -r '.accent // empty' identities/unit-A.json)
  if [[ -n $old_cat && -n $old_host && -n $old_accent ]]; then
    CAT_A=$old_cat; HOST_A=$old_host; ACCENT_A=$old_accent
    [[ $SSID_A_SET -eq 1 || -z $old_ssid ]] || SSID_A=$old_ssid
  fi
fi
CAT_B="Travel Cat"
check_no_qr_breakers "$SSID_A"; check_no_qr_breakers "$SSID_B"

umask 077
write_unit A "$CAT_A" "$SSID_A" "$HOST_A" "$ACCENT_A"
write_unit B "$CAT_B" "$SSID_B" "unit-b" honey
echo
echo "NEXT: review the SSIDs above. The APs ship OPEN (no Wi-Fi password);"
echo "cards get the SSID and an open-network QR only."
echo "No root password exists: root access is the owner SSH key the image bakes"
echo "(files/etc/travelcat/owner-ssh.pubkey; docs/FLASH-CHEAT.md §4)."
