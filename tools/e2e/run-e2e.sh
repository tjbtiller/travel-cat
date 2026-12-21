#!/usr/bin/env bash
# run-e2e.sh — the bench OTA end-to-end on unit A, one step at a time. STEPS.txt is the same
# list for a human. Every step needs TC_E2E_GO=yes: these reflash a real cat.
#
#   e2e/run-e2e.sh prep        record the baseline; point the cat at the bench channel (uci ota_url, ota_channel)
#                             and arm the cat's own dead-man (crontab line tc-e2e-deadman)
#   e2e/run-e2e.sh check       tc-ota check by hand: the candidate (build CAND) is on offer; tc-api reports it
#   e2e/run-e2e.sh negatives   tampered signature, an older build, the same build, no channel: refused or not offered, nothing downloaded
#   e2e/run-e2e.sh install     POST ota.install through tc-api → the engine → tc-ota → sysupgrade (settings kept); waits for the reboot
#   e2e/run-e2e.sh after       fresh ssh master + tunnel; new build, everything kept, health confirmed, pending cleared;
#                             the owner key list is the image's and a real login answers; then puts the cat back on
#                             its own channel and asserts it
#   e2e/run-e2e.sh owner-login the proof on its own, read-only: every owner key the cat carries with a private half on
#                             this laptop logs in for real (a fresh BatchMode ssh per key must answer ok)
#   e2e/run-e2e.sh teardown    put the cat back (idempotent; safe twice; safe without a prep); asserts it
#   e2e/run-e2e.sh assert-restored   only the assertion: baked GitHub channel, channel stable, no server, no tunnel, no dead-man
#   e2e/run-e2e.sh status      read-only: the cat's facts + tc-ota status
#
# A failure, Ctrl-C or a kill in ANY step puts the cat back on its channel before the script
# exits. If the cat cannot be reached at that moment (it is flashing), the restore is recorded
# in $PENDING and done by the next step — and the cat's dead-man cron line removes the bench
# override by itself after TC_E2E_DEADLINE_S seconds (default 3 h), whatever became of this laptop.
#
# Prerequisites: e2e/stage-candidate.sh ran (STATE.env), e2e/channel-up.sh ran with TC_E2E_GO=yes.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
CVER=$(jq -r .version "$HERE/channel/beta/latest.json")
BETA=$HERE/channel/beta
step=${1:-}
[[ $step == status ]] || guard
[[ -e $PENDING && $step != status ]] && restore_first
arm_traps
before() { sed -n "s/^$1=//p" "$(cat "$BEFORE")"; }
need_tunnel() { ensure_tunnel || { say "!! no path to the cat's loopback — not starting this step"; exit 1; }; }
on_bench() {   # the cat is on the bench channel (prep ran and nothing restored it since)
  [[ -s $BEFORE_UCI ]] || { say "no prep on record — run: TC_E2E_GO=yes e2e/run-e2e.sh prep"; exit 1; }
  need_tunnel
  [[ $(dssh 'uci -q get travelcat.config.ota_url; uci -q get travelcat.config.ota_channel' | tr '\n' ' ') == "$URL beta " ]] \
    || { say "the cat is not on the bench channel — run prep again"; exit 1; }
}
case $step in

prep)
  need_tunnel
  facts | tee "$LOGDIR/before-$TS.txt"
  echo "$LOGDIR/before-$TS.txt" > "$BEFORE"
  ck "unit A runs the integrated baseline" "$(before build)" "$BASE"
  ck "…built from the merged tree" "$(before commit)" "$BASE_COMMIT"
  ck "…with its own unit image" "$(before unit)" A
  ck "the updater is in the baseline" "$(dssh 'test -x /usr/bin/tc-ota && test -s /etc/travelcat/ota.pubkey && echo yes')" yes
  ck "nothing is in flight" "$(before pending)" null
  # what the cat had before the FIRST prep — restore() brings exactly this back. A second prep on
  # a cat that is already on the bench channel keeps the first record (or, without one, goes back
  # to the baked channel): the bench address must never be remembered as "how it was".
  cur_u=$(dssh 'uci -q get travelcat.config.ota_url' || true); cur_c=$(dssh 'uci -q get travelcat.config.ota_channel' || true)
  if [[ ! -s $BEFORE_UCI ]]; then
    if [[ $cur_u == "$URL" ]]; then cur_u=""; cur_c=stable; fi
    printf 'URL_BEFORE=%q\nCH_BEFORE=%q\n' "$cur_u" "$cur_c" > "$BEFORE_UCI"
  fi
  if ((FAIL > 0)); then say "preconditions failed — the cat is not touched"; exit 1; fi
  deadline=$(( $(date +%s) + DEADLINE_S ))
  tmp=$(mktemp)
  cat > "$tmp" <<EOF
uci set travelcat.config.ota_url='$URL'
uci set travelcat.config.ota_channel='beta'
uci commit travelcat
chmod 0644 /etc/config/travelcat
( crontab -l 2>/dev/null | grep -v tc-e2e-deadman ; echo '* * * * * [ "\$(date +%s)" -gt $deadline ] && { /sbin/uci -q delete travelcat.config.ota_url; /sbin/uci set travelcat.config.ota_channel=stable; /sbin/uci commit travelcat; /bin/chmod 0644 /etc/config/travelcat; /usr/bin/logger -t tc-e2e "bench channel deadline passed: back on the baked channel"; /usr/bin/crontab -l | grep -v tc-e2e-deadman | /usr/bin/crontab -; } # tc-e2e-deadman' ) | crontab -
EOF
  dssh sh -s < "$tmp"; rm -f "$tmp"; : > "$ONBENCH"
  ck "the cat looks at the bench channel now" \
     "$(dssh 'uci -q get travelcat.config.ota_url; uci -q get travelcat.config.ota_channel' | tr '\n' ' ')" "$URL beta "
  ck "…and will drop it by itself at the dead-man deadline ($(date -d "@$deadline" '+%F %T'), $((DEADLINE_S / 60)) min)" "$(dssh 'crontab -l | grep -c tc-e2e-deadman')" 1
  say "baseline facts: $(cat "$BEFORE"); the cat's own channel as found: $(tr '\n' ' ' < "$BEFORE_UCI")"
  KEEP_BENCH=1
  ;;

check)
  on_bench
  # 75 = another updater pass holds the lock (the engine's own check after a PWA action): transient, ask again
  ck "tc-ota check exits 0" "$(dssh 'i=0; until /usr/bin/tc-ota check; do rc=$?; i=$((i + 1)); if [ "$rc" = 75 ] && [ "$i" -lt 4 ]; then sleep 5; else exit "$rc"; fi; done; echo ok')" ok
  st=$(dssh '/usr/bin/tc-ota status')
  ck "the candidate is on offer: build" "$(jq -r '.available.build_id // "null"' <<<"$st")" "$CAND"
  ck "…version, size" "$(jq -r '[.available.version, .available.size] | join(" ")' <<<"$st")" "$CVER $CAND_A_SIZE"
  ck "outcome update-available, nothing wrong, not busy" "$(jq -r '[.outcome, (.problem // "null"), (.busy // "null")] | join(" ")' <<<"$st")" "update-available null null"
  ck "it did not move the channel address (the manifest names the same one)" "$(dssh 'uci -q get travelcat.config.ota_url')" "$URL"
  ck "a check downloads nothing" "$(dssh 'ls /tmp/travelcat-ota 2>/dev/null | wc -l')" 0
  ck "tc-api reports the offer to the PWA" "$(dssh "curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state' | jq -r '.ota.available.build_id'")" "$CAND"
  say "the offer is on flash now (seen=$CAND): a reboot does not lose it. The cat is still on the bench channel (on purpose, until after/teardown)."
  KEEP_BENCH=1
  ;;

negatives)
  on_bench
  keep=$(mktemp -d); cp "$BETA"/latest.json "$BETA"/latest.json.sig "$keep/"
  # the pointer swaps are undone on a normal end AND on an abort (on_exit runs ON_ABORT first)
  ON_ABORT="cp '$keep'/latest.json '$keep'/latest.json.sig '$BETA'/; rm -rf '$keep'"
  try() {   # try <label> <dir under channel/> <want outcome> <want problem>
    local got
    [[ $2 == beta ]] || ensure_tunnel   # a link flap between two negatives must not fake a refusal
    if [[ $2 != beta ]]; then cp "$HERE/channel/$2/latest.json" "$BETA/latest.json"; cp "$HERE/channel/$2/latest.json.sig" "$BETA/latest.json.sig"; fi
    got=$(dssh '/usr/bin/tc-ota check; /usr/bin/tc-ota status')
    ck "$1: outcome" "$(jq -r '.outcome // "null"' <<<"$got")" "$3"
    ck "$1: what the PWA says" "$(jq -r '.problem // "null"' <<<"$got")" "$4"
    ck "$1: nothing downloaded, nothing flashed" "$(dssh 'ls /tmp/travelcat-ota 2>/dev/null | wc -l; logread 2>/dev/null | grep -c -E "install refused|Commencing upgrade"')" "0 0"
  }
  try "a tampered manifest" tampered failed "The update channel did not pass its security check. Nothing was changed."
  try "an older build, correctly signed" older up-to-date null
  try "the build already running, correctly signed" stable up-to-date null
  stop_server
  try "no channel reachable" beta unreachable null
  serve >/dev/null
  eval "$ON_ABORT"; ON_ABORT=""
  ck "channel is back" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/beta/latest.json")" 200
  ck "the candidate is on offer again" "$(dssh '/usr/bin/tc-ota check; /usr/bin/tc-ota status' | jq -r '.available.build_id // "null"')" "$CAND"
  KEEP_BENCH=1
  ;;

install)
  # A flash already under way (from an earlier try, or a previous run killed mid-step) keeps the cat
  # away: do not insist on the tunnel at once. Prep must be on record; verify the bench channel when up.
  [[ -s $BEFORE_UCI ]] || { say "no prep on record — run: TC_E2E_GO=yes e2e/run-e2e.sh prep"; exit 1; }
  trap '' INT      # from here a Ctrl-C must not leave the cat half-updated: the step runs to its end
  cat_up=no
  if ensure_tunnel; then
    cat_up=yes
    [[ $(dssh 'uci -q get travelcat.config.ota_url; uci -q get travelcat.config.ota_channel' | tr '\n' ' ') == "$URL beta " ]] \
      || { say "the cat is not on the bench channel — run prep again"; exit 1; }
  else
    say "the cat is not reachable right now — a flash from an earlier try may be under way; watching for it to come back"
  fi
  CUR=null; BUSY=null; PTGT=null
  refresh_state() {
    CUR=null; BUSY=null; PTGT=null
    [[ $cat_up == yes ]] || return 0
    local st pend
    st=$(dssh '/usr/bin/tc-ota status' 2>/dev/null) || st=""
    CUR=$(jq -r '.current.build_id // "null"' <<<"$st" 2>/dev/null) || true
    BUSY=$(jq -r '.busy // "null"' <<<"$st" 2>/dev/null) || true
    pend=$(dssh "jq -c '.pending // null' /etc/travelcat/ota-state.json 2>/dev/null || echo null" 2>/dev/null) || pend=null
    PTGT=$(jq -r '.target // "null"' <<<"$pend" 2>/dev/null) || true
    [[ -n $CUR ]] || CUR=null
    [[ -n $BUSY ]] || BUSY=null
    [[ -n $PTGT ]] || PTGT=null
  }
  refresh_state
  flashed=0; already=0
  if [[ $CUR == "$CAND" ]]; then
    say "unit A is already running the candidate ($CAND) — a flash from an earlier try landed; nothing to ask for again"
    flashed=1; already=1
  elif [[ $PTGT == "$CAND" || $BUSY == installing || $BUSY == settling ]]; then
    say "a flash to the candidate is already under way (busy=$BUSY, pending target=$PTGT) — watching for the reboot instead of asking again"
    already=1
  elif [[ $cat_up == no ]]; then
    say "the cat is away at the start — watching for a flash already under way to come back"
    already=1
  fi
  # the baseline facts right before the flash attempt; never overwritten with candidate facts
  if [[ $cat_up == yes && $CUR != "$CAND" ]]; then
    facts > "$LOGDIR/before-install-$TS.txt"
    echo "$LOGDIR/before-install-$TS.txt" > "$BEFORE_INSTALL"
  elif [[ ! -s $BEFORE_INSTALL && -s $BEFORE ]]; then
    cp "$(cat "$BEFORE")" "$LOGDIR/before-install-$TS.txt"
    echo "$LOGDIR/before-install-$TS.txt" > "$BEFORE_INSTALL"
  fi
  up_before=""
  [[ $cat_up == yes ]] && up_before=$(cat_uptime)
  if ((flashed == 0 && already == 0)); then
    ck "beta hands out the candidate" "$(cmp -s "$BETA/latest.json" "$HERE/channel/v$CAND/manifest.json" && echo yes)" yes
    ck "the cat reaches the channel through the tunnel" "$(dssh "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/v$CAND/$(jq -r '.units.A.file' "$BETA/latest.json")")" 200
    # a real flash writes the settings backup first; sysupgrade -T never does that step. No-risk on the cat:
    # this builds the archive and exits (to /dev/null). A failure here is exactly the "could not start" refusal.
    ck "the cat can build its settings backup (the step a real flash takes right before writing)" \
       "$(dssh 'sysupgrade -b - >/dev/null 2>/tmp/tc-e2e-backup.err; echo "rc=$?"; head -n 3 /tmp/tc-e2e-backup.err; rm -f /tmp/tc-e2e-backup.err' | tr -s '[:space:]' ' ')" "rc=0 "
  fi
  TICK=${TC_E2E_TICK:-2}; NEED=$(( ${TC_E2E_AWAY_MIN:-45} / TICK )); CEIL=$(( ${TC_E2E_CEIL_S:-720} / TICK )); BACK=$((10 / TICK))   # seconds → ticks: away long enough = a reboot; ceiling; home again this long = ask the cat…
  tries=${TC_E2E_INSTALL_TRIES:-6}; n=0
  while ((flashed == 0 && n < tries)); do
    n=$((n + 1)); watches=0
    # an earlier try (or a run killed mid-flash) may already have a flash under way or landed: read the
    # cat's own state before POSTing again. Already on the candidate = done; pending to the candidate = watch.
    if [[ $n -gt 1 || $already == 1 ]]; then
      if [[ $cat_up == no ]] && ensure_tunnel; then cat_up=yes; fi
      if [[ $cat_up == yes ]]; then
        refresh_state
        if [[ $CUR == "$CAND" ]]; then
          flashed=1; already=1
          say "unit A is now running the candidate ($CAND) — the earlier flash landed"
          break
        elif [[ $PTGT == "$CAND" || $BUSY == installing || $BUSY == settling ]]; then
          already=1
        else
          already=0
        fi
      fi
    fi
    if ((already == 0)); then
      need_tunnel
      cat_up=yes
      # A signed install needs no admin grant on this build — but the cat on the bench may still run an
      # older image that refuses the POST without one (the side switch's token lives 60 s). The bench is
      # root on the cat and touches that token itself; this build simply ignores the file.
      dssh 'touch /var/run/travelcat/admin.token'
      say "POST ota.install through tc-api — the PWA's own path (engine spool → tc-ota) — try $n of $tries"
      ck "queued" "$(dssh "curl -s -X POST 'http://127.0.0.1/cgi-bin/tc-api?op=ota.install'")" '{"ok":true,"queued":true}'
      ( dssh 'logread -f' > "$LOGDIR/install-$TS-$n.log" 2>&1 & ) &          # what the cat says while it works
      ( dssh 'touch /var/run/travelcat/ota.log; tail -f /var/run/travelcat/ota.log' > "$LOGDIR/updater-$TS-$n.log" 2>&1 & ) &   # …and what the updater + sysupgrade write in their own (tmpfs) log
      say "waiting: download over the tunnel → sha256 → usign → sysupgrade -T → flash → reboot"
    else
      say "watching the flash already under way — no new POST (try $n of the $tries)"
      say "waiting: flash → reboot → return"
    fi
    while :; do
      # one clock for the whole try: a real flash + reboot keeps the cat away for minutes, a Wi-Fi link flap only for seconds
      away=0; gap=0; home=no; t=0; back=0
      while ((t < CEIL)); do
        if reachable; then home=yes; ((gap > away)) && away=$gap; gap=0; back=$((back + 1)); ((away >= NEED)) && break; ((back >= BACK)) && break
        else home=no; gap=$((gap + TICK)); back=0; fi
        t=$((t + TICK)); sleep "$TICK"
      done
      ((gap > away)) && away=$gap
      if ((away >= NEED)); then
        if [[ $home == yes ]]; then
          # a long away plus a probe answer is only a reboot if ssh/uptime says the box restarted
          if ensure_tunnel; then
            if rebooted "$up_before"; then
              flashed=1; ok "unit A was away for minutes and is back after a reboot — run: TC_E2E_GO=yes e2e/run-e2e.sh after (log: $(basename "$LOGDIR")/install-$TS-$n.log)"
              break
            fi
            say "unit A was away ~$((away * TICK)) s but ssh/uptime says no reboot (a link flap) — asking the cat what became of it"
          else
            say "unit A answers the probe but ssh is not back yet — still watching"
          fi
        else
          bad "unit A did not come back within 12 min" "still away" "back after the reboot" " — recovery: docs/OTA.md §10, then e2e/teardown.sh"
          break
        fi
      fi
      watches=$((watches + 1))
      if ((watches > 3)); then say "no flash happened in 36 min on this try — read: logs/install-*.log"; break; fi
      say "back too soon for a flash (~$((away * TICK)) s away at most) — asking the cat what became of it"
      ensure_tunnel || { say "!! the cat is not reachable to ask — still watching"; continue; }
      cat_up=yes
      raw=$(dssh "/usr/bin/tc-ota status" 2>&1) || true
      st=$(jq -r '[(.busy // "idle"), (.outcome // "none"), (.problem // "")] | join("|")' <<<"$raw" 2>/dev/null) || st=""
      case $st in
        checking*|downloading*|verifying*|installing*|settling*) say "the cat is still working ($st) — watching on" ;;
        "idle|failed|The update file did not match"*) close_tunnel; say "install refused: image — the file did not arrive whole over this link (a flap mid-download is the usual cause); nothing was flashed — trying again"; break ;;
        "idle|failed|"*) flashed=-1; bad "install refused: ${st#*|failed|}" "installed" "refused" " — read: logs/install-$TS-$n.log"; break ;;
        *) say "nothing has started yet (${st:-no answer from tc-ota: ${raw:-empty}}) — watching on" ;;
      esac
    done
    ((flashed)) && break
  done
  if ((flashed == 0)); then bad "the cat refused the update $tries times" "installed" "refused: image, $tries times" " — nothing was flashed. Use the ethernet cable (the Wi-Fi link flaps), then: TC_E2E_GO=yes e2e/run-e2e.sh install"; fi
  # a failed step leaves the tunnel to its own exit trap, which needs it to put the cat back
  ((flashed == 1)) && { close_tunnel; KEEP_BENCH=1; }
  ;;

after)
  need_tunnel
  af_file=$LOGDIR/after-$TS.txt
  facts | tee "$af_file"
  # compare the cat AFTER the flash with the facts captured immediately BEFORE install
  bi_file=""
  if [[ -s $BEFORE_INSTALL ]]; then bi_file=$(cat "$BEFORE_INSTALL")
  elif [[ -s $BEFORE ]]; then bi_file=$(cat "$BEFORE"); say "!! no pre-install baseline recorded — using the prep baseline: $bi_file"
  else say "!! no baseline on record — run prep and install first"; exit 1; fi
  af() { sed -n "s/^$1=//p" "$af_file"; }
  bi() { sed -n "s/^$1=//p" "$bi_file"; }
  ck "the cat came back on the candidate" "$(af build)" "$CAND"
  ck "…the build changed from the pre-install baseline" "$([[ $(bi build) != "$CAND" ]] && echo changed || echo same)" changed
  ck "…same tree, same name (only the build is newer)" "$(af commit)/$(af version)" "$(bi commit)/$(bi version)"
  # schema is not a setting but the migration stamp (70-travelcat-migrate): a release with a migration is
  # SUPPOSED to move it — checked on its own, forward only, right below
  for k in hostname ssid2 ssid5 enc lan unit dns_profile tier family_name walkthrough_done led_night ota_auto ota_channel ota_hour ota_url uplinks sta_ifaces sta_ssid psk_digest root_digest shadow_set; do
    ck "kept: $k" "$(af "$k")" "$(bi "$k")"
  done
  ck "moved with the candidate, never back: schema (the migration stamp)" "$(awk -v a="$(af schema)" -v b="$(bi schema)" 'BEGIN { print (a + 0 >= b + 0) ? "forward" : "back" }')" forward
  ck "root ssh carries exactly the owner key list the bench tree bakes" \
     "$(cmp -s <(dssh 'cat /etc/dropbear/authorized_keys') "$WT/files/etc/travelcat/owner-ssh.pubkey" && echo same || echo differs)" same
  owner_login
  say "uplink is $(af state) (reported, never judged)"
  ota=""; i=0
  while ((i < 72)); do
    ota=$(dssh "curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state' | jq -r '.ota.outcome // \"null\"'" 2>/dev/null) || ota=""
    [[ $ota == updated ]] && break
    i=$((i + 1)); sleep 5
  done
  ck "post-boot health confirmed the update (tc-api), after ~$((i * 5)) s" "$ota" updated
  ck "nothing is in flight any more" "$(af pending)" null
  ck "no problem, not busy, the applied version is on record" \
     "$(dssh "curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state' | jq -r '[.ota.problem // \"null\", .ota.busy // \"null\", .ota.last_applied_version // \"null\", (.ota.last_applied > 0)] | join(\" \")'")" "null null $CVER true"
  ck "the engine logged the healthy update" "$(dssh "logread | grep -c 'tc-ota.*is healthy'")" 1
  say "update-status as the PWA read it while on the bench channel:"
  dssh "curl -s 'http://127.0.0.1/cgi-bin/tc-api?op=state' | jq -c '.ota'" | tee -a "$LOG"
  restore
  assert_restored
  ;;

teardown)
  tunnel
  restore
  assert_restored
  ;;

owner-login)
  # Read-only, so the cat is left where it is: on the bench if it was (a later step puts it back), otherwise
  # the tunnel this opens is closed at exit.
  [[ -e $ONBENCH ]] && KEEP_BENCH=1
  need_tunnel
  owner_login
  ;;

assert-restored)
  assert_restored
  ;;

status)
  [[ -e $PENDING ]] && say "!! a restore is pending: $PENDING"
  cat_channel
  facts
  dssh '/usr/bin/tc-ota health; /usr/bin/tc-ota status' | tee -a "$LOG"
  exit 0
  ;;

*) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
done_
