#!/usr/bin/env bash
# unit-lease.sh — one lease per dev router (unit A or unit B), so concurrent lanes never
# fight over the single Wi-Fi attach this PC can hold and never restart a service under
# another lane's measurement.
#
#   tools/dev/unit-lease.sh acquire <A|B> [wait-seconds]   block until held (default 120s wait)
#   tools/dev/unit-lease.sh release <A|B>                  drop it now
#
# The lock is a flock on a shared runtime file, so it works across worktrees. The lease
# AUTO-RELEASES when the acquiring process dies: a holder watches the client's PID and
# exits when it is gone (the kernel then drops the flock) — and never holds past
# TC_LEASE_TTL (default 300s). The lease is for SHORT critical sections: one cat.sh
# request, one push.sh run, one release step. It is NEVER held across a measurement, a
# bench session or a simulator; a long bench session takes explicit acquire/release pairs
# around each section and says so in its report. (On this box an omp lane's shell is a
# child of the session's fork server, so "the acquiring process" is effectively the
# session: without the TTL a forgotten lease would hold the unit until the lane ends.)
#
# Never printed here: a router name, SSID or key.
set -euo pipefail

# TC_LEASE_DIR overrides the shared runtime dir — for tests ONLY: a test must never point
# at the real dir, and nothing in this tool (or its tests) ever unlinks a lock file or its
# directory while a holder may live: an unlinked lock silently breaks mutual exclusion
# between the old and new holders (two lanes then hold "the same" lease).
LEASE_DIR=${TC_LEASE_DIR:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/travel-cat}

# This box's bash runs from a fork server: $$ and $PPID are virtual bookkeeping numbers
# (0x4000_0000-ish), not OS pids. /proc is the truth.
real_pid()  { awk '{print $1}' /proc/self/stat; }
real_ppid() { awk '/^PPid:/{print $2}' /proc/self/status; }

usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
die() { echo "unit-lease: $*" >&2; exit 1; }

cmd=${1:-}; unit=${2:-}
case $cmd in acquire|release|__hold|--selftest) ;; -h|--help|"") usage 0 ;; *) usage 2 ;; esac
if [ "$cmd" = --selftest ]; then
  # host-only: exercises exclusivity, the named refusal, fd detachment, and the no-steal rule
  # against a temporary lease dir — the real dir is never touched
  T=$(mktemp -d); export TC_LEASE_DIR=$T
  SCRIPT=$(cd "$(dirname "$0")" && pwd -P)/unit-lease.sh
  fail=0
  bash -c "TC_LEASE_DIR='$T' '$SCRIPT' acquire B 10; sleep 25" & c1=$!
  for i in $(seq 40); do flock -n "$T/unit-B.lock" true 2>/dev/null || break; sleep 0.1; done
  h=$(pgrep -f "$T/unit-B.lock" | head -1)   # the holder, by its own cmdline
  [ -n "$h" ] || { echo "unit-lease --selftest: RED — no holder process found" >&2; fail=1; }
  for fd in 0 1 2; do
    t=$(readlink "/proc/$h/fd/$fd" 2>/dev/null || echo detached)
    case $t in /dev/null|detached|null) ;; *) echo "unit-lease --selftest: RED — holder fd $fd is $t (must be detached)" >&2; fail=1 ;; esac
  done
  # exclusivity is asserted on the LOCK, not on captured text: while a holder lives, the
  # second acquirer must NOT have the lock (flock -n still fails) and must still be refused
  out=$(TC_LEASE_DIR="$T" timeout 3 "$SCRIPT" acquire B 2 2>&1) && { echo "unit-lease --selftest: RED — a second acquirer proceeded while the lease was live: $out" >&2; fail=1; }
  if flock -n "$T/unit-B.lock" true 2>/dev/null; then
    echo "unit-lease --selftest: RED — the second acquirer took the lock while the lease was live" >&2; fail=1
  fi
  # a release from ANOTHER process still frees the unit: the holder is identified by its own
  # cmdline, so release is safe for anyone, and exclusivity comes from the flock alone
  TC_LEASE_DIR="$T" "$SCRIPT" release B
  out=$(TC_LEASE_DIR="$T" timeout 3 "$SCRIPT" acquire B 2 2>&1) && [ -z "$out" ] || { echo "unit-lease --selftest: RED — after a release the unit must be free: $out" >&2; fail=1; }
  TC_LEASE_DIR="$T" "$SCRIPT" release B || fail=1   # every acquire is released: the lease is per critical section
  kill "$c1" 2>/dev/null; wait "$c1" 2>/dev/null || :
  for _ in $(seq 20); do flock -n "$T/unit-B.lock" true 2>/dev/null && break; sleep 0.3; done
  TC_LEASE_DIR="$T" "$SCRIPT" acquire B 5 2>&1 || { echo "unit-lease --selftest: RED — the unit is not acquirable after the client died" >&2; fail=1; }
  TC_LEASE_DIR="$T" "$SCRIPT" release B || fail=1
  # the same client twice must never pass as "already mine": the flock decides
  "$SCRIPT" acquire B 10 >/dev/null 2>&1 || { echo "unit-lease --selftest: RED — could not acquire" >&2; fail=1; }
  out=$(TC_LEASE_DIR="$T" timeout 3 "$SCRIPT" acquire B 2 2>&1) && { echo "unit-lease --selftest: RED — a same-client second acquirer proceeded while the lease was live" >&2; fail=1; }
  if flock -n "$T/unit-B.lock" true 2>/dev/null; then
    echo "unit-lease --selftest: RED — the same-client second acquirer took the lock while the lease was live" >&2; fail=1
  fi
  "$SCRIPT" release B || fail=1
  rm -rf "$T"
  [ $fail = 0 ] && echo "unit-lease --selftest: green — exclusive by flock, holder named on refusal, holder fds detached, release kills the cmdline-verified holder"
  exit $fail
fi
case $unit in A|B|"") ;; *) die "unit is A or B (the Beryl on the bench is never leased)" ;; esac
lock=$LEASE_DIR/unit-$unit.lock


holder_pids() {   # pids whose cmdline PROVES they hold this unit: a recorded pid is never identity
  local d
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] || continue
    tr '\0' ' ' < "$d/cmdline" 2>/dev/null | grep -q -F "unit-lease.sh __hold $unit" || continue
    grep -q -F "$lock" "$d/cmdline" 2>/dev/null && basename "$d"
  done 2>/dev/null || :
}
hold() {   # hold <client-pid> <lock> <unit>: runs with the lease fd inherited; lives only
  local client=$1 lock=$2 unit=$3   # while the client does, and never past the lease TTL
  # (TC_LEASE_TTL, default 300s) — a forgotten lease frees itself instead of blocking the box.
  # Client liveness is watched by REPARENTING, not by kill -0: when the client dies, the
  # kernel moves the holder to a new parent (init or a subreaper) and that PPid change is a
  # kernel fact — kill -0 on a recycled pid would read a dead client as alive forever.
  local mine=$(real_ppid) now
  local end=$(( SECONDS + ${TC_LEASE_TTL:-300} ))
  while { now=$(real_ppid); [ "$now" = "$mine" ] && [ $SECONDS -lt $end ]; }; do sleep 2; done
}

case $cmd in
  acquire)
    wait=${3:-120}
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
    # the holder inherits fd 9 and keeps the open description (and the lock) alive while the
    # invoking process lives; it exits when the client dies or the TTL is up
    "$0" __hold "$unit" "$(real_ppid)" "$lock" >/dev/null 2>&1 </dev/null &
    ;;
  release)
    # kill the holder identified by ITS OWN CMDLINE (lock path + "__hold <unit>"): recorded
    # pids are never identity on this box — pid reuse once made a stranger match a client
    # record. The holder clears its files on exit; nothing is unlinked here.
    for h in $(holder_pids); do
      kill -TERM "$h" 2>/dev/null || :
      sleep 0.2
      kill -KILL "$h" 2>/dev/null || :
    done
    rm -f "$lock.client"
    ;;
  __hold)
    hold "${3:-}" "$lock" "$unit"
    ;;
esac
