#!/usr/bin/env bash
# ota-keygen.sh — the release key pair for Travel Cat OTA, once (docs/OTA.md §Keys).
#   public  keys/ota.pubkey + keys/ota.fingerprint                in the repo, baked into every image
#   secret  ${TC_OTA_KEY:-~/.config/travel-cat/ota/release.sec}   this host only, 0600, never in git
# A device takes manifests signed by the secret key and nothing else. Regenerating the pair means
# rebuilding the images and reflashing every cat by cable, so this is not a rotation tool.
#
# Usage: tools/ota-keygen.sh [--force]
set -euo pipefail
cd "$(dirname "$0")/.."
sec=${TC_OTA_KEY:-$HOME/.config/travel-cat/ota/release.sec}

if [ -e keys/ota.pubkey ] && [ "${1:-}" != --force ]; then
  echo "keys/ota.pubkey exists — fingerprint $(cat keys/ota.fingerprint 2>/dev/null || echo '?') (use --force to replace, then rebuild + reflash)" >&2
  exit 1
fi
umask 077
mkdir -p "$(dirname "$sec")" keys
[ ! -e "$sec" ] || rm -f "$sec" keys/ota.pubkey keys/ota.fingerprint
tools/ota-usign -G -p "$sec.pub.tmp" -s "$sec" -c "travel-cat release key $(date -u +%F)"
chmod 600 "$sec"
install -m 644 "$sec.pub.tmp" keys/ota.pubkey; rm -f "$sec.pub.tmp"
tools/ota-usign -F -p keys/ota.pubkey > keys/ota.fingerprint
echo "public  keys/ota.pubkey  fingerprint $(cat keys/ota.fingerprint)"
echo "secret  $sec (0600, stays on this host)"
