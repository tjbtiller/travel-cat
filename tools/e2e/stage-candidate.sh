#!/usr/bin/env bash
# stage-candidate.sh — cut the first bench OTA candidate: build_id = the integrated baseline + 1.
#
# The candidate is the SAME tree as the baseline, built again with TC_BUILD_ID = baseline + 1
# (only /etc/travelcat/version.json differs), so the end-to-end test proves the update
# mechanism and not a code change. It is signed with the real release key and laid out as a
# static channel tree. NOTHING IS UPLOADED: the tree is served on this laptop only (e2e/channel-up.sh).
#
# Also staged, for the negative tests and the rollback lookup:
#   stable/  -> the baseline release (a default-configured cat sees "up to date")
#   beta/    -> the candidate
#   older/   -> a correctly signed manifest one build OLDER than the baseline (must not be offered)
#   tampered/-> the candidate manifest with one byte changed, signature untouched (must be refused)
#
# Usage: e2e/stage-candidate.sh --baseline-dir DIR --baseline-id N [--url http://127.0.0.1:8080] [--notes TEXT]
#   DIR = the images/ directory of the integrated build (travelcat-open's), holding
#         travelcat-25.12.6-unit-{A,B}-sysupgrade.bin with /etc/travelcat/version.json build_id N.
# Builds in $TC_E2E_WORKTREE (default: the repo this script lives in), a clean checkout of the
# integrated tree with its own ImageBuilder copy — never in ~/Projects/travel-cat/imagebuilder.
set -euo pipefail
SELF=$(cd "$(dirname "$0")" && pwd -P)
[[ $(basename "$(cd "$SELF/.." && pwd -P)") == tools ]] && HERE="$(cd "$SELF/../.." && pwd -P)/build/ota-staging" || HERE="$(cd "$SELF/.." && pwd -P)"   # the bench (lib.sh: the same rule)
mkdir -p "$HERE"
WT=${TC_E2E_WORKTREE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}   # the repo the script lives in — never a named sibling worktree
URL=${TC_OTA_URL:-http://127.0.0.1:18081}
NOTES="First OTA end-to-end candidate: same tree as the baseline, one build newer"
base_dir= base_id=
while [[ $# -gt 0 ]]; do
  case $1 in
  --baseline-dir) base_dir=$2; shift ;;
  --baseline-id) base_id=$2; shift ;;
  --url) URL=$2; shift ;;
  --notes) NOTES=$2; shift ;;
  *) echo "unknown argument '$1'" >&2; exit 2 ;;
  esac
  shift
done
[[ -n $base_dir && $base_id =~ ^[0-9]{12}$ ]] || { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[[ $(cd "$WT" && git status --porcelain --untracked-files=no | wc -l) -eq 0 ]] || { echo "$WT is not clean" >&2; exit 1; }
cd "$WT"
# shellcheck source=../ota-lib.sh
. tools/ota-lib.sh
TC_OTA_UPLOAD=none   # bench staging never uploads, whatever ~/.config/travel-cat/ota.conf says
[[ -s $TC_OTA_KEY ]] || { echo "no release key at $TC_OTA_KEY" >&2; exit 1; }
PUB=$WT/keys/ota.pubkey
A=travelcat-25.12.6-unit-A-sysupgrade.bin; B=travelcat-25.12.6-unit-B-sysupgrade.bin
cand=$(( base_id + 1 ))

echo "== baseline: the integrated images in $base_dir"
b_stamp=$(ota_read_image "$base_dir/$A" etc/travelcat/version.json | jq -c .) || { echo "baseline image carries no stamp" >&2; exit 1; }
[[ $(jq -r .build_id <<<"$b_stamp") == "$base_id" ]] || { echo "baseline image is build $(jq -r .build_id <<<"$b_stamp"), not $base_id" >&2; exit 1; }
[[ $(sha256sum "$base_dir/$A" | cut -d' ' -f1) == "$(cd "$base_dir" && grep -E " ${A//./\\.}\$" SHA256SUMS | cut -d' ' -f1)" ]] \
  || { echo "$base_dir/$A does not match its SHA256SUMS" >&2; exit 1; }
echo "   build $base_id, commit $(jq -r .commit <<<"$b_stamp"), unit-A sha $(sha256sum "$base_dir/$A" | cut -c1-16)…"

echo "== candidate: the same tree ($(git rev-parse --short HEAD)), built as $cand"
TC_BUILD_ID=$cand tools/build-image.sh all >/dev/null
c_stamp=$(ota_read_image "$WT/images/$A" etc/travelcat/version.json | jq -c .)
[[ $(jq -r .build_id <<<"$c_stamp") == "$cand" && $(jq -r .commit <<<"$c_stamp") == "$(jq -r .commit <<<"$b_stamp")" ]] \
  || { echo "candidate stamp is not $cand at commit $(jq -r .commit <<<"$b_stamp"): $c_stamp" >&2; exit 1; }

echo "== channel tree in $HERE/channel (uploads nothing)"
rm -rf "$HERE/channel"; mkdir -p "$HERE/channel"
TC_OTA_URL=$URL ota_stage_release "$HERE/channel/v$cand" "$NOTES" "$WT/images/$A" "$WT/images/$B"
TC_OTA_URL=$URL ota_stage_release "$HERE/channel/v$base_id" "Integrated baseline, build $base_id" "$base_dir/$A" "$base_dir/$B"
for ch in stable beta older tampered; do mkdir -p "$HERE/channel/$ch"; done
cp "$HERE/channel/v$base_id/manifest.json" "$HERE/channel/stable/latest.json"; cp "$HERE/channel/v$base_id/manifest.json.sig" "$HERE/channel/stable/latest.json.sig"
cp "$HERE/channel/v$cand/manifest.json" "$HERE/channel/beta/latest.json";     cp "$HERE/channel/v$cand/manifest.json.sig" "$HERE/channel/beta/latest.json.sig"
rm -rf "$HERE/_scratch"; TC_OTA_BUILD_ID=$(( base_id - 1 )) TC_OTA_URL=$URL ota_stage_release "$HERE/_scratch/older" "One build older than the baseline" "$WT/images/$A" "$WT/images/$B"
cp "$HERE/_scratch/older/manifest.json" "$HERE/channel/older/latest.json"; cp "$HERE/_scratch/older/manifest.json.sig" "$HERE/channel/older/latest.json.sig"; rm -rf "$HERE/_scratch"
jq '.notes += " (tampered)"' "$HERE/channel/beta/latest.json" > "$HERE/channel/tampered/latest.json"
cp "$HERE/channel/beta/latest.json.sig" "$HERE/channel/tampered/latest.json.sig"

echo "== every signature, checked with the image's own usign against keys/ota.pubkey"
ok=0
for f in "$HERE"/channel/v*/manifest.json "$HERE"/channel/{stable,beta,older}/latest.json; do
  tools/ota-usign -V -q -p "$PUB" -m "$f" -x "$f.sig" && ok=$((ok + 1)) || { echo "FAIL: $f does not verify" >&2; exit 1; }
done
tools/ota-usign -V -q -p "$PUB" -m "$HERE/channel/tampered/latest.json" -x "$HERE/channel/tampered/latest.json.sig" \
  && { echo "FAIL: the tampered manifest still verifies" >&2; exit 1; } || echo "   tampered: refused, as it must be"
echo "   $ok manifests verify"

cat > "$HERE/STATE.env" <<EOF
# written by e2e/stage-candidate.sh $(date '+%F %T')
BASE=$base_id
CAND=$cand
BASE_COMMIT=$(jq -r .commit <<<"$b_stamp")
URL=$URL
BASE_A_SHA=$(sha256sum "$base_dir/$A" | cut -d' ' -f1)
CAND_A_SHA=$(sha256sum "$HERE/channel/v$cand/$(jq -r '.units.A.file' "$HERE/channel/beta/latest.json")" | cut -d' ' -f1)
CAND_A_SIZE=$(jq -r '.units.A.size' "$HERE/channel/beta/latest.json")
EOF
echo "== staged"
grep -E '^(BASE|CAND|URL|BASE_COMMIT)=' "$HERE/STATE.env"
jq -c '{build_id, path, url, units: (.units | map_values({size}))}' "$HERE/channel/beta/latest.json"
du -sh "$HERE/channel" | cut -f1
