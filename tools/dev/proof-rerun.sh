#!/usr/bin/env bash
# proof-rerun.sh — the command for a failed suite's alone-rerun: the failed SCENARIOS where a simulator
# takes them, the whole suite where it does not.
#
#   tools/dev/proof-rerun.sh <suite> <whole-suite command> [failed scenario…]
#   tools/dev/proof-rerun.sh --failed            a suite's output on stdin -> the failed stages, one per line
#
# build-image.sh's proof step reruns a red suite once, alone: a timing flake costs one scenario, not
# the matrix. The suite's own RESULT lines name what failed:
#   tcstate, ota   `tools/simulate-<suite>.sh <scenario>…` — one word each, the simulator takes them;
#   firstboot       the whole suite, `tools/simulate-firstboot.sh all`. Its RESULT lines name stages
#                   like "identity (rom)" and "generic (none)" — words with spaces and parentheses —
#                   and the simulator on this line has no --stage: `--stage generic (none)` printed the
#                   usage line and exited 2, which the receipt then read as "rerun also red" (one
#                   release day, build 202612212042);
#   any other suite the whole-suite command it was run with.
# Prints the command on one line. Never prints a router name, SSID or key.
set -euo pipefail
if [ "${1:-}" = --failed ]; then   # a suite's output on stdin -> its failed stages, one per line, spaces kept;
  # never fatal, whatever the output holds: a red suite that names no failed RESULT line (the web suite
  # answers with a JSON summary) once made a bare grep exit 1 under set -e and ended the proof step
  # before that suite's rerun and before the next suite ran (build 202612212042)
  grep -E '^RESULT [^:]+: .*fail=[1-9]' | sed -E 's/^RESULT ([^:]+):.*/\1/' || :
  exit 0
fi
[ $# -ge 2 ] || { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
suite=$1 whole=$2; shift 2
case $suite in
  tcstate|ota) if [ $# -gt 0 ]; then printf 'tools/simulate-%s.sh' "$suite"; printf ' %s' "$@"; printf '\n'; else printf '%s\n' "$whole"; fi ;;
  firstboot) printf 'tools/simulate-firstboot.sh all\n' ;;
  *) printf '%s\n' "$whole" ;;
esac
