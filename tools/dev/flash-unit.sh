#!/usr/bin/env bash
# flash-unit.sh — what `release.sh publish` does on each unit once the channel is pointed. Sourced by
# tools/dev/release.sh; `tools/dev/flash-unit.sh --selftest` runs the whole step against a stand-in unit.
# Nothing runs when sourced.
#
#   flash_unit <A|B> <build-id>          unit B first, then unit A; pc_home_B after unit A
#
# EVERY request to a unit goes through tools/dev/cat.sh — its lease, the active SSID read from the
# beacon, the cat's own name — which fails closed. GETs included: cat.sh's raw form
# (`cat.sh <unit> -- <curl args…> <path>`) carries the TV relay's status, guide and channels, the play
# list and a segment, the Library's listeners, the app over http and https and by its name. This file
# has no helper of its own that talks to a unit. Two things it does by itself touch no unit: it asks
# NetworkManager for a scan, and it asks the cat's DNS one direct question.
#
# What one release day taught (build 202612211747, 2026-12-21); the step that carries each says so:
#  1. A TV bundle that is installed but BEHIND the store is brought current by extras.install: the
#     unit's extras check restores what a firmware update removed and refreshes the offer, and
#     updated neither unit that was behind. The check runs first anyway (it is the unit's own path
#     and costs seconds), then the install. Current is the store's own record: installed, its files
#     there, nothing to update.
#  2. The unit restarts through its API before the install, and afterwards THIS PC must be attached
#     to it again: while the cat was down NetworkManager auto-joined the other unit's saved network,
#     and it did not see the cat come back until a scan was asked for (five minutes, once). So the
#     wait asks for a scan every round; the attach itself stays cat.sh's. And for the whole of unit
#     B's leg the step turns auto-join OFF on unit A's saved networks (it happened again the same
#     day: nine minutes on A while B flashed) and turns it back on when the leg ends, green or red;
#     a profile that was off by hand is not touched. The held ones are listed in
#     build/flash/autoconnect-held-A, so a run that dies leaves the way back, which the next leg takes.
#  3. After the update the unit's own extras pass puts the TV bundle back about five minutes after
#     boot and the channel list refills about seven minutes after boot. The verification waits for
#     both: run before them it reads an empty list and calls a healthy cat red.
#  4. The bundle's status has no `paused` field (tv 0.1.18): the updater's pause request shows as
#     its own sentence in `problem`, and goes with tv.resume.
#  5. A cat with no TLS key serves no https — it reached the channel image by updating itself. That
#     is RED, by unit and by check, never a skip (tools/tls-push.sh gives a cat its key).
#  6. A test team left followed ("zz probe") made one cat's guide take 25 s: the followed teams are
#     read before the install and that one is unfollowed; no other team is touched.
#  7. The cat's own name for itself (travel.cat) is proven by a DIRECT question to 192.168.77.1: a PC
#     with a global resolver (systemd-resolved here) may never ask the link's DNS, so the app asked
#     by name with no address is reported, and the direct answer is the proof.
#
# Every red is one line "RED — unit <A|B>: <check>: …", and the unit's run ends with the list of them.
# Never prints a router name, SSID or key. Nothing here writes to the store or to a branch.
#
# Knobs a selftest turns (TC_FLASH_*): CAT (the cat.sh path — a stand-in answers), NMCLI, DIG, SHOT
# (the screenshot tool), POLL (seconds between polls), the round caps, DRY, IDENTITIES (where the
# units' identities are read) and STATE_DIR (where the held profiles are listed).

TV_EXTRA=${TV_EXTRA:-tv}     # the Live TV bundle's name on the extras channel
LAN=${LAN:-192.168.77.1}
CAT_NAME=${CAT_NAME:-travel.cat}   # the name a cat answers for itself on its own LAN
CAT=${TC_FLASH_CAT:-tools/dev/cat.sh}
NMCLI=${TC_FLASH_NMCLI:-nmcli}
DIG=${TC_FLASH_DIG:-dig}
SHOT=${TC_FLASH_SHOT:-tools/dev/tv-shot.sh}
POLL=${TC_FLASH_POLL:-5}
DRY=${TC_FLASH_DRY:-0}
ROUNDS_AWAY=${TC_FLASH_ROUNDS_AWAY:-24}     # x POLL: the cat must go away after a restart or an install
ROUNDS_BACK=${TC_FLASH_ROUNDS_BACK:-120}    # x POLL: and answer again (about 4 min for a flash)
ROUNDS_IDLE=${TC_FLASH_ROUNDS_IDLE:-24}     # x POLL: an extras pass ends
ROUNDS_TV=${TC_FLASH_ROUNDS_TV:-150}        # x POLL: bundle back and channel list refilled after boot
ROUNDS_INSTALL=${TC_FLASH_ROUNDS_INSTALL:-90}
PROBE_TEAM=${TC_FLASH_PROBE_TEAM:-zz probe} # test residue from the playlist lane
PAUSE_SENTENCE=${TC_FLASH_PAUSE_SENTENCE:-paused while Travel Cat updates}
YOUNG_BOOT=${TC_FLASH_YOUNG_BOOT:-1800}   # s after a boot until which the engine on builds up to 202612212208 refuses a reboot in silence (job_busy reads a missing flag as "written at boot")
IDENTITIES=${TC_FLASH_IDENTITIES:-identities}   # unit-A.json / unit-B.json: the other unit's beacon SSID is read from here, never printed
STATE_DIR=${TC_FLASH_STATE_DIR:-build/flash}    # autoconnect-held-<unit>: the profiles this leg turned off, one uuid per line
FLASH_REDS=0; RED_LIST=""                    # every red check, as "<unit>:<check>"

pass() { local u=$1 c=$2; shift 2; echo "   ok — $c: $*"; }
red() {   # <unit> <check> <what> — one line per red check; returns 1
  local u=$1 c=$2; shift 2
  echo "   RED — unit $u: $c: $*"
  RED_LIST="$RED_LIST $u:$c"; FLASH_REDS=$((FLASH_REDS + 1)); return 1
}
flash_pause() { [ "${POLL:-0}" -gt 0 ] && sleep "$POLL"; return 0; }

# ---- the unit, through cat.sh -----------------------------------------------------------------------------
catrun() { "$CAT" --wait "${CAT_WAIT:-120}" "$@"; }
unit_state() { catrun "$1" state; }
unit_op() {   # <unit> <op> [json body]
  if [ -n "${3:-}" ]; then catrun "$1" "$2" --data "$3" >/dev/null; else catrun "$1" "$2" >/dev/null; fi
}
# cat.sh's raw form fetches http://192.168.77.1<path> (the trailing argument that starts with a slash)
# with cat.sh's own -f -s -S and --max-time 30 in front of whatever is passed here — and it takes EVERY
# argument that starts with a slash as the path, the last one winning. So a body goes to a RELATIVE
# scratch file under build/flash (never /dev/null, never an absolute temp path: either would quietly
# become the path asked of the cat and the body would land on stdout). Another port, or another name,
# is curl's own doing: --connect-to keeps it one transfer to another port; --url adds a second transfer
# (resolved by this PC itself when it is a name), each with its own -o, --fail-early sparing the cat the
# second request when the first failed. curl runs the --url transfer FIRST: its code is the first line.
scratch() { mkdir -p build/flash && mktemp build/flash/.body.XXXXXX; }
unit_code() {   # <unit> <path> [curl args…] -> the HTTP code ("" when nothing answered)
  local f code; f=$(scratch)
  code=$(catrun "$1" -- -o "$f" -w '%{http_code}\n' "${@:3}" "$2" 2>/dev/null | tail -1); rm -f "$f"
  printf '%s\n' "$code"
}
unit_fetch() {   # <unit> <path> [curl args…] -> "<code> <bytes>" of one download through cat.sh
  local f code; f=$(scratch)
  code=$(catrun "$1" -- -o "$f" -w '%{http_code}\n' "${@:3}" "$2" 2>/dev/null | tail -1)
  printf '%s %s\n' "$code" "$(wc -c < "$f" | tr -d ' ')"; rm -f "$f"
}
unit_xcode() {   # <unit> <path> <url> [curl args…] -> the HTTP code of <url>
  local u=$1 p=$2 x=$3 f1 f2 c; shift 3; f1=$(scratch); f2=$(scratch)
  c=$(catrun "$u" -- --fail-early -o "$f1" -w '%{http_code}\n' --url "$x" "$@" -o "$f2" "$p" 2>/dev/null)
  rm -f "$f1" "$f2"; printf '%s\n' "$c" | head -1
}
unit_xfetch() {   # <unit> <path> <url> [curl args…] -> "<code of <url>> <bytes of <url>>"
  local u=$1 p=$2 x=$3 f1 f2 c; shift 3; f1=$(scratch); f2=$(scratch)
  c=$(catrun "$u" -- --fail-early -o "$f1" -w '%{http_code}\n' --url "$x" "$@" -o "$f2" "$p" 2>/dev/null)
  printf '%s %s\n' "$(printf '%s\n' "$c" | head -1)" "$(wc -c < "$f1" | tr -d ' ')"; rm -f "$f1" "$f2"
}
tv_get() { catrun "$1" -- -s --max-time "${3:-90}" "/cgi-bin/tc-api?op=extras%2F$TV_EXTRA%2Fcgi%2Frelay%2F$2" 2>/dev/null; }
nm_scan() { "$NMCLI" dev wifi list --rescan yes >/dev/null 2>&1 || :; }   # NetworkManager does not see a cat that just came back on its own

# ---- what the unit says ------------------------------------------------------------------------------------
tv_installed() {   # <unit> <state> -> "true" when the TV bundle's record is on the cat
  jq -r --arg n "$TV_EXTRA" '[.extras_channel.installed[]? | select(.name == $n)] | length > 0' <<<"$2" 2>/dev/null
}
tv_bundle() {   # <unit> -> prints "current (<version>)" or the reason; 0 when the store's record says current
  local s offer
  s=$(unit_state "$1") || { echo "no state"; return 1; }
  offer=$(jq -c --arg n "$TV_EXTRA" '.extras_channel.available[]? | select(.name == $n)' <<<"$s")
  [ -n "$offer" ] && [ "$offer" != null ] || { echo "no $TV_EXTRA offer on the channel"; return 1; }
  if jq -e '.installed == true and .missing == false and .update == false' <<<"$offer" >/dev/null; then echo "current ($(jq -r .version <<<"$offer"))"; return 0; fi
  echo "on the cat $(jq -r --arg n "$TV_EXTRA" '[.extras_channel.installed[]? | select(.name == $n) | .version][0] // "none"' <<<"$s"), store $(jq -r .version <<<"$offer") (installed=$(jq -r .installed <<<"$offer") missing=$(jq -r .missing <<<"$offer") update=$(jq -r .update <<<"$offer"))"
  return 1
}
extras_idle() {   # <unit>: wait for the unit's extras pass to end
  local s
  for _ in $(seq 1 "$ROUNDS_IDLE"); do
    s=$(unit_state "$1" 2>/dev/null) && [ -z "$(jq -r '.extras_channel.busy // ""' <<<"$s" 2>/dev/null)" ] && return 0
    flash_pause
  done
  return 1
}
tv_ensure() {   # <unit>: the TV bundle is the store's current — the unit's check first, then the store's install
  local u=$1 why
  if why=$(tv_bundle "$u"); then pass "$u" "tv-bundle" "$why"; return 0; fi
  echo "   unit $u: TV bundle not current ($why) — the unit's own extras check"
  unit_op "$u" extras.check && extras_idle "$u" || { red "$u" "tv-bundle" "extras.check did not finish"; return 1; }
  if why=$(tv_bundle "$u"); then pass "$u" "tv-bundle" "$why after the check"; return 0; fi
  echo "   unit $u: still not current ($why) — extras.install from the store"   # installed but behind: the check does not upgrade
  unit_op "$u" extras.install "{\"name\":\"$TV_EXTRA\",\"confirm\":true}" && extras_idle "$u" || { red "$u" "tv-bundle" "extras.install did not finish"; return 1; }
  why=$(tv_bundle "$u") || { red "$u" "tv-bundle" "still not the store's current ($why)"; return 1; }
  pass "$u" "tv-bundle" "$why after the install"
}
tv_teams() {   # <unit> <status json>: the followed teams; the test team is unfollowed, no other is touched
  local t out=""
  while IFS= read -r t; do   # a team name may hold spaces: one per line, never word-split
    [ -n "$t" ] || continue
    if [ "${t,,}" = "${PROBE_TEAM,,}" ]; then
      unit_op "$1" tv.team.set "$(jq -cn --arg t "$t" '{team: $t, follow: false}')"
      out="$out (unfollowed the test team \"$t\")"
    else out="$out $t"
    fi
  done < <(jq -r '(.teams // [])[]' <<<"$2" 2>/dev/null)
  pass "$1" "teams" "followed:${out:- none}"
}
tv_counts() {   # <unit> -> "channels guide-rows"
  local st gd
  st=$(tv_get "$1" status 2>/dev/null) || { echo "0 0"; return; }
  gd=$(tv_get "$1" guide 150 2>/dev/null) || gd=""
  echo "$(jq -r '.channels // 0' <<<"$st" 2>/dev/null || echo 0) $(jq -r '.rows | length' <<<"${gd:-null}" 2>/dev/null || echo 0)"
}
tv_wait_refill() {   # <unit>: after a boot, the bundle back (the extras pass) and the channel list refilled
  local s c r t0=$SECONDS
  for _ in $(seq 1 "$ROUNDS_TV"); do
    s=$(unit_state "$1" 2>/dev/null) || { flash_pause; continue; }
    read -r c r <<<"$(tv_counts "$1")"
    if [ "${c:-0}" -gt 0 ] && [ "${r:-0}" -gt 0 ] && [ -z "$(jq -r '.extras_channel.busy // ""' <<<"$s")" ]; then
      echo "   unit $1: TV bundle back and the channel list refilled — $c channels, $r guide rows, $((SECONDS - t0))s after this wait began (uptime $(jq -r '.uptime // "?"' <<<"$s")s)"
      return 0
    fi
    flash_pause
  done
  red "$1" "tv-refill" "the TV bundle or its channel list did not come back within $((ROUNDS_TV * POLL))s"
}
wait_away() {   # <unit>: after a restart op or an install the cat must actually go away
  
  for _ in $(seq 1 "$ROUNDS_AWAY"); do unit_state "$1" >/dev/null 2>&1 || return 0; flash_pause; done
  return 1
}
wait_back() {   # <unit>: the cat answers again AND this PC is on it (cat.sh attaches; a scan is asked each round)
  local s
  for _ in $(seq 1 "$ROUNDS_BACK"); do
    nm_scan
    if s=$(unit_state "$1" 2>/dev/null) && [ -n "$(jq -r '.cat // empty' <<<"$s" 2>/dev/null)" ]; then printf '%s' "$s"; return 0; fi
    flash_pause
  done
  return 1
}
dns_ready() {   # <unit>: the cat's own resolver answers a name on the internet. For a minute or two after a boot it
  local a       # does not: dnsmasq restarts as the DNS-over-HTTPS proxy and the blocklist come up, and an
  a=$("$DIG" +short +time=3 +tries=1 "@$LAN" release-assets.githubusercontent.com A 2>/dev/null | head -1)   # update asked then ends "unreachable"
  [ -n "$a" ]
}
wait_up() {   # <unit> <library-was-active 0|1> [<wanted-outcome>]: settled after a boot — updater status written, the Library back, no extras pass running, the cat's resolver answering; the outcome is wanted only when given (release.sh runs this file under set -u: a bare $3 there ended a release's flash after unit B's restart)
  local s
  for _ in $(seq 1 "$ROUNDS_BACK"); do
    if s=$(unit_state "$1" 2>/dev/null) && [ "$(jq -r '.ota | type' <<<"$s" 2>/dev/null)" = object ] \
       && [ "$(jq -r '.ota.outcome // ""' <<<"$s")" != "" ] \
       && [ -z "$(jq -r '.extras_channel.busy // ""' <<<"$s")" ] \
       && { [ "$2" != 1 ] || [ "$(jq -r '.storage.library.mounted // false' <<<"$s")" = true ]; } \
       && { [ -z "${3:-}" ] || [ "$(jq -r '.ota.outcome // ""' <<<"$s")" = "${3:-}" ] || [ "$(jq -r '.ota.outcome // ""' <<<"$s")" = failed ] || [ "$(jq -r '.ota.outcome // ""' <<<"$s")" = rolled-back ]; } \
       && dns_ready "$1"; then
      printf '%s' "$s"; return 0
    fi
    flash_pause
  done
  return 1
}
restart_unit() {   # <unit> <library-was-active>: through its own API, seen going down, back, attached and settled
  local t0=$SECONDS up
  if up=$(unit_state "$1" 2>/dev/null | jq -r '.uptime // 0' 2>/dev/null) && [ -n "$up" ] && [ "$up" -lt "$YOUNG_BOOT" ]; then
    echo "   unit $1: up for ${up}s — this build's engine refuses a reboot until ${YOUNG_BOOT}s after a boot; waiting"
    for _ in $(seq 1 $((YOUNG_BOOT / 5 + 2))); do
      flash_pause
      up=$(unit_state "$1" 2>/dev/null | jq -r '.uptime // 0' 2>/dev/null) || continue
      [ -n "$up" ] && [ "$up" -ge "$YOUNG_BOOT" ] && break
    done
  fi
  unit_op "$1" reboot || { red "$1" "restart" "the restart op was refused"; return 1; }
  wait_away "$1" || { red "$1" "restart" "the unit did not restart (its API never went away)"; return 1; }
  wait_back "$1" >/dev/null || { red "$1" "restart" "the unit did not come back, or this PC could not attach to it again"; return 1; }
  wait_up "$1" "$2" >/dev/null || { red "$1" "restart" "the unit came back but did not settle (updater status not written, the Library not back, no extras pass ended, or its resolver not answering)"; return 1; }
  echo "   unit $1: restart — $((SECONDS - t0))s from the op to back, attached, settled and with its resolver answering"
}
PROBLEM=""
install_once() {   # <unit>: ota.install by API; 0 = the cat went away to flash, 1 = refused (PROBLEM says why),
  local s b started=0 last="" s0 c0="" o0=""   # 2 = this attempt's check could not reach the channel (nothing was flashed)
  PROBLEM=""
  s0=$(unit_state "$1" 2>/dev/null) && { c0=$(jq -r '.ota.last_check // ""' <<<"$s0"); o0=$(jq -r '.ota.outcome // ""' <<<"$s0"); }
  unit_op "$1" ota.install || { PROBLEM="the install op was refused"; return 1; }
  for _ in $(seq 1 "$ROUNDS_INSTALL"); do
    if s=$(unit_state "$1" 2>/dev/null); then
      b=$(jq -r '.ota.busy // ""' <<<"$s")
      [ -n "$b" ] && started=1
      [ "$b" = "$last" ] || echo "   unit $1: ... $b"
      last=$b
      if [ -z "$b" ] && [ "$started" = 1 ] && [ "$(jq -r '.ota.outcome // ""' <<<"$s")" = failed ]; then
        PROBLEM=$(jq -r '.ota.problem // "refused"' <<<"$s"); return 1
      fi
      # "unreachable" is this attempt's only when the check that wrote it is new: last night's check leaves
      # the same outcome on the cat until the next one ends
      if [ -z "$b" ] && [ "$(jq -r '.ota.outcome // ""' <<<"$s")" = unreachable ] \
         && { [ "$o0" != unreachable ] || [ "$(jq -r '.ota.last_check // ""' <<<"$s")" != "$c0" ]; }; then
        PROBLEM=$(jq -r '.ota.problem // "the channel is unreachable"' <<<"$s"); return 2
      fi
      flash_pause
    else
      [ "$started" = 1 ] && return 0   # the cat went away mid-install: it is flashing
      flash_pause
    fi
  done
  PROBLEM="the install did not start"; return 1
}

install_ask() {   # <unit>: ota.install, asked again while this attempt's check ends "unreachable" — right after a boot the
  local u=$1 n=0 rc   # cat's resolver restarts for a minute or two and the updater's fetch resolves nothing. 0 = flashing; 1 = refused (PROBLEM says why)
  while :; do
    install_once "$u"; rc=$?
    [ $rc != 2 ] && return $rc
    n=$((n + 1))
    [ $n -lt 3 ] || { PROBLEM="the update check could not reach the channel three times: $PROBLEM"; return 1; }
    echo "   unit $u: this attempt's check could not reach the channel ($PROBLEM) — nothing was flashed; asking again once the cat's resolver answers"
    for _ in $(seq 1 "$ROUNDS_IDLE"); do dns_ready "$u" && break; flash_pause; done
  done
}

# ---- the verification list ---------------------------------------------------------------------------------
first_entry() { grep -v -E '^(#|$)' <<<"$1" | head -1; }   # the first line of a play list that names something
unit_xbody() {   # <unit> <path> <url> [curl args…] -> the body of <url> ("" when it did not answer 200)
  local u=$1 p=$2 x=$3 f1 f2 c; shift 3; f1=$(scratch); f2=$(scratch)
  c=$(catrun "$u" -- --fail-early -o "$f1" -w '%{http_code}\n' --url "$x" "$@" -o "$f2" "$p" 2>/dev/null)
  if [ "$(printf '%s\n' "$c" | head -1)" = 200 ]; then cat "$f1"; fi; rm -f "$f1" "$f2"
}
body_of() {   # <unit> <address> -> the body of a play list or a segment's address: a path on the cat, or an absolute http URL
  local a=$2
  case $a in
    http://"$LAN"/*) unit_xbody "$1" / "$a" ;;
    /*) catrun "$1" -- -s --max-time 40 "$a" 2>/dev/null ;;
  esac
}
unit_anyfetch() {   # <unit> <address> [curl args…] -> "<code> <bytes>": a path on the cat, or an absolute http URL
  local u=$1 a=$2
  case $a in
    http://"$LAN"/*) shift 2; unit_xfetch "$u" / "$a" "$@" ;;
    /*) shift 2; unit_fetch "$u" "$a" "$@" ;;
  esac
}
tv_segment() {   # <unit> <guide json> [label]: a real Live TV segment through the relay — the play list is a
  # master list (its first entry names a variant list, an absolute URL), the variant names the segments
  local u=$1 gd=$2 label=${3:-} st url tok id cur var line out code bytes
  id=$(jq -r '.rows[0].id // empty' <<<"$gd")
  [ -n "$id" ] || { red "$u" "segment${label:+ ($label)}" "the guide gave no channel to play"; return 1; }
  unit_op "$u" "$TV_EXTRA.play" "$(jq -cn --arg id "$id" '{id: $id}')"
  url=""; tok=""
  for _ in $(seq 1 12); do
    st=$(tv_get "$u" status) || { flash_pause; continue; }
    url=$(jq -r '.play.url // empty' <<<"$st"); tok=$(jq -r '.play.token // empty' <<<"$st")
    case $url in /*) [ "$(jq -r '.play.status // ""' <<<"$st")" = ready ] && break ;; esac   # the page's own url: a path on this cat
    url=""; flash_pause
  done
  if [ -z "$url" ]; then red "$u" "segment${label:+ ($label)}" "no relay session started ($(jq -c '.play.error // .play' <<<"${st:-{}}" 2>/dev/null | cut -c1-120))"; return 1; fi
  stop_play() { unit_op "$u" "$TV_EXTRA.play.stop" "$(jq -cn --arg t "$tok" '{token: $t}')" 2>/dev/null || :; }
  cur=$(body_of "$u" "$url") || { red "$u" "segment${label:+ ($label)}" "the play list did not answer"; stop_play; return 1; }
  line=$(first_entry "$cur")
  [ -n "$line" ] || { red "$u" "segment${label:+ ($label)}" "the play list names nothing"; stop_play; return 1; }
  case $line in /*) cur=$line ;; http://*) cur=$line ;; *) cur="${url%/*}/$line" ;; esac   # absolute, on the cat, or beside the list
  if [[ $cur == *.m3u8 ]]; then   # a master list: its first entry is a variant list of its own
    var=$(body_of "$u" "$cur") || { red "$u" "segment${label:+ ($label)}" "the variant list did not answer"; stop_play; return 1; }
    line=$(first_entry "$var")
    [ -n "$line" ] || { red "$u" "segment${label:+ ($label)}" "the variant list names no segment"; stop_play; return 1; }
    case $line in /*) cur=$line ;; http://*) cur=$line ;; *) cur="${cur%/*}/$line" ;; esac
  fi
  out=$(unit_anyfetch "$u" "$cur" --max-time 40)
  read -r code bytes <<<"$out"
  stop_play
  if [ "$code" = 200 ] && [ "${bytes:-0}" -gt 0 ]; then
    pass "$u" "segment${label:+ ($label)}" "HTTP 200, $bytes B through the relay"; return 0
  fi
  red "$u" "segment${label:+ ($label)}" "HTTP ${code:-none}, ${bytes:-0} B"
}
mem() { jq -r 'if (.memory | type) == "object" and (.memory | has("avail_kib")) then (.memory.avail_kib | tostring) else "not reported" end' <<<"$1" 2>/dev/null; }
tv_pause_request() {   # <unit>: the updater's two verbs by op, with the free memory before, during and after
  local st0 st1 st2
  st0=$(tv_get "$1" status 2>/dev/null) || { red "$1" "pause" "the TV status did not answer before the pause"; return 1; }
  unit_op "$1" "$TV_EXTRA.quiesce" || { red "$1" "pause" "tv.quiesce was refused"; return 1; }
  flash_pause; flash_pause
  st1=$(tv_get "$1" status 2>/dev/null) || { red "$1" "pause" "the TV status did not answer during the pause"; return 1; }
  if jq -e --arg s "$PAUSE_SENTENCE" '(.problem // "") | test($s; "i")' <<<"$st1" >/dev/null; then   # 0.1.18 has no `paused` field: the sentence is the answer
    pass "$1" "pause" "tv.quiesce answered — \"$(jq -r .problem <<<"$st1")\" (relay running: $(jq -r '.relay.running' <<<"$st1")); memory.avail_kib $(mem "$st0") before, $(mem "$st1") during"
  else
    red "$1" "pause" "tv.quiesce left no pause sentence (problem=$(jq -c '.problem' <<<"$st1"), relay running: $(jq -r '.relay.running' <<<"$st1"))"
  fi
  unit_op "$1" "$TV_EXTRA.resume" || red "$1" "resume" "tv.resume was refused"
  flash_pause
  st2=$(tv_get "$1" status 2>/dev/null) || { red "$1" "resume" "the TV status did not answer after the resume"; return 1; }
  if [ -z "$(jq -r '.problem // ""' <<<"$st2")" ]; then pass "$1" "resume" "the pause sentence is gone; memory.avail_kib $(mem "$st2") after"
  else red "$1" "resume" "the pause sentence is still there after tv.resume ($(jq -r .problem <<<"$st2"))"; fi
}
dns_checks() {   # <unit>: the cat's own name for itself, three ways (the direct question is the proof)
  local u=$1 ip
  ip=$("$DIG" +short +time=3 +tries=1 "$CAT_NAME" @"$LAN" 2>/dev/null | head -1)
  [ "$ip" = "$LAN" ] && pass "$u" "dns-direct" "$CAT_NAME answered $ip, asked of $LAN itself" \
    || red "$u" "dns-direct" "$CAT_NAME answered '${ip:-nothing}' asked of $LAN (wanted $LAN)"
  ip=$("$NMCLI" -g IP4.DNS device show wlan0 2>/dev/null | head -1)
  [ "$ip" = "$LAN" ] && pass "$u" "dns-dhcp" "the link's DNS server, as the unit's DHCP hands it out, is $ip" \
    || red "$u" "dns-dhcp" "the link's DNS server is '${ip:-none}', wanted $LAN"
  # by name with no address given, through cat.sh (curl resolves it with THIS PC's resolver): reported, not judged —
  # a PC with a global resolver may never ask the link's DNS; the direct question above is the proof
  local code; code=$(unit_xcode "$u" /travelcat/ "http://$CAT_NAME/travelcat/")
  if [ "$code" = 200 ]; then pass "$u" "dns-app-by-name" "http://$CAT_NAME/travelcat/ answered HTTP 200 with no address given"
  else echo "   note — unit $u: this PC's own resolver got no answer for $CAT_NAME (HTTP ${code:-nothing} by name); the direct question is the proof"; fi
}
verify_unit() {   # <unit> <build-id> <tv-wanted 0|1> <before-channels>
  local u=$1 want=$2 tvw=$3 before=$4 s st gd n r code t0=$SECONDS
  s=$(unit_state "$u") || { red "$u" "gate" "the unit does not answer through cat.sh"; return 1; }
  echo "   unit $u: gate — cat.sh asserted the active SSID and the cat's own name (never printed)"
  [ "$(jq -r '.ota.current.build_id // 0' <<<"$s")" = "$want" ] \
    && pass "$u" "build" "$want @ $(jq -r '.ota.current.commit // "?"' <<<"$s")" \
    || red "$u" "build" "runs $(jq -r '.ota.current.build_id // 0' <<<"$s") @ $(jq -r '.ota.current.commit // "?"' <<<"$s"), wanted $want"
  case "$(jq -r '.ota.outcome // "none yet"' <<<"$s")" in
    updated) pass "$u" "updater" "healthy — outcome updated, problem $(jq -c '.ota.problem' <<<"$s"), nothing in flight" ;;
    *) red "$u" "updater" "outcome $(jq -r '.ota.outcome // "none yet"' <<<"$s"), problem $(jq -c '.ota.problem' <<<"$s")" ;;
  esac
  # the Library and its stick
  if [ "$(jq -r '.storage.library.mode // "none"' <<<"$s")" = active ]; then
    if jq -e '.storage.library.mounted == true' <<<"$s" >/dev/null; then pass "$u" "library" "active, stick mounted ($(jq -r '.storage.library.device' <<<"$s"), $(jq -r '.storage.library.size' <<<"$s") B)"
    else red "$u" "library" "the Library's stick is not mounted"; fi
    # a probe connects and waits (curl's own timeout, 28): the path's transfer never runs (--fail-early)
    local f1 f2; f1=$(scratch); f2=$(scratch)
    "$CAT" --wait 120 "$u" -- --fail-early -s -o "$f1" --max-time 6 --url "telnet://$LAN:445" -o "$f2" /travelcat/ >/dev/null 2>&1; code=$?; rm -f "$f1" "$f2"
    case $code in 28|52|56) pass "$u" "smb" "something accepts on :445" ;; *) red "$u" "smb" "nothing accepts on :445 (curl rc $code)" ;; esac
    code=$(unit_code "$u" /rootDesc.xml --connect-to "$LAN:80:$LAN:8200")
    [ "$code" = 200 ] && pass "$u" "dlna" "HTTP 200 on :8200/rootDesc.xml" || red "$u" "dlna" "HTTP ${code:-nothing} on :8200"
    # the DAV endpoint itself: a PROPFIND with Depth 1 answers 207 (the bare GET answers 403 by design)
    code=$(unit_code "$u" /dav/ --connect-to "$LAN:80:$LAN:8081" -X PROPFIND -H 'Depth: 1')
    [ "$code" = 207 ] && pass "$u" "webdav" "PROPFIND Depth 1 on :8081/dav/ answered HTTP 207" || red "$u" "webdav" "PROPFIND Depth 1 on :8081/dav/ answered HTTP ${code:-nothing} (wanted 207)"
  else
    pass "$u" "library" "not configured on this unit — SMB, DLNA and WebDAV not checked"
  fi
  # the app
  code=$(unit_code "$u" /travelcat/)
  [ "$code" = 200 ] && pass "$u" "app-http" "HTTP 200 on http (the first-run flow's address)" || red "$u" "app-http" "HTTP ${code:-nothing} on http"
  code=$(unit_xcode "$u" /travelcat/ "https://$TLS_DOMAIN/travelcat/" --resolve "$TLS_DOMAIN:443:$LAN")
  [ "$code" = 200 ] && pass "$u" "app-https" "HTTP 200 over https on the trusted origin, the certificate verified by the system CA" \
    || red "$u" "app-https" "HTTP ${code:-nothing} over https — no TLS key on this cat serves it (tools/tls-push.sh gives it the pair)"
  dns_checks "$u"
  # Live TV
  if [ "$tvw" != true ]; then pass "$u" "tv" "Live TV was not on this unit before the release — not checked"; return $FLASH_REDS; fi
  tv_ensure "$u" || true
  st=$(tv_get "$u" status 2>/dev/null) || { red "$u" "tv-status" "the TV status did not answer"; return $FLASH_REDS; }
  gd=$(tv_get "$u" guide 150 2>/dev/null) || gd='{"rows":[]}'
  n=$(jq -r '.channels // 0' <<<"$st"); r=$(jq -r '.rows | length' <<<"$gd" 2>/dev/null || echo 0)
  if [ "${n:-0}" -gt 0 ] && [ "${r:-0}" -gt 0 ]; then
    pass "$u" "tv-channels" "$n channels, $r guide rows, both rebuilt by themselves (epg channels $(jq -r '.epg.channels // 0' <<<"$st"); providers $(jq -r '[.providers[]? | .id + ":" + (.health // "?")] | join(",")' <<<"$st"))"
  else red "$u" "tv-channels" "the list is empty ($n channels, $r guide rows)"; fi
  if [ -n "$before" ] && [ "$before" != 0 ] && [ "$n" != "$before" ]; then red "$u" "tv-channels" "$n channels after the update, $before before"; fi
  tv_teams "$u" "$st"
  tv_segment "$u" "$gd"
  tv_pause_request "$u"
  tv_segment "$u" "$gd" "Live TV is back after the resume"
  # the page itself: rows counted in the DOM, one screenshot for whoever runs the release to read
  mkdir -p build/flash
  local shot out
  shot="build/flash/$u-channels-$(date +%Y%m%d-%H%M%S).png"
  if out=$("$SHOT" "$u" "$shot" 2>&1); then echo "   unit $u: Channels tab — $out (read it: rows must be visible)"
  else red "$u" "channels-tab" "the page drew no channel row ($(printf '%s' "$out" | tail -1))"; fi
  echo "   unit $u: verification took $((SECONDS - t0))s"
  return $FLASH_REDS
}

# ---- one unit ----------------------------------------------------------------------------------------------
flash_plan() {   # <unit>: what flash_unit does, printed by a dry run
  cat <<PLAN
   unit $1
     gate: cat.sh (lease, the active SSID read from the beacon, the cat's own name; fails closed); before-state
     TV bundle = the store's current: extras.check first; extras.install when it is installed but behind
     followed teams read; the test team "$PROBE_TEAM" unfollowed if it is there
     restart by API -> away -> back, AND this PC attached again (a NetworkManager scan each round) -> settled
       (unit B's leg: auto-join of unit A's saved networks off from here until the leg ends, green or red)
     ota.install by API -> checking, downloading, verifying, installing -> away -> back -> settled
       (refused for memory: ONE more restart and ONE more install; refused again: red)
     wait for the TV bundle back and the channel list refilled (about 7 min after boot)
     verify: build · identity and own Wi-Fi · updater healthy · Library and stick (SMB, DLNA, WebDAV) ·
       app on http and on https (system CA) · TV version · channels and guide rows · a Live TV segment ·
       the pause request (the pause sentence; memory.avail_kib before, during, after) · Live TV back ·
       name resolution (a direct question to the cat for $CAT_NAME, the DHCP DNS server, the app by name) ·
       the Channels tab (tools/dev/tv-shot.sh: rows counted, one screenshot to read)
PLAN
}
nm_hold() {   # <other unit>: for unit B's leg, NetworkManager's auto-join of the OTHER unit's saved networks is turned
  local other=$1 f="$STATE_DIR/autoconnect-held-$1" ssid u ac n=0   # off. Touches no unit: a PC's own connection profiles
  nm_release "$other"   # a leg that died may have left its hold on: back as they were before taking this one
  ssid=$(jq -r '.ssid // empty' "$IDENTITIES/unit-$other.json" 2>/dev/null) || ssid=""
  [ -n "$ssid" ] || return 0
  mkdir -p "$STATE_DIR"
  while read -r u; do
    [ -n "$u" ] || continue
    [ "$("$NMCLI" -g 802-11-wireless.ssid connection show "$u" 2>/dev/null)" = "$ssid" ] || continue
    ac=$("$NMCLI" -g connection.autoconnect connection show "$u" 2>/dev/null)
    [ "$ac" = yes ] || continue   # one that is off by hand is not ours to turn back on
    "$NMCLI" connection modify "$u" connection.autoconnect no >/dev/null 2>&1 && { printf '%s\n' "$u" >> "$f"; n=$((n + 1)); }
  done < <("$NMCLI" -g UUID connection show 2>/dev/null)
  [ "$n" -gt 0 ] && echo "   unit B's leg: NetworkManager's auto-join of unit $other's saved network(s) is off until the leg ends ($n profile(s)); the attach itself stays cat.sh's"
  return 0
}
nm_release() {   # <other unit>: the held profiles back as they were
  local other=$1 f="$STATE_DIR/autoconnect-held-$1" u n=0
  if [ -s "$f" ]; then
    while read -r u; do [ -n "$u" ] && "$NMCLI" connection modify "$u" connection.autoconnect yes >/dev/null 2>&1 && n=$((n + 1)); done < "$f"
    echo "   unit B's leg ended: auto-join of unit $other's saved network(s) is back on ($n profile(s))"
  fi
  rm -f "$f"; return 0
}
flash_unit() {   # <unit> <build-id>: one unit's leg; unit B's leg holds unit A's networks off auto-join, green or red
  local rc=0
  if [ "$1" = B ] && [ "$DRY" != 1 ]; then nm_hold A; fi
  flash_unit_leg "$@" || rc=$?
  if [ "$1" = B ] && [ "$DRY" != 1 ]; then nm_release A; fi
  return $rc
}
flash_unit_leg() {   # <unit> <build-id>
  local u=$1 want=$2 s tvw lib before="" st t0=$SECONDS
  FLASH_REDS=0; RED_LIST=""
  echo "== flashing unit $u"
  if [ "$DRY" = 1 ]; then echo "   DRY RUN — nothing is asked of the unit"; flash_plan "$u"; return 0; fi
  nm_scan   # the hop: NetworkManager does not find a cat it is not scanning for (one hop cost five minutes, once)
  s=$(unit_state "$u") || { red "$u" "gate" "the unit does not answer through cat.sh"; return 1; }
  tvw=$(tv_installed "$u" "$s"); lib=0; [ "$(jq -r '.storage.library.mode // "none"' <<<"$s")" = active ] && lib=1
  echo "   unit $u: before — build $(jq -r '.ota.current.build_id // "?"' <<<"$s") @ $(jq -r '.ota.current.commit // "?"' <<<"$s") · Library $(jq -r '.storage.library.mode // "none"' <<<"$s") · $([ "$tvw" = true ] && { tv_bundle "$u" || true; } || echo "no Live TV")"
  if [ "$tvw" = true ]; then
    tv_ensure "$u" || { echo "   unit $u: RED — $RED_LIST"; return 1; }
    st=$(tv_get "$u" status 2>/dev/null) && before=$(jq -r '.channels // 0' <<<"$st") \
      && echo "   unit $u: before — $(tv_counts "$u" | awk '{print $1 " channels, " $2 " guide rows"}'), memory.avail_kib $(mem "$st"), teams [$(jq -r '(.teams // []) | join(", ")' <<<"$st")]"
    tv_teams "$u" "${st:-{\}}"
  fi
  restart_unit "$u" "$lib" || { echo "   unit $u: RED —$RED_LIST"; return 1; }
  if ! install_ask "$u"; then
    case $PROBLEM in
      "Not enough free memory"*)
        echo "   unit $u: refused for memory — one more restart, one retry"
        restart_unit "$u" "$lib" || { echo "   unit $u: RED —$RED_LIST"; return 1; }
        install_ask "$u" || { red "$u" "install" "refused again: $PROBLEM"; echo "   unit $u: RED —$RED_LIST"; return 1; } ;;
      *) red "$u" "install" "$PROBLEM"; echo "   unit $u: RED —$RED_LIST"; return 1 ;;
    esac
  fi
  wait_back "$u" >/dev/null || { red "$u" "install" "the unit did not come back after the flash, or this PC could not attach to it again"; echo "   unit $u: RED —$RED_LIST"; return 1; }
  wait_up "$u" "$lib" updated >/dev/null || { red "$u" "install" "the unit came back but did not settle (updater outcome not written, the Library not back, or its resolver not answering)"; echo "   unit $u: RED —$RED_LIST"; return 1; }
  echo "   unit $u: install — $((SECONDS - t0))s from the restart to back, settled and with its resolver answering"
  if [ "$tvw" = true ]; then tv_wait_refill "$u" || true; fi
  verify_unit "$u" "$want" "$tvw" "$before" || true
  [ ! -s "build/dev-drift-unit-$u.json" ] || echo "   unit $u: drift cleared (had $(jq -r '.files | length' "build/dev-drift-unit-$u.json") pushed files)"
  rm -f "build/dev-drift-unit-$u.json"
  if [ "$FLASH_REDS" -gt 0 ]; then echo "   unit $u: RED — $FLASH_REDS check(s):$RED_LIST"; return 1; fi
  echo "   unit $u: green — $((SECONDS - t0))s for the unit"
}
pc_home_B() {   # after unit A: this PC's Wi-Fi is back on unit B, asserted
  local s
  nm_scan
  if s=$(unit_state B) && [ -n "$(jq -r '.cat // empty' <<<"$s" 2>/dev/null)" ]; then
    echo "== this PC's Wi-Fi is back on unit B (asserted by cat.sh: the active SSID and the cat's own name); build $(jq -r '.ota.current.build_id // "?"' <<<"$s")"
  else
    echo "== RED — unit B: this PC's Wi-Fi is not on unit B after unit A (cat.sh could not attach and assert it)"; return 1
  fi
}
flash_both() {   # <build-id>: the release's flash leg — unit B, then unit A ONLY once B is green, then this PC back on unit B
  local rc=0
  if ! flash_unit B "$1"; then
    # release.sh used to go on to unit A whatever unit B had done (a red B was only counted at the end):
    # the second cat was flashed after a first one had just failed on the same image
    echo "   unit A is not flashed: unit B is red — a red unit stops the leg, and nothing else changes"
    pc_home_B || true
    return 1
  fi
  flash_unit A "$1" || rc=1
  pc_home_B || rc=1
  return $rc
}

# ---- the selftest ------------------------------------------------------------------------------------------
flash_leg_selftest() {   # cases 20–21, called from flash_unit_selftest: its stand-in, its call log and its fail count are the caller's
  local out rc
  # 20. the release's leg: a red unit B means unit A is not flashed, and this PC's Wi-Fi is still back on unit B
  reset; touch "$B/wrong-after-reboot"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_both 202612211747' 2>&1); rc=$?
  [ $rc != 0 ] && grep -q 'RED — unit B: restart' <<<"$out" && grep -q 'unit A is not flashed: unit B is red' <<<"$out" \
    && [ "$(count '^A[[:blank:]]')" = 0 ] && [ "$(tail -1 "$T/stub/calls" | cut -f1,2 | tr '\t' ' ')" = "B op state" ] && [ ! -e "$T/stub/leak" ] \
    && [ "$(awk '$1 == "uuid-A1" {print $3}' "$T/stub/nmprofs")" = yes ]
  check $? "the release's leg: a red unit B means unit A is not flashed, and this PC's Wi-Fi is still back on unit B"

  # 21. …and a green unit B is followed by unit A
  reset; out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_both 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && ! grep -q 'RED —' <<<"$out" && [ "$(count '^B[[:blank:]]op ota\.install')" = 1 ] && [ "$(count '^A[[:blank:]]op ota\.install')" = 1 ] \
    && order '^B[[:blank:]]op ota\.install' '^A[[:blank:]]op ota\.install' \
    && [ "$(tail -1 "$T/stub/calls" | cut -f1,2 | tr '\t' ' ')" = "B op state" ] && [ ! -e "$T/stub/leak" ]
  check $? "the release's leg: a green unit B is followed by unit A, then this PC's Wi-Fi is back on unit B"
}
flash_unit_selftest() {   # the whole step against a stand-in unit: no router, no NetworkManager, no browser
  local T fail=0 fn_missing body f n_fn
  # 0. every function the step's own body names at column 0 is defined now that the file is sourced (the body ends
  #    at the selftest section: below it, column-0 definitions belong to the stand-in's embedded scripts). One
  #    unbalanced quote in ONE definition once swallowed the three definitions after it, bash -n stayed green, and
  #    the helpers were "command not found" at run time (2026-12-22). Named by the file, asked of the shell.
  body=$(sed -n '1,/^# ---- the selftest/p' "${BASH_SOURCE[0]}"); fn_missing=""
  for f in $(grep -o -E '^[a-z_][a-z0-9_]*\(\) \{' <<<"$body" | sed 's/() {//' | sort -u); do
    declare -F "$f" >/dev/null || fn_missing="$fn_missing$f "
  done
  n_fn=$(grep -c -E '^[a-z_][a-z0-9_]*\(\) \{' <<<"$body")
  if [ -z "$fn_missing" ]; then echo "flash-unit --selftest: PASS every function the step's body names is defined ($n_fn)"
  else echo "flash-unit --selftest: RED — named by the file, not defined in the shell: $fn_missing" >&2; fail=1; fi
  T=$(mktemp -d); trap '[ "${TC_FLASH_KEEP:-0}" = 1 ] || rm -rf "$T"' EXIT
  mkdir -p "$T/bin"
  # the stand-in for cat.sh: answers from files under $STUB/<unit>/, records every call in $STUB/calls. A
  # mutating op that arrives without a state call that just passed for that unit is a LEAK: the gate was skipped.
  cat > "$T/bin/cat.sh" <<'STUB'
#!/usr/bin/env bash
S=$STUB; unit=""; op=""; body=""; raw=0; args=()
while [ $# -gt 0 ]; do
  case $1 in
    --wait) shift 2 ;;
    --data) body=$2; shift 2 ;;
    --) raw=1; shift; args=("$@"); break ;;
    *) if [ -z "$unit" ]; then unit=$1; else op=$1; fi; shift ;;
  esac
done
U=$S/$unit
[ -d "$U" ] || { echo "stand-in: no stand-in for unit '$unit' (the caller lost the unit)" >&2; exit 2; }
pop() { local t; [ -s "$U/$1.q" ] || { echo =; return; }; t=$(head -1 "$U/$1.q"); sed -i '1d' "$U/$1.q"; printf '%s\n' "$t"; }
curfile() { printf '%s\n' "$U/$1.$(cat "$U/$1.cur" 2>/dev/null).json"; }
if [ $raw = 0 ] && [ -z "$op" ]; then echo "stand-in: no op" >&2; exit 2; fi
if [ $raw = 0 ]; then
  printf '%s\top %s\t%s\n' "$unit" "$op" "$body" >> "$S/calls"
  if [ "$op" = state ]; then
    [ -e "$U/wrong" ] && { echo fail > "$U/last"; echo "cat.sh: REFUSED — the cat at 192.168.77.1 is not unit $unit (fail closed)" >&2; exit 1; }
    t=$(pop state)
    case $t in fail) echo fail > "$U/last"; exit 1 ;; @*) printf '%s\n' "${t#@}" > "$U/state.cur" ;; esac
    echo ok > "$U/last"
    if [ -f "$U/uptime.tick" ]; then   # a young boot: the uptime the unit reports rises by one with every read
      n=$(( $(cat "$U/uptime.tick") + 1 )); echo "$n" > "$U/uptime.tick"; printf 'upt\t%s\n' "$n" >> "$S/calls"
      exec jq --argjson n "$n" '.uptime = $n' "$(curfile state)"
    fi
    exec cat "$(curfile state)"
  fi
  [ "$(cat "$U/last" 2>/dev/null)" = ok ] || { echo "LEAK: op $op on unit $unit without a gate that just passed" >> "$S/leak"; echo "cat.sh: REFUSED (stand-in: no gate before $op)" >&2; exit 1; }
  case $op in
    reboot) printf 'fail\nfail\nfail\n@after-restart\n' >> "$U/state.q"; [ -e "$U/wrong-after-reboot" ] && touch "$U/wrong"
            printf 'A-autoconnect-at-reboot\t%s\n' "$(awk '$1 == "uuid-A1" {print $3}' "$S/nmprofs" 2>/dev/null)" >> "$S/calls" ;;   # was the other unit's network off auto-join when the cat went down?
    ota.install) if [ -e "$S/dns.settling" ] && [ -e "$U/unreachable-while-settling" ] && [ "$(date +%s%N)" -lt "$(cat "$S/dns.settling")" ]; then p='@check-unreachable'   # asked while the resolver still restarts: the check's fetch resolves nothing
                   else p=$(head -1 "$U/install.plan" 2>/dev/null); sed -i '1d' "$U/install.plan"; fi
                 printf '%s\n' $p >> "$U/state.q" ;;
    extras.check) echo after-check > "$U/state.cur" ;;      # the check restores what is missing and refreshes the offer; it does not upgrade
    extras.install) echo after-install > "$U/state.cur" ;;  # the store's install brings a bundle that is behind current
    tv.play) echo play > "$U/status.cur" ;; tv.play.stop) echo base > "$U/status.cur" ;;
    tv.quiesce) echo paused > "$U/status.cur" ;; tv.resume) echo base > "$U/status.cur" ;;
    tv.team.set) echo noteam > "$U/status.cur" ;;       # the team is unfollowed from here on
  esac
  echo '{"ok":true,"queued":true}'; exit 0
fi
url=${args[-1]}; printf '%s\traw\t%s\n' "$unit" "${args[*]}" >> "$S/calls"
case $url in
  *relay%2Fstatus) t=$(pop status); [ "$t" = fail ] && exit 1; [ "${t#@}" = "$t" ] || printf '%s\n' "${t#@}" > "$U/status.cur"; exec cat "$(curfile status)" ;;
  *relay%2Fguide) exec cat "$U/guide.$(cat "$U/status.cur" 2>/dev/null).json" ;;   # the guide of the status being served
  *index.m3u8*) printf '#EXTM3U\n/cgi-bin/x/v.m3u8\n'; exit 0 ;;   # a master list: its first entry names a variant list
  */v.m3u8) printf '#EXTM3U\nseg-1.ts\n'; exit 0 ;;                   # the variant names its segments beside itself
esac
out=""; w=""; extra=""; prev=""
for a in "${args[@]}"; do case $prev in -o) out=$a ;; -w) w=$a ;; --url) extra=$a ;; esac; prev=$a; done
case $extra in telnet://*) exit 28 ;; esac   # something accepts on that port: the probe connects and waits
[ -n "$w" ] || { echo "stand-in: a raw GET that is neither the relay nor a --write-out form: $url" >&2; exit 2; }
code_for() { local k c; while IFS='=' read -r k c; do [ "$1" = "$k" ] && { printf '%s' "$c"; return; }; done < "$U/codes" 2>/dev/null; printf 404; }   # exactly what it was told of; any other path is not there
codes=()
[ -z "$extra" ] || { case $extra in telnet://*) exit 28 ;; *) codes+=("$(code_for "$extra")") ;; esac; }   # the --url transfer runs first
codes+=("$(code_for "$url")")
for c in "${codes[@]}"; do printf '%s\n' "$c"; done
last=${codes[-1]}; if [ "$last" = 200 ] && [ -n "$out" ] && [ "$out" != /dev/null ]; then case $url in *seg-1.ts) printf 'segment-bytes' > "$out" ;; *) head -c 64 /dev/zero > "$out" ;; esac; fi
[ "$last" -lt 400 ] && exit 0 || exit 22
STUB
  cat > "$T/bin/nmcli" <<'STUB'
#!/usr/bin/env bash
P=$STUB/nmprofs   # the PC's connection profiles: <uuid> <ssid> <autoconnect>, one per line
if [ "${1:-}" = dev ]; then echo scan >> "$STUB/nmcli"; exit 0; fi
if [ "$*" = "-g IP4.DNS device show wlan0" ]; then echo "${STUB_DNS:-192.168.77.1}"; exit 0; fi
if [ "$*" = "-g UUID connection show" ]; then awk '{print $1}' "$P"; exit 0; fi
if [ "${1:-}" = -g ] && [ "${3:-}" = connection ]; then   # -g <field> connection show <uuid>
  case $2 in 802-11-wireless.ssid) awk -v u="$5" '$1 == u {print $2}' "$P" ;; connection.autoconnect) awk -v u="$5" '$1 == u {print $3}' "$P" ;; esac
  exit 0
fi
if [ "${1:-}" = connection ] && [ "${2:-}" = modify ]; then   # connection modify <uuid> connection.autoconnect <yes|no>
  printf 'autoconnect\t%s\t%s\n' "$3" "$5" >> "$STUB/calls"
  awk -v p="$P" -v u="$3" -v a="$5" 'BEGIN { while ((getline l < p) > 0) { split(l, f, " "); if (f[1] == u) f[3] = a; print f[1], f[2], f[3] } }' > "$P.new" && mv -f "$P.new" "$P"   # rc = awk's: a stand-in that cannot record a change must say so
  exit $?
fi
exit 0
STUB
  cat > "$T/bin/dig" <<'STUB'
#!/usr/bin/env bash
case " $* " in   # the step's readiness probe of the cat's resolver: it answers once the stand-in's has settled
  *" release-assets.githubusercontent.com "*)
    printf 'dig\trelease-assets\n' >> "$STUB/calls"
    if [ -e "$STUB/dns.settling" ] && [ "$(date +%s%N)" -lt "$(cat "$STUB/dns.settling" 2>/dev/null || echo 0)" ]; then sleep 0.25; exit 1; fi   # still restarting (the file holds the moment it answers)
    echo 185.199.108.133; exit 0 ;;
esac
echo "${STUB_DIG:-192.168.77.1}"
STUB
  printf '#!/usr/bin/env bash\necho "shot $*" >> "$STUB/calls"; echo "12 rows  build/flash/shot.png"; [ -z "${STUB_SHOT_FAIL:-}" ]\n' > "$T/bin/shot.sh"
  chmod +x "$T/bin/"*
  # the stand-in units' answers
  local B A
  B=$T/stub/B; A=$T/stub/A; mkdir -p "$B" "$A"
  jq -n --arg tv "$TV_EXTRA" '{cat: "stand-in", walkthrough_done: true, uptime: 14103,
    ota: {current: {build_id: 1, commit: "old"}, outcome: "up-to-date", busy: null, problem: null},
    storage: {library: {mode: "active", mounted: true, device: "sda", size: 62026416128}},
    extras_channel: {busy: null, installed: [{name: $tv, version: "0.1.16", missing: false}],
      available: [{name: $tv, version: "0.1.18", installed: true, missing: false, update: true}]}}' > "$B/state.before.json"
  cp "$B/state.before.json" "$B/state.after-check.json"
  jq '.extras_channel.installed[0].version = "0.1.18" | .extras_channel.available[0].update = false' "$B/state.before.json" > "$B/state.after-install.json"
  jq '.ota.current.build_id = 202612211747 | .ota.current.commit = "new" | .ota.outcome = "updated"' "$B/state.after-install.json" > "$B/state.after-flash.json"
  jq '.ota.outcome = null | .storage.library.mode = "none" | .storage.library.mounted = false | .extras_channel.available[0].missing = true | .extras_channel.installed[0].missing = true' "$B/state.after-flash.json" > "$B/state.after-flash-early.json"
  jq '.ota.busy = "checking"' "$B/state.after-install.json" > "$B/state.busy-checking.json"
  jq '.ota.busy = "installing"' "$B/state.after-install.json" > "$B/state.busy-installing.json"
  jq '.ota.outcome = "failed" | .ota.problem = "Not enough free memory to update right now, even after pausing the Library and your extras. Nothing was changed."' "$B/state.after-install.json" > "$B/state.refused-memory.json"
  jq '.ota.busy = null | .ota.outcome = "unreachable" | .ota.last_check = 200 | .ota.problem = null' "$B/state.after-install.json" > "$B/state.check-unreachable.json"   # this attempt's check could not resolve the channel
  for n in 201 202; do jq --argjson n "$n" '.ota.busy = null | .ota.outcome = "unreachable" | .ota.last_check = $n | .ota.problem = null' "$B/state.after-install.json" > "$B/state.check-unreachable$n.json"; done
  jq '.ota.outcome = "unreachable"' "$B/state.before.json" > "$B/state.stale-unreachable.json"   # last night's check: same outcome, not a newer one
  jq -n '{channels: 56, epg: {channels: 39}, providers: [{id: "free-us", health: "ok"}], teams: ["News", "zz probe"], relay: {running: true}, memory: {avail_kib: 33000}, problem: null, play: {url: null, token: null}}' > "$B/status.base.json"
  jq '.teams = ["News"]' "$B/status.base.json" > "$B/status.noteam.json"
  jq '.channels = 0 | .epg = {}' "$B/status.base.json" > "$B/status.empty.json"
  jq '.play = {status: "ready", url: "/cgi-bin/tc-api?op=extras%2Ftv%2Fcgi%2Frelay%2Ftok1%2Findex.m3u8", token: "tok1"}' "$B/status.noteam.json" > "$B/status.play.json"
  jq '.problem = "Live TV is paused while Travel Cat updates." | .relay.running = false' "$B/status.noteam.json" > "$B/status.paused.json"
  jq -n '{rows: [{id: "ch1"}, {id: "ch2"}], teams: []}' > "$B/guide.base.json"
  cp "$B/guide.base.json" "$B/guide.noteam.json"
  echo '{"rows": []}' > "$B/guide.empty.json"
  cp -a "$B/." "$A/"
  for U in "$B" "$A"; do   # both units start here: behind the store, an install that flashes, a list that refills
    echo before > "$U/state.cur"; cp "$U/state.before.json" "$U/state.after-restart.json"
    printf '%s\n' '@busy-installing fail fail @after-flash-early @after-flash' > "$U/install.plan"   # one line per install the unit is asked
    echo base > "$U/status.cur"; printf '@base\n@base\n@empty\n@empty\n@noteam\n' > "$U/status.q"
    # what the stand-in serves: the app on http and by name, DLNA, the trusted origin over https (a case may override it)
    printf '%s\n' '/travelcat/=200' 'http://travel.cat/travelcat/=200' 'https://example.test/travelcat/=200' '/rootDesc.xml=200' '/dav/=207' '/cgi-bin/x/seg-1.ts=200' > "$U/codes"
  done
  # every case runs the step under release.sh's own options (set -euo pipefail): a step that only stands up in a
  # plain shell once ended a release's flash after the first unit's restart
  local common="TC_FLASH_CAT=$T/bin/cat.sh TC_FLASH_NMCLI=$T/bin/nmcli TC_FLASH_DIG=$T/bin/dig TC_FLASH_SHOT=$T/bin/shot.sh TC_FLASH_POLL=0 TC_FLASH_ROUNDS_AWAY=10 TC_FLASH_ROUNDS_BACK=14 TC_FLASH_ROUNDS_IDLE=3 TC_FLASH_ROUNDS_TV=8 TC_FLASH_ROUNDS_INSTALL=10 STUB=$T/stub TC_FLASH_IDENTITIES=$T/identities TC_FLASH_STATE_DIR=$T/state PATH=$T/bin:$PATH"
  check() {   # <ok 0|1> <what>: one selftest line; with TC_FLASH_DEBUG=1 a red case also shows what the step printed
    if [ "$1" = 0 ]; then echo "flash-unit --selftest: PASS $2"
    else echo "flash-unit --selftest: RED — $2" >&2; fail=1
      if [ "${TC_FLASH_DEBUG:-0}" = 1 ]; then printf '%s\n' "${out:-}" | sed 's/^/      | /' >&2; printf '      calls:\n' >&2; sed 's/^/      | /' "$T/stub/calls" >&2 2>/dev/null; fi
    fi
  }
  count() { grep -c -E "$1" "$T/stub/calls" 2>/dev/null || true; }
  order() {   # <first> <second>: the first call's line comes before the second's
    local a b; a=$(grep -n -E -m1 "$1" "$T/stub/calls" | cut -d: -f1); b=$(grep -n -E "$2" "$T/stub/calls" | tail -1 | cut -d: -f1)
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
  }
  reset() {   # a fresh stand-in for a case: units, call log, and the PC's connection profiles (two of unit A's — one off by hand — and one other)
    rm -f "$T/stub/calls" "$T/stub/leak" "$T/stub/dns.settling"; : > "$T/stub/nmcli"; rm -rf "$B" "$A" "$T/state"; mkdir -p "$B" "$A" "$T/state"; cp -a "$T/fix/B/." "$B/"; cp -a "$T/fix/B/." "$A/"
    printf '%s\n' 'uuid-A1 stand-in-A yes' 'uuid-A2 stand-in-A no' 'uuid-X other-net yes' > "$T/stub/nmprofs"
  }
  mkdir -p "$T/fix"; cp -a "$B" "$T/fix/B"; reset
  export TLS_DOMAIN=example.test
  mkdir -p "$T/identities"; echo '{"ssid": "stand-in-A"}' > "$T/identities/unit-A.json"; echo '{"ssid": "stand-in-B"}' > "$T/identities/unit-B.json"

  # 1. a dry run prints the plan and touches nothing
  : > "$T/stub/calls"
  out=$(env $common TC_FLASH_DRY=1 bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && grep -q 'DRY RUN' <<<"$out" && grep -q 'ONE more restart and ONE more install' <<<"$out" && grep -q 'name resolution' <<<"$out" && [ ! -s "$T/stub/calls" ] && [ "$(grep -c . "$T/stub/nmcli" 2>/dev/null || true)" = 0 ]
  check $? "a dry run prints the whole plan and touches nothing (no call, no scan)"

  # 2. a bundle installed but behind the store goes through extras.install; the rest of the step is green
  reset; out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && ! grep -q 'RED —' <<<"$out" && [ ! -e "$T/stub/leak" ] \
    && [ "$(count "^B[[:blank:]]op extras\.check")" = 1 ] && [ "$(count "^B[[:blank:]]op extras\.install[[:blank:]].*\"confirm\":true")" = 1 ] \
    && order 'op extras\.check' 'op extras\.install' && order 'op extras\.install' 'op reboot' && order 'op reboot' 'op ota\.install' \
    && [ "$(count '^B[[:blank:]]op reboot')" = 1 ] && [ "$(count '^B[[:blank:]]op ota\.install')" = 1 ] \
    && [ "$(count '^B[[:blank:]]op tv\.team\.set[[:blank:]].*zz probe.*false')" = 1 ] \
    && order 'op tv\.quiesce' 'op tv\.resume' && order 'op tv\.resume' 'shot ' \
    && grep -q 'ok — app-https' <<<"$out" && grep -q 'ok — webdav: PROPFIND Depth 1 on :8081/dav/ answered HTTP 207' <<<"$out" && grep -q 'ok — pause: tv.quiesce answered' <<<"$out" && grep -q 'ok — updater: healthy' <<<"$out" \
    && grep -q 'ok — dns-direct' <<<"$out" && grep -q 'ok — dns-dhcp' <<<"$out" && grep -q 'ok — dns-app-by-name' <<<"$out"
  check $? "a bundle installed but behind the store is brought current by extras.install, then restart, install, refill, and every check green"

  # 3. a scan is asked for while the cat is away, and the attach is cat.sh's
  [ "$(grep -c . "$T/stub/nmcli" 2>/dev/null || true)" -ge 1 ] && order 'op reboot' '^B[[:blank:]]raw' && [ "$(count '^B[[:blank:]]op reboot')" = 1 ]
  check $? "NetworkManager is asked for a scan between the restart and the first request that needs the cat back"

  # 4. a memory refusal: exactly one more restart and one more install
  reset; printf '%s\n' '@busy-checking @refused-memory' '@busy-installing fail fail @after-flash-early @after-flash' > "$B/install.plan"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && ! grep -q 'RED —' <<<"$out" && [ "$(count '^B[[:blank:]]op reboot')" = 2 ] && [ "$(count '^B[[:blank:]]op ota\.install')" = 2 ] && [ ! -e "$T/stub/leak" ] \
    && grep -q 'ok — build: 202612211747' <<<"$out"
  check $? "refused for memory once: one more restart and one more install, then green"

  # 5. refused twice: red, and nothing beyond the second refusal
  reset; printf '%s\n' '@busy-checking @refused-memory' '@busy-checking @refused-memory' > "$B/install.plan"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc != 0 ] && grep -q 'RED — unit B: install: refused again: Not enough free memory' <<<"$out" && [ "$(count '^B[[:blank:]]op reboot')" = 2 ] && [ "$(count '^B[[:blank:]]op ota\.install')" = 2 ] && [ "$(count '^B[[:blank:]]op tv\.play')" = 0 ] && [ ! -e "$T/stub/leak" ]
  check $? "refused for memory twice: red by unit and check after exactly two restarts and two installs, no verification on the old build"

  # 6. the PC drifts to the other unit mid-sequence: the gate refuses, and nothing else is asked
  reset; touch "$B/wrong-after-reboot"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  n_after=$(sed -n '/^B[[:blank:]]op reboot/,$p' "$T/stub/calls" | grep -c -v -E '^B[[:blank:]]op reboot|^B[[:blank:]]op state|^(autoconnect|A-autoconnect-at-reboot)' || true)   # the PC's own profiles are no request to a unit
  [ $rc != 0 ] && grep -q 'RED — unit B: restart: the unit did not come back, or this PC could not attach' <<<"$out" && [ "$n_after" = 0 ] && [ ! -e "$T/stub/leak" ] \
    && [ "$(count '^B[[:blank:]]op ota\.install')" = 0 ]
  check $? "a PC that ends up on another unit mid-sequence: the gate fails closed — no install, no op, only state attempts and scans"

  # 7. a cat with no TLS key: red by unit and by check, the other checks still run
  reset; sed -i 's|^https://example.test/travelcat/=200$|https://example.test/travelcat/=000|' "$B/codes"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc != 0 ] && grep -q 'RED — unit B: app-https: HTTP 000 over https — no TLS key on this cat' <<<"$out" \
    && grep -q 'unit B: RED — 1 check(s): B:app-https' <<<"$out" && grep -q 'ok — segment: HTTP 200' <<<"$out" && [ ! -e "$T/stub/leak" ]
  check $? "no TLS key on the cat: RED — unit B: app-https, named; every other check still runs"

  # 8. the name is not the cat's own: red by unit and by check
  reset; out=$(env $common STUB_DIG=10.0.0.1 STUB_DNS=10.0.0.2 bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc != 0 ] && grep -q "RED — unit B: dns-direct: travel.cat answered '10.0.0.1'" <<<"$out" && grep -q "RED — unit B: dns-dhcp: the link's DNS server is '10.0.0.2'" <<<"$out" \
    && grep -q 'unit B: RED — 2 check(s): B:dns-direct B:dns-dhcp' <<<"$out"
  check $? "a DNS answer that is not the cat's own address: RED — unit B: dns-direct and dns-dhcp, named"

  # 9. the page drew no row: red by unit and by check
  reset; out=$(env $common STUB_SHOT_FAIL=1 bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc != 0 ] && grep -q 'RED — unit B: channels-tab: the page drew no channel row' <<<"$out" && grep -q 'unit B: RED — 1 check(s): B:channels-tab' <<<"$out"
  check $? "a Channels tab that drew no row: RED — unit B: channels-tab"

  # 10. both units, then the PC back on unit B
  reset; out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747 && flash_unit A 202612211747; pc_home_B' 2>&1); rc=$?
  [ $rc = 0 ] && grep -q "this PC's Wi-Fi is back on unit B (asserted by cat.sh" <<<"$out" && [ "$(tail -1 "$T/stub/calls" | cut -f1,2 | tr '\t' ' ')" = "B op state" ] && [ ! -e "$T/stub/leak" ]
  check $? "unit B then unit A, and at the end this PC's Wi-Fi is back on unit B, asserted"
  ready_probes() { grep -c -E '^dig[[:blank:]]release-assets$' "$T/stub/calls" 2>/dev/null || true; }

  # 11. right after the restart the cat's resolver is still restarting (for 1.5 s here): the step waits for it to answer, then asks once
  reset; touch "$B/unreachable-while-settling"; echo $(( $(date +%s%N) + 1500000000 )) > "$T/stub/dns.settling"; : > "$T/stub/calls"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && ! grep -q 'RED —' <<<"$out" && [ "$(count '^B[[:blank:]]op ota\.install')" = 1 ] && [ "$(count '^B[[:blank:]]op reboot')" = 1 ] \
    && grep -q 'ok — build: 202612211747' <<<"$out" && [ "$(ready_probes)" -ge 2 ] && order '^dig[[:blank:]]release-assets' 'op ota\.install' \
    && grep -q 'restart — .*settled and with its resolver answering' <<<"$out" && [ ! -e "$T/stub/leak" ]
  check $? "the cat's resolver still restarting after the boot: the step waits until it answers, then asks for the install once"

  # 12. the check ends "unreachable" all the same: asked again, no second restart, then green
  reset; printf '%s\n' '@busy-checking @check-unreachable' '@busy-installing fail fail @after-flash-early @after-flash' > "$B/install.plan"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && ! grep -q 'RED —' <<<"$out" && [ "$(count '^B[[:blank:]]op ota\.install')" = 2 ] && [ "$(count '^B[[:blank:]]op reboot')" = 1 ] \
    && grep -q "could not reach the channel (the channel is unreachable) — nothing was flashed; asking again" <<<"$out" && grep -q 'ok — build: 202612211747' <<<"$out" \
    && [ ! -e "$T/stub/leak" ]
  check $? "a check that ends unreachable once: the install is asked again, no second restart, then green"

  # 13. unreachable three times: red at install, by name, and no verification of the old build
  reset; printf '%s\n' '@busy-checking @check-unreachable' '@busy-checking @check-unreachable201' '@busy-checking @check-unreachable202' > "$B/install.plan"   # each check newer than the last, as on a cat
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc != 0 ] && grep -q 'RED — unit B: install: the update check could not reach the channel three times: the channel is unreachable' <<<"$out" \
    && [ "$(count '^B[[:blank:]]op ota\.install')" = 3 ] && [ "$(count '^B[[:blank:]]op reboot')" = 1 ] && [ "$(count '^B[[:blank:]]op tv\.play')" = 0 ] && [ ! -e "$T/stub/leak" ]
  check $? "unreachable three times: RED — unit B: install, named; three asks, one restart, no verification on the old build"

  # 14. last night's check left "unreachable" on the cat: not this attempt's result — the step waits for the new check
  reset; cp "$B/state.stale-unreachable.json" "$B/state.after-restart.json"; printf '%s\n' '@stale-unreachable @busy-installing fail fail @after-flash-early @after-flash' > "$B/install.plan"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && ! grep -q 'RED —' <<<"$out" && [ "$(count '^B[[:blank:]]op ota\.install')" = 1 ] && [ "$(count '^B[[:blank:]]op reboot')" = 1 ] && grep -q 'ok — build: 202612211747' <<<"$out" \
    && [ ! -e "$T/stub/leak" ]
  check $? "an unreachable left over from last night's check is not this attempt's: no second ask, then green"

  # 15. a cat still inside its first half hour after a boot: this build's engine would drop the reboot; the step waits that out
  reset; echo 1790 > "$B/uptime.tick"; : > "$T/stub/calls"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && ! grep -q 'RED —' <<<"$out" && [ "$(count '^B[[:blank:]]op reboot')" = 1 ] \
    && grep -q "up for [0-9]*s — this build's engine refuses a reboot until 1800s after a boot; waiting" <<<"$out" \
    && [ "$(awk -F'\t' '$1 == "upt" {u = $2} $1 == "B" && $2 == "op reboot" {print u; exit}' "$T/stub/calls")" -ge 1800 ] \
    && grep -q 'ok — build: 202612211747' <<<"$out" && [ ! -e "$T/stub/leak" ]
  check $? "a cat inside its first half hour after a boot: the step waits until its uptime passes the engine's rule, then asks for the restart once"

  # 16. unit B's leg holds unit A's saved networks off auto-join and puts them back when it ends; one off by hand is not touched
  reset; : > "$T/stub/calls"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && grep -q "unit B's leg: NetworkManager's auto-join of unit A's saved network(s) is off until the leg ends (1 profile(s))" <<<"$out" \
    && grep -q "unit B's leg ended: auto-join of unit A's saved network(s) is back on (1 profile(s))" <<<"$out" \
    && [ "$(count '^autoconnect[[:blank:]]uuid-A1[[:blank:]]no$')" = 1 ] && [ "$(count '^autoconnect[[:blank:]]uuid-A1[[:blank:]]yes$')" = 1 ] \
    && [ "$(count 'uuid-A2')" = 0 ] && [ "$(count 'uuid-X')" = 0 ] \
    && order '^autoconnect[[:blank:]]uuid-A1[[:blank:]]no' 'op reboot' && order 'shot ' '^autoconnect[[:blank:]]uuid-A1[[:blank:]]yes' \
    && [ "$(count '^A-autoconnect-at-reboot[[:blank:]]no$')" = 1 ] \
    && [ "$(awk '$1 == "uuid-A1" {print $3}' "$T/stub/nmprofs")" = yes ] && [ "$(awk '$1 == "uuid-A2" {print $3}' "$T/stub/nmprofs")" = no ] \
    && [ ! -e "$T/state/autoconnect-held-A" ] && [ ! -e "$T/stub/leak" ]
  check $? "unit B's leg: auto-join of unit A's saved networks off before the first request and back on after the last; a profile off by hand is not touched"

  # 17. a red leg puts them back too
  reset; out=$(env $common STUB_SHOT_FAIL=1 bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc != 0 ] && grep -q 'RED — unit B: channels-tab' <<<"$out" && grep -q "unit B's leg ended: auto-join of unit A's saved network(s) is back on (1 profile(s))" <<<"$out" \
    && [ "$(awk '$1 == "uuid-A1" {print $3}' "$T/stub/nmprofs")" = yes ] && [ ! -e "$T/state/autoconnect-held-A" ]
  check $? "a red unit B leg puts unit A's networks back on auto-join too"

  # 18. a hold a dead leg left behind is put back before the new one is taken
  reset; printf '%s\n' 'uuid-A1 stand-in-A no' 'uuid-A2 stand-in-A no' 'uuid-X other-net yes' > "$T/stub/nmprofs"; printf 'uuid-A1\n' > "$T/state/autoconnect-held-A"; : > "$T/stub/calls"
  out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit B 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && [ "$(count '^autoconnect[[:blank:]]uuid-A1[[:blank:]]yes$')" = 2 ] && [ "$(count '^autoconnect[[:blank:]]uuid-A1[[:blank:]]no$')" = 1 ] \
    && order '^autoconnect[[:blank:]]uuid-A1[[:blank:]]yes' '^autoconnect[[:blank:]]uuid-A1[[:blank:]]no' \
    && [ "$(awk '$1 == "uuid-A1" {print $3}' "$T/stub/nmprofs")" = yes ] && [ ! -e "$T/state/autoconnect-held-A" ]
  check $? "a hold a dead leg left behind is put back before the new one is taken"

  # 19. unit A's leg holds nothing
  reset; out=$(env $common bash -c 'set -euo pipefail; . tools/dev/flash-unit.sh; flash_unit A 202612211747' 2>&1); rc=$?
  [ $rc = 0 ] && [ "$(count '^autoconnect')" = 0 ] && [ "$(grep -c . "$T/stub/nmprofs")" = 3 ]
  check $? "unit A's leg holds nothing: the PC's profiles are touched in unit B's leg only"

  flash_leg_selftest   # cases 20–21: the release's leg, on this stand-in
  [ $fail = 0 ] && echo "flash-unit --selftest: green — dry run, extras.install for a bundle behind the store, scan while away, one retry after a memory refusal, fail-closed on the wrong unit, red by name for no TLS key, DNS and the Channels tab; a young boot's reboot rule and its restarting resolver waited out; an unreachable check asked again; unit A's networks held off auto-join for unit B's leg; the release's leg stops at a red unit"
  return $fail
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then   # executed, not sourced: only the selftest is a command
  cd "$(dirname "$0")/../.." || exit 2
  case "${1:-}" in --selftest) flash_unit_selftest; exit $? ;; *) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;; esac
fi
