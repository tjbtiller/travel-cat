#!/usr/bin/env bash
# publish-ota.sh — cut a Travel Cat release onto the OTA channel (docs/OTA.md).
#
#   1. (optional) bump VERSION, the name people see; ordering is the build stamp's job
#   2. tools/build-image.sh all   — every image built by this run carries one build_id
#   3. the three simulators       — first boot, the engine, the updater — all green or no release
#   4. one signed, immutable release directory per build: build/ota/v<build_id>/
#   5. upload it and point a channel at it (TC_OTA_UPLOAD=none only stages; github / rsync upload)
#
# Usage: tools/publish-ota.sh [--channel stable|beta] [--notes "one line"]
#                             [--bump patch|minor|major] [--no-build] [--no-upload]
#                             [--identity generic|A|B] [--local]
# The default is the PUBLIC image: --identity generic builds and stages the generic, keyless ROM
# for every unit (owner decision). Its ROM identity is generic, and a unit adopting it by OTA
# keeps its name (the kept unit.conf wins over the ROM's).
# The real-identity images A and B carry the TLS private key: local-only, flashed by cable. They
# are never a public-channel publish: selecting one (--identity A|B) is REFUSED unless --local is
# also given, and --local requires TC_OTA_UPLOAD=none (nothing leaves this host). The image that
# is staged is checked before a byte leaves this host (tools/ota-lib.sh).
# Settings: ~/.config/travel-cat/ota.conf (tools/ota-lib.sh). The tree must be committed: the
# stamp names the commit an image was built from.
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/ota-lib.sh

channel=stable notes="" bump="" identity=generic local=0 do_build=1 do_upload=1
while [[ $# -gt 0 ]]; do
  case $1 in
  --channel) channel=$2; shift ;;
  --notes) notes=$2; shift ;;
  --bump) bump=$2; shift ;;
  --identity) identity=$2; shift ;;
  --local) local=1 ;;
  --no-build) do_build=0 ;;
  --no-upload) do_upload=0 ;;
  -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) ota_die "unknown argument '$1'" ;;
  esac
  shift
done
[[ $channel == stable || $channel == beta ]] || ota_die "channel is stable or beta"
case $identity in
  generic|A|B) ;;
  *) ota_die "--identity must be generic, A or B (got '$identity')" ;;
esac
if [[ $identity != generic ]]; then
  [[ $local = 1 ]] || ota_die "REFUSED: the real-identity image ($identity) carries the TLS private key and is local-only — it must never be published to the public channel. Use --local --identity $identity (TC_OTA_UPLOAD=none) to stage it for a bench, or omit --identity for the generic public image"
  [[ $TC_OTA_UPLOAD == none ]] || ota_die "REFUSED: --local stages only — a real-identity image is never uploaded (TC_OTA_UPLOAD=$TC_OTA_UPLOAD)"
fi
ota_need_key
[[ $do_upload = 0 || $TC_OTA_UPLOAD != none ]] || ota_log "TC_OTA_UPLOAD=none: staging only, nothing leaves this host"
[[ -z $bump ]] || tools/bump-version.sh "$bump"
[ -n "$(git status --porcelain --untracked-files=no)" ] && ota_die "uncommitted changes — commit first: the stamp names the commit it was built from"

if [ "$do_build" = 1 ]; then tools/build-image.sh "$identity"; fi
pin=$(sed -n 's/^OPENWRT=//p' tools/build-image.sh)
if [[ $identity == generic ]]; then
  img=images/travelcat-$pin-unit-generic-sysupgrade.bin
else
  img=images/travelcat-$pin-unit-$identity-sysupgrade.bin
fi
[[ -s $img ]] || ota_die "no images — run without --no-build"
# Refused before a single byte leaves this host — and before the sims spend a minute on it: the
# public image carries no private key, and every staged image has a cert with a real run ahead of
# it (every release is how cats renew). A --local real-identity image is allowed its key only on
# this host (nothing leaves it: the upload is disabled and ota_stage_release stays local).
if [[ $identity == generic ]]; then tls_assert_no_privkey "$img"; fi
tls_assert_cert_fresh "$img"
stamp=$(ota_read_image "$img" etc/travelcat/version.json | jq -c .)
[[ $(jq -r .openwrt <<<"$stamp") == "$pin" && $(jq -r .commit <<<"$stamp") != *dirty* ]] || ota_die "images/ are older than the tree — rebuild (drop --no-build)"

# The proof rides the artifact (tools/build-image.sh wrote it when the images were built):
# one full-matrix run on these exact images, never again here. A publish without a matching
# green receipt is refused.
id=$(jq -r .build_id <<<"$stamp")
if [ "${TC_PROOF_WAIVED:-}" = 1 ]; then
  # An explicit, loud, LOCAL-ONLY waiver: the ota simulator's publisher scenarios stage
  # fixture images that never went through build-image.sh. It can never reach a channel —
  # an uploading publish refuses it outright — and it says so in the log.
  [[ $do_upload = 0 || $TC_OTA_UPLOAD == none ]] || ota_die "TC_PROOF_WAIVED=1 is for local staging only (TC_OTA_UPLOAD=none or --no-upload) — a proof waiver never uploads"
  ota_log "NOTICE: proof receipt WAIVED (TC_PROOF_WAIVED=1) — staging without a proof; this is never a release"
else
  proof=build/proof/$id.json
  [[ -s $proof ]] || ota_die "no proof receipt for build $id (build/proof/$id.json missing) — the images carry no full-matrix proof; build with tools/build-image.sh (drop --no-build), never publish unproven images"
  [[ $(jq -r '.ok // false' "$proof") == true ]] || ota_die "the proof receipt for build $id is not green — refused"
  # …and green must mean THE full matrix: tier full, and exactly the five suites, each once. Judged here,
  # where the release leaves, independently of the tool that assembles receipts — a green ok over four
  # suites, a suite counted twice or a tier that is not full is no proof of the image.
  incomplete=$(jq -r '
    ["e2e", "firstboot", "ota", "tcstate", "web"] as $want
    | (.checks // []) as $c
    | [$c[].name] as $names
    | (if .tier == "full" then [] else ["its tier is \(.tier // "absent"), not full"] end)
      + [$want[] as $s | select($names | index($s) | not) | "missing \($s)"]
      + [$c | group_by(.name)[] | select(length > 1) | "duplicated \(.[0].name)"]
      + [$names[] as $n | select($want | index($n) | not) | "\($n) is not a suite of the full matrix"]
    | if length == 0 then "" else join("; ") end' "$proof") \
    || ota_die "the proof receipt for build $id cannot be read as a receipt — refused"
  [ -z "$incomplete" ] || ota_die "the proof receipt for build $id is not the full matrix — refused: $incomplete"
  pkey=$identity; [[ $identity == generic ]] || pkey=$identity
  got=$(jq -r --arg k "$pkey" '.images[$k] // empty' "$proof")
  want=$(sha256sum "$img" | awk '{print $1}')
  [[ -n $got ]] || ota_die "the proof receipt for build $id does not cover the $identity image — refused"
  [[ $got == "$want" ]] || ota_die "images/$img no longer matches the proof receipt (rebuilt or edited after the proof ran) — refused; rebuild and reprove"
  [[ $(jq -r '.commit // ""' "$proof") == "$(jq -r .commit <<<"$stamp")" ]] || ota_die "the proof receipt names a different commit than the image stamp — refused"
  ota_log "proof receipt build/proof/$id.json green: $(jq -r '.checks | map(.name) | join(", ")' "$proof")"
fi

out=$(ota_release_dir "$id")
[ ! -e "$out" ] || ota_die "build $id was staged already — a build is published once (wait a minute and rebuild, or set TC_BUILD_ID)"
if [[ $identity == generic ]]; then
  ota_stage_release "$out" "$notes" "A=$img" "B=$img"   # one image, both units' entry: the kept identity rides over
else
  ota_stage_release "$out" "$notes" "$identity=$img"    # bench-only, local: never a public channel
fi
ota_log "release v$id (Travel Cat $(jq -r .version <<<"$stamp"), OpenWrt $pin) in $out"
jq -c '{build_id, version, openwrt, units: (.units | map_values({size}))}' "$out/manifest.json"
if [ "$do_upload" = 1 ]; then
  ota_upload_release "$out" "$id" "$(jq -r .version <<<"$stamp")" "$pin"
  ota_set_pointer "$out" "$channel"
fi
echo "NEXT: TC_OTA_UPLOAD=$TC_OTA_UPLOAD; a device on channel '$channel' takes it at its next nightly check (docs/OTA.md)."
