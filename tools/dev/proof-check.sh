#!/usr/bin/env bash
# proof-check.sh <name> <rc> [<seconds>] — one receipt entry for a suite run; its output on stdin.
#
# The suite's EXIT CODE is the truth: ok is rc == 0 whatever the output says, and a suite that
# cannot be run at all (rc 127) is red, never skipped. The pass/fail counts are read
# best-effort and are null when the output carries none. Parsing can never be fatal: set -e is
# deliberately OFF here, because "no match" is a legitimate outcome, not an error — that is the
# bug this replaces (a count-less summary killed build-image.sh's proof step under set -e).
#
# Prints {name, rc, pass, fail, seconds, ok} and always exits 0: the caller judges .ok
# (build-image.sh's loop records the entry and stops on rc; land.sh --selftest asserts the
# fields on real output shapes).
# Pinned by tools/dev/land.sh --selftest on real output shapes.
name=${1:?name} rc=${2:?rc} secs=${3:-0}
out=$(cat)
pass='' fail='' n=''
for n in $(printf '%s\n' "$out" | grep -o -E 'pass=[0-9]+' | grep -o -E '[0-9]+'); do pass=$(( ${pass:-0} + n )); done
for n in $(printf '%s\n' "$out" | grep -o -E 'fail=[0-9]+' | grep -o -E '[0-9]+'); do fail=$(( ${fail:-0} + n )); done
if [ -z "$fail" ]; then   # the web suite's JSON summary: {"total": N, "failed": M}
  n=$(printf '%s\n' "$out" | grep -o -E '"failed": *[0-9]+' | grep -o -E '[0-9]+' | tail -1)
  if [ -n "$n" ]; then
    fail=$n
    t=$(printf '%s\n' "$out" | grep -o -E '"total": *[0-9]+' | grep -o -E '[0-9]+' | tail -1)
    [ -n "$t" ] && pass=$(( t - n ))
  fi
fi
if [ -z "$pass" ]; then   # the tcstate summary: "— 824 checks passed in 30 scenario(s)"
  n=$(printf '%s\n' "$out" | grep -o -E '[0-9]+ checks? passed' | grep -o -E '^[0-9]+' | tail -1)
  [ -n "$n" ] && pass=$n
fi
ok=false; [ "$rc" -eq 0 ] && ok=true
jq -cn --arg n "$name" --argjson rc "$rc" --argjson p "${pass:-null}" --argjson f "${fail:-null}" \
  --argjson s "$secs" --argjson ok "$ok" '{name: $n, rc: $rc, pass: $p, fail: $f, seconds: $s, ok: $ok}'
