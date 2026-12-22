#!/usr/bin/env bash
# simulate-ota.sh — run tc-ota on the build host, inside the image's own userland.
#
# The device under test is the image as built, first-booted by simulate-firstboot.sh's own code;
# its MIPS binaries run under qemu-user in a bubblewrap sandbox, so the updater runs on the image's
# own BusyBox ash (flock, uci, crontab), jq, usign, sha256sum and curl. The channel is a LOCAL MOCK:
# a directory on the host served by python's http.server on loopback, holding releases staged by
# the real publisher code (tools/ota-lib.sh) and signed with the real release key when this host
# has it, else a throwaway pair the sandbox is made to trust. Everything tc-ota touches outside
# itself is a shim that records what it was told — sysupgrade above all — so a scenario asserts
# on the status JSON, on the flash state, on that trace and on the uci the image's own uci wrote.
#
# Also here: what a KEEP-CONFIG upgrade really keeps. The image's own `sysupgrade -b` builds the
# backup archive on a configured device; the archive is unpacked onto a new ROM and that boots
# the way a box boots after an upgrade — every uci-defaults script again on the kept config.
#
# What stays for the bench (docs/OTA.md): procd's teardown when the real sysupgrade hands over,
# the real flash, ntpd firing the hotplug chain, jffs2, the LED.
#
# `install` and `force` are the asked-for pass (tc-ota run --force): what the five gates stop, and the
# two gates that hold whoever asks. `room` is a cat short of memory for the image with the Library and an
# extra running: what the updater stops to make room, and what it starts again when the update does not
# happen. `live` is opt-in: the real channel, mirrored into TC_OTA_CHANNEL_DIR, against the image a cat
# really runs (TRAVELCAT_SIM_IMAGE) — "will tonight's pass take it?" (OTA.md §10).
#
# Usage: tools/simulate-ota.sh [scenario ...]      default: all; `list` names them
# Needs what simulate-firstboot.sh needs, plus python3. Image: $TRAVELCAT_SIM_IMAGE or images/.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=tools/simulate-firstboot.sh
source tools/simulate-firstboot.sh
sim_prologue "$@"
# shellcheck source=tools/ota-lib.sh
. tools/ota-lib.sh
B=$PWD/build/sim-ota
IMG=${TRAVELCAT_SIM_IMAGE:-$PWD/images/travelcat-$OWRT-unit-A-sysupgrade.bin}
ROMFS=(--ro-bind "$B/romfs" /rom)   # what a booted box sees of its new squashfs under the kept files (scenario_keep)
HANDOFF=3   # TC_OTA_HANDOFF_WAIT: the seconds a non-zero `sysupgrade -v` may still turn into an upgrade
RUNENV=(--setenv PATH /tc-sim/shims:/usr/sbin:/usr/bin:/sbin:/bin --setenv LC_ALL C --setenv TC_OTA_JITTER 0
        --setenv TC_OTA_POLL 1 --setenv TC_OTA_HEALTH_WAIT 4 --setenv TC_OTA_HOUR_NOW 03
        --setenv TC_OTA_HANDOFF_WAIT "$HANDOFF" --setenv TC_OTA_INIT_COMM /tc-sim/mock/init-comm
        --setenv TC_OTA_DROPCACHES /tc-sim/mock/drop-caches)   # the kernel's caches are never dropped from a sandbox: the ask lands in the mock
PASS=0; FAIL=0; OUT=; RC=; PORT=; CHAN_PID=; EXTRA=()

ck() {   # ck <label> <got> <want>
  local got=${2%"${2##*[! ]}"} want=${3%"${3##*[! ]}"}   # "a b " from tr reads the same as "a b"
  if [[ $got == "$want" ]]; then PASS=$((PASS + 1)); echo "  PASS $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL $1: got '$got' want '$want'"; fi
}
has() {   # has <label> <substring> — in the last command's output
  if [[ $OUT == *"$2"* ]]; then PASS=$((PASS + 1)); echo "  PASS $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL $1: '$2' not in output"; fi
}
my_build() { jq -r .build_id "$B/pristine/etc/travelcat/version.json"; }
fstate() { jq -r "$1" "$B/root/etc/travelcat/ota-state.json" 2>/dev/null; }   # the flash state, from the host
status() { jq -r "$1" "$B/tmp/run/travelcat/ota.json" 2>/dev/null; }           # what tc-api would serve
sysupgrade_calls() { grep -E '^sysupgrade ' "$B/mock/log" 2>/dev/null | sed 's/^sysupgrade //' | tr '\n' ';'; }

# ---- the device and its shims -----------------------------------------------------------------------------
shim() { printf '%s\n' "$2" > "$B/pristine/tc-sim/shims/$1"; chmod 755 "$B/pristine/tc-sim/shims/$1"; }
stage() {   # says why and RETURNS (1): a helper ends a run only through its caller's own decision. The e2e bench
  local out # sources this file, and while stage exited the shell, the bench's `stage … || { echo … }` never ran
            # and it died in silence (build 202612220230's proof, both attempts)
  [ -f "$IMG" ] || { echo "no image at $IMG — tools/build-image.sh, or set TRAVELCAT_SIM_IMAGE" >&2; return 1; }
  rm -rf "$B"
  extract_rootfs "$IMG" "$B/pristine"   # (which starts from an empty directory)
  mkdir -p "$B/pristine/tc-sim/shims" "$B/pristine/tc-sim/mock"
  cp -a files/. "$B/pristine/"   # what the next build ships in place of the image's copies
  # TC_OTA_AS=<commit>: the device runs that commit's updater pair, /usr/bin/tc-ota and its tc-media — the
  # bytes a cat runs (scenario live, docs/OTA.md §10; and the "before" of scenario room)
  for f in tc-ota tc-media; do
    [ -z "${TC_OTA_AS:-}" ] || { git -C "$OTA_ROOT" show "${TC_OTA_AS}:files/usr/bin/$f" > "$B/pristine/usr/bin/$f"; chmod 755 "$B/pristine/usr/bin/$f"; }
  done
  for k in extras-state.json storage-state.json unit.conf unit.json tls/privkey.pem tls/fullchain.pem; do
    grep -q -x "/etc/travelcat/$k" "$B/pristine/lib/upgrade/keep.d/travelcat" ||   # the overlay ships the state + identity in the keep list
      { echo "overlay keep list lacks /etc/travelcat/$k" >&2; return 1; }
  done
  # the unit's identity is gitignored (whatever the builder baked): read it from the image
  ID_HOST=$(jq -r .hostname "$B/pristine/etc/travelcat/unit.json")
  ID_SSID=$(jq -r .ssid "$B/pristine/etc/travelcat/unit.json")
  ln -sf ../init.d/tc-ota "$B/pristine/etc/rc.d/S11tc-ota"   # what the ImageBuilder does for an overlay init script
  if [ ! -s "$TC_OTA_KEY" ]; then   # no release key here (another host): a throwaway pair, trusted by this sandbox only
    TC_OTA_KEY=$B/test.sec; export TC_OTA_KEY
    ota_usign -G -p "$B/pristine/etc/travelcat/ota.pubkey" -s "$TC_OTA_KEY" -c "simulate-ota throwaway key" >/dev/null
    export TC_OTA_PUBKEY=$B/pristine/etc/travelcat/ota.pubkey
  fi
  prepare_inputs; guest_boot "" "" 1 0 > "$B/guest-boot.sh"   # this tree's overlay is on it: its clock and schema are enforced
  out=$(run_guest "$B/pristine" "$B/guest-boot.sh") || true
  echo "== first boot of the image with this overlay (simulate-firstboot.sh's own checks): $(echo "$out" | tail -n 1)"
  echo "$out" | grep -E '^  FAIL' || true
  # TC_OTA_OLDER_IMAGE=1: the image is one that shipped before this tree (scenario `live` puts a cat's real image
  # under the updater). This tree's first-boot checks are not that image's — they are said, and the run goes on.
  if ! echo "$out" | tail -n 1 | grep -q 'fail=0$' && [[ ${TC_OTA_OLDER_IMAGE:-} != 1 ]]; then echo "first boot failed — fix that first" >&2; return 1; fi
  shim sysupgrade '#!/bin/sh
# Records what tc-ota asked for. `-T` is the validator: fails when mock/sysupgrade-test says fail,
# lingers while mock/sysupgrade-slow exists (for the lock). What the real call answers is what procd
# made of the hand-off, as mock/sysupgrade-start says. fail = sysupgrade gave up before the hand-off
# (a check of its own, the settings backup); refused = procd answered with an error and the box goes
# on; taken-error = procd took it: it stops ubusd first, so the call dies "Connection failed", and
# pid 1 is upgraded (mock/init-comm) — at once, or on the updater'"'"'s next second while
# mock/sysupgrade-taken-late exists; lost = the call died and nothing started. Nothing = 0, procd took it.
M=/tc-sim/mock
echo "sysupgrade $*" >> "$M/log"
case " $* " in
*" -T "*) [ -f "$M/sysupgrade-slow" ] && sleep 8; [ "$(cat "$M/sysupgrade-test" 2>/dev/null)" != fail ] ;;
*) case "$(cat "$M/sysupgrade-start" 2>/dev/null)" in
   fail) exit 1 ;;
   refused)
   	echo "Sat Oct 17 22:18:05 2026 upgrade: Commencing upgrade. Closing all shell sessions."
   	echo "{ \"error\": \"Firmware image is invalid\" }"; echo "Command failed: Not supported"; exit 1 ;;
   taken-error|lost)
   	echo "Sat Oct 17 22:18:05 2026 upgrade: Commencing upgrade. Closing all shell sessions."
   	echo "Command failed: Connection failed"
   	: > "$M/ubus-dead"
   	[ "$(cat "$M/sysupgrade-start")" = taken-error ] && [ ! -f "$M/sysupgrade-taken-late" ] && echo upgraded > "$M/init-comm"
   	exit 1 ;;
   esac ;;
esac'
  shim logger '#!/bin/sh
echo "log: $*" >> /tc-sim/mock/log'
  shim ubus '#!/bin/sh
# netifd: what network.wireless status answers (mock/ubus/wireless.json). procd: `system board`
# answers as long as ubusd lives — not once procd has stopped it for an upgrade (mock/ubus-dead).
M=/tc-sim/mock
while [ $# -gt 0 ]; do case $1 in -t) shift 2 ;; -*) shift ;; *) break ;; esac; done
case "$1 $2" in
"call network.wireless") exec cat "$M/ubus/wireless.json" 2>/dev/null ;;
"call system board") [ -e "$M/ubus-dead" ] && exit 4; echo "{}"; exit 0 ;;   # procd answers until it stops ubusd
esac
exit 4'
  shim nslookup '#!/bin/sh
[ "$(cat /tc-sim/mock/dns 2>/dev/null)" = fail ] && exit 1
echo "Name:      travel.cat"
echo "Address 1: 192.168.77.1"'
  shim curl '#!/bin/sh
# The app is not served in this sandbox: travel.cat and tc-api answer from mock flags (app/api =
# down). Everything else — the channel — is the image'"'"'s real curl, on the real wire.
M=/tc-sim/mock out= url= next=
for a in "$@"; do
	case $a in -o) next=out ;; -*) ;; *) case $next in out) out=$a; next= ;; *) url=$a ;; esac ;; esac
done
case $url in
http://127.0.0.1/travelcat/)
	[ "$(cat "$M/app" 2>/dev/null)" = down ] && { printf 503; exit 0; }
	[ -n "$out" ] && printf "<html>app</html>" > "$out"; printf 200 ;;
http://*:8081/*) printf 207 ;;   # the Library listener (tc-media asks whether /dav answers): not served here, and never asked of the LAN
*cgi-bin/tc-api*)
	[ "$(cat "$M/api" 2>/dev/null)" = down ] && { printf 503; exit 0; }
	if [ -n "$out" ]; then printf 200; else printf "{\"state\":\"OFFLINE\"}"; fi ;;
*) [ -f "$M/slow-channel" ] && sleep 2; [ -f "$M/slow-image" ] && set -- --limit-rate 1M "$@"   # slow-channel: the channel takes its time (a status is watched meanwhile);
   exec /usr/bin/curl "$@" ;;                                                   # slow-image: the image comes in at 1 MiB/s (a pass to be stopped mid-download)
esac'
}

# ---- the mock channel -------------------------------------------------------------------------------------
channel() {   # the channel: a static tree on loopback, served by python. Prints its base url.
  # Called in a substitution, so everything the scenarios need later goes through files.
  local port=$(( 30000 + RANDOM % 20000 )) i
  mkdir -p "$B/channel"; echo "$port" > "$B/channel.port"
  nohup python3 -m http.server "$port" --bind 127.0.0.1 --directory "$B/channel" >/dev/null 2>&1 &
  echo $! > "$B/channel.pid"
  # (no trap here: this runs in a substitution, and an EXIT trap would fire at the substitution's end —
  # taking simulate-firstboot.sh's binfmt_misc unmount with it. The runner sets the trap.)
  for ((i = 0; i < 100; i++)); do curl -s -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.1; done
  echo "http://127.0.0.1:$port"
}
port() { cat "$B/channel.port"; }
release() {   # release <build-id|0> <notes> -> the staged dir; 0 = the image's own stamp
  local id=${1:-0}; [ "$id" != 0 ] || id=$(my_build)
  local dir=$B/channel/v$id
  TC_OTA_BUILD_ID=$1 TC_OTA_URL="http://127.0.0.1:$(port)" ota_stage_release "$dir" "${2:-A test release}" "$IMG"
  echo "$dir"
}
point() {   # point <release-dir> <channel>: the channel hands out this manifest
  mkdir -p "$B/channel/$2"; cp "$1/manifest.json" "$B/channel/$2/latest.json"; cp "$1/manifest.json.sig" "$B/channel/$2/latest.json.sig"
}

# ---- driving the device -----------------------------------------------------------------------------------
fresh() {   # a configured cat, as it stands after the walkthrough: fresh tmpfs, nothing in flight
  rm -rf "$B/root" "$B/tmp" "$B/mock"; cp -a "$B/pristine" "$B/root"
  mkdir -p "$B/tmp/run/travelcat/cmd" "$B/mock/ubus"
  : > "$B/mock/log"; ap_up
  echo procd > "$B/mock/init-comm"             # who pid 1 is, until procd hands the box to the flash
  touch "$B/tmp/run/travelcat/ntp.synced"      # ntpd fired the hotplug chain
  echo '{"state":"ONLINE"}' > "$B/tmp/run/travelcat/state.json"
  rm -rf "$B/tmp/travelcat-ota"
}
reboot() {   # a reboot: tmpfs is gone, the flash (root) is not. $1 = the build that came up.
  rm -rf "$B/tmp"; mkdir -p "$B/tmp/run/travelcat/cmd"   # the engine is up again by the time postboot looks
  echo '{"state":"ONLINE"}' > "$B/tmp/run/travelcat/state.json"
  echo procd > "$B/mock/init-comm"; rm -f "$B/mock/ubus-dead"   # pid 1 is procd again, ubusd with it
  if [ -n "${1:-}" ]; then
    jq ".build_id = $1" "$B/root/etc/travelcat/version.json" > "$B/v.json"; mv -f "$B/v.json" "$B/root/etc/travelcat/version.json"
  fi
}
logged() { grep -q -F -- "$1" "$B/mock/log"; }
log_count() { grep -c -F -- "$1" "$B/mock/log" || true; }   # the skip lines stay in the log across a scenario's gates
wireless_fixture() {   # wireless_fixture <radio0-up> <radio1-up> <ap-disabled> <interfaces> — real netifd 25.12 shape:
  # an array of radios (the radio has up); its interfaces carry config/ifname/section/stations/vlans
  # and NO up key (only the radio is up).
  jq -n --arg ssid "$ID_SSID" --argjson r0 "$1" --argjson r1 "$2" --argjson off "$3" --argjson n "$4" '
    def radio($name; $up; $ord; $idx):
      {radio: $name, up: $up, pending: false,
       interfaces: (if $n > 0 then [{section: ("default_" + $name), ifname: ("phy" + ($idx|tostring) + "-ap0"),
                                    config: ({mode: "ap", ssid: $ssid} + (if $off then {disabled: true} else {} end)),
                                    stations: [], vlans: []}] else [] end)};
    [radio("radio0"; $r0; "0"; 0), radio("radio1"; $r1; "1"; 1)]' > "$B/mock/ubus/wireless.json"
}
ap_up() { wireless_fixture true true false 1; }
ap_one_down() { wireless_fixture true false false 1; }
ap_down() { wireless_fixture false false false 1; }
ap_disabled() { wireless_fixture true true true 1; }
ap_no_interface() { wireless_fixture true true false 0; }
guestscript() {   # guestscript <tag> <script-text|@file>: what procd hands a booting box, then the script
  local tag=$1 body=$2
  { echo 'umask 022; mkdir -p /tmp/sysinfo /tmp/.uci /var/run /var/lock /var/log /var/tmp /tmp/travelcat-ota 2>/dev/null; chmod 0700 /tmp/.uci'
    echo 'echo cudy,tr1200-v1 > /tmp/sysinfo/board_name'
    if [[ $body == @* ]]; then cat "${body#@}"; else printf '%s\n' "$body"; fi
    echo 'echo "rc=$?"'; } > "$B/guest.$tag.sh"
  echo "$B/guest.$tag.sh"
}
on_box() {   # on_box <root> <guest-script> [bwrap options…] -> output, last line rc=<status>
  sandbox "$1" "$2" --bind "$B/tmp" /tmp --bind "$B/mock" /tc-sim/mock "${RUNENV[@]}" "${EXTRA[@]}" "${@:3}" 2>&1 || true
}
guest() {   # guest <shell command> [bwrap options…]: OUT = output, RC = status, on the box under test
  local script; script=$(guestscript cmd "$1")
  OUT=$(on_box "$B/root" "$script" "${@:2}")
  RC=${OUT##*rc=}; OUT=${OUT%rc=*}; OUT=${OUT%$'\n'}
}
run_script() {   # run_script <root> <script file> [bwrap options…]
  local script; script=$(guestscript run "@$2")
  OUT=$(on_box "$1" "$script" "${@:3}")
  RC=${OUT##*rc=}; OUT=${OUT%rc=*}; OUT=${OUT%$'\n'}
}
ota() {   # ota <tc-ota arguments…>: the updater exactly as cron or the engine runs it
  guest "/usr/bin/tc-ota $*"
}

device_url() { guest "uci set travelcat.config.ota_url=$1; uci commit travelcat; chmod 0644 /etc/config/travelcat"; }
flags() { grep -E '^sysupgrade ' "$B/mock/log" 2>/dev/null | tr ' ' '\n' | grep -E '^-[a-zA-Z]*[nF]$' | tr '\n' ' '; }

# ---- scenarios ---------------------------------------------------------------------------------------------
scenario_cron() {   # the nightly line: the quiet hour, a minute of the cat's own, never two lines
  fresh; ota cron; guest 'crontab -l'
  ck "one nightly line inside the quiet hour" "$(echo "$OUT" | grep -c -E '^[0-9]{2} 03 \* \* \* /usr/bin/tc-ota run$')" 1
  local first=$OUT
  ota cron; guest 'crontab -l'
  ck "every later boot finds it and writes nothing" "$OUT" "$first"
  EXTRA=(--setenv TC_OTA_HOUR 4); ota cron; guest 'crontab -l'; EXTRA=()
  ck "a changed quiet hour moves the line" "$(echo "$OUT" | grep -c -E '^[0-9]{2} 04 \* \* \* /usr/bin/tc-ota run$')" 1
  ck "…and there is still exactly one" "$(echo "$OUT" | grep -c 'tc-ota run')" 1
}

scenario_check() {   # asking the channel: signature, board, order, reachability. Never installs.
  local base rel new=$(( $(my_build) + 100 ))
  fresh; base=$BASE; device_url "$base"
  rel=$(release "$new" "New and shiny"); point "$rel" stable
  ota check
  ck "check exits 0" "$RC" 0
  ck "the offer is on show: build, version, size" "$(jq -r '[.available.build_id, .available.version, .available.size] | join(" ")' "$B/tmp/run/travelcat/ota.json")" \
     "$new 1.0.0 $(stat -c %s "$IMG")"
  ck "release notes travel with it" "$(status .available.notes)" "New and shiny"
  ck "outcome" "$(status .outcome)" update-available
  ck "who and how" "$(jq -c '{supported, auto, channel, unit, busy, current: .current.build_id}' "$B/tmp/run/travelcat/ota.json")" \
     "{\"supported\":true,\"auto\":true,\"channel\":\"stable\",\"unit\":\"A\",\"busy\":null,\"current\":$(my_build)}"
  ck "checked <when> is on record" "$(jq -r '.last_check > 1760000000' "$B/root/etc/travelcat/ota-state.json")" true
  ck "a check never reaches sysupgrade" "$(sysupgrade_calls)" ""
  ck "…and never downloads the image" "$([ -e "$B/tmp/travelcat-ota" ] && echo yes || echo no)" no
  ck "the offer is remembered on flash (it outlives a reboot)" "$(fstate .seen.build_id)" "$new"
  reboot
  ck "a reboot empties tmpfs: no status until someone asks" "$([ -e "$B/tmp/run/travelcat/ota.json" ] && echo yes || echo no)" no
  ota status
  ck "…and the first ask rebuilds it from flash, offer included" "$(status '.available.build_id, .outcome' | tr '\n' ' ')" "$new update-available"
  ota status
  ck "…and the status file exists again" "$([ -s "$B/tmp/run/travelcat/ota.json" ] && echo yes || echo no)" yes

  fresh; device_url "$base"
  point "$rel" stable; sed -i 's/"version": "[^"]*"/"version": "9.9.9"/' "$B/channel/stable/latest.json"   # bytes changed after signing
  ota check
  ck "a tampered manifest: outcome failed" "$(status .outcome)" failed
  ck "…one calm sentence" "$(status .problem)" "The update channel did not pass its security check. Nothing was changed."
  ck "…nothing on offer" "$(status '.available, .problem != null' | tr '\n' ' ')" "null true"
  ck "…sysupgrade untouched" "$(sysupgrade_calls)" ""

  fresh; device_url "$base"
  ota_usign -G -p "$B/other.pub" -s "$B/other.sec" -c "someone else" >/dev/null
  ota_usign -S -s "$B/other.sec" -m "$rel/manifest.json" -x "$B/channel/stable/latest.json.sig" >/dev/null
  cp "$rel/manifest.json" "$B/channel/stable/latest.json"
  ota check
  ck "a manifest signed by another key is refused" "$(status .outcome)" failed
  ck "…and shows no offer" "$(status .available)" null

  fresh; device_url "$base"
  jq '.board = "other,vendor"' "$rel/manifest.json" > "$B/channel/stable/latest.json"
  ota_usign -S -s "$TC_OTA_KEY" -m "$B/channel/stable/latest.json" -x "$B/channel/stable/latest.json.sig" >/dev/null
  ota check
  ck "a correctly signed manifest for another board is refused" "$(status '.outcome, .available' | tr '\n' ' ')" "failed null"

  fresh; device_url "$base"
  jq '.min_build = 999999999999' "$rel/manifest.json" > "$B/channel/stable/latest.json"
  ota_usign -S -s "$TC_OTA_KEY" -m "$B/channel/stable/latest.json" -x "$B/channel/stable/latest.json.sig" >/dev/null
  ota check
  ck "too far behind for this update: says so, offers nothing" "$(status '.outcome, .problem' | tr '\n' ' ')" "failed This cat is too far behind to update itself. Ask the person who gave you Travel Cat to update it for you."
  # …and whoever the identity names is who it says (DESIGN §5): a dead end is never a person-less one
  jq '.support = "Aunt Robin (call or text 555-0100)"' "$B/root/etc/travelcat/unit.json" > "$B/unit.json" && mv -f "$B/unit.json" "$B/root/etc/travelcat/unit.json"
  ota check
  ck "…with a support contact in the identity, the sentence names that person and how to reach them" "$(status .problem)" "This cat is too far behind to update itself. Ask Aunt Robin (call or text 555-0100) to update it for you."
  jq 'del(.support)' "$B/root/etc/travelcat/unit.json" > "$B/unit.json" && mv -f "$B/unit.json" "$B/root/etc/travelcat/unit.json"

  fresh; device_url "http://127.0.0.1:$(( $(port) + 1 ))"; point "$rel" stable
  ota check
  ck "no uplink is not an error" "$(status '.outcome, .problem, .available' | tr '\n' ' ')" "unreachable null null"

  fresh; device_url "http://192.0.2.1:80"
  ota check
  ck "a plain-http channel off loopback is refused before any fetch" "$(logged 'is not https' && echo yes || echo no)" yes
  ck "…and nothing was checked" "$(fstate '.last_check, .outcome' | tr '\n' ' ')" "null null"

  fresh; device_url "$base"
  rel=$(release 0 "Same build"); point "$rel" stable
  ota check
  ck "the running build is up to date" "$(status '.outcome, .available' | tr '\n' ' ')" "up-to-date null"
  rel=$(release $(( $(my_build) - 50 )) "An old build"); point "$rel" stable
  ota check
  ck "an older build on the channel is not an update (no downgrades)" "$(status '.outcome, .available' | tr '\n' ' ')" "up-to-date null"
  ck "…and nothing was flashed for it" "$(sysupgrade_calls)" ""
}

scenario_install() {   # the asked-for pass: gates 4 and 5, then the flash itself
  local base rel new=$(( $(my_build) + 100 )) img
  fresh; base=$BASE; device_url "$base"
  rel=$(release "$new"); point "$rel" stable
  ota run --force
  ck "sysupgrade: validate, then flash" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "settings kept: never -n, never -F" "$(flags)" ""
  ck "the update is in flight, on flash: target from boots rollback" "$(fstate '.pending | [.target, .from, .boots, .rollback] | join(" ")')" "$new $(my_build) 0 false"
  ck "the status says installing" "$(status .busy)" installing
  ck "the engine's flag is up (rapid LED, update.running)" "$([ -e "$B/tmp/run/travelcat/update.running" ] && echo yes || echo no)" yes

  fresh; device_url "$base"; rel=$(release $(( new + 1 ))); point "$rel" stable
  img=$(ls "$rel"/travelcat-*.bin); printf 'x' | dd of="$img" bs=1 seek=1000 conv=notrunc 2>/dev/null
  ota run --force
  ck "an image that is not what was signed (sha256) never reaches sysupgrade" "$(sysupgrade_calls)" ""
  ck "…outcome and sentence" "$(status '.outcome, .problem' | tr '\n' ' ')" "failed The update file did not match what was signed. Nothing was changed."
  ck "…nothing in flight, no flag" "$(fstate .pending)$( [ -e "$B/tmp/run/travelcat/update.running" ] && echo flag)" "null"
  ck "…the bad file is gone" "$([ -e "$B/tmp/travelcat-ota" ] && echo yes || echo no)" no

  fresh; device_url "$base"; rel=$(release $(( new + 2 ))); point "$rel" stable
  img=$(ls "$rel"/travelcat-*.bin); truncate -s -1 "$img"
  ota run --force
  ck "a short download (size) never reaches sysupgrade" "$(sysupgrade_calls)$(status .outcome)" "failed"

  fresh; device_url "$base"; rel=$(release $(( new + 3 ))); point "$rel" stable; echo fail > "$B/mock/sysupgrade-test"
  ota run --force
  ck "the image's own validator refusing it means no flash" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;"
  ck "…outcome and sentence" "$(status '.outcome, .problem' | tr '\n' ' ')" "failed This cat cannot take that update. Nothing was changed."
  ck "…nothing in flight" "$(fstate .pending)" null

  fresh; device_url "$base"; rel=$(release $(( new + 4 ))); point "$rel" stable; echo fail > "$B/mock/sysupgrade-start"
  ota run --force
  ck "sysupgrade giving up before the hand-off is a refusal: no marker survives it" "$(fstate .pending)" null
  ck "…outcome and sentence" "$(status '.outcome, .problem' | tr '\n' ' ')" "failed The update could not start. Nothing was changed."
  ck "…the flag is down again" "$([ -e "$B/tmp/run/travelcat/update.running" ] && echo yes || echo no)" no
  ck "…said at once: no second spent waiting for an upgrade that is not coming" "$(grep -c '^sleep ' "$B/mock/log")" 0

  fresh; device_url "$base"; rel=$(release $(( new + 5 ))); point "$rel" stable
  printf 'MemAvailable: 1000 kB\n' > "$B/mock/meminfo"
  EXTRA=(--setenv TC_OTA_MEMINFO /tc-sim/mock/meminfo); ota run --force; EXTRA=()
  ck "not enough RAM for the image: nothing is downloaded" "$(sysupgrade_calls)$(status .problem)" "Not enough free memory to update right now. Nothing was changed."

  fresh; device_url "$base"; rel=$(release $(( new + 6 ))); point "$rel" stable; ota status >/dev/null
  jq --argjson b "$(( new + 6 ))" '.blocked += [$b]' "$B/root/etc/travelcat/ota-state.json" > "$B/s.json"; mv -f "$B/s.json" "$B/root/etc/travelcat/ota-state.json"
  ota run --force
  ck "a build rolled back before is never installed again" "$(sysupgrade_calls)$(status .problem)" "That update was withdrawn. This cat stays on the previous version until a newer one arrives."
  ota "unblock" "$(( new + 6 ))"; ota run --force
  ck "…until the owner unblocks it" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"

  fresh; device_url "$base"; rm "$B/root/etc/travelcat/unit.json"; point "$rel" stable
  ota run --force
  ck "a cat without identity does not update itself" "$(status '.supported, .outcome' | tr '\n' ' ')$(sysupgrade_calls)" "false failed"
}

# ---- making room for an update (scenario room) -------------------------------------------------------------
# What /proc/meminfo and df say is the mock's (TC_OTA_MEMINFO, a df shim for /tmp): a stub daemon lets its KiB
# go when it is stopped and takes them back when it starts. The Library's four services are init-script stubs
# tc-media starts and stops for real, on a mounted stick (TC_SIM_MOUNTS). The extras are two bundles: `tv`, with
# a worker its engine.sh stops when asked to quiesce (docs/OTA.md §5.1), and `demo`, from before that verb
# existed — it answers as every bundle does to an op that is not its own.
room_mem() { printf 'MemAvailable: %s kB\n' "$1" > "$B/mock/meminfo"; }   # what /proc/meminfo says, in KiB
room_trace() {   # what the extras and the Library's services were told, in order
  grep -E '^(demo|tv|odd) |^(ksmbd|lighttpd|wsdd2|minidlna) (start|stop)$' "$B/mock/log" 2>/dev/null | tr '\n' ';'
}
room_said() { grep -F -- "log: -t tc-ota $1" "$B/mock/log" 2>/dev/null | sed 's/^log: -t tc-ota //' | tr '\n' ';'; }
room_state() {   # the Library as tc-media keeps it: the markers of what is up, and whether a pass has it quiet
  local m; m=$(ls "$B/tmp/run/travelcat/media.svc/" 2>/dev/null | sort | tr '\n' ' '); m=${m% }
  printf '%s/%s' "${m:-none}" "$([ -e "$B/tmp/run/travelcat/media.quiesced" ] && echo quiet || echo noquiet)"
}
room_wait() {   # room_wait <a line of the log> -> yes once it is there: what follows the updater comes a moment later
  local i; for i in $(seq 1 200); do grep -q -F -- "$1" "$B/mock/log" 2>/dev/null && break; sleep 0.2; done
  grep -q -F -- "$1" "$B/mock/log" 2>/dev/null && echo yes || echo no
}
room_on() {   # on the device as it stands: the Library's services are up on a mounted stick, and two extras are installed
  local svc daemon rss x
  mkdir -p "$B/tmp/run/travelcat/media.svc" "$B/root/srv/media" "$B/root/tc-sim/shims" "$B/mock/pids"
  printf '/dev/sda1 /srv/media ext4 rw,noatime 0 0\n' > "$B/mock/mounts"
  for svc in ksmbd:ksmbd.mountd:500 lighttpd:lighttpd:900 wsdd2:wsdd2:300 minidlna:minidlnad:700; do
    IFS=: read -r svc daemon rss <<<"$svc"
    : > "$B/tmp/run/travelcat/media.svc/$svc"
    cat > "$B/root/etc/init.d/$svc" <<EOF
#!/bin/sh
# $svc: a Library daemon on the bench. tc-media starts and stops it through this script, as on a cat
M=/tc-sim/mock
case "\$1" in
start) /tc-sim/mock/mem -$rss; mkdir -p "\$M/pids"; : > "\$M/pids/$daemon"; echo "$svc start" >> "\$M/log" ;;
stop)  /tc-sim/mock/mem +$rss; rm -f "\$M/pids/$daemon"; echo "$svc stop" >> "\$M/log" ;;
esac
EOF
    chmod 755 "$B/root/etc/init.d/$svc"
  done
  cat > "$B/mock/mem" <<'EOF'
#!/bin/sh
# mem <KiB>: what /proc/meminfo says moves by this much — a stopped thing lets its memory go
m=/tc-sim/mock/meminfo
awk -v d="$1" '/^MemAvailable:/ { printf "MemAvailable: %d kB\n", $2 + d; next } { print }' "$m" > "$m.tmp" && mv -f "$m.tmp" "$m"
EOF
  for x in tv demo; do mkdir -p "$B/root/usr/lib/travelcat/extras/$x"; done
  cat > "$B/root/usr/lib/travelcat/extras/tv/engine.sh" <<'EOF'
#!/bin/sh
# an extra with a worker, as the contract has it since the updater began asking (docs/OTA.md §5.1): asked to
# quiesce, it stops the worker and lets its memory go; asked to resume, it takes the worker back
case "$1" in
quiesce) echo "tv quiesce" >> /tc-sim/mock/log; /tc-sim/mock/mem +1500 ;;
resume)  echo "tv resume" >> /tc-sim/mock/log;  /tc-sim/mock/mem -1500 ;;
*) exit 2 ;;
esac
EOF
  cat > "$B/root/usr/lib/travelcat/extras/demo/engine.sh" <<'EOF'
#!/bin/sh
# an extra from before that contract: an op that is not its own is refused, as the engine's own hook refuses it
echo "demo $1: not offered" >> /tc-sim/mock/log
exit 2
EOF
  printf '%s\n' '{"schema":1,"installed":{"tv":{"version":"1.0.0"},"demo":{"version":"1.0.0"}},"seen":null,"seen_at":null,"last_check":null,"outcome":null,"problem":null,"action":null}' \
    > "$B/root/etc/travelcat/extras-state.json"
  cat > "$B/root/tc-sim/shims/pidof" <<'EOF'
#!/bin/sh
# pidof: a Library daemon is alive while its stub left a pid file (the image's own would look at this host's processes)
M=/tc-sim/mock found=""
for n in "$@"; do [ -e "$M/pids/$n" ] && found="$found 1234"; done
[ -n "$found" ] && echo "$found" || exit 1
EOF
  cat > "$B/root/tc-sim/shims/lighttpd" <<'EOF'
#!/bin/sh
# lighttpd: tc-media asks it whether the config it wrote loads (-tt). The daemon itself is its init-script stub's
echo "lighttpd $*" >> /tc-sim/mock/log
[ "$1" = -tt ] && exit 0
exit 1
EOF
  cat > "$B/root/tc-sim/shims/df" <<'EOF'
#!/bin/sh
# df: what /tmp has free is the mock's figure (mock/tmpfree, KiB); every other path is the real df's
case "$*" in
*'/tmp') printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\nmock 1000000 0 %s 0%% /tmp\n' "$(cat /tc-sim/mock/tmpfree)" ;;
*) exec /bin/df "$@" ;;
esac
EOF
  chmod 755 "$B/mock/mem" "$B/root/tc-sim/shims/"{pidof,lighttpd,df} "$B/root/usr/lib/travelcat/extras/"*/engine.sh
  echo 100000 > "$B/mock/tmpfree"
  EXTRA=(--setenv TC_OTA_MEMINFO /tc-sim/mock/meminfo --setenv TC_SIM_MOUNTS /tc-sim/mock/mounts --setenv TC_MEDIA_LIGHTTPD_SETTLE 1)
}

room_odd() {   # a third bundle: it quiesces, and then cannot resume
  mkdir -p "$B/root/usr/lib/travelcat/extras/odd"
  cat > "$B/root/usr/lib/travelcat/extras/odd/engine.sh" <<'EOF'
#!/bin/sh
# an extra that quiesces and then fails to resume: the updater has to say so
case "$1" in
quiesce) echo "odd quiesce" >> /tc-sim/mock/log; /tc-sim/mock/mem +100 ;;
resume)  echo "odd resume: failed" >> /tc-sim/mock/log; /tc-sim/mock/mem -100; exit 1 ;;
*) exit 2 ;;
esac
EOF
  chmod 755 "$B/root/usr/lib/travelcat/extras/odd/engine.sh"
  jq '.installed.odd = {version: "1.0.0"}' "$B/root/etc/travelcat/extras-state.json" > "$B/x.json" && mv -f "$B/x.json" "$B/root/etc/travelcat/extras-state.json"
}
room_starts() { grep -c -E '^(ksmbd|lighttpd|wsdd2|minidlna) start$' "$B/mock/log" 2>/dev/null; }
room_pass() {   # the asked-for pass in the background, on a channel that hands the image over slowly: the state a kill lands in.
  local script i   # -> PASSPID; returns once the Library is stopped for it
  touch "$B/mock/slow-image"
  script=$(guestscript kill '/usr/bin/tc-ota run --force & p=$!; echo $p > /tc-sim/mock/ota.pid; wait $p; echo "pass rc=$?"')
  on_box "$B/root" "$script" > "$B/pass.out" 2>&1 &
  PASSPID=$!
  for i in $(seq 1 200); do grep -q -F -- 'tc-ota room: the Library' "$B/mock/log" 2>/dev/null && break; sleep 0.1; done
}
room_kill() {   # room_kill <signal>: the updater's own process, while its part of the image is still coming in
  local sig=$1 pid i
  for i in $(seq 1 300); do [ "$(stat -c %s "$B/tmp/travelcat-ota/image.bin.part" 2>/dev/null || echo 0)" -gt 65536 ] && break; sleep 0.1; done   # $IMG.part
  pid=$(cat "$B/mock/ota.pid" 2>/dev/null)
  case "$pid" in ''|*[!0-9]*) echo "  (no updater pid in the mock)" >&2; return 1 ;; esac
  grep -q -a 'tc-ota' "/proc/$pid/cmdline" 2>/dev/null || { echo "  (pid $pid is not an updater)" >&2; return 1; }
  kill -"$sig" "$pid"
}

scenario_room() {   # short of memory with the Library and an extra running: the updater makes room, politely, and gives it back (docs/OTA.md §3.2)
  local base rel new=$(( $(my_build) + 100 )) size need tmpneed stopped="minidlna stop;lighttpd stop;wsdd2 stop;ksmbd stop;"
  size=$(stat -c %s "$IMG"); need=$(( 16384 + size / 1024 )); tmpneed=$(( 2048 + size / 1024 ))   # the gate, as tc-ota holds it
  fresh; base=$BASE; device_url "$base"; rel=$(release "$new"); point "$rel" stable

  # 2000 KiB short. The extra lets 1500 go — not enough, so the Library is asked too — and its services 2400
  fresh; device_url "$base"; room_on; room_mem $(( need - 2000 ))
  ota run --force
  ck "the extras are asked first: one without the verb says so, the one with a worker quiesces — then the Library's services stop, as tc-media stops them" \
     "$(room_trace)" "demo quiesce: not offered;tv quiesce;$stopped"
  ck "…looking again after each: the extra's KiB were not enough and the Library's were, so the caches were left alone" "$(room_said 'room:')" \
     "room: RAM $(( need - 2000 )) of $need KiB, /tmp 100000 of $tmpneed KiB: making room;room: demo does not offer quiesce (2);room: tv quiesced;\
room: RAM $(( need - 500 )) of $need KiB, /tmp 100000 of $tmpneed KiB: after the extras;room: the Library's services are stopped;\
room: RAM $(( need + 1900 )) of $need KiB, /tmp 100000 of $tmpneed KiB: after the Library;"
  ck "the gate passes: the image is validated and flashed, settings kept" "$(sysupgrade_calls)$(flags)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "…in flight on flash, the status says installing" "$(fstate '.pending | [.target, .from] | join(" ")') $(status .busy)" "$new $(my_build) installing"
  ck "a taken update gives nothing back — the reboot brings everything up: nothing was resumed" "$(room_said 'given back')$(grep -c -E '^(tv resume|log: -t tc-media library quiet over)' "$B/mock/log")" "0"
  ck "…the Library is left quiet for it" "$(room_state)" "none/quiet"
  sleep 4   # longer than either watcher's look
  ck "a taken update leaves update.running up: both watchers stand down — the reboot is what brings it all back" \
     "$(room_trace | sed 's/.*ksmbd stop;//') $(room_state) $(room_said 'given back')" " none/quiet "

  # short beyond any of it: all three steps, the gate holds, the sentence says what was tried — and everything is back
  fresh; device_url "$base"; room_on; room_mem $(( need - 100000 ))
  cp "$B/root/etc/config/travelcat" "$B/travelcat.before"; cp "$B/root/etc/config/fstab" "$B/fstab.before"
  ota run --force
  ck "still short after all three steps, in order — and everything started again before the updater returns" "$(room_trace)" \
     "demo quiesce: not offered;tv quiesce;${stopped}tv resume;ksmbd start;wsdd2 start;lighttpd start;minidlna start;"
  ck "…the kernel's own caches were the last thing asked for" "$(cat "$B/mock/drop-caches" 2>/dev/null)" 3
  ck "…nothing downloaded, nothing flashed, and the sentence says what was tried" "$(sysupgrade_calls)$(status '.outcome, .problem' | tr '\n' ' ')" \
     "failed Not enough free memory to update right now, even after pausing the Library and your extras. Nothing was changed."
  ck "…the Library as it was, the status quiet again" "$(room_state) $(status .busy)" "ksmbd lighttpd minidlna wsdd2/noquiet null"
  ck "…the stick never unmounted, and not one stored setting moved" \
     "$(cmp -s "$B/travelcat.before" "$B/root/etc/config/travelcat" && cmp -s "$B/fstab.before" "$B/root/etc/config/fstab" && echo same || echo moved)" same

  # /tmp short with RAM to spare: the Library's services keep nothing there (their files are on the stick), so it is left alone
  fresh; device_url "$base"; room_on; room_mem $(( need + 5000 )); echo $(( tmpneed - 1 )) > "$B/mock/tmpfree"
  ota run --force
  ck "/tmp short is not the Library's to fill: the extras are asked, the Library is not stopped" "$(room_trace)" "demo quiesce: not offered;tv quiesce;tv resume;"
  ck "…the caches are dropped all the same, and the gate still holds" "$(cat "$B/mock/drop-caches" 2>/dev/null) $(sysupgrade_calls)$(status .problem)" \
     "3 Not enough free memory to update right now, even after pausing your extras. Nothing was changed."
  ck "…the sentence names only what was tried; the Library never went quiet" "$(room_state)" "ksmbd lighttpd minidlna wsdd2/noquiet"

  # room made, and then procd refuses the hand-off: the refusal stands — with everything back before the updater returns
  fresh; device_url "$base"; room_on; room_mem $(( need - 2000 )); echo fail > "$B/mock/sysupgrade-start"
  ota run --force
  ck "validated, and the hand-off refused: outcome and sentence at once" "$(sysupgrade_calls)$(status '.outcome, .problem, .busy' | tr '\n' ' ')" \
     "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;failed The update could not start. Nothing was changed. null"
  ck "…nothing in flight, no flag" "$(fstate .pending)$([ -e "$B/tmp/run/travelcat/update.running" ] && echo flag)" null
  ck "…the extra asked back and the Library up again, as it was" "$(room_trace) $(room_state)" \
     "demo quiesce: not offered;tv quiesce;${stopped}tv resume;ksmbd start;wsdd2 start;lighttpd start;minidlna start; ksmbd lighttpd minidlna wsdd2/noquiet"

  # the way back needs the same room: a rollback that is short makes it the same way, and one procd refuses gives it back
  release 0 >/dev/null; point "$B/channel/v$(my_build)" stable
  inflight "$new" "$new" "$(my_build)"; room_on; room_mem $(( need - 2000 ))
  echo down > "$B/mock/app"; echo fail > "$B/mock/sysupgrade-start"; : > "$B/mock/log"
  ota postboot
  ck "a rollback makes room the same way, and flashes the previous release with it" \
     "$(room_trace | sed 's/tv resume.*//')$(sysupgrade_calls)" \
     "demo quiesce: not offered;tv quiesce;${stopped}-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "…refused by procd: given up, as before" "$(fstate '.pending, .outcome' | tr '\n' ' ')" "null failed"
  ck "…and the Library is back, the extra asked back, before the updater returned" "$(room_trace | sed 's/.*ksmbd stop;//') $(room_state)" \
     "tv resume;ksmbd start;wsdd2 start;lighttpd start;minidlna start; ksmbd lighttpd minidlna wsdd2/noquiet"
  point "$rel" stable   # the channel offers the update again: pointed at the previous release, it was only the rollback's fixture

  # a bundle that quiesces and then cannot resume: said, and the rest is given back all the same
  fresh; device_url "$base"; room_on; room_odd; room_mem $(( need - 2000 )); echo fail > "$B/mock/sysupgrade-start"
  ota run --force
  ck "a bundle that quiesces and then fails to resume is said, not skipped silently" "$(room_said 'room: odd')" \
     "room: odd quiesced;room: odd did not resume (1);"
  ck "…and everything else is given back all the same" "$(room_trace) $(room_state)" \
     "demo quiesce: not offered;odd quiesce;tv quiesce;${stopped}odd resume: failed;tv resume;ksmbd start;wsdd2 start;lighttpd start;minidlna start; ksmbd lighttpd minidlna wsdd2/noquiet"

  # the pass killed mid-download (SIGKILL) — after a sync tried to start the Library under it
  fresh; device_url "$base"; room_on; room_mem $(( need - 2000 )); room_pass
  n0=$(room_starts); guest '/usr/bin/tc-media sync; echo "sync rc=$?"'
  ck "while the updater lives, a sync the engine might start starts nothing" "$OUT $(( $(room_starts) - n0 )) $(room_state)" "sync rc=0 0 none/quiet"
  room_kill KILL; wait "${PASSPID:-0}" 2>/dev/null
  ck "SIGKILL mid-download: the Library comes back by itself" "$(room_wait 'minidlna start')" yes
  ck "…the extra that quiesced is asked to resume, by the pass's own watcher" "$(grep -c '^tv resume$' "$B/mock/log")$(room_said 'room: given back')" \
     "1room: given back - the pass that took it was stopped;"
  ck "…and the part of the image it was downloading is gone, the Library as it was" \
     "$([ -e "$B/tmp/travelcat-ota/image.bin.part" ] && echo there || echo gone) $(room_state)" "gone ksmbd lighttpd minidlna wsdd2/noquiet"

  # …and stopped with SIGTERM: the same
  fresh; device_url "$base"; room_on; room_mem $(( need - 2000 )); room_pass
  room_kill TERM; wait "${PASSPID:-0}" 2>/dev/null
  ck "SIGTERM mid-download: the Library comes back, the extra is asked to resume" "$(room_wait 'minidlna start') $(grep -c '^tv resume$' "$B/mock/log") $(room_state)" \
     "yes 1 ksmbd lighttpd minidlna wsdd2/noquiet"

  # a sync holding the lock when the Library is to come back: the quiet stays until the lock is free, and the watcher keeps asking.
  # The asker and the lock holder are two live processes of the host (the sandbox shares the pid space), so their pids can be
  # named to tc-media and then killed from here.
  fresh; device_url "$base"; room_on
  sleep 300 & SP=$!; sleep 300 & SH=$!
  guest "/usr/bin/tc-media quiesce $SP; echo rc=\$?"
  mkdir -p "$B/tmp/run/travelcat/media.sync.lock"; echo "$SH" > "$B/tmp/run/travelcat/media.sync.lock/pid"
  guest "/usr/bin/tc-media resume; echo rc=\$?"
  ck "a resume that finds a sync holding the lock gives up for now — and keeps the quiet" "$(echo "$OUT" | tail -n 1) $(room_state)" "rc=1 none/quiet"
  ck "…and says so" "$(grep -c -F 'tc-media library quiet: not resumed yet' "$B/mock/log")" 1
  kill "$SP" 2>/dev/null; ( sleep 12; kill "$SH" 2>/dev/null ) &   # the asker is gone: the watcher asks again, until the lock is free 12 s after that
  ck "the asker gone: the watcher keeps asking until the lock is free, and the Library is back" "$(room_wait 'minidlna start') $(room_state)" \
     "yes ksmbd lighttpd minidlna wsdd2/noquiet"
  ck "…refused once more before that" "$(( $(grep -c -F 'tc-media library quiet: not resumed yet' "$B/mock/log") > 1 ))" 1
  kill "$SH" "$SP" 2>/dev/null; wait "$SH" "$SP" 2>/dev/null
  EXTRA=()
}

tick_shim() {   # the box's sleep, recorded — and, once, the second in which procd gives pid 1 to /sbin/upgraded
  cat > "$B/root/tc-sim/shims/sleep" <<'EOF'
#!/bin/sh
echo "sleep $1" >> /tc-sim/mock/log
if [ -f /tc-sim/mock/sysupgrade-taken-late ]; then rm -f /tc-sim/mock/sysupgrade-taken-late; echo upgraded > /tc-sim/mock/init-comm; fi
EOF
  chmod 755 "$B/root/tc-sim/shims/sleep"
}
scenario_handoff() {   # `sysupgrade -v` answering non-zero is not a refusal: the box says which it was (docs/OTA.md §9)
  local base rel new=$(( $(my_build) + 100 )) sha
  fresh; base=$BASE; device_url "$base"; rel=$(release "$new"); point "$rel" stable
  sha=$(sha256sum "$(ls "$rel"/travelcat-*.bin)" | cut -d' ' -f1)
  echo taken-error > "$B/mock/sysupgrade-start"; ota run --force
  ck "procd took it, and the call died of that: validate, then flash" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "…what the updater's log holds: the hand-off, then the lost call" "$(grep -o -E 'Commencing upgrade\.|Connection failed' "$B/tmp/run/travelcat/ota.log" | sort -u | tr '\n' ' ')" "Commencing upgrade. Connection failed"
  ck "…not read as a refusal: pid 1 says procd has it" "$(grep -E 'install refused|in procd' "$B/mock/log" | tr '\n' ';')" "log: -t tc-ota the flash is in procd's hands;"
  ck "…the image is where stage2 reads it, byte for byte" "$([ -e "$B/tmp/travelcat-ota/image.bin" ] && sha256sum "$B/tmp/travelcat-ota/image.bin" | cut -d' ' -f1)" "$sha"
  ck "…the marker is in flight, on flash, nothing written over it" "$(fstate '(.pending | [.target, .from, .boots] | join(" ")), .outcome, .problem' | tr '\n' ' ')" "$new $(my_build) 0 null null"
  ck "…the status says installing, the engine's flag is up" "$(status .busy)$([ -e "$B/tmp/run/travelcat/update.running" ] && echo ' flag')" "installing flag"
  ck "…and the updater left the stage alone: rc" "$RC" 0
  reboot "$new"; ota postboot
  ck "after the reboot the new image is judged and confirmed — the old sentence was never written" "$(fstate '.pending, .outcome' | tr '\n' ' ')" "null updated"

  fresh; device_url "$base"; point "$rel" stable
  echo taken-error > "$B/mock/sysupgrade-start"; touch "$B/mock/sysupgrade-taken-late"; tick_shim
  ota run --force
  ck "procd stops the services before it execs: the updater asks the box once more a second later" "$(grep -c '^sleep 1$' "$B/mock/log")" 1
  ck "…then takes it as taken: the marker and the image both stay" "$(fstate '.pending.target, .outcome' | tr '\n' ' ')$([ -e "$B/tmp/travelcat-ota/image.bin" ] && echo image || echo noimage)" "$new null image"
  ck "…and says so, not refused" "$(grep -E 'install refused|in procd' "$B/mock/log" | tr '\n' ';')" "log: -t tc-ota the flash is in procd's hands;"

  fresh; device_url "$base"; point "$rel" stable; echo refused > "$B/mock/sysupgrade-start"; ota run --force
  ck "procd answering the hand-off with a real error: a refusal, outcome and sentence at once" "$(status '.outcome, .problem' | tr '\n' ' ')" "failed The update could not start. Nothing was changed."
  ck "…no second spent waiting for a reboot that is not coming" "$(grep -c '^sleep ' "$B/mock/log")" 0
  ck "…nothing in flight, no flag, no image" "$(fstate .pending)$([ -e "$B/tmp/run/travelcat/update.running" ] && echo flag)$([ -e "$B/tmp/travelcat-ota/image.bin" ] && echo image)" null

  fresh; device_url "$base"; point "$rel" stable; echo lost > "$B/mock/sysupgrade-start"; tick_shim; ota run --force
  ck "the call died, ubusd with it, and nothing starts: a refusal once the grace window is up" "$(status '.outcome, .problem' | tr '\n' ' ')" "failed The update could not start. Nothing was changed."
  ck "…it gave the box the grace window first ($HANDOFF seconds, a look each)" "$(grep -c '^sleep 1$' "$B/mock/log")" "$HANDOFF"
  ck "…so no marker is left to hold the nightly pass up" "$(fstate .pending)$(logged 'still settling' && echo ' held')" null
  rm -f "$B/mock/sysupgrade-start" "$B/mock/ubus-dead"; : > "$B/mock/log"; ota run
  ck "…and the next nightly pass tries again: no skip, all the way to the flash" "$(grep -c 'skip:' "$B/mock/log")$(grep -c -- '^sysupgrade -v' "$B/mock/log")" "01"

  release 0 >/dev/null; point "$B/channel/v$(my_build)" stable   # the previous release is on the channel
  inflight "$new" "$new" "$(my_build)"; echo down > "$B/mock/app"; echo taken-error > "$B/mock/sysupgrade-start"
  ota postboot
  ck "a rollback whose hand-off procd takes is in flight, not given up" "$(fstate '(.pending | [.target, .rollback] | join(" ")), .outcome' | tr '\n' ' ')" "$(my_build) true null"
  ck "…with the image it goes back to still in place" "$([ -e "$B/tmp/travelcat-ota/image.bin" ] && echo yes || echo no)" yes
  inflight "$new" "$new" "$(my_build)"; echo down > "$B/mock/app"; echo refused > "$B/mock/sysupgrade-start"
  ota postboot
  ck "a rollback procd refuses is given up, as before — and the dead end names a person, never an admin" "$(fstate '.pending, .outcome' | tr '\n' ' ')$(status .problem)" "null failed The update did not finish. Ask the person who gave you Travel Cat for help."
}

scenario_lock() {   # one updater at a time: cron, the engine's actions and postboot share one lock
  local base rel new=$(( $(my_build) + 100 )) script lpid i
  fresh; base=$BASE; device_url "$base"; rel=$(release "$new"); point "$rel" stable
  touch "$B/mock/sysupgrade-slow"
  script=$(guestscript lock "/usr/bin/tc-ota run --force")
  on_box "$B/root" "$script" > "$B/lock.out" 2>&1 &
  lpid=$!
  for ((i = 0; i < 200; i++)); do grep -q '^sysupgrade -T' "$B/mock/log" && break; sleep 0.1; done
  ota check
  ck "a second updater cannot take the lock while one is flashing" "$RC" 75
  ck "…and says so, once" "$(grep -c 'another update pass holds the lock' "$B/mock/log")" 1
  ck "…it fetched nothing: one check in all" "$(grep -c 'busy' "$B/mock/log")" 1
  wait "$lpid"
  ck "the first one ran to the flash" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ota status
  ck "…and the lock is free again" "$RC" 0
}
scenario_gates() {   # the nightly pass asks, gate by gate: would anyone be surprised by a reboot now?
  local base rel new=$(( $(my_build) + 100 ))
  fresh; base=$BASE; device_url "$base"; rel=$(release "$new"); point "$rel" stable
  ota status >/dev/null
  guest "uci set travelcat.config.ota_auto=0; uci commit travelcat; chmod 0644 /etc/config/travelcat"; ota run
  ck "auto-update off" "$(logged 'auto-update is off' && echo yes || echo no)" yes
  ck "…nothing fetched" "$(sysupgrade_calls)$(fstate .last_check)" null
  guest "uci set travelcat.config.ota_auto=1; uci set travelcat.config.walkthrough_done=0; uci commit travelcat; chmod 0644 /etc/config/travelcat"; ota run
  ck "walkthrough unfinished" "$(logged 'walkthrough is not finished' && echo yes || echo no)" yes
  guest "uci set travelcat.config.walkthrough_done=1; uci commit travelcat; chmod 0644 /etc/config/travelcat"
  # handed over: walkthrough.restart kept the flag (setup_show is the signpost) — the nightly pass
  # must not learn a new skip on a cat waiting for its person. The skip lines stay in the log from
  # the gates above, so this is asserted by count: no NEW walkthrough skip, exactly one NEW clock skip.
  local wskip cskip
  wskip=$(log_count 'walkthrough is not finished'); cskip=$(log_count 'clock is not set yet')
  guest "uci set travelcat.config.walkthrough_show=1; uci commit travelcat; chmod 0644 /etc/config/travelcat"
  rm -f "$B/tmp/run/travelcat/ntp.synced"; ota run
  ck "setup showing again on a handed-over cat: past the walkthrough gate (this run stops at the clock's)" \
    "$(log_count 'walkthrough is not finished')$(log_count 'clock is not set yet')" "$((wskip))$((cskip + 1))"
  guest "uci -q delete travelcat.config.walkthrough_show; uci commit travelcat; chmod 0644 /etc/config/travelcat"
  touch "$B/tmp/run/travelcat/ntp.synced"   # the next gate removes it itself
  rm "$B/tmp/run/travelcat/ntp.synced"; ota run
  ck "clock still the image's build date" "$(logged 'clock is not set yet' && echo yes || echo no)" yes
  touch "$B/tmp/run/travelcat/ntp.synced"
  EXTRA=(--setenv TC_OTA_HOUR_NOW 14); ota run; EXTRA=()
  ck "middle of the day" "$(logged 'not the quiet hour' && echo yes || echo no)" yes
  echo '{"state":"PORTAL"}' > "$B/tmp/run/travelcat/state.json"; ota run
  ck "someone is signing in to a hotel network" "$(logged 'signing in' && echo yes || echo no)" yes
  echo '{"state":"ONLINE"}' > "$B/tmp/run/travelcat/state.json"; mkdir -p "$B/tmp/run/travelcat/ui"; touch "$B/tmp/run/travelcat/ui/active"; ota run
  ck "the app is open on someone's phone" "$(logged 'app is in use' && echo yes || echo no)" yes
  ck "every skip so far left the channel alone" "$(fstate .last_check)" null
  ota status >/dev/null
  jq --argjson t $(( new + 7 )) '.pending = {target: $t, from: 0, started: 0, boots: 0, rollback: false}' "$B/root/etc/travelcat/ota-state.json" > "$B/s.json"
  mv -f "$B/s.json" "$B/root/etc/travelcat/ota-state.json"; ota run
  ck "an earlier update is still settling" "$(logged 'still settling' && echo yes || echo no)" yes
  fresh; device_url "$base"; point "$rel" stable; ota run
  ck "all gates open: the nightly pass installs" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  fresh; device_url "http://127.0.0.1:$(( $(port) + 1 ))"; ota run
  ck "no uplink at night is not an error: nothing flashed, try tomorrow" "$(sysupgrade_calls)$(status '.outcome, .problem' | tr '\n' ' ')" "unreachable null"
  fresh; device_url "$base"; rel=$(release 0); point "$rel" stable; ota run
  ck "up to date: nothing to do" "$(sysupgrade_calls)$(status .outcome)" "up-to-date"

  # jitter: the only sleep a nightly pass takes is the random wait before it works
  local i v vals=""
  shim sleep '#!/bin/sh
echo "sleep $1" >> /tc-sim/mock/log'
  point "$(release "$new")" stable; EXTRA=(--setenv TC_OTA_JITTER 9)
  for i in 1 2 3 4 5 6; do
    fresh; device_url "$base"; ota run; vals="$vals $(sed -n 's/^sleep //p' "$B/mock/log" | tr '\n' ' ')"
  done
  EXTRA=(); rm -f "$B/pristine/tc-sim/shims/sleep"
  ck "six nights of jitter: one wait each, all inside 0..9 s" "$(echo $vals | wc -w) $(for v in $vals; do echo $(( v >= 0 && v <= 9 )); done | sort -u | tr '\n' ' ')" "6 1"
  ck "…and not the same wait every night (waits seen:$vals)" "$([ "$(echo $vals | tr ' ' '\n' | sort -u | wc -l)" -ge 3 ] && echo yes || echo no)" yes
}

scenario_force() {   # `tc-ota run --force`: the nightly pass the moment someone asks for it. The cat is the one that
                     # was locked out — no side-switch grant ever lands on it — at its worst moment: auto-update off,
                     # the walkthrough flag gone, the clock still the image's, the app open at 14:00. The fix is signed.
  local base rel new=$(( $(my_build) + 100 )) img script lpid i
  sleeps() { printf '#!/bin/sh\necho "sleep $1" >> /tc-sim/mock/log\n' > "$B/root/tc-sim/shims/sleep"; chmod 755 "$B/root/tc-sim/shims/sleep"; }
  fresh; base=$BASE; device_url "$base"; rel=$(release "$new"); point "$rel" stable; sleeps
  guest "uci set travelcat.config.ota_auto=0; uci set travelcat.config.walkthrough_done=0; uci commit travelcat; chmod 0644 /etc/config/travelcat"
  rm -f "$B/tmp/run/travelcat/ntp.synced"; mkdir -p "$B/tmp/run/travelcat/ui"; touch "$B/tmp/run/travelcat/ui/active"
  EXTRA=(--setenv TC_OTA_HOUR_NOW 14)
  ota run
  ck "the nightly pass still leaves this cat alone (auto-update off at 14:00)" "$(logged 'auto-update is off' && echo yes || echo no)$(sysupgrade_calls)" "yes"
  : > "$B/mock/log"; touch "$B/mock/slow-channel"
  script=$(guestscript force "/usr/bin/tc-ota run --force")
  on_box "$B/root" "$script" > "$B/force.out" 2>&1 &
  lpid=$!
  for ((i = 0; i < 200; i++)); do [ "$(status .busy)" = checking ] && break; sleep 0.02; done
  ck "whoever asked sees at once that the pass was taken: status busy = checking" "$(status .busy)" checking
  wait "$lpid"
  ck "…and it ends in procd's hands" "$(tail -n 1 "$B/force.out")" "rc=0"
  ck "no side-switch grant ever existed on this cat" "$([ -e "$B/tmp/run/travelcat/admin.token" ] && echo yes || echo no)" no
  ck "the asked-for pass takes the signed release: validate, then flash" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "…no gate skipped it: 14:00, the app open, auto-update off, the clock unset" "$(grep -c 'skip:' "$B/mock/log")" 0
  ck "…settings kept" "$(flags)" ""
  ck "…in flight on flash: target from" "$(fstate '.pending | [.target, .from] | join(" ")')" "$new $(my_build)"
  rm -f "$B/mock/slow-channel"

  fresh; device_url "$base"; rel=$(release $(( new + 1 ))); point "$rel" stable
  img=$(ls "$rel"/travelcat-*.bin); printf 'x' | dd of="$img" bs=1 seek=1000 conv=notrunc 2>/dev/null
  ota run --force
  ck "--force flashes nothing that is not what was signed (sha256)" "$(sysupgrade_calls)" ""
  ck "…outcome and sentence, as at night" "$(status '.outcome, .problem, .busy' | tr '\n' ' ')" "failed The update file did not match what was signed. Nothing was changed. null"
  ck "…nothing in flight, no flag, the file gone" "$(fstate .pending)$([ -e "$B/tmp/run/travelcat/update.running" ] && echo flag)$([ -e "$B/tmp/travelcat-ota" ] && echo file)" "null"

  fresh; device_url "$base"; rel=$(release $(( new + 2 ))); point "$rel" stable
  sed -i 's/"version": "[^"]*"/"version": "9.9.9"/' "$B/channel/stable/latest.json"   # bytes changed after signing
  ota run --force
  ck "--force on a tampered manifest: the signature gate stops it before any download" "$(status '.outcome, .problem' | tr '\n' ' ')$([ -e "$B/tmp/travelcat-ota" ] && echo file || echo nofile)" "failed The update channel did not pass its security check. Nothing was changed. nofile"

  fresh; device_url "$base"; rel=$(release $(( new + 3 ))); point "$rel" stable
  ota_usign -G -p "$B/other.pub" -s "$B/other.sec" -c "someone else" >/dev/null
  ota_usign -S -s "$B/other.sec" -m "$rel/manifest.json" -x "$B/channel/stable/latest.json.sig" >/dev/null
  ota run --force
  ck "--force on a release signed by another key" "$(status .outcome)$(sysupgrade_calls)" "failed"

  fresh; device_url "$base"; rel=$(release $(( new + 4 ))); point "$rel" stable
  jq '.board = "other,vendor"' "$rel/manifest.json" > "$B/channel/stable/latest.json"
  ota_usign -S -s "$TC_OTA_KEY" -m "$B/channel/stable/latest.json" -x "$B/channel/stable/latest.json.sig" >/dev/null
  ota run --force
  ck "--force on a correctly signed release for another board" "$(status '.outcome, .problem' | tr '\n' ' ')" "failed The update channel answered with something this cat cannot use. Nothing was changed."

  # the two gates that hold whoever asks
  fresh; device_url "$base"; point "$(release "$(( new + 5 ))")" stable
  echo '{"state":"PORTAL"}' > "$B/tmp/run/travelcat/state.json"; ota run --force
  ck "someone mid sign-in: the asked-for pass waits for them too, and fetches nothing" "$(logged 'signing in' && echo yes || echo no)$(fstate .last_check)$(sysupgrade_calls)" "yesnull"
  fresh; device_url "$base"; point "$(release "$(( new + 6 ))")" stable; ota status >/dev/null
  jq --argjson t $(( new + 6 )) '.pending = {target: $t, from: 0, started: 0, boots: 0, rollback: false}' "$B/root/etc/travelcat/ota-state.json" > "$B/s.json"
  mv -f "$B/s.json" "$B/root/etc/travelcat/ota-state.json"; ota run --force
  ck "an update still settling is postboot's, whoever asks" "$(logged 'still settling' && echo yes || echo no)$(sysupgrade_calls)" "yes"
  ck "…the marker is untouched" "$(fstate '.pending | [.target, .boots] | join(" ")')" "$(( new + 6 )) 0"

  fresh; device_url "$base"; point "$(release 0)" stable; sleeps; EXTRA+=(--setenv TC_OTA_JITTER 540); : > "$B/mock/log"
  ota run --force; EXTRA=(--setenv TC_OTA_HOUR_NOW 14)
  ck "nothing offered: the asked-for pass says so and touches nothing" "$(status .outcome)$(sysupgrade_calls)" "up-to-date"
  ck "…and it never left the status busy" "$(status .busy)" null
  ck "…nor waited: the jitter is the nightly pass's (nine minutes were on offer)" "$(grep -c '^sleep ' "$B/mock/log")" 0
  ota install
  ck "tc-ota install is gone: run --force is the one asked-for pass" "$RC" 2
  ota run --nonsense; ck "…run takes its one flag, or nothing" "$RC" 2
  ota run --force --force; ck "…and nothing beside it" "$RC" 2
  ota; ck "…and no command at all is still the usage" "$RC" 2
  EXTRA=()
}
inflight() {   # inflight <build the box is running> <target> <from> [boots] [rollback]
  fresh; device_url "$BASE"; ota status >/dev/null
  jq --argjson t "$2" --argjson f "$3" --argjson b "${4:-0}" --argjson r "${5:-false}" \
     '.pending = {target: $t, from: $f, started: 1, boots: $b, rollback: $r}' "$B/root/etc/travelcat/ota-state.json" > "$B/s.json"
  mv -f "$B/s.json" "$B/root/etc/travelcat/ota-state.json"
  reboot "$1"
}

scenario_postboot() {   # the box came back with an update in flight: judge, confirm, or go back
  local base new=$(( $(my_build) + 100 )) mine
  mine=$(my_build); base=$BASE
  inflight "$new" "$new" "$mine"
  ota postboot
  ck "the new image is healthy: the update is confirmed" "$(fstate '.pending, .outcome, .problem' | tr '\n' ' ')" "null updated null"
  ck "…last applied is on record" "$(fstate '(.last_applied > 1760000000), .last_applied_version' | tr '\n' ' ')" "true 1.0.0"
  ck "…no rollback was started" "$(sysupgrade_calls)" ""
  ck "…status is quiet again" "$(status '.busy, .available, .outcome' | tr '\n' ' ')" "null null updated"

  release 0 >/dev/null; point "$B/channel/v$mine" stable   # the previous release is on the channel
  inflight "$new" "$new" "$mine"; echo down > "$B/mock/app"
  ota postboot
  ck "unhealthy new image: sysupgrade is sent BACK to the previous release" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "…the bad build is never offered again" "$(fstate '.blocked | join(",")')" "$new"
  ck "…and nothing else is" "$(fstate '.blocked | length')" 1
  ck "…why, in the log" "$(logged 'unhealthy after' && echo yes || echo no)" yes
  ck "…the flight is now the rollback: target from rollback" "$(fstate '.pending | [.target, .from, .rollback] | join(" ")')" "$mine $new true"
  echo up > "$B/mock/app"; : > "$B/mock/log"; reboot "$mine"
  ota postboot
  ck "back on the previous release and healthy" "$(fstate '.pending, .outcome' | tr '\n' ' ')" "null rolled-back"
  ck "…in one calm sentence" "$(status .problem)" "Travel Cat went back to its previous version because the update did not work well here. Everything is working as before — there is nothing for you to do."
  ck "…the withdrawn build stays withdrawn" "$(fstate ".blocked | index($new) != null")" true
  ota status
  ck "…and the status offers nothing" "$(status .available)" null

  inflight "$new" "$new" $(( mine - 999 )); echo down > "$B/mock/app"; : > "$B/mock/log"   # unhealthy, and from a build the channel never had
  ota postboot
  ck "no way back: stops, and says who to ask" "$(fstate '.pending, .outcome' | tr '\n' ' ')$(sysupgrade_calls)" "null failed"
  ck "…in one calm sentence" "$(status .problem)" "The update did not finish. Ask the person who gave you Travel Cat for help."
  inflight "$new" "$new" $(( mine - 999 )); echo down > "$B/mock/app"; : > "$B/mock/log"   # inflight resets the device: the contact goes on afterwards
  jq '.support = "Aunt Robin (call or text 555-0100)"' "$B/root/etc/travelcat/unit.json" > "$B/unit.json" && mv -f "$B/unit.json" "$B/root/etc/travelcat/unit.json"
  ota postboot
  ck "…and with a support contact in the identity, the sentence names that person instead" "$(status .problem)" "The update did not finish. Ask Aunt Robin (call or text 555-0100) for help."
  jq 'del(.support)' "$B/root/etc/travelcat/unit.json" > "$B/unit.json" && mv -f "$B/unit.json" "$B/root/etc/travelcat/unit.json"
  ck "…the bad build is still withdrawn" "$(fstate '.blocked | join(",")')" "$new"

  inflight "$new" "$new" "$mine" 2   # third boot on an image that has not settled
  ota postboot
  ck "three boots without settling: straight back" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "…the image went back to is the previous one" "$(fstate '.pending | [.target, .rollback] | join(" ")')" "$mine true"

  inflight "$mine" "$new" "$mine"; : > "$B/mock/log"; release 0 >/dev/null
  ota postboot
  ck "still the old image once: might be a power cut before the write — wait" "$(fstate '.pending.boots')" 1
  reboot "$mine"; ota postboot
  ck "still the old image twice: it never started — give up, say so" "$(fstate '.pending, .outcome' | tr '\n' ' ')" "null failed"
  ck "…in one calm sentence" "$(status .problem)" "The update did not finish. Ask the person who gave you Travel Cat for help."
  ck "…and nothing was flashed" "$(sysupgrade_calls)" ""

  inflight $(( new + 50 )) "$new" "$mine"
  ota postboot
  ck "something else was flashed by hand: nothing of ours to settle" "$(fstate '.pending, .outcome' | tr '\n' ' ')" "null null"

  fresh; ota postboot
  ck "nothing in flight: postboot only makes sure the status exists" "$(status '.busy, .supported' | tr '\n' ' ')" "null true"
}

scenario_health() {   # what postboot judges an image by — and what it deliberately does not
  fresh; ota health; ck "a healthy box (real shape: radio up, AP in config, no interface.up)" "$OUT" "ok"
  ap_one_down; ota health; ck "one radio down, the other's AP up: still healthy" "$OUT" "ok"
  echo down > "$B/mock/app"; ota health; ck "the app not served" "$OUT" "ok app"
  : > "$B/mock/app"; echo fail > "$B/mock/dns"; ota health; ck "travel.cat not resolving" "$OUT" "ok dns"
  : > "$B/mock/dns"; echo down > "$B/mock/api"; ota health; ck "the API not answering JSON" "$OUT" "ok api"
  : > "$B/mock/api"; ap_down; ota health; ck "both radios down" "$OUT" "ok ap"
  ap_disabled; ota health; ck "AP interface disabled" "$OUT" "ok ap"
  ap_no_interface; ota health; ck "radio up but no AP interface" "$OUT" "ok ap"
  ap_up; touch -d '5 minutes ago' "$B/tmp/run/travelcat/state.json"; ota health; ck "tc-state not writing state" "$OUT" "ok tc-state"
  touch "$B/tmp/run/travelcat/state.json"; echo '{"state":"OFFLINE"}' > "$B/tmp/run/travelcat/state.json"; ota health
  ck "no uplink is NOT a health failure (3 am in a hotel)" "$OUT" "ok"
}

scenario_clock() {   # "03:00 local" is true (docs/OTA.md §3.1): the image sets the cat's clock to US Mountain time, so
                     # tc-ota's quiet hour and every cron line are read there — never at 03:00 UTC, the US evening
  local l u z line
  fresh
  ck "the image's own system init gives every process the zone uci holds (/tmp/TZ, read through /etc/TZ)" \
     "$(grep -c -F 'echo "$timezone" > /tmp/TZ' "$B/root/etc/init.d/system")" 1
  guest 'uci -q get system.@system[0].timezone'
  ck "the zone a cat has, once the image's first boot has run" "$OUT" "MST7MDT,M3.2.0,M11.1.0"
  guest 'echo "$(uci -q get system.@system[0].timezone)" > /tmp/TZ; date +%Z; date +%H; date -u +%H'
  z=$(echo "$OUT" | sed -n 1p); l=$(echo "$OUT" | sed -n 2p); l=${l#0}; u=$(echo "$OUT" | sed -n 3p); u=${u#0}
  ck "…what a boot leaves in /tmp/TZ: the image's own date reads it — the zone's name, 7 or 6 hours behind UTC" "$z/$(( (l - u + 24) % 24 ))" \
     "$(TZ='MST7MDT,M3.2.0,M11.1.0' date +%Z)/$(( ( $(TZ='MST7MDT,M3.2.0,M11.1.0' date +%k) - $(date -u +%k) + 24 ) % 24 ))"
  # in_window() reads `date +%H`, on whatever clock its sandbox has: a fresh tmpfs has no /tmp/TZ and falls back
  # to UTC, so each run gets what a boot leaves (boot_clock), and that is checked before the pass is judged
  boot_clock() { guest 'mkdir -p /tmp; echo "$(uci -q get system.@system[0].timezone)" > /tmp/TZ; date +%Z'; }
  guest "uci set travelcat.config.walkthrough_done=1; uci commit travelcat; chmod 0644 /etc/config/travelcat"
  device_url "http://127.0.0.1:1"   # nothing to reach: a pass that leaves the window ends at its check
  boot_clock
  ck "what a boot leaves for tc-ota: the cat's zone in /tmp/TZ, so its clock is the cat's" "$OUT" "$z"
  EXTRA=(--unsetenv TC_OTA_HOUR_NOW --setenv TC_OTA_HOUR "$l"); ota run
  ck "the quiet hour, set to the hour the CAT's clock says: the pass is inside its window" "$(logged 'not the quiet hour' && echo outside || echo inside)" inside
  EXTRA=(--unsetenv TC_OTA_HOUR_NOW --setenv TC_OTA_HOUR "$u"); fresh; device_url "http://127.0.0.1:1"
  guest "uci set travelcat.config.walkthrough_done=1; uci commit travelcat; chmod 0644 /etc/config/travelcat"; boot_clock
  ota run
  ck "…set to the UTC hour, which is another hour on the cat: outside (03:00 UTC is not 03:00 here)" "$(logged 'not the quiet hour' && echo outside || echo inside)" outside
  EXTRA=()
  ota cron; guest 'crontab -l'; line=$(echo "$OUT" | grep -E '^[0-9]{2} 03 \* \* \* /usr/bin/tc-ota run$')
  ck "the nightly line still says 03 — the hour tc-ota compares against the cat's own clock" "$(echo "$line" | awk '{print $2}')" 03
  # …and cron reads that line on the same clock: the image's own crond, with a line for every minute of the CAT's
  # hour and one for every minute of the UTC hour (and of the hour after each, so a turn of the hour mid-wait
  # changes nothing), logging each job it dispatches. Only the cat's own hour may be dispatched, at two minute
  # boundaries in a row. The job's own process cannot start in this sandbox: an unprivileged user namespace
  # denies the setgroups(2) call crond makes for every job (the line after each dispatch says so), so crond's own
  # dispatch record is the proof. Mostly waiting: two minutes.
  cat > "$B/crond.sh" <<'EOF'
echo "$(uci -q get system.@system[0].timezone)" > /tmp/TZ
lh=$(date +%H); lh=${lh#0}; uh=$(date -u +%H); uh=${uh#0}; th=$(( lh % 24 )); nh=$(( (th + 1) % 24 )); uh2=$(( (uh + 1) % 24 ))
printf '* %02d * * * touch /tmp/fired-cat\n* %02d * * * touch /tmp/fired-cat-next-hour\n' "$th" "$nh" > /tmp/cron.new
printf '* %02d * * * touch /tmp/fired-utc\n* %02d * * * touch /tmp/fired-utc-next-hour\n' "$uh" "$uh2" >> /tmp/cron.new
crontab /tmp/cron.new
: >/tmp/crond.log
crond -f -c /etc/crontabs -L /tmp/crond.log >/dev/null 2>&1 &
pid=$!
i=0; while [ "$(grep -c 'cmd touch /tmp/fired-cat' /tmp/crond.log)" -lt 2 ] && [ "$i" -lt 150 ]; do sleep 1; i=$((i + 1)); done
sleep 5
kill "$pid" 2>/dev/null
c=$(grep -c 'cmd touch /tmp/fired-cat' /tmp/crond.log); u=$(grep -c 'cmd touch /tmp/fired-utc' /tmp/crond.log); a=$(grep -c 'USER root pid' /tmp/crond.log)
if [ "$c" -ge 2 ] && [ "$u" = 0 ] && [ "$a" = "$c" ]; then v=ok; else v="cat=$c utc=$u dispatched=$a"; fi
echo "verdict=$v"
echo "evidence waited=${i}s zone=$(date +%Z) cat-hours=$th,$nh utc-hours=$uh,$uh2 log=[$(tr '\n' ';' </tmp/crond.log | cut -c1-240)]"
EOF
  run_script "$B/root" "$B/crond.sh"
  ck "the image's own crond dispatches the CAT-hour line at two minute boundaries — and never the UTC hour's" "$(echo "$OUT" | sed -n 's/^verdict=//p')" "ok"
  echo "        $(echo "$OUT" | sed -n 's/^evidence //p' | cut -c1-330)"
  ota cron; guest 'crontab -l'
  ck "…and the nightly line is back as tc-ota writes it, exactly once" "$(echo "$OUT" | grep -c '/usr/bin/tc-ota run')" 1
}

# ---- what a keep-config upgrade really keeps ---------------------------------------------------------------
newrom() {   # newrom <build> <pubkey marker>: a fresh ROM with this overlay — the image after an upgrade
  rm -rf "$B/rom"; extract_rootfs "$IMG" "$B/rom"; cp -a files/. "$B/rom/"
  ln -sf ../init.d/tc-ota "$B/rom/etc/rc.d/S11tc-ota"
  jq ".build_id = $1" "$B/rom/etc/travelcat/version.json" > "$B/v.json"; mv -f "$B/v.json" "$B/rom/etc/travelcat/version.json"
  printf 'untrusted comment: marker\n%s\n' "$2" > "$B/rom/etc/travelcat/ota.pubkey"
  romfs_of "$B/rom"
}

romfs_of() {   # <new rootfs> -> $B/romfs: the slice of it /rom keeps showing once the kept files sit on top — its cert
  rm -rf "$B/romfs"; mkdir -p "$B/romfs/etc/travelcat/tls"
  [ ! -s "$1/etc/travelcat/tls/fullchain.pem" ] || cp -a "$1/etc/travelcat/tls/fullchain.pem" "$B/romfs/etc/travelcat/tls/"
}

same_as() {   # same_as <file> <file> -> same | differs. Hashes are compared here and never printed: one of them is the key.
  [ "$(sha256sum "$1" | cut -c1-16)" = "$(sha256sum "$2" | cut -c1-16)" ] && echo same || echo differs
}

ev() { sed -n "s/^$1=//p" <<<"$OUT"; }
KEPT='etc/config/travelcat etc/config/travelmate etc/config/wireless etc/shadow etc/travelcat/extras-state.json etc/travelcat/ota-state.json etc/travelcat/storage-state.json etc/travelcat/tls/fullchain.pem etc/travelcat/tls/privkey.pem etc/travelcat/unit.conf etc/travelcat/unit.json etc/uci-defaults/10_disable_services '

scenario_keep() {   # the image's own `sysupgrade -b` on a configured cat, unpacked on a new ROM, booted
  local mine; mine=$(my_build)
  cat > "$B/configure.sh" <<'EOF'
# the user's cat after a month: settings, a joined network, a root password, a switched-off service
uci set travelcat.config.dns_profile=quad9
uci set travelcat.config.tier=basic
uci set travelcat.config.family_name='The Smiths'
uci set travelcat.config.led_night=1
uci set travelcat.config.ota_auto=0
uci commit travelcat; chmod 0644 /etc/config/travelcat
uci set travelmate.hilton=uplink
uci set travelmate.hilton.device=radio1
uci set travelmate.hilton.ssid='Hilton Honors'
uci set travelmate.hilton.enabled=1
uci commit travelmate
uci set wireless.trm_uplink1=wifi-iface
uci set wireless.trm_uplink1.mode=sta
uci set wireless.trm_uplink1.device=radio1
uci set wireless.trm_uplink1.network=trm_wwan
uci set wireless.trm_uplink1.ssid='Hilton Honors'
uci set wireless.trm_uplink1.encryption=psk2
uci set wireless.trm_uplink1.key='hotel-psk-123'
uci set wireless.trm_uplink1.disabled=1
uci commit wireless
sed -i 's|^root:[^:]*:|root:$1$abc$xyzhash:|' /etc/shadow
uci set dropbear.@dropbear[0].PasswordAuth='on'; uci set dropbear.@dropbear[0].RootPasswordAuth='on'; uci commit dropbear   # the older image's default
rm -f /etc/rc.d/S20https-dns-proxy
# …on the PREVIOUS release: its stamp, and the clock config_generate leaves because no image ever set one
# (docs/OTA.md §3.1 — this tree's first boot has already moved both on, so they are written back)
uci set travelcat.config.schema=2
uci set system.@system[0].timezone=GMT0
uci set system.@system[0].zonename=UTC
uci commit travelcat; chmod 0644 /etc/config/travelcat; uci commit system
jq -n '{schema:1,pending:{target:2,from:1,started:1,boots:1,rollback:false},blocked:[],seen:null,last_check:5,last_applied:null,last_applied_version:null,outcome:null,problem:null}' > /etc/travelcat/ota-state.json
# … and an extra it added from the private channel: the RECORD is the cat's (kept); the files are
# not in the keep list on purpose — the new ROM's overlay replaces them and the next check restores them
jq -n '{schema:1,installed:{demo:{version:"1.0.0",sha256:"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",installed:5}},seen:{},seen_at:5,last_check:5,outcome:"ok",problem:null,action:null}' > /etc/travelcat/extras-state.json
jq -n '{schema:1,storage_enabled:true,library_enabled:true}' > /etc/travelcat/storage-state.json
mkdir -p /usr/lib/travelcat/extras/demo /etc/travelcat/extras/demo && echo x > /usr/lib/travelcat/extras/demo/lib.sh && echo y > /etc/travelcat/extras/demo/demo.conf
mkdir -p /etc/travelcat/tls && sha256sum /etc/travelcat/tls/privkey.pem /etc/travelcat/tls/fullchain.pem > /tc-sim/mock/tls-before.sha   # the pair as it stands (compared, never shown)
/sbin/sysupgrade -b /tc-sim/mock/sysupgrade.tgz   # the image's real one, not the recording shim
EOF
  cat > "$B/old-image.sh" <<'EOF'
# a cat on an image older than 63-travelcat-root — blank root, password auth on, a key a bench session
# added by hand (this root already carries the posture, so the old state is written out) — then the backup
sed -i 's|^root:[^:]*:|root::|' /etc/shadow
printf 'ssh-ed25519 AAAAa-bench-session-added-this-key bench\n' > /etc/dropbear/authorized_keys
uci set dropbear.@dropbear[0].PasswordAuth='on'; uci set dropbear.@dropbear[0].RootPasswordAuth='on'; uci commit dropbear
/sbin/sysupgrade -b /tc-sim/mock/sysupgrade.tgz
EOF
  cat > "$B/reboot.sh" <<'EOF'
# the first boot after an upgrade: board.json is regenerated, the radios come back, every
# uci-defaults script of the new ROM runs again — on top of the configuration that was kept
umask 022
mkdir -p /tmp/sysinfo /tmp/.uci /var/run /var/lock /var/log /var/tmp /tmp/resolv.conf.d; chmod 0700 /tmp/.uci
echo cudy,tr1200-v1 > /tmp/sysinfo/board_name
/bin/board_detect /tmp/board.json >/dev/null && mv /tmp/board.json /etc/board.json
ucode /usr/share/hostap/wifi-detect.uc
jq '.wlan += input' /etc/board.json /inputs-radios.json > /etc/board.json.new && mv /etc/board.json.new /etc/board.json
ucode /lib/wifi/mac80211.uc | uci -q batch
for phy in phy0 phy1; do
  ACTION=add DEVPATH=/devices/virtual/ieee80211/$phy HOTPLUG_TYPE=ieee80211 /sbin/hotplug-call ieee80211 2>/dev/null
done
eval "$(sed -n '/^uci_apply_defaults() {/,/^}/p' /etc/init.d/boot)"
uci_apply_defaults >/tc-sim/mock/uad.out 2>&1; cd /   # kept: what the first boot said (tc-tls reports there)
echo "host=$(uci -q get system.@system[0].hostname)"
echo "ssid=$(uci -q get wireless.default_radio0.ssid)/$(uci -q get wireless.default_radio1.ssid)"
echo "enc=$(uci -q get wireless.default_radio0.encryption)"
echo "profile=$(uci -q get travelcat.config.dns_profile) $(uci -q get travelcat.config.tier) $(uci -q get travelcat.config.family_name) $(uci -q get travelcat.config.led_night) $(uci -q get travelcat.config.ota_auto) $(uci -q get travelcat.config.walkthrough_done)"
echo "sta=$(uci -q get wireless.trm_uplink1.ssid)/$(uci -q get wireless.trm_uplink1.key)"
echo "uplink=$(uci -q get travelmate.hilton.ssid)/$(uci -q get travelmate.hilton.enabled)"
echo "shadow=$(grep -c '^root:$1$abc$xyzhash:' /etc/shadow)"
echo "rootpw=$(awk -F: '$1 == "root" { print ($2 == "" ? "blank" : ($2 ~ /^\*/ ? "locked" : "set")); exit }' /etc/shadow)"
echo "pwauth=$(uci -q get dropbear.@dropbear[0].PasswordAuth)/$(uci -q get dropbear.@dropbear[0].RootPasswordAuth)"
echo "akeys=$(cmp -s /etc/travelcat/owner-ssh.pubkey /etc/dropbear/authorized_keys && echo image-list || echo other)/$(ls -l /etc/dropbear/authorized_keys | cut -c1-10)"
echo "travelcat_dns=$(uci -q get dhcp.@dnsmasq[0].address | grep -o '/travel.cat/192.168.77.1' | wc -l)"
echo "build=$(jq -r .build_id /etc/travelcat/version.json)"
echo "key=$(sed -n 2p /etc/travelcat/ota.pubkey | cut -c1-16)"
echo "pending=$(jq -c .pending /etc/travelcat/ota-state.json)"
echo "extras=$(jq -c '{installed: (.installed | keys), version: .installed.demo.version}' /etc/travelcat/extras-state.json 2>/dev/null)"
echo "extras_files=$([ -e /usr/lib/travelcat/extras/demo ] || [ -e /etc/travelcat/extras/demo ] && echo kept || echo gone)"
echo "storage_state=$(jq -c . /etc/travelcat/storage-state.json 2>/dev/null)"
sha256sum /etc/travelcat/tls/privkey.pem /etc/travelcat/tls/fullchain.pem > /tc-sim/mock/tls-after.sha 2>/dev/null
echo "tls_https=$(uci -q get uhttpd.main.listen_https)|$(uci -q get uhttpd.main.cert)|$(uci -q get uhttpd.main.redirect_https)"
echo "cgi_prefix=$(set -- $(uci -q export uhttpd | grep -E '^[[:space:]]*(option|list)[[:space:]]+cgi_prefix[[:space:]]'); echo "$#:[$1][$2][$3]")"
echo "defaults=[$(ls /etc/uci-defaults | tr '\n' ' ')]"
echo "schema=$(uci -q get travelcat.config.schema)"
echo "zone=$(uci -q get system.@system[0].timezone)"
echo "zname=$(uci -q get system.@system[0].zonename)"
echo "zdate=$(echo "$(uci -q get system.@system[0].timezone)" > /tmp/TZ; date +%Z)"
echo "doh_link=$([ -e /etc/rc.d/S20https-dns-proxy ] && echo yes || echo no)"
EOF
  cat > "$B/broken-cgi.sh" <<'EOF'
# release 202612212208's own 65-travelcat-portal, on the cat's config: what a unit that booted that release keeps
uci -q delete uhttpd.main.cgi_prefix
for p in /cgi-bin /generate_204 /gen_204 /hotspot-detect.html /connecttest.txt /ncsi.txt /success.txt /canonical.html; do
	uci add_list "uhttpd.main.cgi_prefix=$p"
done
uci commit uhttpd
/sbin/sysupgrade -b /tc-sim/mock/sysupgrade.tgz
EOF
  cat > "$B/chosen-zone.sh" <<'EOF'
# the owner picked a zone for this cat by hand (uci set system.@system[0].timezone=…), on the previous release
uci set system.@system[0].timezone='EST5EDT,M3.2.0,M11.1.0'
uci commit system
/sbin/sysupgrade -b /tc-sim/mock/sysupgrade.tgz
EOF
  fresh; run_script "$B/root" "$B/configure.sh"
  ck "the backup archive is the image's own sysupgrade -b at work" "$([ -s "$B/mock/sysupgrade.tgz" ] && echo yes || echo no)" yes
  ck "it carries the cat's state and per-unit identity — no stamp/key of the image's" "$(tar -tzf "$B/mock/sysupgrade.tgz" | grep -E '^(etc/travelcat/|etc/config/travelcat$|etc/shadow$|etc/config/(wireless|travelmate)$|etc/uci-defaults/)' | sort | tr '\n' ' ')" "$KEPT"
  newrom $(( mine + 100 )) NEW-ROM-KEY
  tar -xzf "$B/mock/sysupgrade.tgz" -C "$B/rom"   # what preinit does with sysupgrade.tgz after the flash
  run_script "$B/rom" "$B/reboot.sh" --ro-bind "$WORK/radios.json" /inputs-radios.json "${ROMFS[@]}"
  ck "identity" "$(ev host)/$(ev ssid)/$(ev enc)" "$ID_HOST/$ID_SSID/$ID_SSID/none"
  ck "the user's settings" "$(ev profile)" "quad9 basic The Smiths 1 0 1"
  ck "the joined network, key included" "$(ev sta)/$(ev uplink)" "Hilton Honors/hotel-psk-123/Hilton Honors/1"
  ck "the root password" "$(ev shadow)" 1
  ck "…SSH is key-only again although the kept dropbear config allowed passwords" "$(ev pwauth)" off/off
  ck "…and authorized_keys is the new image's owner list, whatever the kept one held" "$(ev akeys)" image-list/-rw-------
  ck "travel.cat exactly once, although the uci-defaults ran again" "$(ev travelcat_dns)" 1
  ck "version, key and pending marker are the NEW image's" "$(ev build) $(ev key) $(ev pending)" \
     "$(( mine + 100 )) NEW-ROM-KEY {\"target\":2,\"from\":1,\"started\":1,\"boots\":1,\"rollback\":false}"
  ck "an extra's record rides over (the next check restores its files); the files themselves do not" "$(ev extras) $(ev extras_files)" \
     '{"installed":["demo"],"version":"1.0.0"} gone'
  ck "storage/library flags state rides over" "$(ev storage_state)" '{"schema":1,"storage_enabled":true,"library_enabled":true}'
  # The TLS pair (DESIGN §install). The key is in no image the channel carries, so the kept one is all a
  # cat has after an upgrade: it must come back whole, and https with it.
  ck "the image under test is a real-identity ROM: the pair is in it" "$(tls_image_privkeys "$IMG" || true)" etc/travelcat/tls/privkey.pem
  ck "the TLS pair rides over the upgrade, key and cert byte for byte (compared, never shown)" "$(cmp -s "$B/mock/tls-before.sha" "$B/mock/tls-after.sha" && echo same || echo differs)" same
  ck "…so https is back on at the first boot after the upgrade" "$(ev tls_https)" "0.0.0.0:443|/etc/travelcat/tls/fullchain.pem|0"
  ck "every uci-defaults script of the new ROM ran again and was consumed" "$(ev defaults)" "[]"
  ck "…the schema stamp moves with the release: the migration step for the clock has run" "$(ev schema)" 3
  ck "an upgraded cat's clock leaves UTC for the zone the image ships (docs/OTA.md §3.1): the stock default, replaced once" "$(ev zone)" "MST7MDT,M3.2.0,M11.1.0"
  ck "…and the stock zonename that would overrule it goes with it" "$(ev zname)" ""
  ck "…and the image's own date keeps it, the way cron and tc-ota read it" "$(ev zdate)" "$(TZ='MST7MDT,M3.2.0,M11.1.0' date +%Z)"
  ck "a service the owner switched off stays off" "$(ev doh_link)" no

  # The config release 202612212208 left behind outlives it. sysupgrade keeps /etc/config, so its eight cgi_prefix
  # list lines rode the first broken unit's own rollback — and would ride every later image: uhttpd takes ONE prefix,
  # so its init script built one bogus -x argument from them and no CGI ran. The kept file lands on the new ROM
  # before its first boot, the uci-defaults run on top, and uhttpd is judged on the command its own init script builds.
  fresh; run_script "$B/root" "$B/configure.sh"; run_script "$B/root" "$B/broken-cgi.sh"
  ck "the backup carries /etc/config/uhttpd with the eight cgi_prefix list lines" "$(tar -xzOf "$B/mock/sysupgrade.tgz" etc/config/uhttpd | grep -c 'list cgi_prefix')" 8
  newrom $(( mine + 100 )) NEW-ROM-KEY; tar -xzf "$B/mock/sysupgrade.tgz" -C "$B/rom"
  ck "…onto the new ROM before its first boot, as preinit lays a kept archive down" "$(grep -c 'list cgi_prefix' "$B/rom/etc/config/uhttpd")" 8
  run_script "$B/rom" "$B/reboot.sh" --ro-bind "$WORK/radios.json" /inputs-radios.json "${ROMFS[@]}"
  ck "this image's first boot turns the kept list back into the one option /cgi-bin" "$(ev cgi_prefix)" "3:[option][cgi_prefix]['/cgi-bin']"
  ck "…65-travelcat-portal is what did it, and was consumed" "$(ev defaults)" "[]"
  uhttpd_exec_proof "$B/rom" ck || :

  # What every cat ran before 63-travelcat-root: a blank root password, password auth on, a key a bench
  # session added by hand. preinit restores exactly that over the new ROM, before uci-defaults run.
  fresh; run_script "$B/root" "$B/old-image.sh"
  newrom $(( mine + 100 )) NEW-ROM-KEY; tar -xzf "$B/mock/sysupgrade.tgz" -C "$B/rom"
  run_script "$B/rom" "$B/reboot.sh" --ro-bind "$WORK/radios.json" /inputs-radios.json "${ROMFS[@]}"
  ck "a kept BLANK root password does not come back: locked" "$(ev rootpw)" locked
  ck "…the kept password-enabled dropbear is key-only again" "$(ev pwauth)" off/off
  ck "…and a hand-added key is not the image's: gone" "$(ev akeys)" image-list/-rw-------

  fresh; run_script "$B/root" "$B/configure.sh"; run_script "$B/root" "$B/chosen-zone.sh"
  newrom $(( mine + 100 )) NEW-ROM-KEY; tar -xzf "$B/mock/sysupgrade.tgz" -C "$B/rom"
  run_script "$B/rom" "$B/reboot.sh" --ro-bind "$WORK/radios.json" /inputs-radios.json "${ROMFS[@]}"
  ck "…a zone the owner chose for the cat is not the stock default, and the upgrade leaves it alone" "$(ev zone)/$(ev zdate)" "EST5EDT,M3.2.0,M11.1.0/EST"

  # …and what the new image brings for the cert. Every image carries the cert, so a renewal arrives as a
  # NEWER cert for the SAME key in the new ROM, under the kept (old) one. The first boot judges it on
  # the cat, with BusyBox awk and nothing else: the key must be this cat's, and the cert strictly
  # newer and unspent. Anything else is left exactly as it was, and said.
  local kdir=$B/pristine/etc/travelcat/tls variant romc note
  for variant in adopt rollback otherkey; do
    fresh; run_script "$B/root" "$B/configure.sh"
    newrom $(( mine + 100 )) NEW-ROM-KEY
    case $variant in
      adopt)    sim_pair "$B/renewed" "$kdir/privkey.pem" 365 ;;   # this cat's own key, a year ahead: a renewal
      rollback) sim_pair "$B/renewed" "$kdir/privkey.pem" 5 ;;     # this cat's own key, nearly spent: an older image
      otherkey) sim_pair "$B/renewed" "" 365 ;;                    # another key: a rotation nobody pushed to this cat
    esac
    cp "$B/renewed/fullchain.pem" "$B/rom/etc/travelcat/tls/fullchain.pem"; romfs_of "$B/rom"
    tar -xzf "$B/mock/sysupgrade.tgz" -C "$B/rom"
    run_script "$B/rom" "$B/reboot.sh" --ro-bind "$WORK/radios.json" /inputs-radios.json "${ROMFS[@]}"
    if [ "$(same_as "$B/rom/etc/travelcat/tls/fullchain.pem" "$B/renewed/fullchain.pem")" = same ]; then romc=rom; else romc=kept; fi
    case $variant in
      adopt)    note="a newer cert for this cat's key: taken" ; want="rom 0.0.0.0:443" ;;
      rollback) note="an older cert for this cat's key: the kept one stays" ; want="kept 0.0.0.0:443" ;;
      otherkey) note="a cert for ANOTHER key: the kept one stays" ; want="kept 0.0.0.0:443" ;;
    esac
    ck "after the upgrade, the ROM's cert is — $note" "$romc $(ev tls_https | cut -d'|' -f1)" "$want"
    ck "…the key untouched" "$(same_as "$B/rom/etc/travelcat/tls/privkey.pem" "$kdir/privkey.pem")" same
    case $variant in
      adopt)    want="tc-tls: took the new image's cert" ;;
      otherkey) want="tc-tls: the new image's cert is not for this cat's key" ;;
      *)        want="" ;;   # nothing to say: what the cat has is the newer one
    esac
    ck "…and the first boot says what it did" "$(grep -o -E "tc-tls: (took the new image.s cert|the new image.s cert is not for this cat.s key)" "$B/mock/uad.out" | head -n1)" "$want"
  done

  fresh; printf '/etc/travelcat\n' > "$B/root/lib/upgrade/keep.d/travelcat"   # the keep list this replaces
  run_script "$B/root" "$B/configure.sh"
  newrom $(( mine + 100 )) NEW-ROM-KEY; tar -xzf "$B/mock/sysupgrade.tgz" -C "$B/rom"
  run_script "$B/rom" "$B/reboot.sh" --ro-bind "$WORK/radios.json" /inputs-radios.json "${ROMFS[@]}"
  ck "why the keep list is narrow: keeping all of /etc/travelcat makes the OLD stamp and key shadow the new image" \
     "$(ev build) $(ev key)" "$mine $(sed -n 2p "$B/pristine/etc/travelcat/ota.pubkey" | cut -c1-16)"
}

newrom_public() {   # newrom_public <build> <pubkey marker>: new ROM from the --public-identity overlay (generic)
  rm -rf "$B/rom-public" "$B/overlay-public"
  extract_rootfs "$IMG" "$B/rom-public"
  tools/build-image.sh --stage-only generic >/dev/null
  cp -a build/overlay-generic "$B/overlay-public"
  cp -a "$B/overlay-public/." "$B/rom-public/"
  ln -sf ../init.d/tc-ota "$B/rom-public/etc/rc.d/S11tc-ota"
  jq ".build_id = $1" "$B/rom-public/etc/travelcat/version.json" > "$B/v.json"; mv -f "$B/v.json" "$B/rom-public/etc/travelcat/version.json"
  printf 'untrusted comment: marker\n%s\n' "$2" > "$B/rom-public/etc/travelcat/ota.pubkey"
  romfs_of "$B/rom-public"
}

scenario_keep_identity() {   # OLD ROM real identity -> NEW ROM --public-identity: identity survives (no flip)
  local mine old_host old_ssid old_cat new=$(( $(my_build) + 100 ))
  mine=$(my_build)
  old_host=$ID_HOST old_ssid=$ID_SSID
  old_cat=$(jq -r '.cat_name // empty' "$B/pristine/etc/travelcat/unit.json")
  cat > "$B/configure-id.sh" <<'EOF'
uci set travelcat.config.walkthrough_done=1
uci commit travelcat; chmod 0644 /etc/config/travelcat
/sbin/sysupgrade -b /tc-sim/mock/sysupgrade.tgz
EOF
  cat > "$B/id-boot.sh" <<'EOF'
umask 022
mkdir -p /tmp/sysinfo /tmp/.uci /var/run /var/lock /var/log /var/tmp /tmp/resolv.conf.d; chmod 0700 /tmp/.uci
echo cudy,tr1200-v1 > /tmp/sysinfo/board_name
/bin/board_detect /tmp/board.json >/dev/null && mv /tmp/board.json /etc/board.json
/bin/config_generate >/dev/null
ucode /usr/share/hostap/wifi-detect.uc
jq '.wlan += input' /etc/board.json /inputs-radios.json > /etc/board.json.new && mv /etc/board.json.new /etc/board.json
ucode /lib/wifi/mac80211.uc | uci -q batch
for phy in phy0 phy1; do
  ACTION=add DEVPATH=/devices/virtual/ieee80211/$phy HOTPLUG_TYPE=ieee80211 /sbin/hotplug-call ieee80211 2>/dev/null
done
eval "$(sed -n '/^uci_apply_defaults() {/,/^}/p' /etc/init.d/boot)"
uci_apply_defaults >/dev/null 2>&1; cd /
echo "host=$(uci -q get system.@system[0].hostname)"
echo "ssid=$(uci -q get wireless.default_radio0.ssid)/$(uci -q get wireless.default_radio1.ssid)"
echo "cat=$(jq -r .cat_name /etc/travelcat/unit.json 2>/dev/null)"
echo "unit_ssid=$(sed -n "s/^TC_SSID='\(.*\)'$/\1/p" /etc/travelcat/unit.conf 2>/dev/null)"
echo "override=$(sed -n "s/^TC_SSID='\(.*\)'$/\1/p" /etc/travelcat/identity-override.conf 2>/dev/null)"
echo "api=$(REQUEST_METHOD=GET QUERY_STRING=op=state /www/cgi-bin/tc-api 2>/dev/null | tail -n 1 | jq -r .cat)"
echo "tls_key=$([ -s /etc/travelcat/tls/privkey.pem ] && echo kept || echo gone)"
echo "tls_https=$(uci -q get uhttpd.main.listen_https)|$(uci -q get uhttpd.main.cert)|$(uci -q get uhttpd.main.redirect_https)"
EOF
  cat > "$B/id-reset.sh" <<'EOF'
umask 022
mkdir -p /tmp/sysinfo /tmp/.uci /var/run /var/lock /var/log /var/tmp /tmp/resolv.conf.d; chmod 0700 /tmp/.uci
echo cudy,tr1200-v1 > /tmp/sysinfo/board_name
rm -f /etc/board.json /etc/config/system /etc/config/wireless
/bin/board_detect /tmp/board.json >/dev/null && mv /tmp/board.json /etc/board.json
/bin/config_generate >/dev/null
ucode /usr/share/hostap/wifi-detect.uc
[ -f /etc/config/wireless ] || touch /etc/config/wireless
jq '.wlan += input' /etc/board.json /inputs-radios.json > /etc/board.json.new && mv /etc/board.json.new /etc/board.json
ucode /lib/wifi/mac80211.uc | uci -q batch
for phy in phy0 phy1; do
  ACTION=add DEVPATH=/devices/virtual/ieee80211/$phy HOTPLUG_TYPE=ieee80211 /sbin/hotplug-call ieee80211 2>/dev/null
done
echo "host=$(uci -q get system.@system[0].hostname)"
echo "ssid=$(uci -q get wireless.default_radio0.ssid)/$(uci -q get wireless.default_radio1.ssid)"
echo "cat=$(jq -r .cat_name /etc/travelcat/unit.json 2>/dev/null)"
echo "unit_ssid=$(sed -n "s/^TC_SSID='\(.*\)'$/\1/p" /etc/travelcat/unit.conf 2>/dev/null)"
echo "override=$(sed -n "s/^TC_SSID='\(.*\)'$/\1/p" /etc/travelcat/identity-override.conf 2>/dev/null)"
EOF
  fresh; run_script "$B/root" "$B/configure-id.sh"
  ck "old real ROM backup carries the real identity files" "$(tar -tzf "$B/mock/sysupgrade.tgz" | grep -c -E '^etc/travelcat/unit\.(conf|json)$')" 2
  newrom_public "$new" NEW-PUBLIC-KEY
  ck "new ROM is a public-identity build (generic unit.conf + override)" \
     "$(sed -n "s/^TC_SSID='\(.*\)'$/\1/p" "$B/rom-public/etc/travelcat/unit.conf")/$(sed -n "s/^TC_SSID='\(.*\)'$/\1/p" "$B/rom-public/etc/travelcat/identity-override.conf")" \
     "Unit A express/Unit A express"
  tar -xzf "$B/mock/sysupgrade.tgz" -C "$B/rom-public"   # kept config + kept real identity over the public ROM
  run_script "$B/rom-public" "$B/id-boot.sh" --ro-bind "$WORK/radios.json" /inputs-radios.json "${ROMFS[@]}"
  ck "post-upgrade hostname + SSID stay the kept real identity" "$(ev host)/$(ev ssid)" "$old_host/$old_ssid/$old_ssid"
  ck "post-upgrade cat_name/display_name stay real (unit.json/conf kept)" "$(ev cat) $(ev api) $(ev unit_ssid)" "$old_cat $old_cat $old_ssid"
  ck "the generic override is present but did not win over the kept real unit.conf" "$(ev override)" "Unit A express"
  # The new ROM is a channel image: it carries no key. The kept key is the cat's, and https needs nothing else.
  ck "a keyless channel image + the kept key: https is on (kept key, no baked key)" "$(ev tls_key) $(ev tls_https)" "kept 0.0.0.0:443|/etc/travelcat/tls/fullchain.pem|0"
  ck "…and the kept key is the one the old ROM held" "$(same_as "$B/rom-public/etc/travelcat/tls/privkey.pem" "$B/pristine/etc/travelcat/tls/privkey.pem")" same

  # the kept real identity files are still in place when the config is regenerated on the public ROM
  # (that is a keep-settings upgrade again — NOT a factory reset: that wipes /etc/travelcat with the
  # rest of the overlay, and a public-identity image then re-arms generic; docs/OTA.md §4)
  mkdir -p "$B/kept-identity"
  cp -a "$B/rom-public/etc/travelcat/unit.conf" "$B/rom-public/etc/travelcat/unit.json" "$B/kept-identity/"
  newrom_public "$new" NEW-PUBLIC-KEY
  cp -a "$B/kept-identity/unit.conf" "$B/kept-identity/unit.json" "$B/rom-public/etc/travelcat/"
  run_script "$B/rom-public" "$B/id-reset.sh" --ro-bind "$WORK/radios.json" /inputs-radios.json
  ck "config regenerated with the kept identity files: real hostname + SSID, override ignored" "$(ev host)/$(ev ssid)" "$old_host/$old_ssid/$old_ssid"
  ck "…cat_name/display_name stay real (unit.json/conf kept)" "$(ev cat) $(ev unit_ssid)" "$old_cat $old_ssid"
  ck "the generic override is present but the kept real unit.conf still wins" "$(ev override)" "Unit A express"
}

ask() { guest "$1"; echo "$OUT"; }   # ask <command>: its output (guest keeps it in OUT for the assertions)
cgi_post() {   # cgi_post <op> <body-json>: the real tc-api, the way uhttpd hands it a POST
  guest "printf %s '$2' | REQUEST_METHOD=POST QUERY_STRING=op=$1 /www/cgi-bin/tc-api 2>/dev/null | tail -n 1"
}
drain() { guest "/usr/bin/tc-state drain; $1"; }   # the engine consumes the spool, then waits as told

scenario_api() {   # the PWA's path: tc-api → the action spool → tc-state → tc-ota
  local new=$(( $(my_build) + 100 ))
  fresh; device_url "$BASE"; point "$(release "$new")" stable
  ota status >/dev/null
  cgi_post ota.auto '{"auto":false}'
  ck "POST ota.auto is queued" "$OUT" '{"ok":true,"queued":true}'
  drain ''
  ck "…the engine switches it off, in uci" "$(ask 'uci -q get travelcat.config.ota_auto')" 0
  ota status; ck "…and the status says so" "$(status .auto)" false
  cgi_post ota.auto '{"auto":"maybe"}'; drain ''
  ck "a value that is not true or false is refused where it lands" "$(ask 'uci -q get travelcat.config.ota_auto')" 0
  cgi_post ota.auto '{"auto":true}'; drain ''
  ck "…and back on" "$(ask 'uci -q get travelcat.config.ota_auto')" 1
  cgi_post ota.check '{}'
  ck "POST ota.check is queued" "$OUT" '{"ok":true,"queued":true}'
  drain 'i=0; while [ $i -lt 250 ] && ! grep -q "\"last_check\":[0-9]" /var/run/travelcat/ota.json 2>/dev/null; do sleep 0.2; i=$((i + 1)); done'
  ck "the engine ran the check: the offer is there" "$(status '.outcome, .available.build_id' | tr '\n' ' ')" "update-available $new"
  ck "…sysupgrade untouched by a check" "$(sysupgrade_calls)" ""
  guest "REQUEST_METHOD=GET QUERY_STRING=op=state /www/cgi-bin/tc-api 2>/dev/null | tail -n 1"
  ck "GET op=state carries the ota object" "$(jq -c '{a: .ota.available.build_id, s: .ota.supported, b: .ota.busy, st: .state}' <<<"$OUT")" "{\"a\":$new,\"s\":true,\"b\":null,\"st\":\"ONLINE\"}"
  guest "rm -f /var/run/travelcat/admin.token; REQUEST_METHOD=POST QUERY_STRING=op=admin.request /www/cgi-bin/tc-api 2>/dev/null | tail -n 1"
  ck "no side-switch grant on this cat" "$OUT" '{"granted":false,"hint":"flip the side switch (60s)"}'
  cgi_post ota.install '{}'
  ck "POST ota.install is queued without the side switch — the signature is the gate" "$OUT" '{"ok":true,"queued":true}'
  drain 'i=0; while [ $i -lt 300 ] && ! grep -q "^sysupgrade -v" /tc-sim/mock/log 2>/dev/null; do sleep 0.2; i=$((i + 1)); done'
  ck "POST ota.install → engine → tc-ota → sysupgrade, settings kept" "$(sysupgrade_calls)$(flags)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  sed -i 's/"version": "[^"]*"/"version": "9.9.9"/' "$B/channel/stable/latest.json"   # bytes changed after signing
  cgi_post ota.install '{}'
  ck "an unsigned offer is queued just the same: the CGI judges nothing about the offer" "$OUT" '{"ok":true,"queued":true}'
  drain 'i=0; while [ $i -lt 250 ] && ! jq -e ".busy == null" /var/run/travelcat/ota.json >/dev/null 2>&1; do sleep 0.2; i=$((i + 1)); done'
  ck "…but an update is already in flight: a second ask changes nothing — no second sysupgrade, the marker as it was" "$(sysupgrade_calls)$(fstate '[(.pending | [.target, .from, .boots] | map(tostring) | join(" "))] | join(" ")')" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;$new $(my_build) 0"
  ck "…and says so" "$(logged 'still settling' && echo yes || echo no)" yes
  reboot "$new"; ota postboot   # the box came back on the new build, and the first update settled
  cgi_post ota.install '{}'
  drain 'i=0; while [ $i -lt 250 ] && ! jq -e ".outcome == \"failed\"" /var/run/travelcat/ota.json >/dev/null 2>&1; do sleep 0.2; i=$((i + 1)); done'
  ck "…with nothing in flight, the updater's gates stop the unsigned offer: still no second sysupgrade" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "…said calmly" "$(status '.outcome, .problem' | tr '\n' ' ')" "failed The update channel did not pass its security check. Nothing was changed."
  cgi_post ota.nonsense '{}'
  ck "an unknown op is refused at the CGI" "$OUT" '{"error":"unknown op"}'
}

scenario_live() {   # the channel as it stands, on the cat that has to take it — nothing staged here, nothing signed here.
                     # TC_OTA_CHANNEL_DIR mirrors <base>/stable/latest.json{,.sig} and the release directory the manifest
                     # names; TRAVELCAT_SIM_IMAGE is the image that cat runs (its own userland, stamp, identity and ROM
                     # key); TC_OTA_AS=<commit> makes it run that commit's updater pair (staged by stage: /usr/bin/tc-ota
                     # and its tc-media). `sysupgrade -T` is the image's
                     # real validator, as in e2e/dry-run.sh; only the flash is recorded (docs/OTA.md §10).
  local dir=${TC_OTA_CHANNEL_DIR:-} base path file unit bid as=${TC_OTA_AS:-} m   # $as: only to say which updater ran
  if [ -z "$dir" ]; then echo "  (not run: TC_OTA_CHANNEL_DIR is unset — docs/OTA.md §10)"; return 0; fi
  m=$dir/stable/latest.json
  [ -s "$m" ] && [ -s "$m.sig" ] || { echo "  FAIL live: no stable/latest.json{,.sig} under $dir"; FAIL=$((FAIL + 1)); return 0; }
  unit=$(jq -r .unit "$B/pristine/etc/travelcat/unit.json"); bid=$(jq -r .build_id "$m")
  path=$(jq -r '.path // ""' "$m"); file=$(jq -r --arg u "$unit" '.units[$u].file // ""' "$m")
  [ -n "$path" ] && [ -n "$file" ] && [ -s "$dir/$path/$file" ] || { echo "  FAIL live: $dir/$path/$file is missing"; FAIL=$((FAIL + 1)); return 0; }
  mkdir -p "$B/channel/stable" "$B/channel/$path"
  cp "$m" "$m.sig" "$B/channel/stable/"; cp "$dir/$path/$file" "$B/channel/$path/$file"
  shim sysupgrade '#!/bin/sh
# -T is the image'"'"'s real validator (output kept); the flash itself is only recorded.
M=/tc-sim/mock
echo "sysupgrade $*" >> "$M/log"
case " $* " in *" -T "*) exec /sbin/sysupgrade -T "$2" >> "$M/sysupgrade-T.log" 2>&1 ;; esac
[ "$(cat "$M/sysupgrade-start" 2>/dev/null)" != fail ]'
  base=$BASE
  fresh; device_url "$base"
  echo "  (the cat: build $(my_build) $(jq -r .commit "$B/root/etc/travelcat/version.json"), unit $unit, /usr/bin/tc-ota from ${as:-this tree}; the channel: build $bid for it, min_build $(jq -r .min_build "$m"))"
  ota check
  ck "a check offers this cat the channel's build: what the PWA reads as Update available" "$(jq -c '{offer: .available.build_id, current: .current.build_id, busy, outcome, problem}' "$B/tmp/run/travelcat/ota.json")" "{\"offer\":$bid,\"current\":$(my_build),\"busy\":null,\"outcome\":\"update-available\",\"problem\":null}"
  ck "…and fetches nothing" "$(sysupgrade_calls)$([ -e "$B/tmp/travelcat-ota" ] && echo file || echo nofile)" "nofile"
  guest 'uci -q get travelcat.config.ota_url'
  ck "…the manifest's own url is adopted (on the real cat it already is the channel's)" "$OUT" "$(jq -r .url "$m")"

  fresh; device_url "$base"   # the same cat on another night: the pass itself, before the address could move
  ota run
  ck "the nightly pass (tc-ota run, the quiet hour) takes what the channel hands this cat: the real validator, then the flash" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  ck "…the image's own validator accepted it" "$(grep -c -i -E 'invalid|not supported|failed' "$B/mock/sysupgrade-T.log" 2>/dev/null)" 0
  ck "…what was handed over is the signed image, byte for byte" "$(sha256sum "$B/tmp/travelcat-ota/image.bin" | cut -d' ' -f1)" "$(jq -r --arg u "$unit" '.units[$u].sha256' "$m")"
  ck "…the status the PWA reads while it flashes, and the pass in flight on flash" "$(jq -c '{offer: .available.build_id, current: .current.build_id, busy, problem}' "$B/tmp/run/travelcat/ota.json")$(fstate '[(.pending | [.target, .from, .boots, .rollback] | map(tostring) | join(" "))] | join(" ")')" "{\"offer\":null,\"current\":$(my_build),\"busy\":\"installing\",\"problem\":null}$bid $(my_build) 0 false"

  fresh; device_url "$base"
  EXTRA=(--setenv TC_OTA_HOUR_NOW 14); mkdir -p "$B/tmp/run/travelcat/ui"; touch "$B/tmp/run/travelcat/ui/active"   # 14:00, the app open
  ota run --force; EXTRA=()
  if [ -n "$as" ]; then
    ck "that updater has no --force: asked at 14:00, it waits for its quiet hour" "$(logged 'not the quiet hour' && echo yes || echo no)$(sysupgrade_calls)" "yes"
  else
    ck "the same release on demand: 14:00, the app open, no grant anywhere — the real validator, then the flash" "$(sysupgrade_calls)" "-T /tmp/travelcat-ota/image.bin;-v /tmp/travelcat-ota/image.bin;"
  fi
}

# ---- the host tools around the pair --------------------------------------------------------------------------
# Nothing with a private key in it is ever uploaded, and the cert tool never lets the key change. Both run for
# real here, offline: a throwaway HOME (the owner's ota.conf and gh never come into it), stand-ins for gh, rsync,
# curl and git earlier in PATH that only record, a fake acme.sh that behaves as the real one's source says, and —
# for publish-ota.sh itself — a tiny repository holding the real scripts.

calls() { tr '\n' ';' < "$B/hostbin/called" 2>/dev/null; }
conf() {   # the throwaway ~/.config/travel-cat/ota.conf
  printf 'TC_OTA_UPLOAD=%s\nTC_OTA_GITHUB_REPO=sim/nothing\nTC_OTA_RSYNC_DEST=%s/nowhere\n' "$1" "$B" > "$B/fakehome/.config/travel-cat/ota.conf"
}

scenario_publish_guard() {   # the one choke point every upload passes through, and publish-ota.sh before it
  local G=$PWD/images/travelcat-$OWRT-unit-generic-sysupgrade.bin pub=$B/publish sk=$B/skel rc m f s k stamp clean
  [ -s "$G" ] || { echo "  FAIL no channel image at $G — tools/build-image.sh all first"; FAIL=$((FAIL + 1)); return 1; }
  rm -rf "$pub" "$sk" "$B/hostbin" "$B/fakehome"; mkdir -p "$pub" "$sk/tools" "$sk/images" "$sk/keys" "$B/hostbin" "$B/fakehome/.config/travel-cat"
  for m in gh rsync; do
    cat > "$B/hostbin/$m" <<SH
#!/bin/sh
echo "$m \$*" >> "$B/hostbin/called"
exit 1
SH
    chmod 755 "$B/hostbin/$m"   # an upload that happened leaves a trace; a real one can never be reached from here
  done
  echo "== the upload choke point (tools/ota-lib.sh): every upload passes through it"
  TC_OTA_UPLOAD=none ota_stage_release "$pub/real" "guard test" "$IMG"   # staging is local: a bench channel may hold a real-identity image
  ck "the image under test carries a key — the thing to refuse" "$(tls_image_privkeys "$IMG" || true)" etc/travelcat/tls/privkey.pem
  for m in github rsync; do
    conf "$m"; : > "$B/hostbin/called"
    ( PATH="$B/hostbin:$PATH"; TC_OTA_UPLOAD=$m TC_OTA_GITHUB_REPO=sim/nothing TC_OTA_RSYNC_DEST=$B/nowhere ota_upload_release "$pub/real" 202601010000 9.9.9 test ) > "$pub/$m.out" 2>&1 && rc=0 || rc=$?
    ck "…a release with a key in it is refused ($m)" "$rc" 1
    ck "……naming the file" "$(grep -c 'carries a private key: etc/travelcat/tls/privkey.pem' "$pub/$m.out")" 1
    ck "……before any network: the uploader never ran" "$(calls)" ""
  done
  TC_OTA_UPLOAD=none ota_stage_release "$pub/channel" "guard test" "A=$G" "B=$G"   # what publish-ota.sh stages
  ck "the channel's release is ONE image, both units' entry" "$(ls "$pub/channel" | grep -c '\.bin$') $(jq -c '[.units.A.file, .units.B.file] | unique | length' "$pub/channel/manifest.json") $(jq -r '.units.A.sha256 == .units.B.sha256' "$pub/channel/manifest.json")" "1 1 true"
  conf rsync; : > "$B/hostbin/called"
  ( PATH="$B/hostbin:$PATH"; TC_OTA_UPLOAD=rsync TC_OTA_RSYNC_DEST=$B/nowhere ota_upload_release "$pub/channel" 202601010000 9.9.9 test ) > "$pub/rsync-ok.out" 2>&1 && rc=0 || rc=$?
  ck "a keyless release is not stopped: it reaches the uploader" "$rc $(grep -c '^rsync -a .*travelcat-.*\.bin' "$B/hostbin/called")" "0 1"
  TLS_RENEW_DAYS=400000 tls_assert_cert_fresh "$G" > "$pub/stale.out" 2>&1 && rc=0 || rc=$?
  ck "a cert with too little run left is refused (the gate, asked for 400000 days)" "$rc $(grep -c 'day(s) left' "$pub/stale.out")" "1 1"
  tls_assert_cert_fresh "$G" && rc=0 || rc=$?
  ck "……and the real image's cert, at the real threshold, passes" "$rc" 0

  echo "== publish-ota.sh itself, from a tiny repository that holds the real scripts"
  for f in publish-ota.sh ota-lib.sh tls-lib.sh build-image.sh ota-usign; do cp "tools/$f" "$sk/tools/"; done
  for s in firstboot tcstate ota; do printf '#!/bin/sh\necho "RESULT stub %s"\n' "$s" > "$sk/tools/simulate-$s.sh"; done
  chmod 755 "$sk"/tools/simulate-*.sh; cp keys/ota.pubkey "$sk/keys/" 2>/dev/null || true
  git -C "$sk" init -q && git -C "$sk" add -A && git -C "$sk" -c user.name=sim -c user.email=sim@invalid commit -qm sim
  proof_of() {   # proof_of <image> [identity] [ok] [sha256] [commit] -> the receipt build-image.sh writes:
    local img=$1 id com sha checks n        # tier full and the five suites, each once, unless SIM_CHECKS / SIM_TIER say otherwise
    id=$(ota_read_image "$img" etc/travelcat/version.json | jq -r .build_id)
    com=$(ota_read_image "$img" etc/travelcat/version.json | jq -r .commit)
    sha=$(sha256sum "$img" | awk '{print $1}')
    checks=$(for n in ${SIM_CHECKS:-firstboot tcstate ota web e2e}; do jq -cn --arg n "$n" '{name: $n, pass: 1, fail: 0, seconds: 0, ok: true}'; done | jq -cs .)
    mkdir -p "$sk/build/proof"
    jq -n --arg id "$id" --arg c "${5:-$com}" --argjson ok "${3:-true}" --arg k "${2:-generic}" --arg v "${4:-$sha}" \
          --arg tier "${SIM_TIER:-full}" --argjson checks "$checks" \
      '{build_id: $id, commit: $c, ok: $ok, tier: $tier, checks: $checks, images: {($k): $v}}' > "$sk/build/proof/$id.json"
  }
  refused_matrix() {   # refused_matrix <what the gate must say> <SIM_CHECKS> [SIM_TIER]: a receipt that is not the full matrix, refused
    ( SIM_CHECKS="$2" SIM_TIER="${3:-full}" proof_of "$G" ); pubrun
    ck "……a receipt with $1 is refused" "$rc $(grep -c -F "is not the full matrix — refused: $1" "$pub/publish.out") $(ls "$sk/build/ota" 2>/dev/null | wc -l)" "1 1 0"
  }
  pubrun() {   # pubrun [TLS_RENEW_DAYS]
    rc=0; ( cd "$sk" && env HOME=$B/fakehome TC_OTA_KEY=$TC_OTA_KEY TC_OTA_USIGN_IMAGE=$G ${1:+TLS_RENEW_DAYS=$1} "$sk/tools/publish-ota.sh" --no-build --no-upload ) > "$pub/publish.out" 2>&1 || rc=$?
  }
  conf github; : > "$B/hostbin/called"
  ln -sf "$IMG" "$sk/images/$(basename "$G")"   # a key-bearing image where the channel's should be
  pubrun
  ck "publish refuses a key-bearing image: rc, the reason, nothing staged" "$rc $(grep -c 'REFUSED: .* carries a private key' "$pub/publish.out") $(ls "$sk/build" 2>/dev/null | wc -l)" "1 1 0"
  ck "……no simulator run, no uploader run" "$(grep -c 'simulators on' "$pub/publish.out") $(calls)" "0 "
  rm "$sk/images/$(basename "$G")"; ln -s "$G" "$sk/images/$(basename "$G")"
  stamp=$(ota_read_image "$G" etc/travelcat/version.json | jq -c .)
  clean=$(jq -r --arg p "$OWRT" '(.openwrt == $p) and (.commit | test("dirty") | not)' <<<"$stamp")
  # ---- the proof receipt gate (build/proof/<build-id>.json), as build-image.sh writes it ----
  pubrun
  ck "a publish without a proof receipt is refused, nothing staged" "$rc $(grep -c 'no proof receipt' "$pub/publish.out") $(ls "$sk/build" 2>/dev/null | wc -l)" "1 1 0"
  rc=0; ( cd "$sk" && env HOME=$B/fakehome TC_OTA_KEY=$TC_OTA_KEY TC_OTA_USIGN_IMAGE=$G TC_PROOF_WAIVED=1 "$sk/tools/publish-ota.sh" --no-build ) > "$pub/waiver-upload.out" 2>&1 || rc=$?
  ck "a proof waiver never uploads: an uploading publish with the waiver and no receipt is refused" "$rc $(grep -c 'proof waiver never uploads' "$pub/waiver-upload.out")" "1 1"
  rc=0; ( cd "$sk" && env HOME=$B/fakehome TC_OTA_KEY=$TC_OTA_KEY TC_OTA_USIGN_IMAGE=$G TC_PROOF_WAIVED=1 "$sk/tools/publish-ota.sh" --no-build --no-upload ) > "$pub/waiver-local.out" 2>&1 || rc=$?
  ck "the waiver is for manual local staging only: --no-upload stages, and says the proof was waived" "$rc $(grep -c 'proof receipt WAIVED' "$pub/waiver-local.out") $(ls "$sk/build/ota" 2>/dev/null | wc -l)" "0 1 1"
  rm -rf "$sk/build/ota"
  proof_of "$G" generic false
  pubrun
  ck "……a receipt that is not green is refused" "$rc $(grep -c 'is not green' "$pub/publish.out")" "1 1"
  proof_of "$G" generic true 0000000000000000000000000000000000000000000000000000000000000000
  pubrun
  ck "……a receipt whose sha256 is not the image's is refused" "$rc $(grep -c 'no longer matches the proof receipt' "$pub/publish.out")" "1 1"
  proof_of "$G" generic true '' 0000000
  pubrun
  ck "……a receipt naming another commit than the stamp is refused" "$rc $(grep -c 'names a different commit' "$pub/publish.out")" "1 1"
  proof_of "$G" A
  pubrun
  ck "……a receipt that does not cover the staged identity is refused" "$rc $(grep -c 'does not cover the generic image' "$pub/publish.out") $(ls "$sk/build/ota" 2>/dev/null | wc -l)" "1 1 0"
  # ---- a green ok is not enough: the receipt must be THE full matrix, tier full and the five suites each once ----
  refused_matrix "missing e2e" 'firstboot tcstate ota web'
  refused_matrix "duplicated e2e" 'firstboot tcstate ota web e2e e2e'
  refused_matrix "sim is not a suite of the full matrix" 'firstboot tcstate ota web e2e sim'
  refused_matrix "its tier is 3, not full" 'firstboot tcstate ota web e2e' 3
  proof_of "$G"   # the receipt build-image.sh writes for a proven image: the real gate passes
  pubrun
  ck "the channel's image passes both gates" "$rc $(grep -c REFUSED "$pub/publish.out")" "0 0"
  if [ "$clean" = true ]; then
    ck "……and, built from a committed tree, the release is staged: one image, both units, nothing uploaded" "$rc $(ls "$sk/build/ota" | wc -l) $(jq -r '[(.units | keys | join(","))] + [.units.A.sha256 == .units.B.sha256] | join(" ")' "$sk"/build/ota/v*/manifest.json) $(calls)" "0 1 A,B true "
    ck "……the default publish stages the generic (public, keyless) image" "$(ls "$sk"/build/ota/v*/ | grep -c '^travelcat-.*-generic-sysupgrade\.bin$') $(tls_assert_no_privkey "$sk"/build/ota/v*/travelcat-*.bin && echo keyless)" "1 keyless"
  else
    ck "……an image built from an uncommitted tree is stopped right after them, as publishing requires" "$rc $(grep -c 'images/ are older than the tree' "$pub/publish.out") $(ls "$sk/build" 2>/dev/null | wc -l)" "1 1 0"
  fi
  pubrun 400000
  ck "a nearly spent cert stops the release, before the sims" "$rc $(grep -c 'day(s) left' "$pub/publish.out") $(grep -c 'simulators on' "$pub/publish.out")" "1 1 0"
  echo x >> "$sk/tools/build-image.sh"; pubrun
  ck "an uncommitted tree is refused before anything else" "$rc $(grep -c 'uncommitted changes' "$pub/publish.out")" "1 1"
  : > "$B/hostbin/called"
  rc=0; ( cd "$sk" && env HOME=$B/fakehome TC_OTA_KEY=$TC_OTA_KEY TC_OTA_USIGN_IMAGE=$G "$sk/tools/publish-ota.sh" --no-build --no-upload --identity A ) > "$pub/real-pub.out" 2>&1 || rc=$?
  ck "a real-identity publish to the public channel is refused before anything runs" "$rc $(grep -c 'REFUSED: the real-identity image' "$pub/real-pub.out") $(grep -c 'simulators on' "$pub/real-pub.out") $(calls)" "1 1 0 "
  : > "$B/hostbin/called"
  rc=0; ( cd "$sk" && env HOME=$B/fakehome TC_OTA_KEY=$TC_OTA_KEY TC_OTA_USIGN_IMAGE=$G "$sk/tools/publish-ota.sh" --no-build --no-upload --identity A --local ) > "$pub/real-local.out" 2>&1 || rc=$?
  ck "……and --local refuses to upload it (stages only, TC_OTA_UPLOAD=none)" "$rc $(grep -c 'REFUSED: --local stages only' "$pub/real-local.out") $(grep -c 'simulators on' "$pub/real-local.out") $(calls)" "1 1 0 "
}

scenario_tls_cert() {   # tools/tls-cert.sh: the key never changes, and nothing is installed that is not for it
  local R=$B/cert-tool d rc out S k0 c0 c1
  rm -rf "$R" "$B/hostbin" "$B/fakehome"; mkdir -p "$R" "$B/hostbin" "$B/fakehome/.config/travel-cat"
  sim_pair "$R/ca" "" 3650   # the CA the fake acme.sh signs with, named as $TLS_ISSUER_RE
  cat > "$R/acme.sh" <<AW
#!/usr/bin/env bash
# acme.sh as its SOURCE says it behaves: --renew, forced or not, keeps the key in its store; --issue mints one.
set -euo pipefail
echo "acme \$*" >> "$R/log"
m= d=; while [ \$# -gt 0 ]; do case \$1 in --renew) m=renew ;; --issue) m=issue ;; -d) d=\$2; shift ;; esac; shift; done
s="\$TLS_ACME/\${d}_ecc"; mkdir -p "\$s"
if [ "\$m" = issue ] || [ "\$CERT_TEST_STRAY" = 1 ]; then openssl ecparam -name secp384r1 -genkey -out "\$s/\$d.key" 2>/dev/null
elif [ ! -s "\$s/\$d.key" ]; then echo "fake acme.sh: no key in the store to renew for" >&2; exit 3; fi
openssl req -new -key "\$s/\$d.key" -subj "/CN=\$d" -addext "subjectAltName=DNS:\$d" -out "\$s/\$d.csr"
openssl x509 -req -in "\$s/\$d.csr" -CA "\$CERT_CA/ca.pem" -CAkey "\$CERT_CA/ca.key" -CAcreateserial -days 365 -copy_extensions copy -out "\$s/\$d.cer" 2>/dev/null
cat "\$s/\$d.cer" "\$CERT_CA/ca.pem" > "\$s/fullchain.cer"; printf 'Le_Domain="%s"\n' "\$d" > "\$s/\$d.conf"
AW
  chmod 755 "$R/acme.sh"
  cat > "$B/hostbin/curl" <<'CW'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  */zones?name=*)   echo '{"success":true,"result":[{"id":"zone0"}]}' ;;
  */dns_records?*)  echo '{"success":true,"result":[{"id":"rec0","content":"192.168.77.1","proxied":false}]}' ;;
  *) echo "fake curl: $url" >&2; exit 1 ;;
esac
CW
  cat > "$B/hostbin/git" <<GT
#!/bin/sh
echo "BOOTSTRAP git \$*" >> "$R/log"; touch "$R/BOOTSTRAPPED"; exit 99   # only reached without a fake acme.sh in place
GT
  chmod 755 "$B/hostbin/"*
  printf 'export CF_API_TOKEN=%s\n' "fake-token-0000000000000000000000000000000000000" > "$R/cf-env"   # token-shaped, not a token
  new() {   # new <case> [days left]: a scratch TLS_DIR with a pair (or empty) and an acme home holding the fake
    d=$R/$1; rm -rf "$d"; mkdir -p "$d/tls" "$d/home" "$d/acme"; chmod 700 "$d/tls"; ln -s "$R/acme.sh" "$d/acme/acme.sh"
    [ -z "${2:-}" ] || sim_pair "$d/tls" "" "$2"; : > "$R/log"
  }
  run() {   # run [tool args…] — on the scratch dirs only; rc and its output are kept
    rc=0; out=$(CERT_CA=$R/ca TLS_DIR=$d/tls TLS_ACME=$d/acme TLS_CF_ENV=$R/cf-env HOME=$d/home PATH="$B/hostbin:$PATH" \
                CERT_TEST_STRAY=${CERT_TEST_STRAY:-0} tools/tls-cert.sh "$@" 2>&1) || rc=$?
  }
  id() { tls_key_id "$1" | cut -c1-12; }
  echo "== tools/tls-cert.sh"
  new fresh 90; run
  ck "a pair with a real run left: nothing done, nothing called" "$rc $(grep -c 'nothing to do' <<<"$out") $(wc -l < "$R/log")" "0 1 0"
  new due 5; S=$d/acme/${TLS_DOMAIN}_ecc; mkdir -p "$S"; printf 'Le_Domain="%s"\n' "$TLS_DOMAIN" > "$S/$TLS_DOMAIN.conf"
  openssl ecparam -name secp384r1 -genkey -out "$S/$TLS_DOMAIN.key" 2>/dev/null   # the store holds ANOTHER key
  k0=$(id "$d/tls/privkey.pem"); c0=$(sha256sum "$d/tls/fullchain.pem" | cut -c1-12); run
  ck "due: renewed with --renew — the mode that keeps a key, and forced" "$rc $(grep -c -x "acme --renew -d $TLS_DOMAIN --ecc -f" "$R/log")" "0 1"
  ck "……for the pinned key: the store was given it first and holds it after" "$(id "$S/$TLS_DOMAIN.key")" "$k0"
  ck "……a new cert, and it is for the pinned key" "$(tls_cert_key_id "$d/tls/fullchain.pem" | cut -c1-12) $( [ "$(sha256sum "$d/tls/fullchain.pem" | cut -c1-12)" = "$c0" ] && echo same || echo new)" "$k0 new"
  ck "……the key itself did not move" "$(id "$d/tls/privkey.pem")" "$k0"
  ck "……and a copy of the renewal state is kept beside the pair" "$([ -s "$d/tls/acme-store/$TLS_DOMAIN.conf" ] && id "$d/tls/acme-store/$TLS_DOMAIN.key" | cut -c1-12)" "$k0"
  c1=$(sha256sum "$d/tls/fullchain.pem" | cut -c1-12); CERT_TEST_STRAY=1 run --force
  ck "a cert for ANOTHER key (what --issue --force mints) is refused, nothing installed" "$rc $(grep -c 'does not match' <<<"$out") $(sha256sum "$d/tls/fullchain.pem" | cut -c1-12)" "1 1 $c1"
  ck "……and the store does not keep the other key" "$(id "$S/$TLS_DOMAIN.key")" "$k0"
  unset CERT_TEST_STRAY; rm -rf "$S"; run --force   # ~/.acme.sh rebuilt: no state for the name
  ck "a rebuilt ~/.acme.sh: the state comes back from the copy, the key with it" "$rc $(grep -c 'had no state' <<<"$out") $(id "$d/tls/privkey.pem")" "0 1 $k0"
  rm -rf "$S" "$d/tls/acme-store"; : > "$R/log"; run --force
  ck "……with no copy either: it stops and says why, before calling anything" "$rc $(grep -c 'mint a different key' <<<"$out") $(grep -c '^acme' "$R/log")" "1 1 0"
  new first; run
  ck "the first issue: --issue with no force, and the key it made is adopted as THE key" "$rc $(grep -c -x "acme --issue --dns dns_cf --server letsencrypt -d $TLS_DOMAIN --keylength ec-384" "$R/log") $(stat -c '%a' "$d/tls/privkey.pem")$(stat -c '%a' "$d/tls/fullchain.pem")" "0 1 600644"
  k0=$(id "$d/tls/privkey.pem"); run --rotate-key
  ck "--rotate-key: the only path that asks for a new key, and it says what must happen next" "$rc $(grep -c -- '--force$' "$R/log") $( [ "$(id "$d/tls/privkey.pem")" != "$k0" ] && echo new || echo same) $(ls "$d/tls" | grep -c rotated) $(grep -c 'BEFORE publishing' <<<"$out")" "0 1 new 1 1"
  rm -f "$d/tls/privkey.pem" "$d/tls/"*.rotated-*; : > "$R/log"; run --force
  ck "the key lost with the cert still there: stops short of minting another" "$rc $(grep -c 'is gone while' <<<"$out") $(grep -c '^acme' "$R/log")" "1 1 0"
  ck "…and the real acme.sh was never fetched: no run got past its fake" "$([ -e "$R/BOOTSTRAPPED" ] && echo bootstrapped || echo never)" never
}

# ---- the bench -----------------------------------------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 0; fi   # sourced for a bench: helpers only
SCENARIOS=(cron clock lock check install room handoff gates force postboot health keep keep_identity api publish_guard tls_cert live)
if [[ ${1:-} == list ]]; then printf '%s\n' "${SCENARIOS[@]}"; exit 0; fi
stage
BASE=$(channel)
trap 'pkill -f "http.server .* --directory $B/channel" 2>/dev/null; umount "$BINFMT" 2>/dev/null || true; rmdir "$BINFMT" 2>/dev/null || true' EXIT
echo "== mock channel on $BASE"
for s in ${*:-${SCENARIOS[*]}}; do
  p=$PASS f=$FAIL; t=$SECONDS
  echo "== $s"
  "scenario_$s" || echo "  (scenario aborted)"
  echo "RESULT $s: pass=$((PASS - p)) fail=$((FAIL - f)) ($((SECONDS - t))s)"
done
echo "RESULT ota: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
