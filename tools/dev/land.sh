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
#                    tcstate:library firstboot:http' — printed in the landing line;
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
  local suite=${1%%:*} rest="" s
  [ "$1" = "$suite" ] || rest=${1#*:}
  case $suite in
    tcstate|ota) echo "tools/simulate-$suite.sh $rest" ;;
    # a bare firstboot stage mode (http, identity-tool, …) dies at a stage's first intentional
    # refusal under set -e: only --stage <name> carries the guard, so every firstboot:<stage>
    # goes through it; a bare `firstboot` is the whole suite
    firstboot) if [ -n "$rest" ]; then for s in $rest; do echo "tools/simulate-firstboot.sh --stage $s"; done
               else echo "tools/simulate-firstboot.sh all"; fi ;;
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
    case "$(spec_lines firstboot:http)" in *'tools/simulate-firstboot.sh --stage http') ;;
      *) echo "land.sh --selftest: RED — firstboot:<stage> must run through --stage" >&2; fail=1 ;; esac
    if [ "$(spec_lines firstboot)" != "tools/simulate-firstboot.sh all" ]; then
      echo "land.sh --selftest: RED — a bare firstboot must be the whole suite, never an empty proof" >&2; fail=1; fi
    # the proof receipt's per-suite entry: the suite's exit code decides, counts are best-effort
    pc() { printf '%s' "$3" | tools/dev/proof-check.sh "$1" "$2" 0; }
    [ "$(pc web 1 '{"total": 377, "failed": 3}' | jq -r '.ok, .fail, .pass' | tr '\n' ' ')" = "false 3 374 " ] \
      || { echo "land.sh --selftest: RED — a JSON summary with failures: rc decides, counts parsed" >&2; fail=1; }
    [ "$(pc tcstate 0 '== simulation: GREEN — 824 checks passed in 30 scenario(s)' | jq -r '.ok, .fail, .pass' | tr '\n' ' ')" = "true null 824 " ] \
      || { echo "land.sh --selftest: RED — a summary with no failed field must never be fatal" >&2; fail=1; }
    [ "$(pc ota 0 'RESULT ota: pass=257 fail=0' | jq -r '.ok, .pass, .fail' | tr '\n' ' ')" = "true 257 0 " ] \
      || { echo "land.sh --selftest: RED — RESULT counts" >&2; fail=1; }
    [ "$(pc suite 0 '' | jq -c .)" = '{"name":"suite","rc":0,"pass":null,"fail":null,"seconds":0,"ok":true}' ] \
      || { echo "land.sh --selftest: RED — empty output with rc 0 is green with null counts" >&2; fail=1; }
    [ "$(pc suite 127 '' | jq -r .ok)" = "false" ] \
      || { echo "land.sh --selftest: RED — a suite that cannot be run is red, never skipped" >&2; fail=1; }
    [ "$(pc suite 1 'RESULT x: pass=9 fail=0' | jq -r .ok)" = "false" ] \
      || { echo "land.sh --selftest: RED — a non-zero rc is red whatever the counts say" >&2; fail=1; }
    if ! tools/dev/unit-lease.sh --selftest >/dev/null 2>&1; then
      echo "land.sh --selftest: RED — unit-lease --selftest" >&2; fail=1; fi
    if ! grep -q 'dev wifi list --rescan no' tools/dev/cat.sh || grep -q 'con show --active' tools/dev/cat.sh; then
      echo "land.sh --selftest: RED — cat.sh must compare the active SSID (the beacon), never a profile NAME" >&2; fail=1; fi
    [ $fail = 0 ] && echo "land.sh --selftest: green — classification, firstboot --stage, the proof receipt's rc-decides rule, the exclusive lease, and the SSID-by-beacon rule"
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
