#!/usr/bin/env bash
# reflash.sh — put a built image on the cat BY HAND over ssh, settings kept: the one path that does
# not involve the updater. For a cat whose own updater cannot flash (an image older than the
# hand-off fix), and for a baseline the bench E2E starts from.
#
#   TC_E2E_GO=yes e2e/reflash.sh <image>
#
# Keeps settings (never -n unless TC_E2E_REFLASH_FLAGS says so), so the unit identity, the
# walkthrough flag and the ssh host key survive, and authorized_keys becomes the new image's owner
# key list (FLASH-CHEAT §4). The ssh call that starts the upgrade ends with an error or a drop
# when procd takes the box over: that is normal.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
img=${1:?image file}
guard
[[ -s $img ]] || { say "no image at $img"; exit 1; }
want=$(sha256sum "$img" | cut -d' ' -f1)
ensure_tunnel || { say "!! no path to the cat — not flashing"; exit 1; }
say "unit A now: $(dssh 'echo -n "build="; jq -r .build_id /etc/travelcat/version.json; echo -n " walkthrough_done="; uci -q get travelcat.config.walkthrough_done; echo -n " uptime="; cut -d. -f1 /proc/uptime; echo -n " /tmp free kB="; df -k /tmp | awk "NR == 2 {print \$4}"' | tr '\n' ' ')"
say "copying $(basename "$img") ($(stat -c %s "$img") B) to the cat's /tmp over ssh"
dssh 'cat > /tmp/tc-reflash.bin' < "$img"
got=$(dssh 'sha256sum /tmp/tc-reflash.bin | cut -c1-64')
[[ $got == "$want" ]] || { say "!! sha256 on the cat is $got, the image's is $want — NOT flashing"; dssh 'rm -f /tmp/tc-reflash.bin' || true; exit 1; }
say "sha256 on the cat matches: $want"
if ! dssh "sysupgrade -T /tmp/tc-reflash.bin" > "$LOGDIR/reflash-validator-$TS.log" 2>&1; then
  say "!! the image's own validator refused it — NOT flashing:"; tail -n 5 "$LOGDIR/reflash-validator-$TS.log" | tee -a "$LOG"
  dssh 'rm -f /tmp/tc-reflash.bin' || true
  exit 1
fi
up0=$(cat_uptime)
say "the validator accepted it ($(tail -n 1 "$LOGDIR/reflash-validator-$TS.log"))"
( dssh 'logread -f' > "$LOGDIR/reflash-$TS.log" 2>&1 & ) &   # what the cat says until it goes down
keepmsg="settings kept"; [[ ${TC_E2E_REFLASH_FLAGS:-} == *-n* ]] && keepmsg="SETTINGS WIPED (-n)"
say "sysupgrade -v, $keepmsg — the connection will drop when procd takes over (normal)"
dssh "sysupgrade ${TC_E2E_REFLASH_FLAGS:--v} /tmp/tc-reflash.bin </dev/null" || say "the ssh call ended with rc=$? at the hand-off (expected)"
say "waiting for unit A to go away and come back (a flash and a reboot take minutes)"
away=0; i=0
while ((i < 240)); do
  if reachable; then away=0; else away=$((away + 1)); fi
  ((away >= 15)) && break          # 30 s of silence = the reboot, not a link flap
  i=$((i + 1)); sleep 2
done
say "unit A went away after ~$((i * 2)) s"
close_tunnel
i=0
while ((i < 240)); do
  if reachable; then
    ensure_tunnel >/dev/null 2>&1 || true
    b=$(dssh 'cat /etc/travelcat/version.json' 2>/dev/null) || b=""
    up=$(cat_uptime)
    rebooted_ok=0
    if [[ -n $b ]]; then
      if [[ ! $up0 =~ ^[0-9]+$ ]]; then rebooted_ok=1
      elif [[ $up =~ ^[0-9]+$ ]] && (( up < up0 )); then rebooted_ok=1; fi
    fi
    if ((rebooted_ok)); then
      say "unit A is back after ~$((i * 2)) s on build $(jq -r .build_id <<<"$b") (commit $(jq -r .commit <<<"$b"))"
      say "kept: walkthrough_done=$(dssh 'uci -q get travelcat.config.walkthrough_done') hostname=$(dssh 'uci -q get system.@system[0].hostname') channel=$(dssh 'uci -q get travelcat.config.ota_channel') ota_url=$(dssh 'uci -q get travelcat.config.ota_url')"
      # the image's owner keys had their say in making the tunnel (lib.sh SSHO); this says it per key
      owner_login || { say "!! the cat is up on build $(jq -r .build_id <<<"$b") but no owner key logs in — root SSH is unreachable (FLASH-CHEAT §4)"; close_tunnel; exit 1; }
      close_tunnel
      exit 0
    fi
  fi
  i=$((i + 1)); sleep 2
done
say "!! unit A did not come back within 8 min — recovery: docs/OTA.md §10 (Cudy u-boot TFTP recovery), then reflash again"
exit 1
