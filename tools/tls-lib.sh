# tls-lib.sh — the PWA's trusted origin, https://travelcat.tyler-browning.com (docs/DESIGN.md §install).
# Shared helpers for tools/tls-cert.sh, tools/tls-push.sh, tools/build-image.sh and tools/ota-lib.sh.
# Sourced, never run.
#
# ONE pair for every cat: every cat is 192.168.77.1 on its own LAN, dnsmasq pins the name to it, and
# the public A record points at the same address (so it also resolves over Tailscale). The pair is
# issued OFF-BOX by Let's Encrypt over ACME DNS-01 (the Cloudflare API token; no port opens on a
# cat) and lives outside the repo, in $TLS_DIR, like the unit identities. Its halves do not travel
# alike:
#
#   fullchain.pem  A certificate is public. Every image carries it, so a renewal reaches every cat
#                  through the normal OTA: the first boot of a new ROM takes the ROM's cert over the
#                  kept one (tc-tls). tools/tls-cert.sh refuses a release whose cert is nearly spent.
#   privkey.pem    The one secret. It is baked ONLY into a real-identity image (A, B as built from
#                  identities/): that image is flashed by cable and never uploaded — a public-identity
#                  build (generic, --public-identity) carries no key, and tls_assert_no_privkey refuses
#                  a key at every upload. A cat with no key gets the pair pushed over SSH by the
#                  owner (tools/tls-push.sh). It goes into no public artifact: not the channel image,
#                  not a release, and not the extras origin — that tree is readable by anyone who
#                  knows its address.
#
# THE KEY NEVER CHANGES. Every renewal signs the same key, which is what lets the cert alone ride an
# OTA. A cat keeps its key across upgrades (keep.d), so it can use any cert the channel brings.
# Rotating the key is a different operation with an order of its own (tools/tls-cert.sh --rotate-key).

TLS_DOMAIN=${TLS_DOMAIN:-travelcat.tyler-browning.com}
TLS_ZONE=tyler-browning.com
TLS_LAN_IP=192.168.77.1
TLS_DIR=${TLS_DIR:-$HOME/.config/travel-cat/tls}
TLS_ISSUER_RE=${TLS_ISSUER_RE:-"Let's Encrypt"}   # a throwaway pair for the sims names its own CA here
TLS_RENEW_DAYS=${TLS_RENEW_DAYS:-30}              # renew, and refuse to publish, below this many days
TLS_ACME=${TLS_ACME:-$HOME/.acme.sh}
TLS_CF_ENV=${TLS_CF_ENV:-$HOME/.config/cloudflare/env}

tls_cf_token() {  # read the Cloudflare API token into CF_TOKEN (+CF_ACCOUNT_ID); values never printed
  [ -f "$TLS_CF_ENV" ] || { echo "no $TLS_CF_ENV — the Cloudflare API token lives there (same file ~/tools/cf-purge-zone-20261021.mjs reads)" >&2; return 1; }
  CF_TOKEN=$(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?(CLOUDFLARE_API_TOKEN|CF_API_TOKEN)[[:space:]]*=[[:space:]]*"?([A-Za-z0-9_-]{30,})"?[[:space:]]*$/\3/p' "$TLS_CF_ENV" | head -1)
  [ -n "$CF_TOKEN" ] || { echo "no CF_API_TOKEN/CLOUDFLARE_API_TOKEN in $TLS_CF_ENV" >&2; return 1; }
  CF_ACCOUNT_ID=$(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?CF_ACCOUNT_ID[[:space:]]*=[[:space:]]*"?([A-Za-z0-9]+)"?[[:space:]]*$/\2/p' "$TLS_CF_ENV" | head -1)
}

tls_cf() {  # tls_cf <METHOD> <path> [json-body] -> prints the result JSON; fails on API errors
  local res why
  res=$(curl -fsS -X "$1" -H "Authorization: Bearer $CF_TOKEN" -H "Content-Type: application/json" \
        ${3:+--data "$3"} "https://api.cloudflare.com/client/v4$2") \
    || { echo "cloudflare $1 $2: no answer from the API (curl exit $?)" >&2; return 1; }
  jq -e '.success == true' >/dev/null 2>&1 <<<"$res" && { jq '.result' <<<"$res"; return 0; }
  # what came back, said plainly: the API's own errors when it sent JSON, the body's first bytes when it did not
  why=$(jq -c '.errors // .' <<<"$res" 2>/dev/null || true)
  [ -n "$why" ] || why="not JSON: $(head -c 120 <<<"$res")"
  echo "cloudflare $1 $2 failed: $why" >&2
  return 1
}

tls_ensure_a_record() {  # the public DNS A record -> 192.168.77.1, DNS-only. Idempotent.
  # DNS-01 never needs it (only the TXT challenge does); the name does, wherever it is resolved.
  local zid rec
  zid=$(tls_cf GET "/zones?name=$TLS_ZONE" | jq -er '.[0].id') || { echo "zone $TLS_ZONE not visible to this token" >&2; return 1; }
  rec=$(tls_cf GET "/zones/$zid/dns_records?type=A&name=$TLS_DOMAIN" | jq -c '.[0]')
  if [ "$rec" = "null" ]; then
    tls_cf POST "/zones/$zid/dns_records" \
      "{\"type\":\"A\",\"name\":\"$TLS_DOMAIN\",\"content\":\"$TLS_LAN_IP\",\"ttl\":300,\"proxied\":false,\"comment\":\"Travel Cat PWA - the router's own LAN address; a private IP in public DNS on purpose (docs/DESIGN.md section install)\"}" >/dev/null
    echo "== created DNS A record $TLS_DOMAIN -> $TLS_LAN_IP (DNS-only)"
  elif [ "$(jq -r '.content' <<<"$rec")" != "$TLS_LAN_IP" ] || [ "$(jq -r '.proxied' <<<"$rec")" = "true" ]; then
    tls_cf PATCH "/zones/$zid/dns_records/$(jq -r '.id' <<<"$rec")" \
      "{\"content\":\"$TLS_LAN_IP\",\"proxied\":false,\"ttl\":300}" >/dev/null
    echo "== corrected DNS A record $TLS_DOMAIN -> $TLS_LAN_IP (DNS-only)"
  else
    echo "== DNS A record $TLS_DOMAIN -> $TLS_LAN_IP already in place"
  fi
}

tls_cert_days() {  # <cert> -> whole days left (negative once expired); nothing if it does not parse
  local end
  end=$(openssl x509 -in "$1" -noout -enddate 2>/dev/null | cut -d= -f2)
  [ -n "$end" ] && echo $(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
}

tls_key_id() {  # <private-key file> -> sha256 of its public half; nothing when the file is not a key. A key is named by, never shown as, this
  local id
  id=$(set -o pipefail; openssl pkey -in "$1" -pubout -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1) || return 1
  printf '%s' "$id"
}

tls_cert_key_id() {  # <cert file> -> sha256 of the public key it was signed for; nothing when the file is not a cert
  local id
  id=$(set -o pipefail; openssl x509 -in "$1" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1) || return 1
  printf '%s' "$id"
}

tls_verify() {  # tls_verify <dir> [quiet] — the pair in <dir> parses, matches, covers $TLS_DOMAIN, is signed, not spent
  [ -n "${1:-}" ] || { echo "tls_verify needs the directory holding the pair" >&2; return 2; }
  local dir=$1 quiet=${2:-} cert=$1/fullchain.pem key=$1/privkey.pem issuer cpub kpub left
  [ -s "$cert" ] && [ -s "$key" ] || { echo "no cert pair in $dir" >&2; return 1; }
  openssl x509 -in "$cert" -noout >/dev/null 2>&1 || { echo "$cert does not parse" >&2; return 1; }
  openssl pkey -in "$key" -noout >/dev/null 2>&1 || { echo "$key does not parse" >&2; return 1; }
  openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | grep -qF "DNS:$TLS_DOMAIN" \
    || { echo "cert SAN does not cover $TLS_DOMAIN" >&2; return 1; }
  issuer=$(openssl x509 -in "$cert" -noout -issuer)
  grep -q -- "$TLS_ISSUER_RE" <<<"$issuer" || { echo "cert is not signed by $TLS_ISSUER_RE: $issuer" >&2; return 1; }
  # Each id is empty when its file cannot be read — an empty id matches nothing (not even another
  # empty one): a cert that is not for THIS key never passes, whatever is wrong with either file.
  cpub=$(tls_cert_key_id "$cert"); kpub=$(tls_key_id "$key")
  [ -n "$cpub" ] && [ -n "$kpub" ] && [ "$cpub" = "$kpub" ] || { echo "privkey.pem does not match fullchain.pem" >&2; return 1; }
  left=$(tls_cert_days "$cert")
  [ "${left:-0}" -ge 0 ] || { echo "cert is EXPIRED: $(openssl x509 -in "$cert" -noout -enddate)" >&2; return 1; }
  if [ -z "$quiet" ]; then
    [ "$left" -ge "$TLS_RENEW_DAYS" ] || echo "== WARNING: $left day(s) left — tools/tls-cert.sh, then rebuild" >&2
    echo "== cert OK: $(openssl x509 -in "$cert" -noout -subject)"
    echo "           $issuer"
    echo "           $(openssl x509 -in "$cert" -noout -ext subjectAltName | tail -n1)"
    echo "           expires $(openssl x509 -in "$cert" -noout -enddate | cut -d= -f2) ($left days)"
    echo "           key pubkey sha256 $kpub"
  fi
}

tls_stage() {  # tls_stage <overlay-dir> <with-key 0|1> — the cert into an image overlay, and the key or not
  local dir=$1
  tls_verify "$TLS_DIR" quiet || { echo "the cert pair in $TLS_DIR is not shippable — fix it before building (tools/tls-cert.sh)" >&2; return 1; }
  install -d -m 700 "$dir/etc/travelcat/tls"
  install -m 644 "$TLS_DIR/fullchain.pem" "$dir/etc/travelcat/tls/fullchain.pem"
  [ "$2" = 1 ] && install -m 600 "$TLS_DIR/privkey.pem" "$dir/etc/travelcat/tls/privkey.pem"
  return 0
}

# ---- what may carry a private key ----------------------------------------------------------------------------
# A private key file is a PEM file that HOLDS a key header on a line of its own. "A PEM file" is the part
# that matters: the mbedtls libraries carry the same header as a string constant inside a binary, so a
# match anywhere proves nothing — a PEM file begins with a BEGIN line. And a key made by
# `openssl ecparam -genkey` begins with an EC PARAMETERS block, the key a block later.
tls_dir_privkeys() {  # <dir> -> every private key file under <dir>, by path under it. Always rc 0: "none" is an answer, not a failure
  local f
  grep -rlE -- '^-----BEGIN [A-Z ]*PRIVATE KEY-----' "$1" 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do
    if head -n 1 "$f" | grep -qxE -- '-----BEGIN [A-Z0-9 ]+-----'; then echo "${f#"$1"/}"; fi
  done
  return 0
}

tls_image_rootfs() {  # <image> <dest> — the image's squashfs extracted into <dest>; rc 1 = no readable squashfs
  local off
  rm -rf "$2"; mkdir -p "$2"
  while read -r off; do
    unsquashfs -s -o "$off" "$1" >/dev/null 2>&1 || continue
    unsquashfs -q -no-xattrs -no-progress -d "$2" -o "$off" "$1" >/dev/null 2>&1 || true   # device nodes want root; files do not
    return 0
  done < <(grep -abo 'hsqs' "$1" | cut -d: -f1)
  return 1
}

tls_image_privkeys() {  # <image> -> every private key file in the image's rootfs, by path. rc 1 = found, 2 = unreadable
  local x keys rc
  x=$(mktemp -d) || return 2
  if ! tls_image_rootfs "$1" "$x"; then rm -rf "$x"; echo "cannot read a squashfs in $1" >&2; return 2; fi
  keys=$(tls_dir_privkeys "$x")
  if [ -n "$keys" ]; then printf '%s\n' "$keys"; rc=1; else rc=0; fi
  rm -rf "$x"
  return $rc
}

tls_assert_no_privkey() {  # <image>... — nothing that carries a private key is uploaded: die naming the file
  local img keys rc
  for img in "$@"; do
    keys=$(tls_image_privkeys "$img") && rc=0 || rc=$?   # found is a result, not an error, until judged here
    [ $rc -ne 2 ] || { echo "REFUSED: $img cannot be read, so nothing in it can be vouched for" >&2; return 1; }
    [ $rc -eq 0 ] || {
      echo "REFUSED: $img carries a private key: $(tr '\n' ' ' <<<"$keys")" >&2
      echo "  an uploaded image is public the moment it lands. A real-identity image carries the TLS key: flash it by cable and never upload it; the channel takes the generic image." >&2
      return 1; }
  done
}

tls_assert_pair_baked() {  # <image> — a real-identity ROM: exactly one private key (its TLS key) beside the cert
  local x keys
  x=$(mktemp -d) || return 2
  tls_image_rootfs "$1" "$x" || { rm -rf "$x"; echo "cannot read a squashfs in $1" >&2; return 2; }
  keys=$(tls_dir_privkeys "$x")
  if [ "$keys" != etc/travelcat/tls/privkey.pem ]; then
    rm -rf "$x"; echo "REFUSED: $1 must carry exactly its TLS key (etc/travelcat/tls/privkey.pem); found: ${keys:-none}" >&2; return 1
  fi
  [ -s "$x/etc/travelcat/tls/fullchain.pem" ] || { rm -rf "$x"; echo "REFUSED: $1 carries no /etc/travelcat/tls/fullchain.pem" >&2; return 1; }
  rm -rf "$x"
}

tls_assert_cert_fresh() {  # <image> — the cert an image carries has TLS_RENEW_DAYS or more ahead
  local x left
  x=$(mktemp -d) || return 2
  tls_image_rootfs "$1" "$x" || { rm -rf "$x"; echo "cannot read a squashfs in $1" >&2; return 2; }
  left=$(tls_cert_days "$x/etc/travelcat/tls/fullchain.pem"); rm -rf "$x"
  [ -n "$left" ] && [ "$left" -ge "$TLS_RENEW_DAYS" ] || {
    echo "REFUSED: the cert in $1 has ${left:-no} day(s) left — tools/tls-cert.sh, then rebuild" >&2; return 1; }
}
