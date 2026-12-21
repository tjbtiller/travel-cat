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
# WHERE the counts come from, in this order — the suite's own words, never a sum over lines that
# repeat or nest other results (a sum once counted the first-boot RESULT a suite prints in its
# staging header, and every per-scenario line plus the suite's total, on top of the total):
#  1. the simulation summary: "— 823 checks passed in 30 scenario(s)", with its failed count when
#     there is one ("1 failed check(s), 0 bad scenario(s) — …"); none failed = 0
#  2. the suite's own TOTAL line: "RESULT ota: pass=296 fail=0" (named for the suite itself)
#  3. the web suite's JSON summary: {"total": 377, "failed": 0}
#  4. the stage results a suite prints one per line ("  RESULT ownerlogin: pass=4 fail=0"): a sum —
#     firstboot has no total line; this is its best-effort count
#  5. nothing: null
n=$(printf '%s\n' "$out" | grep -o -E '[0-9]+ checks? passed' | grep -o -E '[0-9]+' | tail -1)
if [ -n "$n" ]; then
  pass=$n fail=0
  n=$(printf '%s\n' "$out" | grep -o -E '[0-9]+ failed checks?' | tail -1)
  [ -n "$n" ] && fail=${n%% *}
else
  own=$(printf '%s\n' "$out" | grep -o -E "^RESULT ${name}: pass=[0-9]+ fail=[0-9]+" | tail -1)
  if [ -n "$own" ]; then
    pass=${own##*pass=}; pass=${pass%% *}
    fail=${own##*fail=}
  else
    n=$(printf '%s\n' "$out" | grep -o -E '"failed": *[0-9]+' | grep -o -E '[0-9]+' | tail -1)
    if [ -n "$n" ]; then
      fail=$n
      t=$(printf '%s\n' "$out" | grep -o -E '"total": *[0-9]+' | grep -o -E '[0-9]+' | tail -1)
      [ -n "$t" ] && pass=$(( t - n ))
    else
      for n in $(printf '%s\n' "$out" | grep -E '^[[:space:]]*RESULT [^:]*: pass=[0-9]+ fail=[0-9]+' | grep -o -E 'pass=[0-9]+' | grep -o -E '[0-9]+'); do pass=$(( ${pass:-0} + n )); done
      for n in $(printf '%s\n' "$out" | grep -E '^[[:space:]]*RESULT [^:]*: pass=[0-9]+ fail=[0-9]+' | grep -o -E 'fail=[0-9]+' | grep -o -E '[0-9]+'); do fail=$(( ${fail:-0} + n )); done
    fi
  fi
fi
ok=false; [ "$rc" -eq 0 ] && ok=true
jq -cn --arg n "$name" --argjson rc "$rc" --argjson p "${pass:-null}" --argjson f "${fail:-null}" \
  --argjson s "$secs" --argjson ok "$ok" '{name: $n, rc: $rc, pass: $p, fail: $f, seconds: $s, ok: $ok}'
