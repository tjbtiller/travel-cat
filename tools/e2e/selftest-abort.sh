#!/usr/bin/env bash
# selftest-abort.sh — prove, with no hardware, that the bench E2E can never leave a cat on the
# bench channel. The REAL entry points (channel-up.sh, run-e2e.sh, teardown.sh) run unmodified
# against a stand-in `ssh` (simcat/ssh) whose "unit" is the shipped baseline image in the repo's
# simulator sandbox: the image's own uci, crontab, crond, tc-ota and tc-api answer. The laptop
# side (static server on loopback) is real, on its own port with its own re-signed copy of the
# channel, so nothing here touches unit A, the live run, or the staged tree.
#
#   S0  the simulated cat starts on the baked GitHub channel
#   S1  prep fails right after setting the override           -> trap restores
#   S2  check killed by SIGTERM mid-step                      -> trap restores
#   S3  SIGKILL to the whole process group (no trap can run)  -> teardown.sh afterwards restores
#   S4  negatives exits non-zero mid-way                      -> trap restores, pointer swaps undone
#   S5  the cat is unreachable when the step aborts           -> restore recorded as pending, done by the next step
#   S6  teardown.sh twice, and with no prep ever               -> idempotent
#   S7  assert-restored catches a leftover override            -> and its own exit restores
#   S8  the dead-man cron line fires by itself (run the way crond runs a job; the deadline already passed)
#   S8b the nightly pass under crond's PATH reaches the flash hand-off (no gate skipped for a missing tool)
#   S9  install on a flapping link: a refused download is retried; a real flash is told apart from a link flap
#   S12 owner-login is a real call per key: a refused key, or a list nothing here can test, fails
#
# Usage: e2e/selftest-abort.sh   (≈4 min; no network host is touched)
set -uo pipefail
# Everything long-lived this run starts — the bench server, the slowed run — starts in its OWN
# process group (setsid), and the exit trap kills every owned group TERM-then-KILL, so no
# helper can outlive the run and be reparented to init (the orphan shape that held a lock).
OWNED_GROUPS=()
own_group() { setsid "$@" >/dev/null 2>&1 & OWNED_GROUPS+=("$!"); }
own_groups_kill() {
  local g
  for g in "${OWNED_GROUPS[@]}"; do kill -TERM -- -"$g" 2>/dev/null || :; done
  sleep 0.5
  for g in "${OWNED_GROUPS[@]}"; do kill -KILL -- -"$g" 2>/dev/null || :; done
}
trap own_groups_kill EXIT
SELF=$(cd "$(dirname "$0")" && pwd -P); E2E=$SELF            # the entry points under test
REPO=$(cd "$SELF/../.." && pwd -P)                            # the repo that owns this script
[[ $(basename "$(dirname "$SELF")") == tools ]] && HERE="$REPO/build/ota-staging" || HERE="$(dirname "$SELF")"   # the bench: a build/ path inside the repo
HERE=${TC_E2E_HERE:-$HERE}
# shellcheck source=../STATE.env
. "$HERE/STATE.env"
WT=${TC_E2E_WORKTREE:-$REPO}   # the repo the script lives in — never a named sibling worktree
IMG=${TC_E2E_BASELINE_IMAGE:-$HERE/channel/v$BASE/$(jq -r '.units.A.file' "$HERE/channel/v$BASE/manifest.json")}   # the bench's own copy: the images/ dir gets rebuilt under it
[[ $(sha256sum "$IMG" | cut -d' ' -f1) == "$BASE_A_SHA" ]] || { echo "$IMG is not the baseline this channel was staged for" >&2; exit 1; }
cd "$WT"
export TRAVELCAT_SIM_IMAGE="$IMG"
export TC_OTA_OLDER_IMAGE=1             # the bench's baseline is an image that shipped before this tree: this tree's
                                        # first-boot checks are SAID of it, not judged (a new check on an old image
                                        # ended the bench in silence: build 202612220230's proof)
# shellcheck source=/dev/null
source tools/simulate-ota.sh            # helpers; sourcing it already puts us in the private user+mount
                                        # namespace with qemu's binfmt registration (its own sim_prologue)
stage_log=$(mktemp)                     # stage makes its own directory as it goes: the log cannot start inside it
stage > "$stage_log" 2>&1 || { echo "could not stage the baseline image (simulate-ota.sh's stage, its last lines):" >&2; tail -n 12 "$stage_log" >&2; rm -f "$stage_log"; exit 1; }
mv -f "$stage_log" "$B/e2e-stage.log"
grep -E '^== first boot|^  FAIL' "$B/e2e-stage.log" >&2   # on record: what the first boot of the baseline said
# shellcheck source=/dev/null
. tools/ota-lib.sh                      # ota_usign, to re-sign the channel for the test port

# ---- an isolated copy of the bench: own port, own staging, own state -------------------------
S=$B/simcat; rm -rf "$S"; mkdir -p "$S"
TPORT=""; for p in 18100 18101 18102 18103 18104; do ss -ltn 2>/dev/null | grep -q -E ":$p " || { TPORT=$p; break; }; done
[[ -n $TPORT ]] || { echo "no free test port" >&2; exit 1; }
T=$S/stage; TURL="http://127.0.0.1:$TPORT"
sign() { jq --arg u "$TURL" '.url = $u' "$1" > "$2" && ota_usign -S -s "$TC_OTA_KEY" -m "$2" -x "$2.sig" >/dev/null; }
for d in "v$BASE" "v$CAND"; do
  mkdir -p "$T/channel/$d"
  for f in "$HERE/channel/$d"/*; do case $f in *.json) sign "$f" "$T/channel/$d/manifest.json" ;; *.sig) ;; *) ln -f "$f" "$T/channel/$d/$(basename "$f")" 2>/dev/null || cp "$f" "$T/channel/$d/" ;; esac; done
done
for ch in beta stable older; do mkdir -p "$T/channel/$ch"; sign "$HERE/channel/$ch/latest.json" "$T/channel/$ch/latest.json"; done
mkdir -p "$T/channel/tampered"
jq '.notes += " (tampered)"' "$T/channel/beta/latest.json" > "$T/channel/tampered/latest.json"; cp "$T/channel/beta/latest.json.sig" "$T/channel/tampered/"
sed "s|^URL=.*|URL=$TURL|" "$HERE/STATE.env" > "$T/STATE.env"
echo "== bench copy for the test: $T on 127.0.0.1:$TPORT (manifests re-signed for the test port; images hard-linked)"

export SIMCAT_ROOT=$S/root SIMCAT_TMP=$S/tmp SIMCAT_STATE=$S/state SIMCAT_FAKE_SYS=$WORK/fake-sys SIMCAT_QEMU=$QEMU SIMCAT_SHIMS=$S/shims
export TC_E2E_HERE=$T TC_E2E_GO=yes TC_E2E_HOST=simcat TC_E2E_CTRL=$S/ctrl TC_E2E_STATE_DIR=$S/e2e TC_E2E_LOGDIR=$S/e2e/logs TC_E2E_DEADLINE_S=10800
export TC_E2E_SERVER=nohup              # the test's servers are plain processes; no transient units on this laptop
export PATH="$E2E/simcat:$PATH"        # from here, `ssh` is the stand-in
# shellcheck source=/dev/null
. "$E2E/lib.sh"                        # this shell drives; the children act
set +e                                 # the sourced simulators switched errexit on; a self-test must survive failures
PASS=0; FAIL=0
t() { if [[ $2 == "$3" ]]; then PASS=$((PASS + 1)); echo "  PASS $1"; else FAIL=$((FAIL + 1)); echo "  FAIL $1: got '$2' want '$3'"; fi; }
tnz() { if [[ $2 != 0 ]]; then PASS=$((PASS + 1)); echo "  PASS $1 (rc=$2)"; else FAIL=$((FAIL + 1)); echo "  FAIL $1: rc=0, expected non-zero"; fi; }
simssh() { ( unset SIMCAT_FAIL SIMCAT_SLOW; "$E2E/simcat/ssh" root@simcat "$@" ); }
catstate() { simssh 'echo "ota_url=[$(uci -q get travelcat.config.ota_url)] channel=[$(uci -q get travelcat.config.ota_channel)] deadman=$(crontab -l 2>/dev/null | grep -c tc-e2e-deadman)"' 2>/dev/null; }
ON="ota_url=[$TURL] channel=[beta] deadman=1"
OFF="ota_url=[$BAKED_URL] channel=[stable] deadman=0"
CLOSED="server=down tunnel=down pending=no"
laptop() { echo "server=$(curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/" && echo up || echo down) tunnel=$([[ -e $SIMCAT_STATE/tunnel ]] && echo up || echo down) pending=$([[ -e $PENDING ]] && echo yes || echo no)"; }
fresh_cat() {   # a cat as it comes off the reflash, and a clean laptop
  stop_server; rm -f "$SIMCAT_STATE/tunnel"
  local s; for s in "$SIMCAT_STATE"/sess/*; do [[ -e $s ]] && kill "$(basename "$s")" 2>/dev/null; done   # sandboxes still open
  rm -rf "$SIMCAT_ROOT" "$SIMCAT_TMP" "$SIMCAT_STATE" "$SD" "$SIMCAT_SHIMS"
  cp -a "$B/pristine" "$SIMCAT_ROOT"; mkdir -p "$SIMCAT_TMP/run/travelcat/cmd" "$SIMCAT_STATE" "$SD" "$SIMCAT_SHIMS"
  echo '{"state":"ONLINE"}' > "$SIMCAT_TMP/run/travelcat/state.json"
  cat > "$SIMCAT_SHIMS/curl" <<'EOF'
#!/bin/sh
# tc-api is not served in the sandbox: a local API call gets the image's own CGI; everything
# else is the image's real curl (the channel on the laptop's loopback).
url=""
for a in "$@"; do url=$a; done
case $url in
*cgi-bin/tc-api*) q=${url#*\?}; REQUEST_METHOD=GET QUERY_STRING="$q" /www/cgi-bin/tc-api | tail -n 1 ;;
*) exec /usr/bin/curl "$@" ;;
esac
EOF
  chmod 755 "$SIMCAT_SHIMS/curl"
  if ! "$E2E/channel-up.sh" >"$S/up.log" 2>&1; then echo "channel-up failed: $(tail -n 3 "$S/up.log")"; exit 1; fi
}
step() { "$E2E/run-e2e.sh" "$1" >"$S/$1.log" 2>&1; echo $?; }
slowkill() {   # run a step, hold its first tc-ota call, deliver $1 to it (pid / -pgid), return its rc
  SIMCAT_SLOW='/usr/bin/tc-ota check' SIMCAT_SLEEP="${2:-12}" setsid "$E2E/run-e2e.sh" check >"$S/kill.log" 2>&1 & local pid=$! i
  OWNED_GROUPS+=("$pid")
  for i in $(seq 150); do [[ -e $SIMCAT_STATE/.slowed ]] && break; sleep 0.1; done
  kill "-$1" "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
}

echo "== simulated cat = the shipped baseline image (build $BASE); laptop side real on :$TPORT; no network host"
fresh_cat
echo "== S0 start"; t "the cat starts on the baked GitHub channel" "$(catstate)" "$OFF"

echo "== S1 prep fails right after it set the override (the cat goes unreachable on the verify call)"
fresh_cat
rc=$(SIMCAT_FAIL='uci -q get travelcat.config.ota_url; uci -q get travelcat.config.ota_channel' step prep)
tnz "prep exits non-zero" "$rc"; t "…the trap ran" "$(grep -c 'aborted (rc=' "$S/prep.log")" 1
t "…the cat is back on its own channel" "$(catstate)" "$OFF"
t "…laptop side closed, nothing pending" "$(laptop)" "$CLOSED"

echo "== S2 check killed by SIGTERM in the middle of a call"
fresh_cat; rc=$(step prep); t "prep ok: the cat is on the bench channel, dead-man armed" "$rc $(catstate)" "0 $ON"
slowkill TERM 12; rc=$?
tnz "check died from the signal" "$rc"; t "…the trap ran" "$(grep -c 'aborted (rc=' "$S/kill.log")" 1
t "…the cat is back on its own channel" "$(catstate)" "$OFF"
t "…laptop side closed, nothing pending" "$(laptop)" "$CLOSED"

echo "== S3 SIGKILL to the whole process group: no trap can run"
fresh_cat; step prep >/dev/null
slowkill KILL 60
t "a killed run leaves the cat on the bench channel (nothing could run)" "$(catstate)" "$ON"
rc=$("$E2E/teardown.sh" >"$S/teardown.log" 2>&1; echo $?)
t "e2e/teardown.sh puts it back" "$rc" 0; t "…cat" "$(catstate)" "$OFF"; t "…laptop" "$(laptop)" "$CLOSED"
echo "  (teardown.sh: $(grep -c '^PASS' "$S/teardown.log") assertions passed, $(grep -c '^FAIL' "$S/teardown.log") failed — incl. assert-restored)"

echo "== S4 negatives exits non-zero half-way (the cat goes unreachable inside the checks)"
fresh_cat; step prep >/dev/null
rc=$(SIMCAT_FAIL='ls /tmp/travelcat-ota' step negatives); tnz "negatives exits non-zero" "$rc"
t "…the cat is back on its own channel" "$(catstate)" "$OFF"
t "…the candidate pointer swaps are undone" "$(cmp -s "$T/channel/beta/latest.json" "$T/channel/v$CAND/manifest.json" && echo restored)" restored
t "…laptop side closed, nothing pending" "$(laptop)" "$CLOSED"

echo "== S5 the cat is unreachable when the step aborts"
fresh_cat; step prep >/dev/null
rc=$(SIMCAT_FAIL='*' step check); tnz "check fails with the cat unreachable" "$rc"
t "…restore recorded as pending, loudly" "$(grep -c 'could not reach the cat to restore' "$S/check.log")" 1
t "…the cat (once reachable) is still on the bench channel" "$(catstate)" "$ON"
t "…laptop side closed, restore pending" "$(laptop)" "server=down tunnel=up pending=yes"
rc=$("$E2E/teardown.sh" >"$S/teardown2.log" 2>&1; echo $?)
t "the next entry point restores first" "$rc" 0; t "…cat" "$(catstate)" "$OFF"; t "…pending cleared, laptop closed" "$(laptop)" "$CLOSED"

echo "== S6 teardown twice, and with no prep ever"
fresh_cat
rc=$("$E2E/teardown.sh" >"$S/t6a.log" 2>&1; echo $?); t "teardown with no prep" "$rc" 0; t "…cat untouched, on the baked channel" "$(catstate)" "$OFF"
rc=$("$E2E/teardown.sh" >"$S/t6b.log" 2>&1; echo $?); t "teardown a second time" "$rc" 0; t "…cat" "$(catstate)" "$OFF"

echo "== S7 assert-restored catches a leftover override"
fresh_cat; step prep >/dev/null
rc=$(step assert-restored); tnz "assert-restored fails while the override is set" "$rc"
grep -E '^FAIL' "$S/assert-restored.log" | cut -c1-150 | sed 's/^/    /'
t "…and its own exit put the cat back" "$(catstate)" "$OFF"

echo "== S8 the dead-man cron line fires by itself (run the way crond runs a job: sh -c with crond's PATH; deadline passed)"
echo "   (the image's crond itself cannot run jobs in this unprivileged sandbox: setgroups is denied there)"
fresh_cat; step prep >/dev/null
simssh 'crontab -l | sed "s/-gt [0-9][0-9]*/-gt 1/" | crontab -; cd /; export PATH=/sbin:/usr/sbin:/bin:/usr/bin; eval "$(crontab -l | grep tc-e2e-deadman | sed "s/^[^ ]* [^ ]* [^ ]* [^ ]* [^ ]* //")"; crontab -l | grep -c tc-e2e-deadman' >/dev/null 2>&1
t "the cat took itself off the bench channel (the line deletes the override; the updater falls back to its baked address)" "$(catstate)" "ota_url=[] channel=[stable] deadman=0"

echo "== S8b the nightly pass under crond's PATH (uci lives in /sbin): no gate skips, the updater runs"
fresh_cat; step prep >/dev/null
simssh 'uci set travelcat.config.ota_hour="$(date +%H)"; uci commit travelcat; chmod 0644 /etc/config/travelcat; touch /var/run/travelcat/ntp.synced; cd /; export PATH=/sbin:/usr/sbin:/bin:/usr/bin TC_OTA_JITTER=0; /usr/bin/tc-ota run; echo "rc=$?"; echo "skips=$(grep -c "skip:" /var/run/travelcat/ota.log)"; grep -E "refused|check:" /var/run/travelcat/ota.log | tail -n 1; /usr/bin/tc-ota status | jq -r "\"outcome=\(.outcome)\""' >"$S/s8b.txt" 2>&1
echo "  nightly pass under crond's PATH said: $(tr '\n' ';' < "$S/s8b.txt" | cut -c1-170)"
t "no gate skipped the nightly pass for a missing tool" "$(grep -o 'skips=[0-9]*' "$S/s8b.txt")" "skips=0"
t "…it went all the way to the flash hand-off (refused only because this sandbox has no procd)" "$(grep -o 'install refused: [a-z]*' "$S/s8b.txt" | tail -n 1)" "install refused: nostart"
echo "== S9 install on a flapping link: a refused download is retried; a real flash is told apart from a link flap"
echo "   (a 1 s watch clock, 'away long enough' lowered to 5 s; a stand-in engine runs the engine's own line for every queued job)"
fresh_cat; step prep >/dev/null; step check >/dev/null
OTA_LINE=$(grep -o -E 'tc-ota (run --force|install)' "$SIMCAT_ROOT/usr/bin/tc-state" | head -n 1)   # what the engine under test runs for ota.install
echo "   (that line is: $OTA_LINE)"
img="$T/channel/v$CAND/$(jq -r '.units.A.file' "$T/channel/beta/latest.json")"
mv "$img" "$img.real"; head -c "$CAND_A_SIZE" /dev/zero > "$img"   # the TEST copy only: same size, wrong bytes — the updater's real "image" refusal
: > "$S/.s9-run"
engine() {   # the engine's own line — ( /usr/bin/<line> >/dev/null 2>&1 ) & — for every queued ota.install
  local f n=0
  while [[ -e $S/.s9-run ]]; do
    for f in "$SIMCAT_TMP"/run/travelcat/cmd/*ota.install.json; do
      [[ -e $f ]] || continue
      rm -f "$f"; n=$((n + 1))
      if ((n == 1)); then : > "$SIMCAT_STATE/away"; sleep 2; rm -f "$SIMCAT_STATE/away"; fi   # a 2 s link flap right after the POST
      if ((n >= 2)); then mv -f "$img.real" "$img"; : > "$SIMCAT_STATE/away"; fi               # the real image again; the cat is away while it works
      simssh "/usr/bin/$OTA_LINE" >/dev/null 2>&1
      rm -f "$SIMCAT_STATE/away"
    done
    sleep 0.5
  done
}
engine & ENGINE=$!
export TC_E2E_TICK=1 TC_E2E_AWAY_MIN=5 TC_E2E_INSTALL_TRIES=3 TC_E2E_PROBE='[[ ! -e $SIMCAT_STATE/away ]]' TC_E2E_REBOOT_PROBE=true
step install >"$S/install.log" 2>&1; rc=$?
rm -f "$S/.s9-run"; wait "$ENGINE" 2>/dev/null
unset TC_E2E_PROBE TC_E2E_TICK TC_E2E_AWAY_MIN TC_E2E_INSTALL_TRIES TC_E2E_REBOOT_PROBE
t "install ends well once the cat was away long enough" "$rc" 0
t "…the first try's refusal (image) was named and retried" "$(grep -c 'install refused: image .* trying again' "$S/install.log")" 1
t "…exactly two tries were made" "$(grep -c 'try [0-9] of 3' "$S/install.log")" 2
t "…the flash is told from the flap by the time away" "$(grep -c 'away for minutes and is back' "$S/install.log")" 1
t "…install captured the pre-install baseline (build $BASE)" "$(sed -n 's/^build=//p' "$(cat "$BEFORE_INSTALL" 2>/dev/null)" 2>/dev/null)" "$BASE"
t "…the staged candidate image is untouched (sha256 of the test copy's file)" "$(sha256sum "$img" | cut -d' ' -f1)" "$CAND_A_SHA"
t '…the tunnel is closed, the bench itself stays up for after' "$(laptop)" "server=up tunnel=down pending=no"

echo "== S10 install recognises a flash already landed from an earlier try (no new POST)"
fresh_cat; step prep >/dev/null
tmp=$(mktemp); jq --argjson b "$CAND" '.build_id = $b' "$SIMCAT_ROOT/etc/travelcat/version.json" > "$tmp"; mv "$tmp" "$SIMCAT_ROOT/etc/travelcat/version.json"
rc=$(step install); t "install exits 0 when the cat already runs the candidate" "$rc" 0
t "…it says the earlier flash landed" "$(grep -c 'already running the candidate' "$S/install.log")" 1
t "…it did not POST ota.install again" "$(grep -c 'POST ota.install' "$S/install.log")" 0
t "…the baseline stayed the pre-flash one (build $BASE)" "$(sed -n 's/^build=//p' "$(cat "$BEFORE_INSTALL" 2>/dev/null)" 2>/dev/null)" "$BASE"
t "…the cat stays on the bench for after" "$(catstate)" "$ON"

echo "== S10b a cat that never comes back: the message names got/want the right way round"
fresh_cat; step prep >/dev/null
export TC_E2E_PROBE='false' TC_E2E_TICK=1 TC_E2E_AWAY_MIN=2 TC_E2E_CEIL_S=2 TC_E2E_INSTALL_TRIES=1
rc=$(step install); tnz "install exits non-zero when the cat stays away" "$rc"
unset TC_E2E_PROBE TC_E2E_TICK TC_E2E_AWAY_MIN TC_E2E_CEIL_S TC_E2E_INSTALL_TRIES
t "…got/want are not swapped" "$(grep -c "unit A did not come back within 12 min — got 'still away' want 'back after the reboot'" "$S/install.log")" 1

echo "== S11 reachable() uses a portable probe (nc/curl fallback), not bash /dev/tcp alone"
p=""; pc=""; for q in $(seq 18200 18230); do
  ss -ltn 2>/dev/null | grep -q -E ":$q " && continue
  if [[ -z $p ]]; then p=$q; elif [[ -z $pc ]]; then pc=$q; break; fi
done
  own_group bash -c "cd '$S' && exec python3 -m http.server $p --bind 127.0.0.1"   # double quotes: $S and $p expand HERE
  spid=${OWNED_GROUPS[${#OWNED_GROUPS[@]}-1]}
for i in $(seq 50); do curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$p/" && break; sleep 0.1; done
probe() { ( export HOST=127.0.0.1 TC_E2E_SSH_PORT="$1" TC_E2E_HTTP_PORT="$1"; reachable; echo $? ); }
up=$(probe "$p"); down=$(probe "$pc")
kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
t "reachable() finds an open port (nc or curl fallback)" "$up" 0
t "reachable() says down for a closed port" "$down" 1

echo "== S12 owner-login: a real call per key proves the login — a refused key, or a list nothing here can test, fails"
fresh_cat
args() { tr ' ' '\n' < "$SIMCAT_STATE/last-ssh-args"; }   # the last ssh call's words, one per line
dssh true >/dev/null 2>&1
t "the bench's own ssh offers the baked keys this laptop holds, and only those (-i from the owner list)" "$(args | grep -c -x -- -i)" "$((${#IDFILES[@]} / 2))"
kpub=${IDFILES[1]}.pub   # a key the bench tree bakes AND this laptop holds (lib.sh derived it): the one case that must pass
setkeys() { printf 'mkdir -p /etc/dropbear; cat > /etc/dropbear/authorized_keys <<"keys"\n%s\nkeys\nchmod 0600 /etc/dropbear/authorized_keys\n' "$1" | simssh sh -s >/dev/null; }   # a script on stdin: the stand-in's cat would read /dev/null
probe() { ( PASS=0 FAIL=0; owner_login >/dev/null 2>&1; echo "$PASS/$FAIL/$( ((FAIL == 0)) && echo ok || echo failed)" ); }
setkeys "$(cat "$kpub")"
t "a key the cat carries and this laptop holds: the login call answers ok" "$(probe)" "2/0/ok"
t "…and that login call offers exactly that one key (no other identity may vouch for it)" "$(args | grep -c -x -- -i)" 1
t "…a refused login (the cat unreachable on exactly that call) fails" "$(SIMCAT_FAIL='echo ok' probe)" "0/1/failed"
setkeys "$(cut -c1-30 "$kpub")X$(cut -c31- "$kpub")"   # same shape, another key: nothing on this laptop can test it
t "…a key list with no private half on this laptop fails (it is not 'nothing to see')" "$(probe)" "0/1/failed"
setkeys "$(cat "$kpub")"
rc=$(step owner-login); t "e2e/run-e2e.sh owner-login on its own passes while the key answers" "$rc" 0
t "…said so for the key" "$(grep -c '^PASS  owner key .* a real login answers ok' "$S/owner-login.log")" 1
t "…read-only on a cat that is not on the bench: the laptop is closed again" "$(laptop)" "$CLOSED"

stop_server; rm -f "$SIMCAT_STATE/tunnel"
echo "RESULT selftest-abort: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
