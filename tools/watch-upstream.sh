#!/usr/bin/env bash
# watch-upstream.sh — keep every Travel Cat on the newest OpenWrt of its series with nobody
# watching (docs/OTA.md §Upstream). Run hourly from the user timer (tools/systemd/):
#
#   1. upstream  downloads.openwrt.org/.versions.json names a 25.12.x newer than the pin in
#                tools/build-image.sh -> in a worktree of its own: bump the pin and VERSION,
#                build all images, run the three simulators, publish to beta. All green, or nothing.
#   2. promote   a build that has sat on beta for TC_OTA_SOAK_HOURS goes to stable
#                (touch ~/.local/state/travel-cat-ota/hold to stop that while it exists)
#   3. app       opt-in (TC_OTA_AUTO_PUBLISH=1): commits on the base branch that touch the image
#                (files/, web/, tools/, VERSION) are published to beta the same way.
#
# Only point releases of the PINNED series are taken unwatched: a new series (26.x) changes
# kernels and packages too much to ship without a human on the bench.
# Usage: tools/watch-upstream.sh [--check-only]      exit 10 = a newer upstream exists
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/ota-lib.sh
check_only=0
[[ ${1:-} != --check-only ]] || check_only=1
mkdir -p "$OTA_STATE"
WT=

# release_worktree <new-openwrt-version|''> <ref> -> $WT: a checkout of its own, never the owner's
release_worktree() {
  local ver=$1 ref=$2 branch v
  WT=${TC_UPSTREAM_WORKTREE:-$OTA_ROOT.upstream-watch}
  branch="chore/upstream-$series"
  if [ ! -d "$WT" ]; then git worktree add -q "$WT" -b "$branch" "$ref"
  else git -C "$WT" checkout -q "$branch"; git -C "$WT" reset -q --hard "$ref"; fi
  # what a build needs and git never carries: the two identities and the ImageBuilder
  mkdir -p "$WT/identities" "$WT/images/upstream"
  cp -a "$OTA_ROOT"/identities/unit-?.json "$OTA_ROOT"/identities/unit-?.conf "$WT/identities/"
  [ -d "$WT/imagebuilder" ] || cp -a --reflink=auto "$OTA_ROOT/imagebuilder" "$WT/imagebuilder" 2>/dev/null || true
  [ -n "$ver" ] || return 0
  v=$(tr -d '[:space:]' < "$WT/VERSION")
  sed -i "s/^OPENWRT=.*/OPENWRT=$ver/" "$WT/tools/build-image.sh"
  printf '%s\n' "${v%.*}.$((${v##*.} + 1))" > "$WT/VERSION"   # an upstream security bump is a patch
  git -C "$WT" add tools/build-image.sh VERSION
  git -C "$WT" commit -q -m "chore(release): OpenWrt $ver — Travel Cat v$(cat "$WT/VERSION")" -m "Co-Authored-By: omp"
}

# ota_release_in <worktree> <notes> <skip-if-pinned|''> <channel>: build, simulate, publish, remember
ota_release_in() {
  local wt=$1 notes=$2 skip=$3 ch=$4 id pin
  pin=$(sed -n 's/^OPENWRT=//p' "$wt/tools/build-image.sh")
  [ "$pin" != "$skip" ] || { ota_log "OpenWrt $skip was released already"; return 0; }
  "$wt/tools/publish-ota.sh" --channel "$ch" --notes "$notes"
  id=$(cd "$wt" && ota_read_image "images/travelcat-$pin-unit-A-sysupgrade.bin" etc/travelcat/version.json | jq -r .build_id)
  jq -n --argjson id "$id" --argjson since "$(date +%s)" --arg c "$(git -C "$wt" rev-parse HEAD)" '{build_id: $id, since: $since, commit: $c}' > "$OTA_STATE/beta.json"
  echo "{\"commit\": \"$(git -C "$wt" rev-parse HEAD)\"}" > "$OTA_STATE/published.json"
  [ "$TC_UPSTREAM_PUSH" != 1 ] || git -C "$wt" push -q origin HEAD
  ota_log "build $id is on beta; stable follows after ${TC_OTA_SOAK_HOURS}h unless $OTA_STATE/hold exists"
}

pin=$(sed -n 's/^OPENWRT=//p' tools/build-image.sh)
series=${pin%.*}
latest=$(curl -fsSL -m 60 https://downloads.openwrt.org/.versions.json |
         jq -r --arg s "$series" '[.versions_list[] | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
                                   | select(startswith($s + "."))] | sort_by(split(".") | map(tonumber)) | last // empty')
if [ -z "$latest" ]; then ota_log "downloads.openwrt.org named no $series.x release — next hour"; exit 0; fi
if [ "$latest" = "$pin" ] || [ "$(printf '%s\n%s\n' "$pin" "$latest" | sort -V | tail -n 1)" = "$pin" ]; then
  ota_log "OpenWrt $pin is the newest $series.x"
else
  ota_log "OpenWrt $latest is out (pinned: $pin)"
  [ "$check_only" = 0 ] || exit 10
  if [ "$TC_UPSTREAM_AUTO" != 1 ]; then
    ota_log "report only (TC_UPSTREAM_AUTO=0): set OPENWRT=$latest in tools/build-image.sh, then tools/publish-ota.sh"
    exit 10
  fi
  git fetch -q origin || true
  release_worktree "$latest" "$(git rev-parse -q --verify "origin/$TC_UPSTREAM_BASE" 2>/dev/null || git rev-parse -q --verify "$TC_UPSTREAM_BASE")"
  ota_release_in "$WT" "OpenWrt $latest" "" beta
  exit 0
fi
[ "$check_only" = 0 ] || exit 0

# ---- what soaked on beta goes to stable ----------------------------------------------------------------------
if [ -s "$OTA_STATE/beta.json" ] && [ "$TC_OTA_AUTO_PROMOTE" = 1 ] && [ ! -e "$OTA_STATE/hold" ]; then
  read -r since bid < <(jq -r '"\(.since) \(.build_id)"' "$OTA_STATE/beta.json")
  if (( $(date +%s) - since >= TC_OTA_SOAK_HOURS * 3600 )); then tools/promote-ota.sh "$bid" stable; fi
fi

# ---- app changes, opt-in, through the same gates --------------------------------------------------------------
if [ "${TC_OTA_AUTO_PUBLISH:-0}" = 1 ] && [ "$TC_OTA_UPLOAD" != none ]; then
  git fetch -q origin || true
  head=$(git rev-parse -q --verify "origin/$TC_UPSTREAM_BASE" 2>/dev/null || git rev-parse -q --verify "$TC_UPSTREAM_BASE")
  last=$(jq -r '.commit // ""' "$OTA_STATE/published.json" 2>/dev/null || true)
  if [ -n "$last" ] && ! git diff --quiet "$last" "$head" -- files web tools VERSION; then
    ota_log "image changes on $TC_UPSTREAM_BASE since ${last:0:7}"
    release_worktree "" "$head"
    ota_release_in "$WT" "$(git log -1 --format=%s "$head")" x beta
  fi
fi
