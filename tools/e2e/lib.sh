# lib.sh — shared by the bench OTA scripts (source it; do not run it).
# Everything here reads STATE.env, written by e2e/stage-candidate.sh. Nothing touches unit A
# unless a step is run with TC_E2E_GO=yes (the guard): these steps reflash a real cat.
#
# The one hazard of this bench: the cat is pointed at a channel that only exists while this
# laptop serves it. Three layers make sure it never stays that way (docs in e2e/STEPS.txt):
#   1. every entry point that sets the override restores it on abort, signal or failure (trap)
#   2. a dead-man cron line ON THE CAT removes the override itself at a deadline (survives the
#      update's reboot: the crontab is kept; self-contained: no file outside ROM is needed)
#   3. e2e/teardown.sh and `assert-restored` are idempotent and safe without a prior prep
SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# The bench (STATE.env + channel/) is the directory holding these scripts — or, for the copy kept in
# the repo (tools/e2e), the gitignored build/ota-staging of that checkout.
[[ $(basename "$(cd "$SELF/.." && pwd -P)") == tools ]] && HERE="$(cd "$SELF/../.." && pwd -P)/build/ota-staging" || HERE="$(cd "$SELF/.." && pwd -P)"
HERE=${TC_E2E_HERE:-$HERE}
# shellcheck source=../STATE.env
. "$HERE/STATE.env" || { echo "no STATE.env — run e2e/stage-candidate.sh first" >&2; exit 1; }
WT=${TC_E2E_WORKTREE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}   # the repo the script lives in — never a named sibling worktree
PORT=${URL##*:}
HOST=${TC_E2E_HOST:-192.168.77.1}
CTRL=${TC_E2E_CTRL:-/tmp/tc-e2e-ssh.sock}
SD=${TC_E2E_STATE_DIR:-$HERE/e2e}                  # this run's bookkeeping (the self-test redirects it)
LOGDIR=${TC_E2E_LOGDIR:-$SD/logs}
BEFORE=$SD/.before                                # facts of the cat before prep
BEFORE_UCI=$SD/.before-uci                        # ota_url / ota_channel as prep found them
BEFORE_INSTALL=$SD/.before-install                # facts of the cat immediately before install
PENDING=$SD/.restore-pending                      # the cat could not be reached to restore
ONBENCH=$SD/.on-bench                             # the cat IS on the bench channel right now (prep sets it, a restore clears it)
DEADLINE_S=${TC_E2E_DEADLINE_S:-10800}            # the cat restores itself after this long, whatever happened here
mkdir -p "$LOGDIR"
# the channel address the image bakes (the integrated tree the baseline was built from)
BAKED_URL=$(sed -n "s/^[[:space:]]*option ota_url '//p" "$WT/files/etc/config/travelcat" | tr -d "'")
# IPQoS=none: over the open Wi-Fi OpenSSH otherwise hangs (bench 2026-12-18, FLASH-CHEAT §9).
# One master connection, authenticated by the owner SSH key the image bakes (root has no password:
# dropbear is key-only): the reverse tunnel rides it.
# Own known_hosts file: a reflash with -n regenerates the cat's host key, and the laptop's main
# known_hosts still holds the old one. The alias is per baseline; after another reflash: rm e2e/known_hosts.
key_lines() {  # the key lines of a file as "type blob" (comment dropped): the form keys are compared in
  sed -n 's/^[[:space:]]*\([A-Za-z0-9@.-]\{1,\} [A-Za-z0-9+/=]\{1,\}\).*/\1/p' "$1" 2>/dev/null
}
local_key_for() {  # <"type blob"> → the private key in ~/.ssh whose public half is exactly that, or nothing
  local pub
  for pub in "$HOME"/.ssh/*.pub; do
    [[ -s $pub && -s ${pub%.pub} && $(cut -d' ' -f1,2 "$pub") == "$1" ]] && { echo "${pub%.pub}"; return 0; }
  done
  return 1
}
# No identity is named: every key of the bench tree's owner list (files/etc/travelcat/owner-ssh.pubkey,
# the file the image bakes) whose private half is in this laptop's ~/.ssh is offered, and nothing else.
# The image's dropbear verifies RSA only, and the owner's RSA key is not one of OpenSSH's default
# identities: without this a flashed cat takes no key (bench 2026-12-19, an ed25519-only list).
IDFILES=()
while IFS= read -r kl; do
  key=$(local_key_for "$kl") || continue   # a baked key with no private half here is simply not offered
  IDFILES+=(-i "$key")
done < <(key_lines "$WT/files/etc/travelcat/owner-ssh.pubkey")
((${#IDFILES[@]})) || { echo "no key in ~/.ssh is the private half of an owner key in $WT/files/etc/travelcat/owner-ssh.pubkey — the bench cannot log in" >&2; exit 1; }
SSHO_BASE=(-o IPQoS=none -o ControlMaster=auto -o ControlPersist=4h -o "ControlPath=$CTRL" -o ServerAliveInterval=15 -o ConnectTimeout=8
            -o "UserKnownHostsFile=$SD/known_hosts" -o HostKeyAlias="tc-e2e-$BASE" -o StrictHostKeyChecking=accept-new)
SSHO=(-o IPQoS=none "${IDFILES[@]}" -o IdentitiesOnly=yes "${SSHO_BASE[@]}")
TS=$(date +%Y%m%d-%H%M%S)
LOG=$LOGDIR/$TS.log
PASS=0; FAIL=0
say() { printf '%s\n' "$*" | tee -a "$LOG"; }
ok() { PASS=$((PASS + 1)); say "PASS  $*"; }
bad() { FAIL=$((FAIL + 1)); say "FAIL  $1${2:+ — got '$2' want '$3'}"; }
ck() {   # exact after whitespace is folded (a two-line answer reads the same as "a b")
  local g w; g=$(printf '%s' "$2" | tr -s '[:space:]' ' '); w=$(printf '%s' "$3" | tr -s '[:space:]' ' ')
  if [[ $g == "$w" ]]; then ok "$1"; else bad "$1" "$2" "$3"; fi
}
done_() { say "---- $PASS passed, $FAIL failed ($LOG)"; [[ $FAIL -eq 0 ]]; }
guard() {   # every step that talks to unit A
  [[ ${TC_E2E_GO:-} == yes ]] || { say "refusing: this step talks to unit A ($HOST). Rerun with TC_E2E_GO=yes."; exit 3; }
}

# ---- connection -------------------------------------------------------------------------------------------
tunnel_up() { ssh -o ControlPath="$CTRL" -O check "root@$HOST" >/dev/null 2>&1; }
tunnel() {   # (re)open the ssh master with the reverse tunnel; the cat authenticates the owner SSH key
  close_tunnel
  say "opening ssh master + reverse tunnel 127.0.0.1:$PORT on the cat (owner SSH key)"
  ssh "${SSHO[@]}" -N -f -R "127.0.0.1:$PORT:127.0.0.1:$PORT" "root@$HOST"
}
dssh() { ssh "${SSHO[@]}" "root@$HOST" "$@"; }
tunnel_ok() {   # the cat really reaches the channel on its own loopback (master alone is not enough)
  tunnel_up && [[ $(dssh "curl -s -o /dev/null --max-time 6 -w '%{http_code}' http://127.0.0.1:$PORT/beta/latest.json" 2>/dev/null) == 200 ]]
}
ensure_tunnel() {   # laptop server + a master that carries the reverse tunnel, verified end to end
  serve >/dev/null || true
  if tunnel_ok; then return 0; fi
  say "opening the ssh master with the reverse tunnel 127.0.0.1:$PORT on the cat (owner SSH key)"
  tunnel
  local i; for i in 1 2 3 4 5 6; do tunnel_ok && return 0; sleep 1; done
  say "!! the cat cannot reach the channel on its loopback (is the ssh master allowed -R? port $PORT free on both?)"
  return 1
}
close_tunnel() { tunnel_up && ssh -o ControlPath="$CTRL" -O exit "root@$HOST" >/dev/null 2>&1 || true; rm -f "$CTRL"; }
reachable() {   # the cat is up: its ssh port answers (nc, or its HTTP port), never bash /dev/tcp alone.
                # A restricted non-interactive bash can refuse /dev/tcp; the self-test substitutes
                # TC_E2E_PROBE. Ports are parameters only so the self-test can point them at a local listener.
  if [[ -n ${TC_E2E_PROBE:-} ]]; then eval "$TC_E2E_PROBE"; return $?; fi
  local rport=${TC_E2E_SSH_PORT:-22} hport=${TC_E2E_HTTP_PORT:-80}
  if command -v nc >/dev/null 2>&1 && nc -z -w 2 "$HOST" "$rport" >/dev/null 2>&1; then return 0; fi
  curl -s -o /dev/null --max-time 3 "http://$HOST:$hport/" >/dev/null 2>&1 && return 0
  timeout 3 bash -c "exec 3<>/dev/tcp/$HOST/$rport" 2>/dev/null   # bounded: a down-cat must not hang the wait
}
cat_uptime() {   # the cat's own uptime in seconds over ssh (empty when unreachable)
  dssh 'cut -d. -f1 /proc/uptime 2>/dev/null' 2>/dev/null | tr -d ' \n' || true
}
rebooted() {   # after a long away: did the cat really reboot? (uptime reset or the candidate runs)
               # $1 = uptime measured before the install (empty = unknown). The self-test substitutes.
  if [[ -n ${TC_E2E_REBOOT_PROBE:-} ]]; then eval "$TC_E2E_REBOOT_PROBE"; return $?; fi
  local up0=${1:-} up cur
  cur=$(dssh 'jq -r .build_id /etc/travelcat/version.json 2>/dev/null' 2>/dev/null | tr -d ' \n') || cur=""
  [[ $cur == "$CAND" ]] && return 0
  up=$(cat_uptime)
  if [[ $up =~ ^[0-9]+$ ]]; then
    if [[ $up0 =~ ^[0-9]+$ ]]; then (( up < up0 )) && return 0
    else (( up <= 120 )) && return 0; fi
  fi
  return 1
}
stop_server() {   # whatever listens on the bench port on this laptop (it is ours by definition)
  local pids
  pids=$(ss -ltnpH "sport = :$PORT" 2>/dev/null | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | sort -u)   # no match is normal here
  [[ -n $pids ]] && kill $pids 2>/dev/null || true
  rm -f "$SD/.http.pid"
}
stop_channel() { close_tunnel; stop_server; }

serve() {   # the static channel on this laptop, loopback only. It must outlive the shell that started it: a
            # transient user unit when there is a user manager (no job control can reach it), else nohup.
  if ! curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/beta/latest.json"; then
    local unit="tc-e2e-channel-$PORT" i started=no
    if [[ ${TC_E2E_SERVER:-systemd} == systemd ]] && systemd-run --user --quiet --collect --unit="$unit" \
         --working-directory="$HERE/channel" python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1; then
      started=systemd
    else
      ( cd "$HERE/channel" && exec nohup python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
      echo $! > "$SD/.http.pid"; started=nohup
    fi
    for ((i = 0; i < 60; i++)); do curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$PORT/beta/latest.json" && break; sleep 0.1; done
    say "static channel server started ($started) on 127.0.0.1:$PORT"
  fi
  curl -s -o /dev/null --max-time 3 "http://127.0.0.1:$PORT/beta/latest.json"
}

# ---- restoring the cat's channel ----------------------------------------------------------------------------
restore() {   # back to what prep found (the baked channel unless the owner had set another).
              # Never prompts: from a trap there is nobody to type a password. Idempotent, and
              # fine without a prior prep (then: remove any override, channel stable).
              # Returns 2 and leaves $PENDING when the cat cannot be reached right now.
  local tmp rc=0 cur=""
  if ! tunnel_up; then
    : > "$PENDING"
    say "!! could not reach the cat to restore its channel — $PENDING written."
    say "!! run: TC_E2E_GO=yes e2e/teardown.sh  (owner SSH key; every step also restores first)"
    say "!! and the cat restores itself at the dead-man deadline (crontab line tc-e2e-deadman)."
    stop_channel
    return 2
  fi
  if [[ ! -s $BEFORE_UCI ]]; then
    # no prep on record: only a cat still holding THIS bench's address needs anything
    cur=$(dssh 'uci -q get travelcat.config.ota_url' || true)
    if [[ $cur != "$URL" ]]; then
      rm -f "$PENDING" "$ONBENCH"
      RESTORED=1; stop_channel
      return 0
    fi
  fi
  tmp=$(mktemp)
  {
    if [[ -s $BEFORE_UCI ]]; then
      # shellcheck source=/dev/null
      . "$BEFORE_UCI"
      if [[ -n ${URL_BEFORE:-} ]]; then echo "uci set travelcat.config.ota_url='$URL_BEFORE'"; else echo "uci -q delete travelcat.config.ota_url"; fi
      if [[ -n ${CH_BEFORE:-} ]]; then echo "uci set travelcat.config.ota_channel='$CH_BEFORE'"; else echo "uci set travelcat.config.ota_channel='stable'"; fi
    else
      echo "uci -q delete travelcat.config.ota_url"
      echo "uci set travelcat.config.ota_channel='stable'"
    fi
    echo "uci commit travelcat"
    echo "chmod 0644 /etc/config/travelcat"
    echo "( crontab -l 2>/dev/null | grep -v tc-e2e-deadman ) | crontab -"
    echo "logger -t tc-e2e 'bench channel removed'"
  } > "$tmp"
  dssh sh -s < "$tmp" || { rc=1; : > "$PENDING"; say "!! the restore did not take — $PENDING kept"; }
  rm -f "$tmp"
  ((rc == 0)) && rm -f "$PENDING" "$ONBENCH" && RESTORED=1 && say "restored: the cat is off the bench channel"
  stop_channel
  return "$rc"
}
restore_first() {   # a previous run could not restore: do it before anything else (may prompt)
  if [[ -e $PENDING ]]; then
    say "a previous run could not restore the cat's channel — restoring first"
    tunnel
    restore || exit 1
  fi
}
ON_ABORT=""     # a step's own tidy-up (pointer swaps), run before the cat is put back
RESTORED=0      # this step already put the cat back: a later non-zero exit must not "fail" at it again
KEEP_BENCH=0    # only prep / check / negatives / install set this, at their successful end: the cat then stays on the bench
on_exit() {   # the trap of every step. The default is that the cat goes back: a step has to say
              # that it ended well AND that the cat is meant to stay — anything else (a failure, a
              # signal, an internal error that skips the rest of the step) restores.
  local rc=$?
  ((rc == 0 && KEEP_BENCH == 1)) && return 0
  local p=$PASS f=$FAIL
  [[ -n $ON_ABORT ]] && { eval "$ON_ABORT"; ON_ABORT=""; }
  if [[ ! -e $ONBENCH ]]; then     # the cat is not on the bench: there is nothing to undo
    stop_channel
    ((rc == 0)) && return 0
    say "---- ended non-zero (rc=$rc), the cat not on the bench: $PASS passed, $FAIL failed ($LOG)"
    return "$rc"
  fi
  ((rc != 0)) && say "!! aborted (rc=$rc) — putting the cat back on its own channel"
  restore
  PASS=$p FAIL=$f
  ((rc != 0)) && say "---- aborted: $PASS passed, $FAIL failed ($LOG)"
  return "$rc"
}
arm_traps() { trap 'exit 130' INT; trap 'exit 143' TERM; trap on_exit EXIT; }
owner_login() {  # the proof the bench lacked on 2026-12-19: that the cat lets the owner in, not that a key
                  # file exists. Every line of the cat's /etc/dropbear/authorized_keys whose private half
                  # is in this laptop's ~/.ssh gets a connection of its own (no master, BatchMode, that
                  # key only: nothing else may vouch for it) that must answer `ok` to `echo ok`. At least
                  # one must; a list nothing here can test counts as none. A line the cat refuses is said,
                  # not failed: this image's dropbear verifies RSA only; the ed25519 line stays for builds
                  # that can.
  local type blob comment key rc out tested=0 good=0
  while IFS=' ' read -r type blob comment; do
    key=$(local_key_for "$type $blob") || continue
    tested=$((tested + 1))
    out=$(ssh -o IPQoS=none "${SSHO_BASE[@]}" -o IdentitiesOnly=yes -o ControlMaster=no -o ControlPath=none -o BatchMode=yes -o LogLevel=ERROR \
            -i "$key" "root@$HOST" 'echo ok' 2>&1); rc=$?   # from the base options only: SSHO's own -i would vouch for the key
    comment=$(tr -d '\n' <<<"$comment")
    if [[ $rc -eq 0 && $(tr -d '[:space:]' <<<"$out") == ok ]]; then
      good=$((good + 1)); ok "owner key $type ${comment:+($comment)}: a real login answers ok"
    else
      say "   note: the cat does not accept owner key $type ${comment:+($comment)} (rc=$rc: $(grep -v -E 'WARNING|openssh.com/pq|vulnerable' <<<"$out" | tail -n 1 | cut -c1-90))"
    fi
  done < <(key_lines <(dssh 'cat /etc/dropbear/authorized_keys' 2>/dev/null))
  if ((tested == 0)); then
    bad "an owner key of the cat logs in for real" "no line of its authorized_keys has a private half in ~/.ssh" "at least one real login"
  elif ((good == 0)); then
    bad "an owner key of the cat logs in for real" "0 of $tested keys accepted" "at least one real login"
  else
    ok "at least one owner key the cat carries logs in for real ($good of $tested with a private half here)"
  fi
  ((good > 0))
}

# ---- what the cat must look like afterwards -----------------------------------------------------------------
cat_channel() {   # the cat's channel facts as key=value lines
  dssh sh -s <<'EOF'
echo "url=[$(uci -q get travelcat.config.ota_url)]"
echo "channel=[$(uci -q get travelcat.config.ota_channel)]"
echo "effective=[$(uci -q get travelcat.config.ota_url || sed -n "s/^DEFAULT_URL='\(.*\)'$/\1/p" /usr/bin/tc-ota)]"
echo "deadman=$(crontab -l 2>/dev/null | grep -c tc-e2e-deadman)"
echo "status_channel=[$(/usr/bin/tc-ota status 2>/dev/null | jq -r '.channel // "null"')]"
echo "api_channel=[$(curl -s -m 5 'http://127.0.0.1/cgi-bin/tc-api?op=state' | jq -r '.ota.channel // "null"')]"
echo "api_auto=[$(curl -s -m 5 'http://127.0.0.1/cgi-bin/tc-api?op=state' | jq -r '.ota.auto')]"
EOF
}
assert_restored() {   # the cat is on the baked GitHub channel, the bench left nothing behind
  local f was_up entry_tunnel
  was_up=$(curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/" && echo up || echo down)
  entry_tunnel=$(tunnel_up && echo up || echo down)
  restore_first
  tunnel_up || tunnel
  cat_channel > "$SD/.channel.txt"
  f() { sed -n "s/^$1=//p" "$SD/.channel.txt"; }
  say "cat: $(tr '\n' ' ' < "$SD/.channel.txt")"
  if [[ $(f url) == "[]" || $(f url) == "[$BAKED_URL]" ]]; then ok "ota_url is unset or the baked GitHub URL ($(f url))"; else bad "ota_url" "$(f url)" "unset or $BAKED_URL"; fi
  if [[ $(f channel) == "[]" || $(f channel) == "[stable]" ]]; then ok "channel is stable"; else bad "channel" "$(f channel)" "stable"; fi
  ck "the address the updater will use is the baked one" "$(f effective)" "[$BAKED_URL]"
  ck "no dead-man line left in the crontab" "$(f deadman)" 0
  ck "tc-ota status reports the stable channel" "$(f status_channel)" "[stable]"
  ck "tc-api reports the stable channel to the PWA" "$(f api_channel)" "[stable]"
  ck "auto-update is still on" "$(f api_auto)" "[true]"
  ck "no loopback channel server was left running on this laptop" "$was_up" down
  ck "no tunnel was left open" "$entry_tunnel" down
  ck "no restore pending" "$([ -e $PENDING ] && echo yes || echo no)" no
  ((FAIL == 0)) && close_tunnel || say "!! the cat is NOT restored — this step's exit puts it back (the tunnel stays open for that)"
}

facts() {   # what must survive an update — printed as key=value; no secret leaves the cat:
            # the joined network's key and the root hash appear only as digests bound to the
            # dropbear host key (which never leaves the cat and is kept across upgrades).
  dssh sh -s <<'EOF'
echo "build=$(jq -r .build_id /etc/travelcat/version.json 2>/dev/null)"
echo "version=$(jq -r .version /etc/travelcat/version.json 2>/dev/null)"
echo "commit=$(jq -r .commit /etc/travelcat/version.json 2>/dev/null)"
echo "hostname=$(uci -q get system.@system[0].hostname)"
echo "ssid2=$(uci -q get wireless.default_radio0.ssid)"
echo "ssid5=$(uci -q get wireless.default_radio1.ssid)"
echo "enc=$(uci -q get wireless.default_radio0.encryption)"
echo "lan=$(uci -q get network.lan.ipaddr)"
for o in dns_profile tier family_name walkthrough_done led_night ota_auto ota_channel ota_url ota_hour schema; do
  echo "$o=$(uci -q get travelcat.config.$o)"
done
echo "uplinks=$(uci -q show travelmate | grep -c '=uplink$')"
echo "sta_ifaces=$(uci -q show wireless | grep -c 'mode=.sta.$')"
echo "sta_ssid=$(uci -q get wireless.trm_uplink1.ssid)"
echo "psk_digest=$( (uci -q get wireless.trm_uplink1.key; cat /etc/dropbear/dropbear_rsa_host_key 2>/dev/null) | sha256sum | cut -c1-16)"
echo "root_digest=$(grep '^root:' /etc/shadow | sha256sum | cut -c1-16)"
echo "shadow_set=$(grep -c '^root:[^!*:]' /etc/shadow)"
echo "unit=$(jq -r .unit /etc/travelcat/unit.json 2>/dev/null)"
curl -s -m 5 'http://127.0.0.1/cgi-bin/tc-api?op=state' | jq -r '"state=\(.state)", "cat=\(.cat)", "ota_available=\(.ota.available.build_id // "null")", "ota_outcome=\(.ota.outcome // "null")", "ota_busy=\(.ota.busy // "null")", "ota_problem=\(.ota.problem // "null")", "ota_last_applied=\(.ota.last_applied // "null")", "ota_last_applied_version=\(.ota.last_applied_version // "null")", "ota_auto=\(.ota.auto)"' 2>/dev/null
p=$(jq -c '.pending // null' /etc/travelcat/ota-state.json 2>/dev/null || true)
echo "pending=${p:-null}"   # no state file yet (a cat on which tc-ota has not run) = nothing in flight
echo "blocked=$(jq -c '.blocked // []' /etc/travelcat/ota-state.json 2>/dev/null || echo '[]')"
EOF
}
