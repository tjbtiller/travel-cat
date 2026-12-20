#!/usr/bin/env bash
# teardown.sh — put the cat back on its own channel, whatever happened before.
# Safe to run twice, and without a prior prep. Opens the tunnel (the owner SSH key the image bakes).
# Then asserts the result (the same check as `run-e2e.sh assert-restored`).
set -euo pipefail
exec "$(dirname "$0")/run-e2e.sh" teardown "$@"
