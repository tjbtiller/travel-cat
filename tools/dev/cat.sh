#!/usr/bin/env bash
# cat.sh — the door to a dev router's API from this PC. Every request to a unit goes through
# it, or through tools/dev/push.sh (a file push, which guards the unit the same way).
#
#   tools/dev/cat.sh <A|B> <op>                    GET state / GET admin.request / POST a spool action
#   tools/dev/cat.sh <A|B> <op> --data '<json>'    POST the action with a JSON body
#   tools/dev/cat.sh <A|B> -- <curl args...>       raw curl, URL appended last
#   tools/dev/cat.sh --selftest                    host only, against a stand-in unit: no router is contacted
#
# For each call it: takes the unit's lease (unit-lease.sh), switches this PC's Wi-Fi to the
# unit's SSID if needed (nmcli), asserts the SSID and the cat's own name against the LOCAL
# identity files (identities/unit-<unit>.json — private, never committed), and only then
# speaks http://192.168.77.1. Any mismatch fails CLOSED: never a request to a cat that is
# not the one asked for. The Beryl on the bench is never a unit here.
#
# The lease is released when this process exits, however it exits: the exit trap runs on
# every path, so no command below ends in `exec` (an exec'd curl skipped the trap once, and
# every later request waited on the lease).
# The PC stays attached to the unit's SSID afterwards; the next cat.sh call switches if it
# must. Never prints a router name, SSID or key.
set -euo pipefail
cd "$(dirname "$0")/../.."

# ---- selftest: a stand-in unit -----------------------------------------------------------------------------
# Fake nmcli and curl go first on PATH. The lease is the real unit-lease.sh (the one beside
# this script) on a private lease dir — never the real one — and this script is reached through
# a temp "repo" that holds a generated identity: never a real name or SSID.
selftest() {
  local T r=0
  T=$(mktemp -d)
  selftest_cases "$T" || r=$?
  rm -rf "$T"
  return "$r"
}
selftest_cases() {
  local T=$1 ROOT=$PWD U hex fail=0 n=0 form
  export TC_LEASE_DIR=$T/lease
  U=$T/unit
  mkdir -p "$TC_LEASE_DIR" "$T/tools/dev" "$T/identities" "$U/bin" "$U/state"
  ln -s "$ROOT/tools/dev/cat.sh" "$T/tools/dev/cat.sh"
  cp "$ROOT/tools/dev/unit-lease.sh" "$T/tools/dev/"
  export U
  hex=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
  jq -n --arg s "self-$hex" --arg c "selfcat-$hex" '{ssid: $s, cat_name: $c}' > "$T/identities/unit-B.json"
  cat > "$U/bin/nmcli" <<'EOF'
#!/usr/bin/env bash
[ -f "$U/state/ssid" ] && printf 'yes:%s\n' "$(cat "$U/state/ssid")"; exit 0   # the beacon; a connect changes nothing here
EOF
  cat > "$U/bin/curl" <<'EOF'
#!/usr/bin/env bash
post=0 url=''
for a in "$@"; do case $a in -X) post=1 ;; http://*) url=$a ;; esac; done
echo "$url" >> "$U/state/urls"   # every request the stand-in unit sees, one per line; what it answered, beside it
f=$U/state/get_rc; [ $post = 0 ] || f=$U/state/post_rc
rc=0; [ ! -f "$f" ] || rc=$(cat "$f")
if [ $post = 0 ] && [[ $url == *op=state* ]]; then jq -n --arg c "$(cat "$U/state/cat" 2>/dev/null)" '{cat: $c}' | tee "$U/state/served.$(wc -l < "$U/state/urls")"; else echo '{"ok":true}' | tee "$U/state/served.$(wc -l < "$U/state/urls")"; fi
exit "$rc"
EOF
  chmod +x "$U/bin/"*
  export PATH="$U/bin:$PATH"
  pass() { n=$((n + 1)); echo "  ok $n — $1"; }
  red() { echo "cat.sh --selftest: RED — $*" >&2; fail=1; }
  catrun() ( "$T/tools/dev/cat.sh" "$@" >"$U/out" 2>"$U/err"; echo $? > "$U/rc" )   # rc in a file: set -e never sees it
  rc() { cat "$U/rc"; }
  free_now() { flock -n "$TC_LEASE_DIR/unit-B.lock" true 2>/dev/null; }   # the truth is the lock itself, read with no wait
  next_get_ok() ( catrun --wait 2 B state; [ "$(rc)" = 0 ] && [ -n "$(cat "$U/out")" ] )   # a held lease would refuse after 2s
  reset() { rm -f "$U"/state/*_rc "$U"/state/urls "$U"/state/served.* "$U/rc" "$U/out" "$U/err"; echo "self-$hex" > "$U/state/ssid"; echo "selfcat-$hex" > "$U/state/cat"; }

  # 1. every GET form releases at once, and the next GET does not wait
  reset
  for form in state admin.request; do
    catrun B "$form"
    [ "$(rc)" = 0 ] && [ -n "$(cat "$U/out")" ] || red "a GET ($form) did not answer"
    free_now || red "the lease was still held the moment a GET ($form) returned"
    next_get_ok || red "the next GET waited after a GET ($form)"
  done
  catrun B -- /cgi-bin/tc-api?op=state   # the raw form
  [ "$(rc)" = 0 ] || red "a raw GET did not answer"
  free_now || red "the lease was still held the moment a raw GET returned"
  next_get_ok || red "the next GET waited after a raw GET"
  [ $fail = 0 ] && pass "a GET releases the lease at once and the next GET does not wait (state, admin.request, raw)"

  # 1b. the raw form is ONE request and ONE answer: the gate's own question, the request, and nothing
  # after it — the output is byte-identical to what the stand-in served for that one request (it once
  # fell through to the op form with an empty op, asked a second question and appended its answer)
  reset
  catrun B -- -s /cgi-bin/tc-api?op=state
  { [ "$(rc)" = 0 ] && [ "$(wc -l < "$U/state/urls")" -eq 2 ] && cmp -s "$U/out" "$U/state/served.2" && ! grep -q 'unknown op' "$U/out"; } \
    || red "a raw GET must make exactly one request after the gate and print exactly what was served (no second document)"
  reset; echo 28 > "$U/state/get_rc"
  catrun B -- -s /cgi-bin/tc-api?op=state
  { [ "$(rc)" = 28 ] && free_now; } || red "a failing raw GET must exit with curl's code and release the lease"
  [ $fail = 0 ] && pass "the raw form is one request with one answer; a failing one exits with curl's code and releases"

  # 2. a failing POST releases
  reset; echo 22 > "$U/state/post_rc"
  catrun B reboot --data '{}'
  [ "$(rc)" = 22 ] || red "a refused POST must exit with curl's code"
  free_now || red "the lease was still held after a failing POST"
  next_get_ok || red "the next GET waited after a failing POST"
  [ $fail = 0 ] && pass "a failing POST releases the lease"

  # 3. a failing GET releases
  reset; echo 28 > "$U/state/get_rc"
  catrun B state
  [ "$(rc)" = 28 ] || red "an unreachable cat must exit with curl's code"
  free_now || red "the lease was still held after a failing GET"
  rm -f "$U/state/get_rc"; next_get_ok || red "the next GET waited after a failing GET"
  [ $fail = 0 ] && pass "a failing GET releases the lease"

  # 4. another cat's name: refused, released, no identity printed
  reset; echo othercat > "$U/state/cat"
  catrun B state
  { [ "$(rc)" != 0 ] && grep -q 'REFUSED' "$U/err" && free_now && ! grep -q -e othercat -e "self-$hex" "$U/out" "$U/err"; } \
    || red "a wrong cat name must refuse, release and print no identity"
  [ $fail = 0 ] && pass "an identity mismatch refuses and releases the lease"

  # 5. a PC that cannot attach to the unit's Wi-Fi: refused, released
  reset; echo other > "$U/state/ssid"
  catrun B state
  { [ "$(rc)" != 0 ] && grep -q 'assertion failed' "$U/err" && free_now; } || red "a wrong SSID must refuse and release"
  [ $fail = 0 ] && pass "a wrong SSID refuses and releases the lease"

  if [ $fail = 0 ]; then echo "cat.sh --selftest: green — $n case(s)"; else echo "cat.sh --selftest: RED"; fi
  return "$fail"
}

# --wait and --data go wherever they are written (before or after the unit and op, as the usage
# above shows); everything after -- is passed to curl untouched.
WAIT=120 BODY='' RAW=0 pos=()
while [ $# -gt 0 ]; do
  case $1 in
    --wait) WAIT=$2; shift 2 ;;
    --data) BODY=$2; shift 2 ;;
    --) RAW=1; shift; break ;;
    -h|--help) sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    --selftest) selftest; exit $? ;;
    *) pos+=("$1"); shift ;;
  esac
done
[ ${#pos[@]} -ge 1 ] || { echo "usage: cat.sh <A|B> <op> [--data '<json>'] [-- curl args...]" >&2; exit 2; }
unit=${pos[0]}; op=${pos[1]:-}
case $unit in A|B) ;; *) echo "cat.sh: unit is A or B" >&2; exit 2 ;; esac

# real identities are gitignored: a worktree uses the primary checkout's copy
ident=identities/unit-$unit.json
[ -s "$ident" ] || ident=$HOME/Projects/travel-cat/identities/unit-$unit.json
[ -s "$ident" ] || { echo "cat.sh: identities/unit-$unit.json missing — run tools/gen-identity.sh in the primary checkout" >&2; exit 2; }
ssid=$(jq -r '.ssid // empty' "$ident")
name=$(jq -r '.cat_name // empty' "$ident")
[ -n "$ssid" ] && [ -n "$name" ] || { echo "cat.sh: $ident has no ssid/cat_name" >&2; exit 2; }

cleanup() { tools/dev/unit-lease.sh release "$unit" 2>/dev/null || :; }   # releases what this call took — on EVERY exit path
trap cleanup EXIT
tools/dev/unit-lease.sh acquire "$unit" "$WAIT"

# the SSID the Wi-Fi device is actually ON (the beacon), never a saved profile's NAME —
# several profiles may exist for one network under different names. Never deletes or edits
# profiles; `nmcli device wifi connect <ssid>` picks the profile named as the SSID when one exists.
current_ssid() { nmcli -t -f ACTIVE,SSID dev wifi list --rescan no 2>/dev/null | awk -F: '$1 == "yes" {sub(/^yes:/, ""); print; exit}'; }

if [ "$(current_ssid)" != "$ssid" ]; then
  # the AP ships open; a unit whose owner set a password cannot be attached from here
  nmcli device wifi connect "$ssid" >/dev/null 2>&1 || {
    echo "cat.sh: could not attach to unit $unit's Wi-Fi (is it up? did its owner set an AP password?)" >&2
    exit 1; }
  sleep 2   # let the link settle before the first request
fi
[ "$(current_ssid)" = "$ssid" ] || { echo "cat.sh: SSID assertion failed — not attached to unit $unit" >&2; exit 1; }

state() { curl -fsS --max-time 10 'http://192.168.77.1/cgi-bin/tc-api?op=state' 2>/dev/null; }
live_cat=$(state | jq -r '.cat // empty')
if [ "$live_cat" != "$name" ]; then
  echo "cat.sh: REFUSED — the cat at 192.168.77.1 is not unit $unit (identity mismatch; fail closed)" >&2
  exit 1
fi

BASE='http://192.168.77.1'
if [ "$RAW" = 1 ]; then
  # raw curl passthrough; a trailing argument beginning with '/' selects <origin><path>. This is the
  # whole request: the call ends here with curl's status (the exit trap releases the lease) — it once
  # fell through to the op form with an empty op, asked the cat a second question and appended
  # {"error":"unknown op"} to every raw answer
  url=$BASE
  args=()
  for a in "$@"; do
    case $a in /*) url=$BASE$a ;; *) args+=("$a") ;; esac
  done
  curl -fsS --max-time 30 ${args[@]+"${args[@]}"} "$url"; rc=$?
  exit "$rc"
fi

[ $RAW = 1 ] || [ ${#pos[@]} -le 2 ] || { echo "cat.sh: unknown op form '${pos[*]:1}' — pass a body with --data" >&2; exit 2; }
urlenc() { jq -rn --arg op "$1" '$op|@uri'; }
case $op in
  state|admin.request)   # plain GETs (the exit trap releases the lease: nothing here is exec'd)
    curl -fsS --max-time 30 "$BASE/cgi-bin/tc-api?op=$(urlenc "$op")" ;;
  *)
    if [ -n "$BODY" ]; then
      curl -fsS --max-time 30 -X POST -H 'Content-Type: application/json' --data "$BODY" \
        "$BASE/cgi-bin/tc-api?op=$(urlenc "$op")"
    else
      curl -fsS --max-time 30 -X POST "$BASE/cgi-bin/tc-api?op=$(urlenc "$op")"
    fi ;;
esac
