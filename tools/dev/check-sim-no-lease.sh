#!/usr/bin/env bash
# check-sim-no-lease.sh — lease hygiene, statically (tier 0):
#   1. the sims take no router lease, ever: no simulator, e2e helper or overlay file may
#      reference the unit lease or its lock files (the lease serializes only the REAL
#      router path: cat.sh / push.sh / release.sh);
#   2. nothing in the tooling ever unlinks a lock file or its directory — an unlinked
#      lock silently breaks mutual exclusion between old and new holders.
set -euo pipefail
cd "$(dirname "$0")/../.."
hits=$(grep -rn -l -E 'unit-lease|travel-cat/unit-[AB]\.lock' \
        tools/simulate-* tools/sim-* tools/e2e files web extras tools/dev/what.sh tools/dev/verify.sh tools/dev/sim-slot \
        2>/dev/null || true)
if [ -n "$hits" ]; then
  echo "check-sim-no-lease: RED — the simulator path must never take a router lease:" >&2
  echo "$hits" >&2
  exit 1
fi
echo "check-sim-no-lease: green — no simulator path references the unit lease"

unlinks=$(grep -rn -E '(rm|unlink)[^#]*travel-cat/unit-|rm[^#]*\$LEASE_DIR|rm[^#]*\$TC_LEASE_DIR' tools/dev/*.sh 2>/dev/null | grep -v 'rm -f "$lock.holder" "$lock.granted" "$lock.client"' || true)
if [ -n "$unlinks" ]; then
  echo "check-sim-no-lease: RED — lock files are never unlinked (sidecar state only):" >&2
  echo "$unlinks" >&2
  exit 1
fi
echo "check-sim-no-lease: green — no code path unlinks a lock file or the lease dir"
