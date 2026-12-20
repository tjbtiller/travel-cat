#!/usr/bin/env bash
# tls-cert.sh — issue once and renew when due: the shared pair for https://travelcat.tyler-browning.com
# (docs/DESIGN.md §install). Runs OFF-BOX: a cat never talks to an ACME server and no port opens on
# it. The name is a public DNS A record -> 192.168.77.1 (DNS-only) and the cert is issued over ACME
# DNS-01 through the Cloudflare API token (~/.config/cloudflare/env). acme.sh lives in ~/.acme.sh
# (bootstrapped on the first run: user space, no root, no cron).
#
#   tools/tls-cert.sh                issue when there is no pair yet, renew when TLS_RENEW_DAYS are
#                                    left (tools/tls-lib.sh, 30); otherwise nothing to do
#   tools/tls-cert.sh --force        renew now whatever is left (say, after a revocation)
#   tools/tls-cert.sh --rotate-key   make a NEW key — the last paragraph, and only on purpose
#
# THE KEY NEVER CHANGES. $TLS_DIR/privkey.pem (~/.config/travel-cat/tls, 0600) is made by the first
# issue and every later cert is signed for that same key. That is what lets a renewal reach every
# cat as a certificate riding a normal OTA — a cat keeps its key across upgrades and takes the new
# ROM's cert at first boot — with nobody pushing anything to anybody.
#
# How acme.sh is made to keep it (acme.sh 3.1x, read from its source and not from its help text):
# `--issue --force` and `--signcsr` both MINT A NEW domain key — the latter signs the caller's CSR
# only when its store holds no key — while `--renew`, with or without -f, keeps whatever key sits in
# its store. So before a renewal the pinned key is put into the store, and the cert that comes back
# is judged against the pinned key, never against whatever acme.sh left there. A cert that is not
# for THIS key is refused and nothing is installed.
#
# The renewal state is acme.sh's own directory for the name. A rebuilt ~/.acme.sh has none, and a
# fresh `--issue` there would mint a different key, so a copy of that directory is kept in
# $TLS_DIR/acme-store after every run and put back when it is missing. Back the whole of $TLS_DIR up.
#
# Rotating the key is another matter. A cat holding the old key cannot use a cert made for the new
# one, so the order is: rotate here, tools/tls-push.sh the new pair to EVERY cat, and only then
# publish an image. --rotate-key says so again when it runs. Needs: curl jq openssl; network.
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/tls-lib.sh

force=0 rotate=0
for a in "${@:-}"; do
  case $a in
  --force) force=1 ;;
  --rotate-key) rotate=1 force=1 ;;   # a rotation is never "nothing to do"
  -h|--help) sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  '') ;;   # no arguments at all
  *) echo "usage: $0 [--force] [--rotate-key]" >&2; exit 2 ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }

key=$TLS_DIR/privkey.pem cert=$TLS_DIR/fullchain.pem
store=$TLS_ACME/${TLS_DOMAIN}_ecc            # acme.sh's directory for an ECDSA P-384 cert of this name
backup=$TLS_DIR/acme-store
install -d -m 700 "$TLS_DIR"; umask 077

if [ "$force" = 0 ] && tls_verify "$TLS_DIR" quiet >/dev/null 2>&1 && [ "$(tls_cert_days "$cert")" -ge "$TLS_RENEW_DAYS" ]; then
  tls_verify "$TLS_DIR"; echo "== nothing to do (--force renews now)"; exit 0
fi

if [ "$rotate" = 1 ] && [ -s "$key" ]; then
  mv "$key" "$key.rotated-$(date +%Y%m%d-%H%M%S)"
  echo "== the old key is set aside beside the new one; a cat still holding it needs the new pair pushed"
fi
if [ ! -s "$key" ] && [ -s "$cert" ] && [ "$rotate" = 0 ]; then
  die "$key is gone while $cert is still there. Restore the key (every real-identity cat's ROM holds it), or pass --rotate-key on purpose"
fi

tls_cf_token
tls_ensure_a_record
[ -x "$TLS_ACME/acme.sh" ] || { echo "== bootstrapping acme.sh -> $TLS_ACME"; git clone --depth 1 https://github.com/acmesh-official/acme.sh.git "$TLS_ACME"; }
export CF_Token="$CF_TOKEN"
[ -z "$CF_ACCOUNT_ID" ] || export CF_Account_ID="$CF_ACCOUNT_ID"

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir "$work/pair"
if [ -s "$key" ]; then
  # A RENEWAL, for the key every cat holds
  if [ ! -s "$store/$TLS_DOMAIN.conf" ]; then
    [ -d "$backup" ] || die "no acme.sh state for $TLS_DOMAIN under $store and no copy in $backup: restore ~/.acme.sh from your backup (a fresh --issue would mint a different key), or pass --rotate-key"
    rm -rf "$store"; cp -a "$backup" "$store"
    echo "== ~/.acme.sh had no state for $TLS_DOMAIN: put back from $backup"
  fi
  install -d -m 700 "$store"
  install -m 600 "$key" "$store/$TLS_DOMAIN.key"   # acme.sh signs for whatever key sits there
  echo "== renewing via ACME DNS-01 (Let's Encrypt): $TLS_DOMAIN"
  "$TLS_ACME/acme.sh" --renew -d "$TLS_DOMAIN" --ecc -f
  install -m 600 "$key" "$store/$TLS_DOMAIN.key"   # and the store holds this key again, whatever it did
  cp "$key" "$work/pair/privkey.pem"; cp "$store/fullchain.cer" "$work/pair/fullchain.pem"
  tls_verify "$work/pair"                          # not for THIS key: refused, nothing installed
  install -m 644 "$work/pair/fullchain.pem" "$cert.new" && mv -f "$cert.new" "$cert"
else
  # THE FIRST ISSUE (or a rotation): acme.sh makes the key, and this host adopts it as THE key
  echo "== issuing via ACME DNS-01 (Let's Encrypt): $TLS_DOMAIN"
  issue_args=(--issue --dns dns_cf --server letsencrypt -d "$TLS_DOMAIN" --keylength ec-384)
  [ "$rotate" = 1 ] && issue_args+=(--force)   # the ONLY way acme.sh makes a new key — so the only way this script ever asks for one
  rc=0; "$TLS_ACME/acme.sh" "${issue_args[@]}" || rc=$?
  [ "$rc" = 0 ] || [ "$rc" = 2 ] || die "acme.sh failed (rc=$rc)"   # 2: a valid cert is already there — adopted below
  [ -s "$store/$TLS_DOMAIN.key" ] && [ -s "$store/fullchain.cer" ] || die "acme.sh left no pair in $store"
  cp "$store/$TLS_DOMAIN.key" "$work/pair/privkey.pem"; cp "$store/fullchain.cer" "$work/pair/fullchain.pem"
  tls_verify "$work/pair"
  install -m 600 "$work/pair/privkey.pem" "$key.new" && mv -f "$key.new" "$key"
  install -m 644 "$work/pair/fullchain.pem" "$cert.new" && mv -f "$cert.new" "$cert"
  echo "== the key (ECDSA P-384) in $key is THE key from now on: it leaves this host only inside a cable-flashed image or tools/tls-push.sh"
fi
rm -rf "$backup"; cp -a "$store" "$backup"; chmod -R go-rwx "$backup"
tls_verify "$TLS_DIR"
echo "== ship it: every image carries this cert (tools/build-image.sh), so the next release renews every cat"
[ "$rotate" = 0 ] || echo "== THE KEY CHANGED: tools/tls-push.sh every cat BEFORE publishing an image made for the new key"
