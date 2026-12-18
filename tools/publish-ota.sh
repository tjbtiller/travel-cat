#!/usr/bin/env bash
# publish-ota.sh — cut a Travel Cat release onto the OTA channel (docs/OTA.md).
#
#   1. (optional) bump VERSION, the name people see; ordering is the build stamp's job
#   2. tools/build-image.sh all   — every image built by this run carries one build_id
#   3. the three simulators       — first boot, the engine, the updater — all green or no release
#   4. one signed, immutable release directory per build: build/ota/v<build_id>/
#   5. upload it and point a channel at it (TC_OTA_UPLOAD=none only stages; github / rsync upload)
#
# Usage: tools/publish-ota.sh [--channel stable|beta] [--notes "one line"] [--bump patch|minor|major]
#                             [--no-build] [--no-upload]
# Settings: ~/.config/travel-cat/ota.conf (tools/ota-lib.sh). The tree must be committed: the
# stamp names the commit an image was built from.
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/ota-lib.sh

channel=stable notes="" bump="" do_build=1 do_upload=1
while [[ $# -gt 0 ]]; do
  case $1 in
  --channel) channel=$2; shift ;;
  --notes) notes=$2; shift ;;
  --bump) bump=$2; shift ;;
  --no-build) do_build=0 ;;
  --no-upload) do_upload=0 ;;
  -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) ota_die "unknown argument '$1'" ;;
  esac
  shift
done
[[ $channel == stable || $channel == beta ]] || ota_die "channel is stable or beta"
ota_need_key
[[ $do_upload = 0 || $TC_OTA_UPLOAD != none ]] || ota_log "TC_OTA_UPLOAD=none: staging only, nothing leaves this host"
[[ -z $bump ]] || tools/bump-version.sh "$bump"
[ -n "$(git status --porcelain --untracked-files=no)" ] && ota_die "uncommitted changes — commit first: the stamp names the commit it was built from"

if [ "$do_build" = 1 ]; then tools/build-image.sh all; fi
pin=$(sed -n 's/^OPENWRT=//p' tools/build-image.sh)
A=images/travelcat-$pin-unit-A-sysupgrade.bin
B=images/travelcat-$pin-unit-B-sysupgrade.bin
[[ -s $A && -s $B ]] || ota_die "no images — run without --no-build"
stamp=$(ota_read_image "$A" etc/travelcat/version.json | jq -c .)
[[ $(jq -r .openwrt <<<"$stamp") == "$pin" && $(jq -r .commit <<<"$stamp") != *dirty* ]] || ota_die "images/ are older than the tree — rebuild (drop --no-build)"

ota_log "simulators on these exact images"
tools/simulate-firstboot.sh all | tail -n 1
tools/simulate-tcstate.sh | tail -n 1
tools/simulate-ota.sh | tail -n 1

id=$(jq -r .build_id <<<"$stamp")
out=$(ota_release_dir "$id")
[ ! -e "$out" ] || ota_die "build $id was staged already — a build is published once (wait a minute and rebuild, or set TC_BUILD_ID)"
ota_stage_release "$out" "$notes" "$A" "$B"
ota_log "release v$id (Travel Cat $(jq -r .version <<<"$stamp"), OpenWrt $pin) in $out"
jq -c '{build_id, version, openwrt, units: (.units | map_values({size}))}' "$out/manifest.json"
if [ "$do_upload" = 1 ]; then
  ota_upload_release "$out" "$id" "$(jq -r .version <<<"$stamp")" "$pin"
  ota_set_pointer "$out" "$channel"
fi
echo "NEXT: TC_OTA_UPLOAD=$TC_OTA_UPLOAD; a device on channel '$channel' takes it at its next nightly check (docs/OTA.md)."
