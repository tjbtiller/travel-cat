#!/usr/bin/env bash
# health.sh — read-only look at the cat between bench steps.
#   e2e/health.sh                 uptime, the engine and its services, the boot timeline, the kernel tail
#   e2e/health.sh grep PATTERN N  the cat's syslog lines matching PATTERN (default 20; no secret is printed)
set -uo pipefail
. "$(dirname "$0")/lib.sh"
if [[ ${1:-} == run ]]; then   # health.sh run '<command>': anything read-only, on the cat
  cmd=${2:?command}
  for try in 1 2 3 4 5 6; do
    out=$(ssh "${SSHO[@]}" -o ControlMaster=no -o BatchMode=yes -o ConnectTimeout=10 "root@$HOST" "$cmd" 2>&1 | grep -v -E 'WARNING|vulnerable|openssh.com/pq|Entry not found')
    grep -q -E 'timed out|No route|refused|Connection closed|closed by remote' <<<"$out" || break
    echo "try $try: the link is down ($(date +%H:%M:%S))" >&2; sleep 10
  done
  printf '%s\n' "$out" | cut -c1-200; exit 0
fi
if [[ ${1:-} == grep ]]; then
  pat=${2:?pattern}; n=${3:-20}
  for try in 1 2 3 4 5 6; do
    out=$(ssh "${SSHO[@]}" -o ControlMaster=no -o BatchMode=yes -o ConnectTimeout=10 "root@$HOST" "logread 2>/dev/null | grep -E '$pat' | tail -n $n | cut -c1-150" 2>&1 | grep -v -E 'WARNING|vulnerable|openssh.com/pq|Entry not found')
    grep -q -E 'timed out|No route|refused|Connection closed|closed by remote' <<<"$out" || break
    echo "try $try: the link is down ($(date +%H:%M:%S))" >&2; sleep 10
  done
  printf '%s\n' "$out"; exit 0
fi
for try in 1 2 3 4 5 6 7 8; do
  out=$(ssh "${SSHO[@]}" -o ControlMaster=no -o BatchMode=yes -o ConnectTimeout=10 "root@$HOST" '
    echo "clock=$(date "+%F %T %Z") uptime_s=$(cut -d. -f1 /proc/uptime) load=$(cut -d" " -f1-3 /proc/loadavg)"
    echo "build=$(jq -r .build_id /etc/travelcat/version.json) commit=$(jq -r .commit /etc/travelcat/version.json) ota=$(jq -c "{outcome, problem, pending: (.pending.target // null)}" /etc/travelcat/ota-state.json 2>/dev/null) url=[$(uci -q get travelcat.config.ota_url)] channel=[$(uci -q get travelcat.config.ota_channel)]"
    echo "updater log tail:"; tail -n 6 /var/run/travelcat/ota.log 2>/dev/null | cut -c1-150
    echo "procs: engine=$(pgrep -f /usr/bin/tc-state | wc -l) updater=$(pgrep -f /usr/bin/tc-ota | wc -l) dropbear=$(pgrep dropbear | wc -l) uhttpd=$(pgrep uhttpd | wc -l) crond=$(pgrep crond | wc -l) dnsmasq=$(pgrep dnsmasq | wc -l)"
    echo "engine_state=$(jq -c "{state, uptime}" /var/run/travelcat/state.json 2>/dev/null | cut -c1-80)"
    echo "syslog: first=$(logread 2>/dev/null | head -n 1 | cut -c10-15) lines=$(logread 2>/dev/null | wc -l) err_lines=$(logread 2>/dev/null | grep -c -i -E "err|fail|oom|panic|segfault|crash")"
    echo "services first seen (syslog clock, kernel seconds where procd says so):"
    logread 2>/dev/null | grep -E "procd: - init complete|dropbear\[.*[Ss]tarted|dropbear.*(listening|Running)|uhttpd.*[Ss]tart|procd: - " | head -n 8 | cut -c1-110
    echo "kernel tail:"; dmesg 2>/dev/null | tail -n 3 | cut -c1-140
  ' 2>&1 | grep -v -E 'WARNING|vulnerable|openssh.com/pq|Entry not found')
  grep -q -E 'timed out|No route|refused|Connection closed|closed by remote' <<<"$out" || break
  echo "try $try: the link is down ($(date +%H:%M:%S))" >&2; sleep 10
done
printf '%s\n' "$out" | cut -c1-200
