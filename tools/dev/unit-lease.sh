#!/usr/bin/env bash
# unit-lease.sh — one lease per dev router (unit A or unit B), so concurrent lanes never
# fight over the single Wi-Fi attach this PC can hold and never restart a service under
# another lane's measurement.
#
#   tools/dev/unit-lease.sh acquire <A|B> [wait-seconds]   block until held (default 120s wait)
#   tools/dev/unit-lease.sh release <A|B>                  drop it now (from any process)
#
# The lock is a flock on a shared runtime file, so it works across worktrees. The lease
# belongs to the CLIENT: the process that runs `acquire` — cat.sh for one request, push.sh
# for one push (release.sh reaches a unit only through cat.sh). A holder keeps the flock
# while that exact process runs and ends within about a second after it is gone (the kernel
# then drops the flock): a missed `release` costs seconds. The client is a pid TOGETHER WITH
# its process start time, so a recycled pid never passes for it. The lease never outlives
# TC_LEASE_TTL (default 300s): the TTL is only the hard stop. `release` ends a lease from any
# process (cat.sh's and push.sh's own exit paths, a lane's explicit release).
#
# The lease is for SHORT critical sections: one cat.sh request, one push.sh run, one release
# step. It is NEVER held across a measurement, a bench session or a simulator; a long bench
# session takes explicit acquire/release pairs around each section and says so in its report
# — holding each pair from ONE shell that stays alive for the section: acquire in one shell
# and release from another holds nothing, because the lease ends with the acquiring shell.
# (A bare `acquire` typed into an omp lane has the lane's fork server for its client, so it
# lives to its TTL: acquire and release inside one script or one command.)
#
# Never printed here: a router name, SSID or key.
set -euo pipefail

# TC_LEASE_DIR overrides the shared runtime dir — for tests ONLY: a test must never point
# at the real dir, and nothing in this tool (or its tests) ever unlinks a lock file or its
# directory while a holder may live: an unlinked lock silently breaks mutual exclusion
# between the old and new holders (two lanes then hold "the same" lease).
LEASE_DIR=${TC_LEASE_DIR:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/travel-cat}
SCRIPT=${BASH_SOURCE[0]}

# ---- pids: /proc by explicit pid is the truth; nothing may trust $$, $PPID or /proc/self ------------
# On this box an omp lane runs commands from a fork server: $$, $PPID and $BASHPID are virtual
# bookkeeping numbers, and /proc/self answers with the session's own pid, not the reading
# process's. A process that must know ITSELF (the acquirer) therefore runs under a nonce in
# its argv[0] and is found by its own cmdline; every other pid is read from /proc/<pid>.
proc_state() {   # <pid> -> "<state> <start time>" from /proc/<pid>/stat; the comm may hold spaces, so the fields are read after it
  awk '{ i = index($0, ")"); split(substr($0, i + 2), f, " "); print f[1], f[20] }' "/proc/$1/stat" 2>/dev/null
}
ppid_of() { awk '/^PPid:/{print $2}' "/proc/$1/status" 2>/dev/null; }
client_alive() {   # <pid> <start time>: the SAME process is still running — not a recycled pid, not a zombie
  local s; s=$(proc_state "$1")
  [ -n "$s" ] && [ "${s%% *}" != Z ] && [ "${s#* }" = "$2" ]
}
self_pid() {   # -> the real pid of this process, found by the nonce in its argv[0] ($MARK); one grep, then argv[0] is compared
  local f
  [ -n "${MARK:-}" ] || return 1
  for f in $(grep -l -a -F -- "$MARK" /proc/[0-9]*/cmdline 2>/dev/null); do
    [ "$(head -c "${#MARK}" "$f" 2>/dev/null)" = "$MARK" ] && { printf '%s' "${f#/proc/}" | sed 's#/cmdline$##'; return 0; }
  done
  return 1
}

usage() { sed -n '2,/^set -euo pipefail/p' "$SCRIPT" | sed '$d' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
die() { echo "unit-lease: $*" >&2; exit 1; }

holder_pids() {   # pids whose cmdline PROVES they hold this unit: a recorded pid is never identity
  local f c   # one grep names the few candidates (a cmdline is NUL-separated); each is read whole
  for f in $(grep -l -a -P -- "unit-lease\.sh\x00__hold\x00$unit\x00" /proc/[0-9]*/cmdline 2>/dev/null); do
    c=$(tr '\0' ' ' < "$f" 2>/dev/null) || continue
    case $c in *"$lock"*) basename "${f%/cmdline}" ;; esac
  done
}
hold() {   # hold <unit> <client-pid> <client-start-time> <lock>: runs with the lease fd inherited;
  local unit=$1 client=$2 start=$3   # lives while the client does, and never past TC_LEASE_TTL (default 300s)
  local end=$(( SECONDS + ${TC_LEASE_TTL:-300} ))
  # the holder's children never inherit the lease fd: when the holder ends, the flock goes with it at once
  while client_alive "$client" "$start" && [ $SECONDS -lt $end ]; do sleep 1 9>&-; done
}

cmd=${1:-}; unit=${2:-}
case $cmd in acquire|release|__hold|--selftest) ;; -h|--help|"") usage 0 ;; *) usage 2 ;; esac
lock=$LEASE_DIR/unit-${unit:-}.lock

if [ "$cmd" = --selftest ]; then
  # host-only, against a temporary lease dir — the real dir is never touched
  T=$(mktemp -d); export TC_LEASE_DIR=$T; unit=B; lock=$T/unit-B.lock
  fail=0 n=0 bad=0 g=0
  red() { echo "unit-lease --selftest: RED — $*" >&2; fail=1; bad=$((bad + 1)); }
  begin() { g=$bad; }
  ok() { if [ "$bad" = "$g" ]; then n=$((n + 1)); echo "  ok $n — $1"; else echo "  FAILED — $1"; fi; }
  free() { flock -n "$lock" true 2>/dev/null; }   # the truth is the lock itself, never captured text
  wait_free() { local i; for ((i = 0; i < $1; i++)); do free && return 0; sleep 0.1; done; return 1; }   # <tenths of a second>
  wait_held() { local i; for ((i = 0; i < 60; i++)); do free || return 0; sleep 0.1; done; return 1; }
  wait_holder() {   # -> $h: the first holder of this unit (the acquirer holds the lock first; the holder is named a moment later)
    local i; h=''
    for ((i = 0; i < 20; i++)); do h=$(holder_pids | head -1); [ -n "$h" ] && return 0; sleep 0.1; done
  }
  alive() { [ -n "$1" ] && [ -r "/proc/$1/stat" ]; }
  gone_soon() { local i; for ((i = 0; i < $1; i++)); do alive "$2" || return 0; sleep 0.1; done; return 1; }   # <tenths of a second> <pid>
  state_of() { proc_state "$1"; }

  # 1. a live client's lease: exclusive, the holder named on refusal, the holder's fds detached
  begin
  bash -c "'$SCRIPT' acquire B 10 </dev/null; sleep 25" & c1=$!
  wait_held || red "no lease was taken"
  wait_holder   # the acquirer holds the lock first; the holder is a separate process, named a moment later
  [ -n "$h" ] || red "no holder process found"
  for fd in 0 1 2; do
    t=$(readlink "/proc/$h/fd/$fd" 2>/dev/null || echo detached)
    case $t in /dev/null|detached|null) ;; *) red "holder fd $fd is $t (must be detached)" ;; esac
  done
  # while a holder lives a second acquirer must NOT get the lock and must be refused
  out=$(TC_LEASE_DIR="$T" timeout 3 "$SCRIPT" acquire B 2 2>&1) && red "a second acquirer proceeded while the lease was live: $out"
  free && red "the second acquirer took the lock while the lease was live"
  ok "exclusive by flock while the client lives; the holder is named on refusal; holder fds detached"

  # 2. a release from ANOTHER process frees the unit
  begin
  TC_LEASE_DIR="$T" "$SCRIPT" release B
  out=$(TC_LEASE_DIR="$T" timeout 3 "$SCRIPT" acquire B 2 2>&1) && [ -z "$out" ] || red "after a release the unit must be free: $out"
  TC_LEASE_DIR="$T" "$SCRIPT" release B
  ok "a release from another process frees the unit"

  # 3. the unit is acquirable again once the client died
  begin
  kill "$c1" 2>/dev/null || :; wait "$c1" 2>/dev/null || :
  wait_free 60 || red "the unit was not free 6s after its client died"
  TC_LEASE_DIR="$T" "$SCRIPT" acquire B 5 2>&1 || red "the unit is not acquirable after the client died"
  TC_LEASE_DIR="$T" "$SCRIPT" release B
  ok "the unit is acquirable again after its client died"

  # 4. the same client twice must never pass as "already mine": the flock decides
  begin
  "$SCRIPT" acquire B 10 >/dev/null 2>&1 || red "could not acquire"
  out=$(TC_LEASE_DIR="$T" timeout 3 "$SCRIPT" acquire B 2 2>&1) && red "a same-client second acquirer proceeded while the lease was live"
  free && red "the same-client second acquirer took the lock while the lease was live"
  "$SCRIPT" release B
  ok "a second acquire by the same client is refused while its lease is live"

  # 5. a missed release costs seconds, not the TTL: the client that ran acquire is gone, so the
  #    holder ends (the case a cat.sh GET hit while its last word was `exec curl`)
  begin
  bash -c "'$SCRIPT' acquire B 5 </dev/null"
  wait_held || red "no lease was taken"
  wait_free 50 || red "the lease was still held 5s after its client exited"
  ok "a holder whose client has exited ends within a few seconds"

  # 6. a client that stays alive keeps its lease, and its exit ends it
  begin
  bash -c "'$SCRIPT' acquire B 5 </dev/null; sleep 6" & c2=$!
  wait_held || red "no lease was taken"
  sleep 3
  free && red "a live client's lease was dropped"
  wait "$c2" 2>/dev/null || :; kill "$c2" 2>/dev/null || :; wait "$c2" 2>/dev/null || :
  wait_free 50 || red "the lease outlived its client"
  ok "a live client keeps its lease; its exit ends it"

  # 7. a recycled pid never passes for the client: the right pid with another start time ends
  #    the holder at once; the same pid with its own start time keeps it up
  begin
  bash -c "exec -a 'ul-selftest-client' sleep 20" & cl=$!
  sleep 0.3; my=$(state_of "$cl"); my=${my#* }
  [ -n "$my" ] || red "could not read a client's start time"
  "$SCRIPT" __hold B "$cl" 1 "$lock" >/dev/null 2>&1 </dev/null & h=$!
  gone_soon 30 "$h" || red "a holder whose client pid carries another start time is still up after 3s"
  "$SCRIPT" __hold B "$cl" "$my" "$lock" >/dev/null 2>&1 </dev/null & h=$!
  gone_soon 20 "$h" && red "a holder ended while its exact client was alive"
  kill "$h" "$cl" 2>/dev/null || :; wait "$h" "$cl" 2>/dev/null || :
  ok "the client is a pid AND its start time: a recycled pid ends the holder at once"

  # 8. the TTL stays the hard stop: a holder ends at TC_LEASE_TTL even under a live client
  begin
  TC_LEASE_TTL=2 bash -c "'$SCRIPT' acquire B 5 </dev/null; sleep 14" & c3=$!
  wait_held || red "no lease was taken"
  sleep 1
  free && red "the lease was dropped before its TTL"
  wait_free 60 || red "a holder outlived TC_LEASE_TTL while its client was alive"
  kill "$c3" 2>/dev/null || :; wait "$c3" 2>/dev/null || :
  ok "the TTL still ends a holder under a live client"

  rm -rf "$T"
  if [ $fail = 0 ]; then echo "unit-lease --selftest: green — $n case(s)"; else echo "unit-lease --selftest: RED — $n case(s)"; fi
  exit $fail
fi

case $cmd in
  acquire)
    wait=${3:-120}
    # this process's own pid first (self_pid): the client is its parent, and the client's
    # identity is what the holder will watch. One re-execution under a nonce in argv[0].
    if [ -z "${MARK:-}" ]; then
      MARK="unit-lease-acquire $(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
      export MARK
      exec -a "$MARK" bash "$SCRIPT" "$@"
    fi
    me=$(self_pid) || die "cannot find this process's own pid in /proc"
    client=$(ppid_of "$me"); start=$(proc_state "$client"); start=${start#* }
    [ -n "$client" ] && [ -n "$start" ] && [ "${start:-Z}" != Z ] || die "the client of unit $unit is already gone — nothing to hold for"
    mkdir -p "$LEASE_DIR"
    # The grant authority is the FLOCK on this file descriptor — never a sidecar file (a
    # stale sidecar once granted instant access, and a lock file unlinked under a holder
    # gave every new acquirer a fresh, free file). The lock file is created once by
    # append-open and is never unlinked or truncated while a lease exists; all state lives
    # in the holder's cmdline and the exit of the process that holds the open description.
    # A second acquirer — another lane, another shell, or the same client twice — waits on
    # the flock and is refused with the holder named. Exclusive, per critical section.
    exec 9>>"$lock"
    if ! flock -w "$wait" 9; then
      h=$(holder_pids | head -1)
      [ -n "$h" ] && h=" (holder pid $h: $(tr '\0' ' ' < "/proc/$h/cmdline" 2>/dev/null | cut -c1-80))"
      die "unit $unit is busy — lease held elsewhere$h; waited ${wait}s"
    fi
    # the holder inherits fd 9 and keeps the open description (and the lock) while that exact
    # process runs, and no longer than the TTL. Its own cmdline names it (holder_pids).
    bash "$SCRIPT" __hold "$unit" "$client" "$start" "$lock" >/dev/null 2>&1 </dev/null &
    ;;
  release)
    # kill the holder identified by ITS OWN CMDLINE (lock path + "__hold <unit>"): recorded
    # pids are never identity on this box — pid reuse once made a stranger match a client
    # record. Nothing is unlinked here.
    for h in $(holder_pids); do
      kill -TERM "$h" 2>/dev/null || :
      sleep 0.2
      kill -KILL "$h" 2>/dev/null || :
    done
    ;;
  __hold)
    hold "$unit" "${3:-}" "${4:-}" "$lock"
    ;;
esac
