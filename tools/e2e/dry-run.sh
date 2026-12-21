#!/usr/bin/env bash
# dry-run.sh — the staged bench channel against the SHIPPED baseline image, on the image's own
# binaries (bubblewrap + qemu-user, the repo's simulator harness), before anyone touches unit A.
#
# Exactly what unit A will do later: tc-ota check, the negative pointers, then an install whose
# `sysupgrade -T` is the image's REAL validator; the download is the real curl over the real
# bytes, the signature the image's own usign, the checksum its own sha256sum. Only the flash
# itself is a recording shim. No hardware, nothing uploaded.
#
# Usage: e2e/dry-run.sh
set -euo pipefail
SELF=$(cd "$(dirname "$0")" && pwd -P)
[[ $(basename "$(cd "$SELF/.." && pwd -P)") == tools ]] && HERE="$(cd "$SELF/../.." && pwd -P)/build/ota-staging" || HERE="$(cd "$SELF/.." && pwd -P)"   # the bench (lib.sh: the same rule)
# shellcheck source=../STATE.env
. "$HERE/STATE.env"
WT=${TC_E2E_WORKTREE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}   # the repo the script lives in — never a named sibling worktree
IMG=${TC_E2E_BASELINE_IMAGE:-$HERE/channel/v$BASE/$(jq -r '.units.A.file' "$HERE/channel/v$BASE/manifest.json")}   # the bench's own copy: images/ gets rebuilt under it
[[ $(sha256sum "$IMG" | cut -d' ' -f1) == "$BASE_A_SHA" ]] || { echo "$IMG is not the baseline this channel was staged for" >&2; exit 1; }
cd "$WT"
export TRAVELCAT_SIM_IMAGE="$IMG"
# shellcheck source=/dev/null
source tools/simulate-ota.sh          # helpers only (it returns when sourced)
stage                                 # the baseline image, first-booted: its own tc-ota, usign, jq, curl
shim sysupgrade '#!/bin/sh
# -T is the image'"'"'s real validator (output kept); the flash itself is only recorded.
M=/tc-sim/mock
echo "sysupgrade $*" >> "$M/log"
case " $* " in *" -T "*) exec /sbin/sysupgrade -T "$2" >> "$M/sysupgrade-T.log" 2>&1 ;; esac
[ "$(cat "$M/sysupgrade-start" 2>/dev/null)" != fail ]'
PORT=${URL##*:}
nohup python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$HERE/channel" >/dev/null 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null || true; umount "$BINFMT" 2>/dev/null || true; rmdir "$BINFMT" 2>/dev/null || true' EXIT
for i in $(seq 60); do curl -s -o /dev/null "http://127.0.0.1:$PORT/beta/latest.json" && break; sleep 0.1; done

echo "== the shipped baseline image against the staged channel ($URL), no hardware"
device_beta() {   # what run-e2e.sh prep does on the cat: bench address + the beta channel
  device_url "$URL"
  guest 'uci set travelcat.config.ota_channel=beta; uci commit travelcat; chmod 0644 /etc/config/travelcat'
}
fresh; device_beta
ck "the image under test is the integrated baseline" "$(my_build) $(jq -r .commit "$B/root/etc/travelcat/version.json")" "$BASE $BASE_COMMIT"
ck "the cat is on the bench address and the beta channel, as run-e2e.sh prep leaves it" \
   "$(grep -c -E "^[[:space:]]*option ota_(url '$URL'|channel 'beta')$" "$B/root/etc/config/travelcat")" 2
ck "the image's baked channel is GitHub, as travelcat-open reported (the bench address is a uci override)" \
   "$(sed -n "s/^\toption ota_url '//p" "$B/pristine/etc/config/travelcat" | tr -d "'")" "https://github.com/tjbtiller/travel-cat/releases/download"
ck "the release key in the image is the one that signed the channel" \
   "$(cmp -s "$B/pristine/etc/travelcat/ota.pubkey" "$WT/keys/ota.pubkey" && echo same || echo different)" same
ota check
st=$(jq -c '{a: .available.build_id, outcome, problem, busy}' "$B/tmp/run/travelcat/ota.json")
ck "tc-ota check: the candidate is on offer" "$st" "{\"a\":$CAND,\"outcome\":\"update-available\",\"problem\":null,\"busy\":null}"
ck "…no download by a check" "$([ -e "$B/tmp/travelcat-ota" ] && echo yes || echo no)" no
guest 'uci -q get travelcat.config.ota_url'
ck "…the channel address did not move (manifest url == ota_url)" "$OUT" "$URL"
: > "$B/mock/log"
ota run --force
ck "install: validate, then flash — settings kept, never -n/-F" "$(sysupgrade_calls)$(flags)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
ck "the image's REAL validator accepted the candidate" "$(grep -c -i -E 'invalid|not supported|failed' "$B/mock/sysupgrade-T.log" 2>/dev/null)" 0
ck "…after the real download matched the signed size and sha256" "$([ -s "$B/tmp/travelcat-ota/image.bin" ] && sha256sum "$B/tmp/travelcat-ota/image.bin" | cut -d' ' -f1)" "$CAND_A_SHA"
ck "in flight, on flash: target from" "$(fstate '.pending | [.target, .from, .boots] | join(" ")')" "$CAND $BASE 0"
ck "the engine's update flag is up" "$([ -e "$B/tmp/run/travelcat/update.running" ] && echo yes || echo no)" yes

BETA=$HERE/channel/beta; keep=$(mktemp -d); cp "$BETA"/latest.json "$BETA"/latest.json.sig "$keep/"
trap 'cp "$keep"/latest.json "$keep"/latest.json.sig "$BETA"/; rm -rf "$keep"; kill $SRV 2>/dev/null || true; umount "$BINFMT" 2>/dev/null || true; rmdir "$BINFMT" 2>/dev/null || true' EXIT
try() {   # try <label> <dir> <want outcome> <want problem>
  fresh; device_beta; : > "$B/mock/log"
  if [[ $2 != beta ]]; then cp "$HERE/channel/$2/latest.json" "$BETA/latest.json"; cp "$HERE/channel/$2/latest.json.sig" "$BETA/latest.json.sig"; fi
  ota run --force
  ck "$1: outcome" "$(status .outcome)" "$3"
  ck "$1: the sentence" "$(status .problem)" "$4"
  ck "$1: nothing reached sysupgrade, nothing in flight" "$(sysupgrade_calls)$(fstate .pending)" "null"
}
try "tampered signature" tampered failed "The update channel did not pass its security check. Nothing was changed."
try "an older build" older up-to-date null
try "the build already running" stable up-to-date null
kill "$SRV" 2>/dev/null
try "no channel reachable" beta unreachable null
echo "RESULT dry-run: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
