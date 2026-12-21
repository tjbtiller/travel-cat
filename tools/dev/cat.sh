#!/usr/bin/env bash
# cat.sh — the ONE door to a dev router from this PC. Every request to a unit goes through it.
#
#   tools/dev/cat.sh <A|B> <op>                    GET state / GET admin.request / POST a spool action
#   tools/dev/cat.sh <A|B> <op> --data '<json>'    POST the action with a JSON body
#   tools/dev/cat.sh <A|B> -- <curl args...>       raw curl, URL appended last
#
# For each call it: takes the unit's lease (unit-lease.sh), switches this PC's Wi-Fi to the
# unit's SSID if needed (nmcli), asserts the SSID and the cat's own name against the LOCAL
# identity files (identities/unit-<unit>.json — private, never committed), and only then
# speaks http://192.168.77.1. Any mismatch fails CLOSED: never a request to a cat that is
# not the one asked for. The Beryl on the bench is never a unit here.
#
# The lease (and the Wi-Fi attach) is released when this process exits, however it exits.
# The PC stays attached to the unit's SSID afterwards; the next cat.sh call switches if it
# must. Never prints a router name, SSID or key.
set -euo pipefail
cd "$(dirname "$0")/../.."

WAIT=120 BODY='' RAW=0
while [ $# -gt 0 ]; do
  case $1 in
    --wait) WAIT=$2; shift 2 ;;
    --data) BODY=$2; shift 2 ;;
    --) RAW=1; shift; break ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) break ;;
  esac
done
[ $# -ge 1 ] || { echo "usage: cat.sh <A|B> <op> [--data '<json>'] [-- curl args...]" >&2; exit 2; }
unit=$1; shift
case $unit in A|B) ;; *) echo "cat.sh: unit is A or B" >&2; exit 2 ;; esac

# real identities are gitignored: a worktree uses the primary checkout's copy
ident=identities/unit-$unit.json
[ -s "$ident" ] || ident=$HOME/Projects/travel-cat/identities/unit-$unit.json
[ -s "$ident" ] || { echo "cat.sh: identities/unit-$unit.json missing — run tools/gen-identity.sh in the primary checkout" >&2; exit 2; }
ssid=$(jq -r '.ssid // empty' "$ident")
name=$(jq -r '.cat_name // empty' "$ident")
[ -n "$ssid" ] && [ -n "$name" ] || { echo "cat.sh: $ident has no ssid/cat_name" >&2; exit 2; }

cleanup() { tools/dev/unit-lease.sh release "$unit" 2>/dev/null || :; }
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
  # raw curl passthrough; a trailing argument beginning with '/' selects <origin><path>
  url=$BASE
  args=()
  for a in "$@"; do
    case $a in /*) url=$BASE$a ;; *) args+=("$a") ;; esac
  done
  exec curl -fsS --max-time 30 ${args[@]+"${args[@]}"} "$url"
fi

op=$1
urlenc() { jq -rn --arg op "$1" '$op|@uri'; }
case $op in
  state|admin.request)   # plain GETs
    exec curl -fsS --max-time 30 "$BASE/cgi-bin/tc-api?op=$(urlenc "$op")" ;;
  *)
    if [ $# -gt 1 ]; then echo "cat.sh: unknown op form '$*' — pass a body with --data" >&2; exit 2; fi
    if [ -n "$BODY" ]; then
      curl -fsS --max-time 30 -X POST -H 'Content-Type: application/json' --data "$BODY" \
        "$BASE/cgi-bin/tc-api?op=$(urlenc "$op")"
    else
      curl -fsS --max-time 30 -X POST "$BASE/cgi-bin/tc-api?op=$(urlenc "$op")"
    fi ;;
esac
