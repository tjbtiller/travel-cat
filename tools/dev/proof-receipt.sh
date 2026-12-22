#!/usr/bin/env bash
# proof-receipt.sh — assemble a build's proof receipt from the entries its proof loop recorded.
#
#   tools/dev/proof-receipt.sh <repo-root> <build-id> [<target>…] [--proof-seconds N] [--completed "<how>"]
#
# The receipt, <repo-root>/build/proof/<build-id>.json, is the one artifact tools/publish-ota.sh
# and tools/dev/release.sh consume: a publish without a matching green one is refused. It is
# assembled HERE and nowhere else — by build-image.sh's proof step when the matrix has just run,
# and, when that step died after the matrix (it has: a fully green matrix once left no receipt
# because the writer's own jq was wrong), by hand on the same recorded entries. Nothing in it is
# re-judged: the entries are the suites' own words for how they went.
#
# Input:  <repo-root>/build/proof/.<build-id>.body.json.checks — one JSON object per line, as
#         build-image.sh's loop writes them: {name, rc, pass, fail, seconds, ok[, first, rerun,
#         decided]}. A line that is not such an entry refuses the receipt.
# Output: {tier: "full", checks: […], ok, build_id, commit, images: {<target>: sha256},
#          proof_seconds[, completed]} — proof_seconds is --proof-seconds when the proof step
#          passes its own wall time, else the sum of the recorded suite seconds, a rerun's
#          included. `completed` is set only by --completed: one sentence saying how a receipt
#          that the proof step did not write itself was completed.
# Green only when the entries are the whole matrix and EVERY one is ok: anything else writes nothing and
# exits 1, naming what is missing, duplicated or extra. Written whole (a
# temporary file, then renamed), never a half receipt. Every target's image must be on disk: the
# receipt names what was proven by hash.
# Never prints a router name, SSID or key.
set -euo pipefail

usage() { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
die() { echo "proof-receipt: $*" >&2; exit 1; }
[ $# -ge 2 ] || usage 2
root=$(realpath "$1"); bid=$2; shift 2
completed=''; wall=''; targets=()
while [ $# -gt 0 ]; do
  case $1 in
    --completed) [ -n "${2:-}" ] || usage 2; completed=$2; shift ;;
    --proof-seconds) [[ ${2:-} =~ ^[0-9]+$ ]] || usage 2; wall=$2; shift ;;
    -h|--help) usage 0 ;;
    -*) usage 2 ;;
    *) targets+=("$1") ;;
  esac
  shift
done
[ ${#targets[@]} -gt 0 ] || targets=(A B generic)
[[ $bid =~ ^[0-9]{12}$ ]] || die "build id must be 12 digits (UTC yyyymmddHHMM): '$bid'"
[ -d "$root/build/proof" ] || die "no $root/build/proof — not a Travel Cat checkout's build tree?"
entries=$root/build/proof/.$bid.body.json.checks
receipt=$root/build/proof/$bid.json
[ -s "$entries" ] || die "no recorded check entries at $entries"

# the entries, as recorded: one object per line, each with a name, an integer rc and a boolean ok
checks=$(jq -cs 'map(if (type == "object" and (.name | type == "string") and (.rc | type == "number")
                           and (.ok | type == "boolean")) then . else error("not a check entry: \(.)") end)' "$entries") \
  || die "$entries holds a line that is not a check entry — refused"
[ "$(jq length <<<"$checks")" -gt 0 ] || die "$entries holds no check entry — refused"
# THE full matrix, and nothing less: exactly these five suites, each once. build-image.sh appends one
# entry per suite as it finishes, so a matrix that dies mid-run leaves a partial entries file beside the
# image — completed by hand from that file, it must not become the green receipt a publish accepts.
PROOF_SUITES='firstboot tcstate ota web e2e'
missing="" duplicated="" stranger=""
for suite in $PROOF_SUITES; do
  case "$(jq --arg s "$suite" 'map(select(.name == $s)) | length' <<<"$checks")" in
    0) missing="$missing $suite" ;; 1) ;; *) duplicated="$duplicated $suite" ;;
  esac
done
for name in $(jq -r '.[].name' <<<"$checks"); do
  case " $PROOF_SUITES " in *" $name "*) ;; *) stranger="$stranger $name" ;; esac
done
[ -z "$missing$duplicated$stranger" ] \
  || die "not the full matrix — refused:${missing:+ missing$missing}${duplicated:+ duplicated$duplicated}${stranger:+ not a suite of the matrix$stranger}"

# What the matrix left running on the box (tools/dev/leak-sweep.sh): named in the receipt as "leaked" and
# ended — only when the proof step itself asks, which is to say when this script's parent is
# tools/build-image.sh. Written by hand, or from land.sh --selftest's fixtures, the same entries make the
# same receipt and nothing on the box is touched. Never fatal: a sweep that cannot run changes no verdict.
leaked='[]'
case "$(tr '\0' ' ' < "/proc/$PPID/cmdline" 2>/dev/null)" in
  *tools/build-image.sh*) leaked=$(tools/dev/leak-sweep.sh "$root" || echo '[]') ;;
esac

# the images this proof names: every target's, by hash of the file on disk
pin=$(sed -n 's/^OPENWRT=//p' "$root/tools/build-image.sh" | head -1)
[[ $pin =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "no OpenWrt pin in $root/tools/build-image.sh"
images=$(jq -n '{}')
for t in "${targets[@]}"; do
  [[ $t =~ ^[A-Za-z0-9_-]+$ ]] || die "not an image target: '$t'"
  img=$root/images/travelcat-$pin-unit-$t-sysupgrade.bin
  [ -s "$img" ] || die "no image at $img — the receipt names what was proven"
  images=$(jq -cn --argjson o "$images" --arg k "$t" --arg v "$(sha256sum "$img" | awk '{print $1}')" '$o + {($k): $v}')
done
commit=$(git -C "$root" rev-parse --short HEAD 2>/dev/null || echo unknown)

# -n gives jq no input, so the entries are referenced as $checks — never as .checks (null)
body=$(jq -cn --argjson checks "$checks" --argjson wall "${wall:-null}" --argjson leaked "$leaked" \
  '{tier: "full", checks: $checks, ok: (all($checks[]; .ok)),
    proof_seconds: ($wall // ([$checks[] | (.seconds // 0) + (.rerun.seconds // 0)] | add // 0))}
    + (if $leaked == [] then {} else {leaked: $leaked} end)')
if [ "$(jq -r .ok <<<"$body")" != true ]; then
  echo "FULL MATRIX RED — $(jq -r '[.checks[] | select(.ok != true) | .name] | join(", ")' <<<"$body"); see $root/build/proof-logs/$bid/ ; no proof written" >&2
  exit 1
fi
[ -z "$completed" ] || body=$(jq -c --arg c "$completed" '. + {completed: $c}' <<<"$body")
jq -cn --argjson v "$body" --arg id "$bid" --arg c "$commit" --argjson imgs "$images" \
  '$v + {build_id: $id, commit: $c, images: $imgs}' > "$receipt.tmp"
mv -f "$receipt.tmp" "$receipt"
rm -f "$entries" "$root/build/proof/.$bid.body.json"
echo "== proof receipt: $receipt ($(jq -r '.checks | map("\(.name) \(.pass)/\(.fail)\(if .decided == "rerun" then " (rerun-decided)" else "" end)") | join(", ")' "$receipt"))"
