#!/usr/bin/env bash
# channel-down.sh — close the tunnel and stop the laptop's static server, whatever started it.
# (Do not run this by hand while a bench step is under way: it takes the channel away from the cat.)
set -euo pipefail
. "$(dirname "$0")/lib.sh"
if tunnel_up; then ssh -o ControlPath="$CTRL" -O exit "root@$HOST" >/dev/null 2>&1 && say "ssh master closed" || true; else say "no ssh master was open"; fi
rm -f "$CTRL"
if ss -ltnH "sport = :$PORT" | grep -q .; then stop_server; say "static server stopped (127.0.0.1:$PORT)"; else say "no static server was running"; fi
