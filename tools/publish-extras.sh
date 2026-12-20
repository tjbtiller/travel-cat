#!/usr/bin/env bash
# publish-extras.sh — build and publish the PRIVATE extras channel (docs-private/EXTRAS-CHANNEL.md).
#
#   tools/publish-extras.sh stage <payload-root> <name> <version> "<notes>" [min-build]
#   tools/publish-extras.sh manifest            rebuild the channel tree from every staged extra
#   tools/publish-extras.sh upload              rsync the channel tree to TC_EXTRAS_RSYNC_DEST
#   tools/publish-extras.sh all <payload-root> <name> <version> "<notes>" [min-build]
#
# A payload root is the extra's own tree, root-relative (usr/lib/travelcat/extras/<name>/,
# etc/travelcat/extras/<name>/, www/travelcat/extras/<name>/): what tc-extras unpacks is what you
# packed. `stage` packs and signs the bundle with the release key; `manifest` rewrites
# manifest.json from every staged extra and signs it; `upload` copies the tree to the webroot.
# Settings (TC_EXTRAS_UPLOAD, TC_EXTRAS_RSYNC_DEST, TC_EXTRAS_URL) come from
# ~/.config/travel-cat/ota.conf — tools/extras-lib.sh. Staging and signing never touch the network.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=tools/extras-lib.sh
. tools/extras-lib.sh

case "${1:-}" in
  stage)
    [[ $# -ge 5 && $# -le 6 ]] || { echo "usage: $0 stage <payload-root> <name> <version> \"<notes>\" [min-build]" >&2; exit 2; }
    [[ -d $2 ]] || extras_die "no payload root at $2"
    extras_stage "$2" "$3" "$4" "$5" "${6:-0}"
    echo "next: $0 manifest   — then $0 upload   (nothing has left this box)" ;;
  manifest)
    rm -rf "$EXTRAS_CHANNEL"
    extras_manifest "$EXTRAS_CHANNEL"
    [[ $TC_EXTRAS_UPLOAD == rsync ]] && echo "next: $0 upload   -> $TC_EXTRAS_RSYNC_DEST" || echo "upload is off (TC_EXTRAS_UPLOAD=$TC_EXTRAS_UPLOAD): the tree is staged in $EXTRAS_CHANNEL" ;;
  upload)
    extras_upload "$EXTRAS_CHANNEL" ;;
  all)
    [[ $# -ge 5 && $# -le 6 ]] || { echo "usage: $0 all <payload-root> <name> <version> \"<notes>\" [min-build]" >&2; exit 2; }
    [[ -d $2 ]] || extras_die "no payload root at $2"
    extras_stage "$2" "$3" "$4" "$5" "${6:-0}"
    rm -rf "$EXTRAS_CHANNEL"; extras_manifest "$EXTRAS_CHANNEL"
    extras_upload "$EXTRAS_CHANNEL" ;;
  *)
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:+2}" ;;
esac
