#!/usr/bin/env bash
# land.sh — land this lane's branch onto feat/open-wifi without a director round trip.
#
#   tools/dev/land.sh [--full]            run in the lane's worktree; the branch must be committed
#   TC_LAND_CHECKS='ota tcstate:ota tcstate:library' tools/dev/land.sh
#                                         an explicit check list until the selector lands
#   tools/dev/land.sh --selftest          the classification rules, on fixed paths
#
# Rebase onto the current feat/open-wifi tip -> prove what changed -> the merge gate (flock on
# a .git lockfile, invisible to git, auto-released on death, held THROUGH the push; a second
# lane blocks, never refuses) -> re-check the tip did not move (else rebase and re-run) ->
# plain fast-forward push to feat/open-wifi -> mirror local main -> push both to the LAN forge
# -> QC evidence restamps itself (travelcat-qc-regen.sh) -> print the receipt. Never force.
#
# A landing proves the surface it changed, green on the final tree; the full matrix is owed
# once, on the built image. The proof is chosen in this order:
#   TC_LAND_CHECKS   exactly that list — suite[:scenario ...], e.g. 'ota:publish_guard
#                    tcstate:library firstboot:http' — printed in the landing line; firstboot
#                    is always the whole suite (its simulator has no --stage: the scenario
#                    part is a label, and a failed suite's alone-rerun is tools/dev/proof-rerun.sh's);
#   tools/dev/what.sh + verify.sh (perf/sim-fast)   the tier for the diff (tier 0: no simulator);
#   neither present  decided by path: docs, docs-private/, tools/dev/, host tools and
#                    comments-only shell edits are simulator-free (diff hygiene + shellcheck +
#                    the sims-never-lease gate); publish/build/OTA/TLS tooling and simulators
#                    never are (the ota simulator exercises publish-ota.sh) — anything else
#                    is proved by the full suite list.
#
# The simulator lock (/tmp/tc-sim.lock) is taken IF AND ONLY IF this landing will run at
# least one simulator suite — one heavy suite on the box at a time — and the case is printed
# in the landing line so a skipped lock is visible and auditable. A no-lock landing still
# lands on a green proof — a simulator-free one. Never a skipped proof.
set -euo pipefail
cd "$(dirname "$0")/../.."

FREE_RE='^(docs/|docs-private/|README|AGENTS|\.gitignore|VERSION|tools/dev/|tools/[^/]+\.sh$)'
diff_files() { git diff --name-only feat/open-wifi..."$1"; }   # from the merge-base: only THIS branch's changes
red_names() {   # a suite's failing checks BY NAME, bounded: "  FAIL <check>: …" / "not ok <n> — <check>" lines
  printf '%s\n' "$1" | grep -E '^[[:space:]]*(FAIL|not ok|✗)([[:space:]]|$)' | cut -c1-240 | head -n 8 || true
}
comments_only() {   # a shell file whose every changed line is a comment or blank
  [ -z "$(git diff feat/open-wifi..."$1" -- "$2" | grep -E '^[+-]' | grep -v -E '^(\+\+\+|---)' \
        | grep -v -E '^[+-][[:space:]]*(#|$)' || true)" ]
}
path_needs_sim() {   # <file> -> 0: a simulator tier; 1: simulator-free by path; 2: only if edited beyond comments
  case $1 in
    tools/simulate-*|tools/sim-*|tools/e2e/*) return 0 ;;
    tools/publish-ota.sh|tools/build-image.sh|tools/ota-lib.sh|tools/promote-ota.sh|tools/publish-extras.sh|tools/extras-lib.sh|tools/ota-keygen.sh|tools/bump-version.sh|tools/tls-*.sh) return 0 ;;
    tools/dev/*|tools/*.sh) return 1 ;;
    *.sh) return 2 ;;
  esac
  printf '%s\n' "$1" | grep -q -E "$FREE_RE" && return 1 || return 0
}
spec_lines() {   # <suite[:scenario ...]> -> one command per line: exactly what TC_LAND_CHECKS runs
  local suite=${1%%:*} rest=""
  [ "$1" = "$suite" ] || rest=${1#*:}
  case $suite in
    tcstate|ota) echo "tools/simulate-$suite.sh $rest" ;;
    # firstboot runs whole, whatever is asked of it: the simulator on this line has no --stage (a
    # stage mode dies at a stage's first intentional refusal under set -e, and `--stage <name>` only
    # ever printed the usage line, rc 2), and its stage names carry spaces anyway
    firstboot) echo "tools/simulate-firstboot.sh all" ;;
    web) echo "node tools/simulate-web.mjs" ;;
    e2e) echo "tools/e2e/selftest-abort.sh" ;;
    *) die "unknown suite '$suite' — firstboot, tcstate, ota, web, e2e" ;;
  esac
}

case ${1:-} in
  --selftest)   # the classification rules on fixed paths (run by every simulator-free landing)
    fail=0
    for f in tools/publish-ota.sh tools/build-image.sh tools/ota-lib.sh tools/promote-ota.sh \
             tools/tls-push.sh tools/tls-lib.sh tools/simulate-ota.sh tools/sim-slot tools/e2e/run-e2e.sh \
             web/js/app.js files/usr/bin/tc-media; do
      if ! path_needs_sim "$f"; then echo "land.sh --selftest: RED — $f must select a simulator tier" >&2; fail=1; fi
    done
    for f in docs/DEV-LOOP.md docs-private/notes.org tools/dev/land.sh tools/dev/push.sh \
             tools/gen-identity.sh AGENTS.md README.md VERSION; do
      if path_needs_sim "$f"; then echo "land.sh --selftest: RED — $f is simulator-free" >&2; fail=1; fi
    done
    # firstboot is the whole suite, with or without a stage asked for: no simulator on this line takes --stage
    for spec in firstboot firstboot:http 'firstboot:generic (none)'; do
      [ "$(spec_lines "$spec")" = "tools/simulate-firstboot.sh all" ] || { echo "land.sh --selftest: RED — '$spec' must run the whole firstboot suite, never --stage" >&2; fail=1; }
    done
    case "$(spec_lines tcstate:library)$(spec_lines ota:install)" in
      'tools/simulate-tcstate.sh librarytools/simulate-ota.sh install') ;;
      *) echo "land.sh --selftest: RED — tcstate:<scenario> and ota:<scenario> must name the simulator's own scenario" >&2; fail=1 ;; esac
    # a failed suite's alone-rerun (the proof step's, and proof-rerun.sh's one answer): the scenarios a
    # simulator takes, the whole suite for one that does not — a firstboot stage never reaches --stage
    # …under the simulator lock, as every other simulator run takes it (the alone-rerun once ran bare)
    pr() { tools/dev/proof-rerun.sh "$@"; }; L='flock --close -w 3600 /tmp/tc-sim.lock '
    [ "$(pr firstboot 'tools/simulate-firstboot.sh all' 'generic (none)')" = "${L}tools/simulate-firstboot.sh all" ] \
      || { echo "land.sh --selftest: RED — a red firstboot stage must rerun the whole suite under the simulator lock (its simulator has no --stage)" >&2; fail=1; }
    [ "$(pr firstboot 'tools/simulate-firstboot.sh all')" = "${L}tools/simulate-firstboot.sh all" ] || { echo "land.sh --selftest: RED — a red firstboot reruns whole under the simulator lock" >&2; fail=1; }
    [ "$(pr tcstate 'tools/simulate-tcstate.sh' connect library)" = "${L}tools/simulate-tcstate.sh connect library" ] \
      || { echo "land.sh --selftest: RED — a red tcstate reruns its failed scenarios alone under the simulator lock" >&2; fail=1; }
    [ "$(pr ota 'tools/simulate-ota.sh' install)" = "${L}tools/simulate-ota.sh install" ] || { echo "land.sh --selftest: RED — a red ota reruns its failed scenario alone under the simulator lock" >&2; fail=1; }
    [ "$(pr tcstate 'tools/simulate-tcstate.sh')" = "${L}tools/simulate-tcstate.sh" ] || { echo "land.sh --selftest: RED — a suite that named no scenario reruns whole under the simulator lock" >&2; fail=1; }
    [ "$(pr web 'node tools/simulate-web.mjs' x)" = "${L}node tools/simulate-web.mjs" ] || { echo "land.sh --selftest: RED — a suite without scenarios reruns its own command under the simulator lock" >&2; fail=1; }
    # a red suite's failing checks are printed BY NAME: the web suite's are "  FAIL <check>: …" lines above its
    # JSON summary, which tail -2 never reached — a red landing printed two brace lines and no check (2026-12-21)
    [ "$(red_names "$(printf '%s\n' '  PASS a' '  FAIL extras offer: count 0, expected 1' '  PASS b' '{"total": 392,' ' "failed": 1}')")" = "  FAIL extras offer: count 0, expected 1" ] \
      || { echo "land.sh --selftest: RED — a red web check must be printed by name" >&2; fail=1; }
    [ -z "$(red_names "$(printf '%s\n' '  PASS a' '{"total": 392, "failed": 0}')")" ] || { echo "land.sh --selftest: RED — a green suite prints no failing check" >&2; fail=1; }
    # the proof's leak sweep, on stand-ins (no simulator): what the matrix left behind is named and ended
    tools/dev/leak-sweep.sh --selftest || fail=1
    # the failed stages of a suite's output, one per line, spaces kept — and never fatal: a red suite
    # that names no failed RESULT line (the web suite answers with a JSON summary) once ended the proof
    # step under set -e before that suite's rerun and before the next suite ran
    [ "$(printf '%s\n' '{"total":392,"failed":2}' | pr --failed)" = "" ] || { echo "land.sh --selftest: RED — an output with no failed RESULT line has no failed stages" >&2; fail=1; }
    ( set -euo pipefail; mapfile -t f < <(printf '%s\n' '{"total":392,"failed":2}' | pr --failed); [ "${#f[@]}" = 0 ] ) \
      || { echo "land.sh --selftest: RED — reading a red suite's stages must not kill a caller under set -e" >&2; fail=1; }
    [ "$(printf '%s\n' 'RESULT actions: pass=50 fail=2' 'RESULT library: pass=114 fail=0' | pr --failed)" = "actions" ] \
      || { echo "land.sh --selftest: RED — the failed stages of a suite's output, one per line" >&2; fail=1; }
    [ "$(printf '%s\n' 'RESULT generic (none): pass=79 fail=1' 'RESULT ota: pass=16 fail=1' | pr --failed)" = "$(printf '%s\n' 'generic (none)' 'ota')" ] \
      || { echo "land.sh --selftest: RED — a stage name keeps its spaces and parentheses" >&2; fail=1; }
    grep -q 'proof-rerun.sh --failed' tools/build-image.sh || { echo "land.sh --selftest: RED — the proof step must read a red suite's stages through tools/dev/proof-rerun.sh --failed" >&2; fail=1; }
    grep -q 'tools/dev/proof-rerun.sh' tools/build-image.sh || { echo "land.sh --selftest: RED — the proof step must take its rerun command from tools/dev/proof-rerun.sh" >&2; fail=1; }
    grep -q -- '--stage \$' tools/build-image.sh && { echo "land.sh --selftest: RED — the proof step passes --stage to a simulator: none on this line takes it" >&2; fail=1; }
    # the proof receipt's per-suite entry: the suite's exit code decides, counts are best-effort
    pc() { printf '%s' "$3" | tools/dev/proof-check.sh "$1" "$2" 0; }
    [ "$(pc web 1 '{"total": 377, "failed": 3}' | jq -r '.ok, .fail, .pass' | tr '\n' ' ')" = "false 3 374 " ] \
      || { echo "land.sh --selftest: RED — a JSON summary with failures: rc decides, counts parsed" >&2; fail=1; }
    [ "$(pc tcstate 0 '== simulation: GREEN — 824 checks passed in 30 scenario(s)' | jq -r '.ok, .fail, .pass' | tr '\n' ' ')" = "true 0 824 " ] \
      || { echo "land.sh --selftest: RED — a summary with no failed field must never be fatal" >&2; fail=1; }
    [ "$(pc ota 0 'RESULT ota: pass=257 fail=0' | jq -r '.ok, .pass, .fail' | tr '\n' ' ')" = "true 257 0 " ] \
      || { echo "land.sh --selftest: RED — RESULT counts" >&2; fail=1; }
    [ "$(pc suite 0 '' | jq -c .)" = '{"name":"suite","rc":0,"pass":null,"fail":null,"seconds":0,"ok":true}' ] \
      || { echo "land.sh --selftest: RED — empty output with rc 0 is green with null counts" >&2; fail=1; }
    [ "$(pc suite 127 '' | jq -r .ok)" = "false" ] \
      || { echo "land.sh --selftest: RED — a suite that cannot be run is red, never skipped" >&2; fail=1; }
    [ "$(pc suite 1 'RESULT x: pass=9 fail=0' | jq -r .ok)" = "false" ] \
      || { echo "land.sh --selftest: RED — a non-zero rc is red whatever the counts say" >&2; fail=1; }
    # the count is the suite's own word, never a sum over lines that repeat or nest other results
    # (a sum once turned tcstate's 823 into 916 and a 29-check rerun into 122); the stage results a
    # suite prints one per line, the indented ones too, are firstboot's best-effort count
    [ "$(pc tcstate 1 '== first boot of the image with this overlay (simulate-firstboot.sh'"'"'s own checks): RESULT identity (rom): pass=93 fail=0
RESULT connect: pass=28 fail=1
== simulation: 1 failed check(s), 0 bad scenario(s) — 823 checks passed in 30 scenario(s)' | jq -r '.ok, .pass, .fail' | tr '\n' ' ')" = "false 823 1 " ] \
      || { echo "land.sh --selftest: RED — the simulation summary is the count; a nested RESULT line is never added" >&2; fail=1; }
    [ "$(pc tcstate 0 '== first boot of the image with this overlay (simulate-firstboot.sh'"'"'s own checks): RESULT identity (rom): pass=93 fail=0
RESULT connect: pass=29 fail=0
== simulation: GREEN — 29 checks passed in 1 scenario(s)' | jq -r '.pass, .fail' | tr '\n' ' ')" = "29 0 " ] \
      || { echo "land.sh --selftest: RED — a one-scenario rerun counts its own checks only" >&2; fail=1; }
    [ "$(pc firstboot 0 '== first boot: unit-A
RESULT identity (rom): pass=93 fail=0
  RESULT ownerlogin: pass=4 fail=0
== simulation: GREEN' | jq -r '.pass, .fail' | tr '\n' ' ')" = "97 0 " ] \
      || { echo "land.sh --selftest: RED — stage results, the indented ones too, are counted when the suite has no total" >&2; fail=1; }
    # the receipt itself (tools/dev/proof-receipt.sh): assembled from the entries the proof loop
    # recorded — valid JSON with tier, checks, ok, commit and every image's sha256 — and green only
    # when every entry is. These are the two inputs the old inline writer got wrong: ANY green set
    # of entries (under jq -n it read .checks, which is null: "Cannot iterate over null", and wrote
    # nothing), and the finished receipt's own fields (it handed jq the body's PATH for its content).
    RT=$(mkdir -p "$PWD/build" && mktemp -d "$PWD/build/selftest-proof-receipt.XXXXXX") || { echo "land.sh --selftest: RED — no scratch dir for the receipt cases" >&2; exit 1; }
    RTID=202612211747
    mkdir -p "$RT/tools" "$RT/images" "$RT/build/proof"
    echo 'OPENWRT=25.12.6' > "$RT/tools/build-image.sh"
    printf 'fixture image\n' > "$RT/images/travelcat-25.12.6-unit-generic-sysupgrade.bin"
    pr() { tools/dev/proof-receipt.sh "$RT" "$RTID" "$@"; }
    pr_entries() { printf '%s\n' "$@" > "$RT/build/proof/.$RTID.body.json.checks"; }
    # the five suites of the full matrix, as build-image.sh records them
    E_FIRSTBOOT='{"name":"firstboot","rc":0,"pass":659,"fail":0,"seconds":152,"ok":true,"decided":"first"}'
    E_TCSTATE='{"name":"tcstate","rc":0,"pass":823,"fail":0,"seconds":809,"ok":true,"first":{"rc":1,"pass":823,"fail":1},"rerun":{"rc":0,"pass":29,"fail":0,"seconds":48},"decided":"rerun"}'
    E_OTA='{"name":"ota","rc":0,"pass":296,"fail":0,"seconds":695,"ok":true}'
    E_WEB='{"name":"web","rc":0,"pass":377,"fail":0,"seconds":245,"ok":true}'
    E_E2E='{"name":"e2e","rc":0,"pass":58,"fail":0,"seconds":171,"ok":true}'
    # …and the proof step's receipt names what the matrix left behind, each by what was done to it and its
    # command line, while the same entries written BY HAND make the same receipt and touch nothing on the box.
    # (lk: alive means not a zombie — a child this shell has not reaped yet still answers kill -0)
    lk() { [ -d "/proc/$1" ] && [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != Z ]; }
    mkdir -p "$RT/build/leak-selftest"
    python3 -m http.server 0 --bind 127.0.0.1 --directory "$RT/build/leak-selftest" >/dev/null 2>&1 & LK=$!
    sleep 0.5
    pr_entries "$E_FIRSTBOOT" "$E_TCSTATE" "$E_OTA" "$E_WEB" "$E_E2E"; pr generic >/dev/null 2>&1
    [ "$(jq -c 'has("leaked")' "$RT/build/proof/$RTID.json" 2>/dev/null)" = false ] && lk "$LK" \
      || { echo "land.sh --selftest: RED — a receipt written by hand sweeps nothing" >&2; fail=1; }
    pr_entries "$E_FIRSTBOOT" "$E_TCSTATE" "$E_OTA" "$E_WEB" "$E_E2E"
    ( exec -a "bash tools/build-image.sh" bash -c "tools/dev/proof-receipt.sh '$RT' '$RTID' generic; true" ) >/dev/null 2>&1
    [ "$(jq -r --arg k "ended $LK (this-checkout" '(.leaked // []) | map(select(startswith($k))) | length' "$RT/build/proof/$RTID.json" 2>/dev/null)" = 1 ] \
      && ! lk "$LK" \
      || { echo "land.sh --selftest: RED — the proof step's receipt must name and end what the matrix left behind" >&2; fail=1; }
    { kill "$LK" 2>/dev/null || true; wait "$LK" 2>/dev/null || true; }   # a stand-in the sweep ended answers wait with 143: no verdict of this test's
    rm -rf "$RT/build/leak-selftest" "$RT/build/proof/$RTID.json"
    pr_refused() {   # pr_refused <the tool's whole refusal line> <entries…>: no receipt, and the reason named
      pr_entries "${@:2}"
      local out; out=$(pr generic 2>&1); rm -f "$RT/build/proof/.$RTID.body.json.checks"
      [ "$out" = "proof-receipt: $1" ] && [ ! -e "$RT/build/proof/$RTID.json" ] && [ "$(pr generic --completed x >/dev/null 2>&1; echo $?)" != 0 ]
    }
    pr_entries "$E_FIRSTBOOT" "$E_TCSTATE" "$E_OTA" "$E_WEB" "$E_E2E"
    if pr generic --proof-seconds 2110 >/dev/null; then
      got=$(jq -c '{tier, ok, n: (.checks | length), decided: .checks[1].decided, commit, build_id, sha: .images.generic, proof_seconds}' "$RT/build/proof/$RTID.json" 2>/dev/null)
      [ "$got" = "{\"tier\":\"full\",\"ok\":true,\"n\":5,\"decided\":\"rerun\",\"commit\":\"$(git rev-parse --short HEAD)\",\"build_id\":\"$RTID\",\"sha\":\"$(sha256sum "$RT/images/travelcat-25.12.6-unit-generic-sysupgrade.bin" | awk '{print $1}')\",\"proof_seconds\":2110}" ] \
        || { echo "land.sh --selftest: RED — the receipt: tier full, the five checks, ok, commit and the image sha256 (got: ${got:-not valid JSON})" >&2; fail=1; }
      [ ! -e "$RT/build/proof/.$RTID.body.json.checks" ] \
        || { echo "land.sh --selftest: RED — the entries a receipt was written from are consumed, not left to be assembled twice" >&2; fail=1; }
    else
      echo "land.sh --selftest: RED — the five suites, a green set with a rerun-decided entry, write a green receipt" >&2; fail=1
    fi
    rm -f "$RT/build/proof/$RTID.json"
    # the receipt is THE full matrix or nothing: a partial entries file (a matrix that died mid-run leaves
    # one), a suite counted twice, a suite that is not one of the five, each refused with the reason named
    pr_refused 'not the full matrix — refused: missing e2e' "$E_FIRSTBOOT" "$E_TCSTATE" "$E_OTA" "$E_WEB" \
      || { echo "land.sh --selftest: RED — a partial entries file (four suites) must be refused, naming what is missing" >&2; fail=1; }
    pr_refused 'not the full matrix — refused: duplicated e2e' "$E_FIRSTBOOT" "$E_TCSTATE" "$E_OTA" "$E_WEB" "$E_E2E" "$E_E2E" \
      || { echo "land.sh --selftest: RED — a suite that appears twice must be refused, naming it" >&2; fail=1; }
    pr_refused 'not the full matrix — refused: not a suite of the matrix sim' "$E_FIRSTBOOT" "$E_TCSTATE" "$E_OTA" "$E_WEB" "$E_E2E" '{"name":"sim","rc":0,"pass":1,"fail":0,"seconds":0,"ok":true}' \
      || { echo "land.sh --selftest: RED — a suite that is not one of the five must be refused, naming it" >&2; fail=1; }
    pr_refused 'not the full matrix — refused: missing firstboot tcstate ota web' "$E_E2E" \
      || { echo "land.sh --selftest: RED — one suite alone is no receipt, however green" >&2; fail=1; }
    rm -f "$RT/build/proof/$RTID.json"
    pr_entries "$E_FIRSTBOOT" "$E_TCSTATE" "$E_OTA" "$E_WEB" '{"name":"e2e","rc":1,"pass":57,"fail":1,"seconds":171,"ok":false}'
    if pr generic >/dev/null 2>&1 || [ -e "$RT/build/proof/$RTID.json" ]; then
      echo "land.sh --selftest: RED — one not-ok entry among the five: red, and no receipt written" >&2; fail=1; fi
    pr_entries 'not a check entry'
    if pr generic >/dev/null 2>&1 || [ -e "$RT/build/proof/$RTID.json" ]; then
      echo "land.sh --selftest: RED — a line that is not a check entry refuses the receipt" >&2; fail=1; fi
    pr_entries "$E_FIRSTBOOT" "$E_TCSTATE" "$E_OTA" "$E_WEB" "$E_E2E"
    [ "$(pr generic --completed 'assembled by hand' --proof-seconds 0 >/dev/null && jq -r '.ok, .completed, (.images | keys | join(","))' "$RT/build/proof/$RTID.json" | tr '\n' ' ')" = "true assembled by hand generic " ] \
      || { echo "land.sh --selftest: RED — --completed is recorded; only the targets asked for are named" >&2; fail=1; }
    # the publisher judges a receipt by the same rule, where the release leaves: the gate is in publish-ota.sh itself
    grep -q 'is not the full matrix — refused' tools/publish-ota.sh || { echo "land.sh --selftest: RED — publish-ota.sh must refuse a receipt that is not the full matrix" >&2; fail=1; }
    # release.sh keeps its release lock, and no child inherits the fd: the simulators' guests once held it after a matrix
    lockline=$(grep -n '^flock -n 8 || die' tools/dev/release.sh | cut -d: -f1)
    if [ -z "$lockline" ] || [ "$(sed -n "$((lockline + 1))p" tools/dev/release.sh | cut -c1)" != "(" ] || [ "$(grep -v -E '^[[:space:]]*$' tools/dev/release.sh | tail -1)" != ") 8>&-" ]; then
      echo "land.sh --selftest: RED — release.sh must run everything after its lock in a subshell that closes the lock's fd" >&2; fail=1; fi
    rm -rf "$RT"
    if ! tools/dev/unit-lease.sh --selftest >/dev/null 2>&1; then
      echo "land.sh --selftest: RED — unit-lease --selftest" >&2; fail=1; fi
    if ! out=$(tools/dev/cat.sh --selftest 2>&1); then   # its gate, its lease on every exit path, and the raw form: one request, one answer
      echo "land.sh --selftest: RED — cat.sh --selftest: $(grep 'RED' <<<"$out" | head -1)" >&2; fail=1; fi
    if ! grep -q 'dev wifi list --rescan no' tools/dev/cat.sh || grep -q 'con show --active' tools/dev/cat.sh; then
      echo "land.sh --selftest: RED — cat.sh must compare the active SSID (the beacon), never a profile NAME" >&2; fail=1; fi
    # the release's flash step, against a stand-in unit (no router): a dry run that touches nothing, a bundle
    # behind the store going through extras.install, a scan while the cat is away, ONE retry after a memory
    # refusal, fail-closed on the wrong unit, red by name for no TLS key, DNS, the Channels tab
    if ! out=$(tools/dev/flash-unit.sh --selftest 2>&1); then
      echo "land.sh --selftest: RED — flash-unit --selftest: $(tail -1 <<<"$out")" >&2; printf '%s\n' "$out" | grep 'RED' >&2; fail=1; fi
    if ! out=$(tools/dev/tv-shot.sh --selftest 2>&1); then
      echo "land.sh --selftest: RED — tv-shot --selftest: $(tail -1 <<<"$out")" >&2; fail=1; fi
    [ $fail = 0 ] && echo "land.sh --selftest: green — classification, firstboot whole, the alone-rerun's command, the proof receipt's rc-decides rule, counts and assembly, the exclusive lease, the SSID-by-beacon rule, and the release's flash step against a stand-in unit"
    exit $fail ;;
esac

FULL='' CHECKS=${TC_LAND_CHECKS:-}
case ${1:-} in
  "") ;;
  --full) FULL=1 ;;
  -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "usage: [TC_LAND_CHECKS='ota:publish_guard tcstate:library'] land.sh [--full] | land.sh --selftest" >&2; exit 2 ;;
esac

die() { echo "land.sh: $*" >&2; exit 1; }
PRIMARY=$HOME/Projects/travel-cat
SIM_LOCK=/tmp/tc-sim.lock
BRANCH=$(git branch --show-current)
[ -n "$BRANCH" ] || die "detached HEAD — commit to a branch first"
case $BRANCH in main|feat/open-wifi) die "land.sh lands a lane branch; run it from your worktree branch" ;; esac
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes — commit first"
git rev-parse -q --verify refs/heads/feat/open-wifi >/dev/null || die "no feat/open-wifi branch"
command -v "$HOME/tools/travelcat-qc-regen.sh" >/dev/null 2>&1 || die "\$HOME/tools/travelcat-qc-regen.sh missing"

# the merge gate: a lockfile inside the COMMON .git dir — never listed by git status, and
# shared by every worktree of the repo
COMMON=$(git rev-parse --path-format=absolute --git-common-dir)
LAND_LOCK=$COMMON/tc-land.lock

# sets SIM (1 = suites will run) and CASE (the auditable reason)
classify() {   # <tip>
  local f nonfree
  if [ -n "$CHECKS" ]; then SIM=1; CASE="explicit check list [$CHECKS] — sim lock taken"; return; fi
  if [ -x tools/dev/what.sh ]; then
    tier=$(tools/dev/what.sh feat/open-wifi "$1" </dev/null | sed -n 's/^tier://p')
    if [ "${tier:-0}" = 0 ]; then SIM=0; CASE="selector tier 0 — no simulator runs, no sim lock"
    else SIM=1; CASE="selector tier $tier — simulator suites run, sim lock taken"; fi
    return
  fi
  nonfree=""
  for f in $(diff_files "$1"); do
    if path_needs_sim "$f"; then nonfree="$nonfree $f"
    elif [ $? = 2 ]; then comments_only "$1" "$f" || nonfree="$nonfree $f"; fi
  done
  if [ -z "$nonfree" ]; then
    SIM=0; CASE="selector absent — simulator-free diff (docs, tools/dev, host tools, comments-only), self-check, no sim lock"
  else
    SIM=1; CASE="selector absent — sim-reachable diff ($nonfree ) proved by the full suite list, sim lock taken"
  fi
}

SIM=0 CASE=""
classify HEAD
if [ "$SIM" = 1 ] && [ "${TC_LAND_LOCKED:-}" != 1 ]; then
  echo "== simulator suites will run: queueing on $SIM_LOCK"
  # --close: the landing's suites never inherit the lock's file description, so an orphaned
  # guest cannot hold the box lock after the landing ends
  exec flock --close -w 3600 "$SIM_LOCK" env TC_LAND_LOCKED=1 "$0" ${FULL:+--full} </dev/null
fi

t0=$SECONDS
receipt=build/land-receipt.json
mkdir -p build

write_receipt() {   # <checks-json-array> <tier> <ok>
  jq -n --arg tree "$(git rev-parse HEAD)" --arg base feat/open-wifi --arg head "$(git rev-parse HEAD)" \
    --argjson tier "$2" --argjson checks "$1" \
    --arg load "$(cut -d' ' -f1 /proc/loadavg)" --arg started "$(date -u +%FT%TZ)" \
    --arg finished "$(date -u +%FT%TZ)" --argjson ok "$3" \
    '{tree: $tree, base: $base, head: $head, tier: $tier, checks: $checks,
      load_avg_start: $load, started: $started, finished: $finished, ok: $ok}' > "$receipt"
}

run_spec() {   # <suite[:scenario ...]>: exactly the commands spec_lines names, stdin closed, first red stops
  local line argv
  while IFS= read -r line; do
    read -r -a argv <<<"$line"
    "${argv[@]}" </dev/null || return
  done < <(spec_lines "$1")
}
run_list() {   # TC_LAND_CHECKS, or the full suite list: one receipt entry per check, red stops
  local specs="$1" spec pass=0 fail=0 entries="[]" t_c ok out
  [ -n "$specs" ] || specs="firstboot tcstate ota web e2e"
  for spec in $specs; do
    echo "== proving: $spec"
    t_c=$SECONDS; ok=true
    if ! out=$(run_spec "$spec" 2>&1 </dev/null); then ok=false; fi
    red_names "$out" | sed 's/^/   failing check: /'
    printf '%s\n' "$out" | tail -2
    pass=$(grep -o -E 'pass=[0-9]+' <<<"$out" | tail -1 | grep -o '[0-9]*'); pass=${pass:-$([ "$ok" = true ] && echo 1 || echo 0)}
    fail=$(grep -o -E 'fail=[0-9]+' <<<"$out" | tail -1 | grep -o '[0-9]*'); fail=${fail:-$([ "$ok" = true ] && echo 0 || echo 1)}
    entries=$(jq -cn --argjson e "$entries" --arg n "$spec" --argjson p "$pass" --argjson f "$fail" \
      --argjson s "$((SECONDS - t_c))" --argjson ok "$ok" \
      '$e + [{name: $n, pass: $p, fail: $f, seconds: $s, ok: $ok}]')
    [ "$ok" = true ] || { write_receipt "$entries" 3 false; echo "verify RED — $spec (receipt: $receipt)" >&2; exit 1; }
  done
  write_receipt "$entries" 3 true
}

selfcheck() {   # simulator-free proof: diff hygiene, lint, the lease gate, the classification rules
  local pass=0 fail=0 f tier=0
  if git diff --check feat/open-wifi...HEAD >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); fi
  for f in $(diff_files HEAD); do
    case $f in
      *.sh) shellcheck -S warning "$f" >/dev/null 2>&1 && pass=$((pass+1)) || fail=$((fail+1)) ;;
    esac
    case $f in tools/[^/]*.sh) tier=1 ;; esac
  done
  if tools/dev/check-sim-no-lease.sh >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); fi
  if "$0" --selftest >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); fi
  local ok=true; [ $fail -eq 0 ] || ok=false
  write_receipt "$(jq -cn --argjson p "$pass" --argjson f "$fail" '[{name: "selfcheck", pass: $p, fail: $f, seconds: 0, ok: ('"$ok"')}]')" "$tier" "$ok"
  [ "$fail" -eq 0 ] || { echo "verify RED — self-check (receipt: $receipt)" >&2; exit 1; }
}

verify_step() {   # the proof for this landing; exits non-zero on red — never a skipped proof
  if [ -n "$CHECKS" ]; then run_list "$CHECKS"
  elif [ -x tools/dev/verify.sh ]; then
    tools/dev/verify.sh --base feat/open-wifi --head "$(git rev-parse HEAD)" \
      ${FULL:+--full} --receipt "$receipt" </dev/null
  elif [ "$SIM" = 0 ]; then
    echo "== proving: simulator-free self-check (diff hygiene, shellcheck, sims-never-lease, classification rules)"
    selfcheck
  else
    run_list ""
  fi
}

land_once() {   # the whole attempt; returns non-zero only to retry on a moved tip
  echo "== rebasing $BRANCH onto feat/open-wifi ($(git rev-parse --short feat/open-wifi))"
  if ! git rebase feat/open-wifi >/dev/null; then
    git rebase --abort 2>/dev/null || :
    die "rebase onto feat/open-wifi conflicts — resolve in your worktree and land again"
  fi

  echo "== verifying (what changed) — $CASE"
  verify_step || { echo "verify RED — receipt: $receipt" >&2; exit 1; }

  exec 9>>"$LAND_LOCK"
  echo "== waiting on the merge gate (another lane may be landing; it blocks, never refuses)"
  flock -w 900 9 || die "merge gate not granted within 900s"

  local oldtip
  oldtip=$(git rev-parse feat/open-wifi)
  if [ "$oldtip" != "$(git merge-base HEAD feat/open-wifi)" ]; then
    echo "== tip moved while verifying — starting over"
    exec 9>&-
    return 1
  fi

  # fast-forward feat/open-wifi to the tip. If the primary worktree sits on the branch and is
  # clean, its checkout moves with it; a dirty primary keeps its bytes (never destroyed) and
  # gets a loud note to reset when its lane next stops.
  if git -C "$PRIMARY" rev-parse --verify -q refs/heads/feat/open-wifi >/dev/null 2>&1 \
     && [ "$(git -C "$PRIMARY" branch --show-current)" = feat/open-wifi ]; then
    if [ -z "$(git -C "$PRIMARY" status --porcelain --untracked-files=no)" ]; then
      git -C "$PRIMARY" merge --ff-only "$(git rev-parse HEAD)" >/dev/null
    else
      git update-ref -m "land.sh: $BRANCH" refs/heads/feat/open-wifi "$(git rev-parse HEAD)" "$oldtip"
      echo "NOTE: $PRIMARY has uncommitted work on feat/open-wifi — it now shows the landed tip as staged; reset --hard feat/open-wifi there when that lane stops" >&2
    fi
  else
    git update-ref -m "land.sh: $BRANCH" refs/heads/feat/open-wifi "$(git rev-parse HEAD)" "$oldtip"
  fi
  git fetch . "$(git rev-parse HEAD):refs/heads/main" >/dev/null   # plain fetch = fast-forward only, never force

  echo "== pushing to the LAN forge"
  git push lan "$(git rev-parse HEAD):refs/heads/feat/open-wifi" "$(git rev-parse HEAD):refs/heads/main"

  echo "== restamping QC evidence"
  "$HOME/tools/travelcat-qc-regen.sh" "$PRIMARY" >/dev/null 2>&1 || echo "WARN: qc-regen failed — restamp by hand" >&2
  exec 9>&-
}

attempt=0
while : ; do
  attempt=$((attempt + 1))
  if land_once; then break; fi
  [ $attempt -lt 3 ] || die "the tip kept moving under us — land again when the lane quiets"
done

echo "== LANDED $BRANCH -> feat/open-wifi = main = $(git rev-parse --short feat/open-wifi)  [$CASE]"
echo "receipt: tip $(git rev-parse feat/open-wifi), tier $(jq -r .tier "$receipt" 2>/dev/null || echo '?'), \\"
jq -r '.checks[] | "  \(.name): \(.pass) pass / \(.fail) fail (\(.seconds)s)"' "$receipt" 2>/dev/null || true
echo "total: $((SECONDS - t0))s"
