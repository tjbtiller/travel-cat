#!/usr/bin/env bash
# tls-push.sh — give ONE cat the shared TLS pair over SSH, and turn https on with no reboot.
#
# For a cat that boots with no key: one flashed from the channel (generic) image, or one whose kept
# pair went with a factory reset after an upgrade. A real-identity ROM carries the pair from its
# first boot and needs none of this. The key reaches a cat by cable or by this push and by nothing
# else — never an uploaded image, never the extras origin (anyone who knows that address can read
# the whole tree). Needs the pair tools/tls-cert.sh issued; its state is verified before it moves.
#
#   tools/tls-push.sh [host]       default 192.168.77.1; a tailnet name or address works the same:
#                                  root login is key-only, the image's owner key list
#
# BusyBox only, on the far end: mkdir, tar, mv, tc-tls — a cat has no `install`.
# The pair travels as one stream. Each half lands beside its target and is renamed into place —
# the cert first — so uhttpd only ever opens a whole pair, and only once `tc-tls configure`
# reloads it (the same command a first boot runs). Needs: ssh tar.
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/tls-lib.sh

host=${1:-192.168.77.1}
[[ $# -le 1 && $host != -* ]] || { echo "usage: $0 [host]" >&2; exit 2; }
tls_verify "$TLS_DIR" || { echo "the pair in $TLS_DIR is not shippable — tools/tls-cert.sh first" >&2; exit 1; }

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
umask 077; mkdir "$work/bundle"
cp "$TLS_DIR/fullchain.pem" "$work/bundle/fullchain.pem.new"
cp "$TLS_DIR/privkey.pem" "$work/bundle/privkey.pem.new"
echo "== pushing the pair to root@$host over ssh"
tar -czf - --numeric-owner --owner=0 --group=0 --mode='u=rw,go=' -C "$work/bundle" fullchain.pem.new privkey.pem.new | ssh "root@$host" '
  T=/etc/travelcat/tls
  mkdir -p "$T" && chmod 700 "$T" && tar -xzf - -C "$T" &&
  mv -f "$T/fullchain.pem.new" "$T/fullchain.pem" && mv -f "$T/privkey.pem.new" "$T/privkey.pem" &&
  /usr/bin/tc-tls configure && /usr/bin/tc-tls status'
echo "== done: that cat serves https://$TLS_DOMAIN; the pair is kept across upgrades, and the next release renews its cert"
