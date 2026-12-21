#!/usr/bin/env bash
# release.sh — the whole release as one command, or in two steps.
#
#   tools/dev/release.sh [--dry-run] [--channel stable|beta] [--notes "one line"] [build-prove|publish]
#
# build-prove : tools/build-image.sh all — one build_id, three images, and the FULL matrix on
#               them exactly once (build/proof/<build-id>.json). Stops there.
# publish     : requires that receipt (publish-ota.sh verifies the images on disk still hash-
#               match it and never re-runs suites) -> GitHub snapshot through
#               ~/tools/travelcat-gh-push.sh (SNAPSHOT COMMITS ONLY) -> flash both routers by
#               API through cat.sh, unit B first then unit A -> summary.
# no argument : both, in sequence.
#
# The stop between the two is where a lane waits on another lane's on-unit proof of the built
# image: nothing is published until someone runs `publish`.
#
# Per unit, the flash step: confirm the TV bundle is current (the unit's own extras check
# restores what a firmware update removed), restart the unit through its API, install by API,
# one retry after another restart if refused for memory, then the verification list: build id,
# identity, TV bundle current + a Live TV segment, the Library.
#
# Refuses to start while another release holds the release lock. Unit A is never hot-pushed
# (push.sh) — it only ever sees a released, proven image. Never a router name, SSID or key.
set -euo pipefail
cd "$(dirname "$0")/../.."

cmd=both channel=stable notes="" dry=0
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

tip=$(git rev-parse --short HEAD)
version=$(cat VERSION 2>/dev/null || echo '?')
echo "== release @ $tip (Travel Cat $version, channel $channel, step: $cmd)"

# ---- preflight -------------------------------------------------------------------------------------------
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes — commit first: the stamp names the commit it was built from"
for f in tools/build-image.sh tools/publish-ota.sh "$HOME/tools/travelcat-gh-push.sh" "$HOME/tools/travelcat-qc-regen.sh" \
         tools/dev/cat.sh tools/dev/unit-lease.sh "$(ident A)" "$(ident B)"; do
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
                         per unit, B then A: TV bundle current (extras.check if not) -> restart by API
                         -> ota.install -> one retry after a restart if refused for memory
                         -> build id, identity, TV bundle + a Live TV segment, the Library
   last proof receipts: $(ls -t build/proof/*.json 2>/dev/null | head -3 | xargs -r basename -a | tr '\n' ' ')
   preflight green; tree clean at $tip
EOF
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

# ---- flash by API ----------------------------------------------------------------------------------------
TV_EXTRA=tv   # the Live TV bundle's name on the extras channel
unit_state() { tools/dev/cat.sh --wait 300 "$1" state; }   # lease + SSID + identity asserted inside

wait_back() {   # <unit>: after a restart or a flash the cat is away; wait for its API to answer again
  local i s
  for i in $(seq 1 40); do
    if s=$(unit_state "$1" 2>/dev/null) && [ -n "$(jq -r '.cat // empty' <<<"$s" 2>/dev/null)" ]; then
      printf '%s' "$s"; return 0
    fi
    sleep 15
  done
  return 1
}
restart_unit() {   # <unit>: through its own API, seen going down, then waited back
  local i down=0
  echo "   restart by API"
  tools/dev/cat.sh --wait 120 "$1" reboot >/dev/null
  for i in $(seq 1 18); do   # the cat must actually go away: a restart that never happened is not one
    unit_state "$1" >/dev/null 2>&1 || { down=1; break; }
    sleep 5
  done
  [ $down = 1 ] || { echo "   RED — unit $1 did not restart (its API never went away)"; return 1; }
  wait_back "$1" >/dev/null || { echo "   RED — unit $1 did not come back after the restart"; return 1; }
}
# the TV bundle is current when the channel's own record says so: installed, its files there,
# and the channel's version the one on the cat
tv_bundle() {   # <unit> -> prints "current" or the reason; 0 when current
  local s offer
  s=$(unit_state "$1")
  offer=$(jq -c --arg n "$TV_EXTRA" '.extras_channel.available[]? | select(.name == $n)' <<<"$s")
  [ -n "$offer" ] || { echo "no $TV_EXTRA offer on the channel"; return 1; }
  if jq -e '.installed == true and .missing == false and .update == false' <<<"$offer" >/dev/null; then echo current; return 0; fi
  echo "installed=$(jq -r .installed <<<"$offer") missing=$(jq -r .missing <<<"$offer") update=$(jq -r .update <<<"$offer") — on the cat: $(jq -r --arg n "$TV_EXTRA" '[.extras_channel.installed[]? | select(.name == $n) | .version][0] // "none"' <<<"$s"), channel: $(jq -r .version <<<"$offer")"
}
tv_ensure() {   # <unit>: not current -> the unit's own extras check (it restores what a firmware update removed)
  local u=$1 why i s
  if why=$(tv_bundle "$u"); then return 0; fi
  echo "   TV bundle not current ($why) — extras.check"
  tools/dev/cat.sh --wait 120 "$u" extras.check >/dev/null
  for i in $(seq 1 24); do
    sleep 5
    s=$(unit_state "$u" 2>/dev/null) || continue
    [ -z "$(jq -r '.extras_channel.busy // ""' <<<"$s" 2>/dev/null)" ] || continue
    if why=$(tv_bundle "$u"); then return 0; fi
    break
  done
  echo "   TV bundle still not current: $(tv_bundle "$u" 2>/dev/null)"
  return 1
}
tv_segment() {   # <unit>: a real Live TV segment through the relay
  local s tok url idx seg segurl segf bytes chan i
  s=$(unit_state "$1")
  [ "$(jq -r '.tv.channels // 0' <<<"$s")" -gt 0 ] || { echo "tv: RED — no channels"; return 1; }
  chan=$(tools/dev/cat.sh --wait 60 "$1" extras/tv/cgi/relay/guide | jq -r '.rows[0].id // .channels[0].id // empty' 2>/dev/null || true)
  [ -n "$chan" ] || { echo "tv: RED — guide gave no channel"; return 1; }
  tools/dev/cat.sh --wait 60 "$1" tv.play --data "{\"id\":\"$chan\"}" >/dev/null
  url=""; tok=""
  for i in $(seq 1 12); do
    s=$(unit_state "$1")
    tok=$(jq -r '.tv.play.token // empty' <<<"$s"); url=$(jq -r '.tv.play.url // empty' <<<"$s")
    [ "$(jq -r '.tv.state // "idle"' <<<"$s")" = playing ] && [ -n "$url" ] && break
    sleep 5
  done
  [ -n "$url" ] || { echo "tv: RED — no relay session started"; return 1; }
  idx=$(curl -fsS --max-time 20 "http://192.168.77.1$url") || { echo "tv: RED — index.m3u8 did not answer"; return 1; }
  seg=$(grep -v -E '^(#|$)' <<<"$idx" | head -1)
  [ -n "$seg" ] || { echo "tv: RED — index lists no segment"; return 1; }
  case $seg in /*) segurl="http://192.168.77.1$seg" ;; *) segurl="http://192.168.77.1${url%/*}%2F$seg" ;; esac
  segf=$(mktemp)
  if ! curl -fsS --max-time 30 -o "$segf" "$segurl" || [ ! -s "$segf" ]; then rm -f "$segf"; echo "tv: RED — segment fetch failed"; return 1; fi
  bytes=$(wc -c < "$segf"); rm -f "$segf"
  tools/dev/cat.sh --wait 60 "$1" tv.play.stop --data "{\"token\":\"$tok\"}" >/dev/null 2>&1 || :
  echo "tv: segment green ($bytes B through the relay)"
}
library_check() {   # <unit>: the Library's own listener answers
  local s code
  s=$(unit_state "$1")
  if [ "$(jq -r '.storage.library.mode // "none"' <<<"$s")" = none ]; then
    echo "library: NOT CONFIGURED — listener proof skipped"; return 0
  fi
  jq -e '.storage.library.mounted == true' <<<"$s" >/dev/null || { echo "library: RED — not mounted"; return 1; }
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 'http://192.168.77.1:8081/dav/') || code=000
  [ "$code" != 000 ] || { echo "library: RED — nothing listening on :8081"; return 1; }
  echo "library: green (mounted, WebDAV answers HTTP $code)"
}
verify_unit() {   # <unit> <wanted-tv 0|1>: the list after an install
  local s
  s=$(wait_back "$1") || { echo "   RED — unit $1 did not come back"; return 1; }
  [ "$(jq -r '.ota.current.build_id // 0' <<<"$s")" = "$bid" ] \
    || { echo "   RED — build id $(jq -r '.ota.current.build_id // 0' <<<"$s"), wanted $bid"; return 1; }
  echo "   build $bid ($(jq -r '.ota.current.version // "?"' <<<"$s") @ $(jq -r '.ota.current.commit // "?"' <<<"$s")), identity ok (asserted against the identity file by cat.sh; never printed)"
  if [ "$2" = 1 ]; then
    tv_ensure "$1" || return 1
    echo "   TV bundle current ($(tv_bundle "$1"))"
    tv_segment "$1"
  else
    echo "   TV bundle: not on this unit before the release — skipped"
  fi
  library_check "$1"
}
PROBLEM=""
install_once() {   # <unit>: ota.install by API; 0 = the cat went away to flash, 1 = refused (PROBLEM says why)
  local i s started=0
  PROBLEM=""
  tools/dev/cat.sh --wait 300 "$1" ota.install >/dev/null
  for i in $(seq 1 90); do
    if s=$(unit_state "$1" 2>/dev/null); then
      [ "$(jq -r '.ota.busy // ""' <<<"$s")" != "" ] && started=1
      if [ -z "$(jq -r '.ota.busy // ""' <<<"$s")" ] && [ "$(jq -r '.ota.outcome // ""' <<<"$s")" = failed ]; then
        PROBLEM=$(jq -r '.ota.problem // "refused"' <<<"$s"); return 1
      fi
      [ $((i % 6)) -eq 0 ] && echo "   ... installing ($((i * 10))s, $(jq -r '.ota.busy' <<<"$s"))"
      sleep 10
    else
      [ $started = 1 ] && return 0   # the cat went away mid-install: it is flashing
      sleep 10
    fi
  done
  PROBLEM="the install did not start within 15 minutes"; return 1
}
flash_unit() {   # <unit>
  local s tv_wanted=0
  echo "== flashing unit $1"
  s=$(unit_state "$1") || { echo "   RED — unit $1 does not answer"; return 1; }
  [ "$(jq -r --arg n "$TV_EXTRA" '[.extras_channel.installed[]? | select(.name == $n)] | length' <<<"$s")" -gt 0 ] && tv_wanted=1
  if [ $tv_wanted = 1 ]; then tv_ensure "$1" || return 1; fi
  restart_unit "$1" || return 1
  if ! install_once "$1"; then
    case $PROBLEM in
      "Not enough free memory"*)
        echo "   refused for memory — one more restart, one retry"
        restart_unit "$1" || return 1
        install_once "$1" || { echo "   RED — install refused again: $PROBLEM"; return 1; } ;;
      *) echo "   RED — install refused: $PROBLEM"; return 1 ;;
    esac
  fi
  echo "   installing; waiting for the cat"
  verify_unit "$1" "$tv_wanted" || return 1
  [ ! -s "build/dev-drift-unit-$1.json" ] || echo "   drift cleared (had $(jq -r '.files | length' "build/dev-drift-unit-$1.json") pushed files)"
  rm -f "build/dev-drift-unit-$1.json"
}

flash_unit B
flash_unit A

cat <<EOF

== RELEASE SUMMARY
   build $bid (Travel Cat $version), channel $channel, tip $tip
   proof: $receipt ($(jq -r '.checks | length' "$receipt") checks, $(jq -r '.proof_seconds // "?"' "$receipt")s) — consumed, suites NOT re-run
   github: snapshot only (development history stayed local)
   units: B then A, each: TV bundle current, restart by API, install by API, build id, identity, TV segment, Library
EOF
