#!/usr/bin/env bash
# channel-up.sh — the bench OTA channel, reachable from unit A.
#
# A static tree on this laptop (channel/, loopback only) + a reverse ssh tunnel, so the cat
# sees it on ITS own loopback: tc-ota takes plain http from 127.0.0.1 only, and nothing is
# published anywhere. Without TC_E2E_GO=yes it brings up the laptop half and stops; with it,
# it opens the ssh master (the owner SSH key the image bakes) and proves the cat can fetch the manifest.
# This script changes nothing on the cat; if it fails halfway it closes what it opened.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
[[ -s $HERE/channel/beta/latest.json ]] || { say "no staged channel — e2e/stage-candidate.sh first"; exit 1; }
on_exit() { local rc=$?; ((rc == 0)) && return 0; say "!! channel-up failed (rc=$rc) — closing the server and the tunnel"; stop_channel; }
trap 'exit 130' INT; trap 'exit 143' TERM; trap on_exit EXIT
ck "the laptop serves the channel on 127.0.0.1:$PORT (loopback only)" "$(serve >/dev/null; echo $?)" 0
file=$(jq -r '.units.A.file' "$HERE/channel/beta/latest.json")
ck "…the candidate image, whole, at the size the manifest signs" \
   "$(curl -s -o /dev/null -w '%{size_download}' "http://127.0.0.1:$PORT/v$CAND/$file")" "$CAND_A_SIZE"
ck "…its bytes are what was staged" "$(curl -s "http://127.0.0.1:$PORT/v$CAND/$file" | sha256sum | cut -d' ' -f1)" "$CAND_A_SHA"
ck "…and the baseline release is there for a rollback" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/v$BASE/manifest.json")" 200
if [[ ${TC_E2E_GO:-} != yes ]]; then
  ((FAIL)) && { stop_server; exit 1; }
  say "laptop side is up (pid $(cat "$SD/.http.pid")). The tunnel needs the owner SSH key the image bakes; rerun with TC_E2E_GO=yes to open it."
  exit 0
fi
tunnel
ck "unit A reaches the channel on its own loopback" "$(dssh "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/beta/latest.json")" 200
ck "…and the candidate image through the tunnel" "$(dssh "curl -s -o /dev/null -w '%{size_download}' http://127.0.0.1:$PORT/v$CAND/$file")" "$CAND_A_SIZE"
done_ || { stop_channel; exit 1; }
