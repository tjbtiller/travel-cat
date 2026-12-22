#!/usr/bin/env bash
# release.sh — the whole release as one command, or in two steps.
#
#   tools/dev/release.sh [--dry-run] [--channel stable|beta] [--notes "one line"] [build-prove|publish]
#
# build-prove : tools/build-image.sh all — one build_id, three images, and the FULL matrix on
#               them exactly once (build/proof/<build-id>.json). Stops there.
# publish     : requires that receipt (publish-ota.sh verifies the images on disk still hash-
#               match it and never re-runs suites) -> GitHub snapshot through
#               ~/tools/travelcat-gh-push.sh (SNAPSHOT COMMITS ONLY) -> the flash leg by API through
#               cat.sh (tools/dev/flash-unit.sh, flash_both): unit B first, unit A only once B is
#               green, this PC's Wi-Fi back on unit B -> summary.
# no argument : both, in sequence.
#
# The stop between the two is where a lane waits on another lane's on-unit proof of the built
# image: nothing is published until someone runs `publish`.
#
# A red unit B ends the leg: unit A is not flashed (release.sh once went on to the second cat after
# the first had failed on the same image; its red was only counted at the end).
#
# Per unit (unit B, then unit A — tools/dev/flash-unit.sh, every request through cat.sh): the TV
# bundle brought to the store's current (extras.install when it is installed but behind), the followed
# teams read, a restart through the unit's API, the install by API with ONE retry after a memory
# refusal, the wait for the TV bundle and the channel list to come back, then the verification list —
# build, identity and own Wi-Fi, the updater, the Library and its stick, the app on http and https,
# Live TV (a segment, the pause request), name resolution, and the Channels tab in one screenshot.
# Every red is named by unit and check. Afterwards this PC's Wi-Fi is back on unit B.
#
# Refuses to start while another release holds the release lock. Unit A is never hot-pushed
# (push.sh) — it only ever sees a released, proven image. Never a router name, SSID or key.
set -euo pipefail
cd "$(dirname "$0")/../.."

cmd=both channel=stable notes="" dry=0 FLASH_RED=0
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) dry=1 ;;
    --channel) channel=$2; shift ;;
    --notes) notes=$2; shift ;;
    -h|--help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    build-prove|publish) cmd=$1 ;;
    *) echo "unknown argument '$1'" >&2; exit 2 ;;
  esac
  shift
done
[[ $channel == stable || $channel == beta ]] || { echo "channel is stable or beta" >&2; exit 2; }

die() { echo "release.sh: $*" >&2; exit 1; }
ident() { local f=identities/unit-$1.json; [ -s "$f" ] || f=$HOME/Projects/travel-cat/identities/unit-$1.json; printf '%s' "$f"; }
COMMON=$(git rev-parse --path-format=absolute --git-common-dir)
exec 8>>"$COMMON/tc-release.lock"
flock -n 8 || die "REFUSED — another release holds the release lock"
(   # everything from here on runs with the lock's fd CLOSED for every child (the subshell closes it; this
    # shell keeps fd 8, and so the lock, until the script ends). Open, it was inherited by every process
    # the release started — the simulators' orphaned guests held tc-release.lock after one matrix, and
    # the next release would have been refused as "another release holds the release lock".

tip=$(git rev-parse --short HEAD)
version=$(cat VERSION 2>/dev/null || echo '?')
echo "== release @ $tip (Travel Cat $version, channel $channel, step: $cmd)"

# ---- preflight -------------------------------------------------------------------------------------------
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes — commit first: the stamp names the commit it was built from"
for f in tools/build-image.sh tools/publish-ota.sh "$HOME/tools/travelcat-gh-push.sh" "$HOME/tools/travelcat-qc-regen.sh" \
         tools/dev/cat.sh tools/dev/unit-lease.sh tools/dev/flash-unit.sh tools/dev/tv-shot.sh "$(ident A)" "$(ident B)"; do
  [ -e "$f" ] || die "missing: $f"
done
. tools/ota-lib.sh
[[ ${TC_OTA_UPLOAD:-} != none ]] || die "TC_OTA_UPLOAD=none stages only — a release must reach the channel (check ~/.config/travel-cat/ota.conf)"
ota_need_key
PIN=$(sed -n 's/^OPENWRT=//p' tools/build-image.sh)
GENERIC=images/travelcat-$PIN-unit-generic-sysupgrade.bin

if [ $dry = 1 ]; then
  cat <<EOF
== DRY RUN — nothing is built, published, uploaded or flashed
   step 1  build-prove : tools/build-image.sh all -> build/proof/<build-id>.json (the full matrix, once)
           -- the stop: a lane may prove the built image on a unit before anything is published
   step 2  publish     : tools/publish-ota.sh --channel $channel --no-build (consumes the receipt)
                         ~/tools/travelcat-gh-push.sh (snapshot commit only)
                         then the flash step, unit B then unit A (the plan for each unit follows)
   last proof receipts: $(ls -t build/proof/*.json 2>/dev/null | head -3 | xargs -r basename -a | tr '\n' ' ')
   preflight green; tree clean at $tip
EOF
  # the flash step's own plan, per unit, from the file that runs it
  TC_FLASH_DRY=1 . tools/dev/flash-unit.sh
  flash_unit B "<build-id>"; flash_unit A "<build-id>"
  echo "     after unit A: this PC's Wi-Fi back on unit B, asserted by cat.sh"
  exit 0
fi

[ "$(git rev-parse HEAD)" = "$(git rev-parse feat/open-wifi)" ] || die "release from the landing tip: this worktree is not feat/open-wifi — land first, then release"

if [ "$cmd" = both ] || [ "$cmd" = build-prove ]; then
  # ---- step 1: build + prove ----------------------------------------------------------------------------
  echo "== 1/2 build-prove"
  tools/build-image.sh all
  echo "== proof written; nothing is published until 'tools/dev/release.sh publish' runs"
  if [ "$cmd" = build-prove ]; then
    echo "next: prove the built image on a unit if you need to, then: tools/dev/release.sh publish --channel $channel"
    exit 0
  fi
fi

# ---- step 2: publish -------------------------------------------------------------------------------------
bid=$(ota_read_image "$GENERIC" etc/travelcat/version.json | jq -r .build_id) || die "no built images — run build-prove first"
receipt=build/proof/$bid.json
[ -s "$receipt" ] || die "no proof receipt for build $bid — run build-prove first; nothing is released without one"
jq -e '.ok == true' "$receipt" >/dev/null || die "proof receipt not green — no release"
[ "$(jq -r .commit "$receipt")" = "$tip" ] || die "the tree moved since the proof (receipt $(jq -r .commit "$receipt"), tree $tip) — build-prove again"

echo "== 2/2 publish (consumes the receipt; no suites re-run)"
tools/publish-ota.sh --channel "$channel" --no-build ${notes:+--notes "$notes"}
echo "== GitHub snapshot"
~/tools/travelcat-gh-push.sh

# ---- the flash: unit B, then unit A -------------------------------------------------------------------------------
. tools/dev/flash-unit.sh
flash_both "$bid" || FLASH_RED=1   # unit B, then unit A only once B is green, then this PC back on unit B

cat <<EOF

== RELEASE SUMMARY
   build $bid (Travel Cat $version), channel $channel, tip $tip
   proof: $receipt ($(jq -r '.checks | length' "$receipt") checks, $(jq -r '.proof_seconds // "?"' "$receipt")s) — consumed, suites NOT re-run
   github: snapshot only (development history stayed local)
   units: B then A (A only once B is green) — TV bundle current, restart by API, install by API (one retry after
          a memory refusal), the channel list back, then every check; each red is named above by unit and check
EOF
[ "${FLASH_RED:-0}" = 0 ] || die "RED — at least one unit or check is red (see the RED lines above)"
) 8>&-
