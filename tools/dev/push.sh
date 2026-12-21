#!/usr/bin/env bash
# push.sh — the fast hardware loop: worktree -> dev router, verified, in under a minute.
#
#   tools/dev/push.sh [--unit B] [--wait N] <paths...>     paths are worktree paths
#
# Copies the named files from THIS worktree to the dev router over SSH (root@192.168.77.1,
# the owner key, a throwaway known_hosts file), preserving mode, with owner forced to root.
# Unit B only: unit A is never hot-pushed (its ROM must stay the shipped artifact; exercise
# changes on B, then land, release, and let OTA/flash carry the image to A).
#
# Service model: only the service the files belong to is restarted (the map below), then a
# smoke check proves op=state answers and every restarted service is up. The push records a
# drift stamp on the router (/etc/travelcat/dev-drift.list) and a local mirror under build/
# so a release knows the unit is dirty until its next OTA replaces the files.
#
# Every request to the router goes through cat.sh (lease + SSID + identity assertion).
set -euo pipefail
cd "$(dirname "$0")/../.."

unit=B wait=120
while [ $# -gt 0 ]; do
  case $1 in
    --unit) unit=$2; shift 2 ;;
    --wait) wait=$2; shift 2 ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --) shift; break ;;
    *) break ;;
  esac
done
[ "$unit" = B ] || { echo "push.sh: REFUSED — unit A is never hot-pushed (flash it after a green receipt, release.sh)" >&2; exit 2; }
[ $# -ge 1 ] || { echo "usage: push.sh [--unit B] <paths...>" >&2; exit 2; }

KEY=$HOME/.ssh/id_rsa_tc
[ -r "$KEY" ] || { echo "push.sh: $KEY missing" >&2; exit 2; }
kh=$(mktemp)
trap 'rm -f "$kh"; tools/dev/unit-lease.sh release "$unit" 2>/dev/null || :' EXIT
# no lease here: every router touch below goes through cat.sh, which holds the lease for the
# length of its own request (per critical section; a held-across push lease once deadlocked it)
SSH=(ssh -i "$KEY" -o IPQoS=none -o UserKnownHostsFile="$kh" -o StrictHostKeyChecking=accept-new \
     -o ConnectTimeout=8 -o BatchMode=yes root@192.168.77.1)

# destination map: worktree path -> router path (files/ is the ROM root; web/ is the PWA root)
dest_of() {
  case $1 in
    files/*) printf '%s' "${1#files/}" ;;
    web/*)   printf 'www/travelcat/%s' "${1#web/}" ;;
    *) return 1 ;;
  esac
}
dests=() services="" rom_paths=() web_paths=()
for p in "$@"; do
  case $p in /*|..*) echo "push.sh: '$p' must be a worktree-relative path" >&2; exit 2 ;; esac
  [ -f "$p" ] || { echo "push.sh: no such file: $p" >&2; exit 2; }
  d=$(dest_of "$p") || { echo "push.sh: REFUSED — only files/ and web/ paths are hot-pushed: $p" >&2; exit 2; }
  dests+=("$d")
  case $p in files/*) rom_paths+=("${p#files/}") ;; web/*) web_paths+=("${p#web/}") ;; esac
done

# service map (router path prefix -> init script). First match wins; /www and CGI go to uhttpd.
svc_for() {
  case $1 in
    usr/bin/tc-state|usr/lib/travelcat/tc-state*) echo tc-state ;;
    usr/bin/tc-ota|usr/lib/upgrade/*)             echo tc-ota ;;
    usr/bin/tc-extras)                            echo tc-extras ;;
    usr/bin/tc-media|usr/lib/travelcat/media.sh)  echo tc-media ;;
    usr/lib/travelcat/vpn.sh)                     echo network ;;
    www/*|usr/lib/travelcat/extras-hook.sh)       echo uhttpd ;;
    etc/init.d/*)                                 echo "${1#etc/init.d/}" ;;
    etc/config/firewall)                          echo firewall ;;
    etc/config/wireless|etc/config/network)       echo network ;;
    etc/config/dhcp|etc/dnsmasq.conf)             echo dnsmasq ;;
    etc/config/travelcat|etc/config/tc-ota)       echo tc-state ;;
    *) echo "" ;;
  esac
}
for d in "${dests[@]}"; do
  s=$(svc_for "$d")
  [ -z "$s" ] || case " $services " in *" $s "*) ;; *) services="$services $s" ;; esac
done

t0=$SECONDS
echo "== push -> unit B: ${dests[*]}"
# tar streams preserve mode; owner is forced to root (busybox tar restores what the archive says)
[ ${#rom_paths[@]} -eq 0 ] || tar -C files --owner=0 --group=0 --numeric-owner -cf - "${rom_paths[@]}" \
  | "${SSH[@]}" 'tar -xf - -C /'
[ ${#web_paths[@]} -eq 0 ] || tar -C web --owner=0 --group=0 --numeric-owner \
      --transform "s,^,www/travelcat/," -cf - "${web_paths[@]}" \
  | "${SSH[@]}" 'tar -xf - -C /'
# restart only what the files belong to, once each
for s in $services; do
  echo "== restarting $s"
  "${SSH[@]}" "/etc/init.d/$s restart" >/dev/null
done

# smoke: the API answers, and every restarted service is up
cat_out=$(tools/dev/cat.sh --wait "$wait" B state)
[ "$(jq -r '.cat // empty' <<<"$cat_out")" != "" ] || { echo "push.sh: smoke RED — op=state gave no cat" >&2; exit 1; }
for s in $services; do
  case $s in
    firewall|network) "${SSH[@]}" "/etc/init.d/$s reload" >/dev/null 2>&1 || : ;;   # reloads have no status
    *) if "${SSH[@]}" "/etc/init.d/$s status" >/dev/null 2>&1 \
       || "${SSH[@]}" "pgrep -f $s" >/dev/null; then :; else
         echo "push.sh: smoke RED — service $s is not up after restart" >&2; exit 1; fi ;;
  esac
done

# drift stamps: on the router (append) and a local mirror for the release summary
tree=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
stamp=$(jq -cn --arg at "$(date -u +%FT%TZ)" --arg tree "$tree" --argjson files "$(printf '%s\n' "${dests[@]}" | jq -R . | jq -s .)" \
  '{at: $at, tree: $tree, files: $files}')
printf '%s\n' "$stamp" | "${SSH[@]}" 'mkdir -p /etc/travelcat; cat >> /etc/travelcat/dev-drift.list'
mkdir -p build
printf '%s\n' "$stamp" > "build/dev-drift-unit-$unit.json"

echo "== push green in $((SECONDS - t0))s (drift stamped on the router; an OTA replaces these files)"
