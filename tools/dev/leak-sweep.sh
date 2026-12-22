#!/usr/bin/env bash
# leak-sweep.sh — what a proof left running on the box: named, and ended.
#
#   tools/dev/leak-sweep.sh <repo-root>        -> a JSON array on stdout, [] when nothing is left behind
#   tools/dev/leak-sweep.sh --selftest         the sweep on stand-ins (no simulator, no unit)
#
# Two benches leaked on every proof of 2026-12-21: the e2e selftest three qemu guests left looping in
# `tail -f /var/run/travelcat/ota.log`, the ota suite the mock channel's http.server. None may outlive the
# matrix that started it. tools/dev/proof-receipt.sh runs this once the matrix is over, puts what it found
# in the receipt as "leaked" (one string per process: what was done to it, its pid, the bench it reads as,
# its command line) and this script ends each one it names as ended.
#
# What is a leftover: a guest-shaped process — a qemu-mipsel guest or a `python3 -m http.server` — whose
# parent is NOT a simulator or its sandbox (a run's own guests are owned and alive; a leftover is an
# orphan). Each one is then read as
#   the bench it reads as    e2e: a guest in `… /var/run/travelcat/ota.log`; ota: an http.server under a
#                            sim-ota directory; otherwise "unattributed";
#   whose it is               this checkout: its command line, working directory or environment names a
#                            path under <repo-root>; another checkout: a travel-cat checkout's path once
#                            this one's are gone (a child's own PWD= names the checkout's root and says
#                            nothing about who started it); else: no checkout names it.
# Ended: this checkout's, and an orphaned guest that no checkout names (an orphaned guest is a leak by
# definition — it has no owner left). Left alone and still named: another checkout's, and an http.server
# that no checkout names (anyone's own server).
#
# Never fatal, and nothing but the array on stdout. A home directory in a command line is written as ~.
set -uo pipefail

leak_alive() { [ -d "/proc/$1" ] && [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != Z ]; }
leak_names() {   # <command line> <pid>: every path the process names — its command line, its working directory, its environment
  printf '%s\n' "$1"; readlink "/proc/$2/cwd" 2>/dev/null; tr '\0' '\n' < "/proc/$2/environ" 2>/dev/null; }
leak_bench() {   # <command line> -> the bench it reads as
  case $1 in
    *'/var/run/travelcat/ota.log'*) echo e2e ;;
    *http[.]server*sim-ota*) echo ota ;;
    *) echo unattributed ;;
  esac
}
leak_sweep() {   # <repo-root> -> a JSON array of strings, [] when nothing is left behind
  local root=${1%/} pid ppid pc full line where guest bench names others found=() ended=() _ alive
  for pid in $(pgrep -f '^(/[^ ]*/)?qemu-mipsel(-static)? |^python3 -m http[.]server ' 2>/dev/null); do
    leak_alive "$pid" || continue
    # the whole command line says whose it is (an ota server's directory sits past the 110th byte in a long
    # checkout's name); the receipt's name for it is cut
    full=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null); line=$(cut -c1-150 <<<"$full")
    ppid=$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null); pc=$(tr '\0' ' ' < "/proc/$ppid/cmdline" 2>/dev/null)
    # a guest or a server whose parent is a simulator or its sandbox is that run's, alive and owned — never a leftover
    case $pc in *tools/simulate-*|*tools/e2e/*|*bwrap*|*tc-sim*) continue ;; esac
    # the names are read from a string, never through a pipe: under pipefail a grep -q that matches early
    # leaves its writer a SIGPIPE, and the match would read as a failure
    where=no-checkout; names=$(leak_names "$full" "$pid"); others=${names//"$root"/}
    if grep -q -F -- "$root/" <<<"$names"; then where=this-checkout
    elif grep -q -E '/travel-cat[./]' <<<"$others"; then where=another-checkout; fi
    bench=$(leak_bench "$line"); guest=no; case $bench in e2e) guest=yes ;; esac
    line=${line//"$HOME"\//'~/'}
    if [ "$where" = another-checkout ]; then found+=("left $pid — another checkout's, not touched ($bench): $line")
    elif [ "$where" = no-checkout ] && [ $guest = no ]; then found+=("left $pid — no checkout names it, not touched ($bench): $line")
    else
      kill -TERM "$pid" 2>/dev/null && { ended+=("$pid"); found+=("ended $pid ($where, $bench): $line"); }
    fi
  done
  for _ in 1 2 3 4 5 6 7 8 9 10; do   # a TERM is answered within 2 s; what is still there after that is killed
    alive=0; for pid in ${ended[@]+"${ended[@]}"}; do leak_alive "$pid" && alive=1; done
    [ $alive = 1 ] || break; sleep 0.2
  done
  for pid in ${ended[@]+"${ended[@]}"}; do leak_alive "$pid" && kill -KILL "$pid" 2>/dev/null; done
  for line in ${found[@]+"${found[@]}"}; do echo "leak sweep: $line" >&2; done
  if [ ${#found[@]} -eq 0 ]; then echo '[]'; else printf '%s\n' "${found[@]}" | jq -Rn '[inputs]'; fi
}

leak_sweep_selftest() {   # stand-ins for the leaks, none of them a simulator: ended and named; another checkout's and an owned guest untouched
  local ROOT=$1 T f1 f2 f3 f4 e a1 a2 a3 a4 S rc=0
  T="$ROOT/build/leak-selftest.$$"; mkdir -p "$T/x"
  bash -c 'exec -a "qemu-mipsel-static /usr/bin/tail -f /var/run/travelcat/ota.log" sleep 300' & f1=$!
  python3 -m http.server 0 --bind 127.0.0.1 --directory "$T/x" >/dev/null 2>&1 & f2=$!
  bash -c 'exec -a "python3 -m http.server 0 --bind 127.0.0.1 --directory /tmp/travel-cat.some-lane/build/sim-ota/channel" sleep 300' & f3=$!
  bash -c 'exec -a "bash tools/simulate-tcstate.sh selftest" bash -c "(exec -a \"qemu-mipsel-static /bin/sh /usr/bin/tc-media resume\" sleep 300) & wait"' & f4=$!
  sleep 0.7
  # the four stand-ins are judged each by its own pid, so a real leftover of another lane's on this box changes no verdict
  e=$(tools/dev/leak-sweep.sh "$ROOT" 2>/dev/null)
  a1=$(kill -0 "$f1" 2>/dev/null && echo alive || echo dead); a2=$(kill -0 "$f2" 2>/dev/null && echo alive || echo dead)
  a3=$(kill -0 "$f3" 2>/dev/null && echo alive || echo dead); a4=$(kill -0 "$f4" 2>/dev/null && echo alive || echo dead)
  pkill -TERM -P "$f4" 2>/dev/null; kill "$f1" "$f2" "$f3" "$f4" 2>/dev/null; wait 2>/dev/null   # whatever the sweep did, nothing of this test outlives it
  rm -rf "$T"
  [ "$(jq -r --arg f1 "ended $f1 (no-checkout, e2e): qemu-mipsel-static /usr/bin/tail -f /var/run/travelcat/ota.log" '[.[] | select(startswith($f1))] | length' <<<"$e")" = 1 ] \
    && [ "$(jq -r --arg f2 "ended $f2 (this-checkout, unattributed): python3 -m http.server" '[.[] | select(startswith($f2))] | length' <<<"$e")" = 1 ] \
    && [ "$(jq -r --arg f3 "left $f3 — another checkout's, not touched (ota): python3 -m http.server" '[.[] | select(startswith($f3))] | length' <<<"$e")" = 1 ] \
    && [ $a1 = dead ] && [ $a2 = dead ] && [ $a3 = alive ] && [ $a4 = alive ] \
    && ! grep -q -F "$HOME/" <<<"$e" \
    && echo "leak-sweep --selftest: PASS an orphaned e2e guest and this checkout's http.server are named and ended; another checkout's server and a run's own guest are named or skipped and left alone" \
  || { echo "leak-sweep --selftest: RED — (found: $e; stand-ins after the sweep: $a1 $a2 $a3 $a4)" | sed "s|$HOME/|~/|g" >&2; rc=1; }
  # nothing left behind means an empty array — judged with a pgrep that finds nothing, so another lane's own leftovers on this box are no verdict of mine
  S=$(mktemp -d); printf '#!/bin/sh\nexit 1\n' > "$S/pgrep"; chmod +x "$S/pgrep"
  [ "$(PATH="$S:$PATH" tools/dev/leak-sweep.sh "$ROOT" 2>/dev/null)" = '[]' ] \
    && echo "leak-sweep --selftest: PASS nothing left behind is []" || { echo "leak-sweep --selftest: RED — no leftover must be []" >&2; rc=1; }
  rm -rf "$S"
  return $rc
}

if [ "${1:-}" = --selftest ]; then
  leak_sweep_selftest "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"; exit $?
fi
[ $# -eq 1 ] && [ -d "$1" ] || { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
leak_sweep "$1"
