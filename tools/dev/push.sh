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
# Both units answer at 192.168.77.1 and this PC's Wi-Fi hops between them, so a push is
# closed unless it is certainly talking to unit B:
#   - it holds unit B's lease (unit-lease.sh) for the WHOLE run, from before the first
#     request to the end, and its exit releases only the lease it acquired itself;
#   - before the first write, and again before every later write (each service restart, the
#     drift stamp), it asserts that the active SSID (the beacon) is unit B's and that the cat
#     answering op=state is unit B's. Any mismatch fails CLOSED with one sentence, before
#     anything is written. It never switches Wi-Fi itself: cat.sh B state attaches this PC.
# Because the lease is held, nothing here goes through cat.sh (the lease refuses a second
# acquire by the same client): the same assertions and requests run over this tool's own ssh.
#
# Service model: only the service the files belong to is restarted (the map below), then a
# smoke check proves op=state answers and every restarted service is up. The push records a
# drift stamp on the router (/etc/travelcat/dev-drift.list) and a local mirror under build/
# so a release knows the unit is dirty until its next OTA replaces the files.
#
#   tools/dev/push.sh --selftest    host only, against a stand-in unit: no router is contacted
#
# Never prints a router name, SSID or key.
set -euo pipefail
cd "$(dirname "$0")/../.."

# ---- selftest: a stand-in unit -----------------------------------------------------------------------------
# Fake ssh, nmcli and curl go first on PATH. Every absolute /usr/bin/, /etc/ or /www/ path in a
# remote command is rewritten under a temp root, so the REAL commands run as plain sh on this PC
# and what they wrote can be checked. The lease is the real unit-lease.sh on a private lease dir
# (never the real one); this script and unit-lease.sh are reached through a temp "repo" that
# holds two generated identities — never a real name or SSID.
selftest() {   # the cases run in a temp tree that is removed however they end (no EXIT trap: a command substitution inherits it)
  local T r=0
  T=$(mktemp -d)
  selftest_cases "$T" || r=$?
  rm -rf "$T"
  return "$r"
}
selftest_cases() {
  local T=$1 ROOT=$PWD U R fail=0 n=0 hex
  export TC_LEASE_DIR=$T/lease
  U=$T/unit; R=$U/root
  mkdir -p "$TC_LEASE_DIR" "$T/tools/dev" "$T/identities" "$U/bin" "$U/state" "$U/root/www" \
           "$R/usr/bin" "$R/etc/init.d" "$T/files/usr/bin" "$T/web/js"
  ln -s "$ROOT/tools/dev/push.sh" "$T/tools/dev/push.sh"
  cp "$ROOT/tools/dev/unit-lease.sh" "$T/tools/dev/"
  printf '#!/bin/sh\necho new\n' > "$T/files/usr/bin/tc-x"
  printf 'body{}\n' > "$T/web/js/x.css"
  hex=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
  jq -n --arg s "self-$hex" --arg c "selfcat-$hex" '{ssid: $s, cat_name: $c}' > "$T/identities/unit-B.json"
  echo "export U=$U R=$R LEASE=$TC_LEASE_DIR BSSID=self-$hex" > "$U/env.sh"
  export U R LEASE=$TC_LEASE_DIR
  cat > "$U/held.sh" <<'HELD'
# sourced by the fakes: 1 when a unit-lease holder for unit B is live, by its own cmdline
held() {
  local d
  for d in /proc/[0-9]*; do
    # as unit-lease.sh names a holder: its own cmdline says "__hold B" and this lock's path
    [ -r "$d/cmdline" ] || continue
    tr '\0' ' ' < "$d/cmdline" | grep -q -F "unit-lease.sh __hold B " || continue
    tr '\0' ' ' < "$d/cmdline" | grep -q -F "$LEASE/unit-B.lock" || continue
    echo 1; return
  done
  echo 0
}
HELD
  cat > "$U/bin/ssh" <<'EOF'
#!/usr/bin/env bash
# the stand-in's ssh: every request is one line in $U/calls, `held=<0|1> <state|write> <command>`
. "$U/env.sh"; . "$U/held.sh"
while [ $# -gt 0 ]; do case $1 in -i|-o) shift 2 ;; -*) shift ;; *) break ;; esac; done
eval "cmd=\${$#}"
tag=write; case $cmd in *tc-api?op=state*) tag=state ;; esac
echo $(( $(cat "$U/n" 2>/dev/null || echo 0) + 1 )) > "$U/n"   # the stand-in's clock: a Wi-Fi hop can be set for the Nth request
if [ "$tag" = state ] && [ -f "$U/state/flip-at" ] && [ "$(cat "$U/n")" -ge "$(cat "$U/state/flip-at")" ]; then echo other > "$U/state/ssid"; fi
echo "held=$(held) $tag $cmd" >> "$U/calls"
PATH="$U/bin:$PATH" exec sh -c "$(printf '%s' "$cmd" | sed -e "s#/usr/bin/#$R/usr/bin/#g" -e "s#/etc/#$R/etc/#g" -e "s#/www/#$R/www/#g" -e "s#-C /\$#-C $R/#")"
EOF
  cat > "$U/bin/nmcli" <<'EOF'
#!/usr/bin/env bash
[ -f "$U/state/ssid" ] && printf 'yes:%s\n' "$(cat "$U/state/ssid")"; exit 0
EOF
  cat > "$U/bin/curl" <<'EOF'
#!/usr/bin/env bash
jq -n --arg c "$(cat "$U/state/cat" 2>/dev/null)" '{cat: $c}'
EOF
  printf '#!/bin/sh\necho "restarted $1" >> %s/init.log\n' "$U" > "$R/etc/init.d/tc-x"
  printf '#!/bin/sh\necho "restarted $1" >> %s/init.log\n' "$U" > "$R/etc/init.d/uhttpd"
  chmod +x "$R/etc/init.d/tc-x" "$R/etc/init.d/uhttpd" "$U/bin/"*
  export PATH="$U/bin:$PATH"
  pass() { n=$((n + 1)); echo "  ok $n — $1"; }
  red() { echo "push --selftest: RED — $*" >&2; fail=1; }
  push() ( "$T/tools/dev/push.sh" "$@" >"$U/out" 2>"$U/err"; echo $? > "$U/rc" )   # rc in a file: set -e never sees it
  rc() { cat "$U/rc"; }
  lease_free() { tools/dev/unit-lease.sh acquire B 5 </dev/null 2>&1 && tools/dev/unit-lease.sh release B; }
  writes() { grep -v ' state ' "$U/calls" 2>/dev/null | wc -l; }
  nothing_written() { [ ! -e "$R/usr/bin/tc-x" ] && [ ! -e "$R/etc/travelcat/dev-drift.list" ] && [ ! -e "$U/init.log" ]; }
  reset() {
    rm -rf "$U/calls" "$U/n" "$U/init.log" "$U/rc" "$U/out" "$U/err" "$U/state/flip-at" "$R/etc/travelcat" "$R/usr/bin/tc-x" "$R/www" "$T/build"
    mkdir -p "$R/www"; echo "self-$hex" > "$U/state/ssid"; echo "selfcat-$hex" > "$U/state/cat"
  }

  # 1. green: every request under the lease, an assertion right before each write phase, delivered
  reset; push files/usr/bin/tc-x web/js/x.css
  if [ "$(rc)" = 0 ] && cmp -s "$T/files/usr/bin/tc-x" "$R/usr/bin/tc-x" && [ -f "$R/www/travelcat/js/x.css" ] \
     && [ -s "$R/etc/travelcat/dev-drift.list" ] && [ -s "$T/build/dev-drift-unit-B.json" ]; then :; else
    red "a green push did not deliver files, stamp drift and exit 0 (rc=$(rc)): $(cat "$U/err")"; fi
  [ "$(sed -n 1p "$U/calls" | cut -d' ' -f2)" = state ] || red "the first request was not the identity assertion"
  for w in 'tar -xf' 'dev-drift.list'; do   # the request right before each write phase is an assertion
    [ "$(awk -v w="$w" '$0 ~ w && !d { print p; d=1 } { p=$2 }' "$U/calls")" = state ] || red "'$w' ran without an assertion right before it"
  done
  [ "$(grep -c '^held=1 ' "$U/calls")" = "$(wc -l < "$U/calls")" ] || red "a request ran with the lease not held"
  lease_free || red "the lease was not released at exit"
  [ $fail = 0 ] && pass "green push: every request under the lease, an assertion before each write phase, delivered, drift stamped, lease released"

  # 2. this PC is on another unit's Wi-Fi: one-sentence refusal, not one request sent
  reset; echo other > "$U/state/ssid"; push files/usr/bin/tc-x
  { [ "$(rc)" != 0 ] && grep -q 'REFUSED' "$U/err" && [ ! -e "$U/calls" ] && nothing_written && lease_free; } \
    || red "a wrong SSID must refuse with nothing sent and nothing written"
  [ $fail = 0 ] && pass "wrong SSID: one-sentence refusal, no request, nothing written, lease released"

  # 3. the beacon says unit B but the cat at 192.168.77.1 answers with another name: the
  #    read-only assertion runs, then refusal with nothing written and no identity printed
  reset; echo othercat > "$U/state/cat"; push files/usr/bin/tc-x
  { [ "$(rc)" != 0 ] && grep -q 'REFUSED' "$U/err" && [ "$(writes)" = 0 ] && nothing_written && lease_free; } \
    || red "a wrong cat name must refuse after the read-only assertion and before any write"
  grep -q -e "othercat" -e "self-$hex" "$U/out" "$U/err" && red "a refusal printed an identity"
  [ $fail = 0 ] && pass "wrong cat name: read-only assertion, then refusal before any write, no identity printed"

  # 4. the Wi-Fi changes under a running push: the re-assertion before a later phase stops it
  reset; echo 3 > "$U/state/flip-at"; push files/usr/bin/tc-x
  { [ "$(rc)" != 0 ] && grep -q 'REFUSED' "$U/err" && [ ! -e "$R/etc/travelcat/dev-drift.list" ] && lease_free; } \
    || red "a Wi-Fi hop mid-push must stop the later write phases"
  [ $fail = 0 ] && pass "Wi-Fi hop mid-push: the next write phase is refused"

  # 5. unit A by argument: one sentence, nothing acquired, no request
  reset; push --unit A files/usr/bin/tc-x
  { [ "$(rc)" != 0 ] && [ "$(grep -c 'REFUSED' "$U/err")" = 1 ] && [ ! -e "$U/calls" ] && lease_free; } \
    || red "unit A must be refused in one sentence with nothing acquired"
  [ $fail = 0 ] && pass "unit A: refused in one sentence, nothing acquired"

  # 6. an exit before the acquire releases nothing: another lane's live lease survives a
  #    refused push, and a push that cannot get the lease leaves that holder alive too
  reset; rm -f "$T/files/usr/bin/tc-x"
  bash -c "'$T/tools/dev/unit-lease.sh' acquire B 5 </dev/null; sleep 25" & other=$!
  for _ in $(seq 40); do grep -l -a -F "unit-lease.sh __hold B " /proc/[0-9]*/cmdline 2>/dev/null | grep -q . && break; sleep 0.1; done
  push files/usr/bin/tc-x; r1=$(rc)
  push --wait 1 web/js/x.css; r2=$(rc)
  alive=held; tools/dev/unit-lease.sh acquire B 2 >/dev/null 2>&1 </dev/null && alive=free
  { [ "$r1" != 0 ] && [ "$r2" != 0 ] && [ "$alive" = held ] && [ ! -e "$U/calls" ]; } \
    || red "a push that acquired nothing must not release another lane's lease (r1=$r1 r2=$r2 $alive)"
  kill "$other" 2>/dev/null; wait "$other" 2>/dev/null || :; tools/dev/unit-lease.sh release B 2>/dev/null || :
  [ $fail = 0 ] && pass "exits before acquire and a busy lease: another lane's holder is left alive"

  # 7. the header tells the truth: no cat.sh call under a held lease, the release is conditional
  ! grep -q -E '^\s*tools/dev/cat\.sh' tools/dev/push.sh || red "push.sh calls cat.sh while it holds the lease"
  grep -q 'HELD = 1 ] && tools/dev/unit-lease.sh release' tools/dev/push.sh || red "the exit trap must release only an acquired lease"
  [ $fail = 0 ] && pass "header matches behavior: no cat.sh under a held lease, conditional release"

  if [ $fail = 0 ]; then echo "push --selftest: green — $n case(s)"; else echo "push --selftest: RED"; fi
  exit $fail
}

case ${1:-} in
  --selftest) shift; selftest; exit $? ;;
  -h|--help) sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

unit=B wait=120
while [ $# -gt 0 ]; do
  case $1 in
    --unit) unit=$2; shift 2 ;;
    --wait) wait=$2; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    --) shift; break ;;
    *) break ;;
  esac
done
[ "$unit" = B ] || { echo "push.sh: REFUSED — unit A is never hot-pushed (flash it after a green receipt, release.sh)" >&2; exit 2; }
[ $# -ge 1 ] || { echo "usage: push.sh [--unit B] <paths...>" >&2; exit 2; }

# real identities are gitignored: a worktree uses the primary checkout's copy (cat.sh's source)
ident=identities/unit-$unit.json
[ -s "$ident" ] || ident=$HOME/Projects/travel-cat/identities/unit-$unit.json
[ -s "$ident" ] || { echo "push.sh: identities/unit-$unit.json missing — run tools/gen-identity.sh in the primary checkout" >&2; exit 2; }
ssid=$(jq -r '.ssid // empty' "$ident")
name=$(jq -r '.cat_name // empty' "$ident")
[ -n "$ssid" ] && [ -n "$name" ] || { echo "push.sh: $ident has no ssid/cat_name" >&2; exit 2; }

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

KEY=$HOME/.ssh/id_rsa_tc
[ -r "$KEY" ] || { echo "push.sh: $KEY missing" >&2; exit 2; }
kh=$(mktemp)
HELD=0   # the trap releases only a lease THIS run acquired: an exit before it never touches another lane's
cleanup() {
  [ "$HELD" = 1 ] && tools/dev/unit-lease.sh release "$unit" 2>/dev/null || :
  rm -f "$kh"
}
trap cleanup EXIT
# the lease is held through the whole run (one critical section: push, restarts, drift, smoke)
tools/dev/unit-lease.sh acquire "$unit" "$wait"; HELD=1
SSH=(ssh -i "$KEY" -o IPQoS=none -o UserKnownHostsFile="$kh" -o StrictHostKeyChecking=accept-new \
     -o ConnectTimeout=8 -o BatchMode=yes root@192.168.77.1)

# the SSID the Wi-Fi device is actually ON (the beacon), never a saved profile's NAME —
# as cat.sh reads it. Never switches Wi-Fi and never prints either identity.
current_ssid() { nmcli -t -f ACTIVE,SSID dev wifi list --rescan no 2>/dev/null | awk -F: '$1 == "yes" {sub(/^yes:/, ""); print; exit}'; }
assert_unit() {   # <phase>: the beacon is unit B's AND the cat answering op=state is unit B's, or refuse
  if [ "$(current_ssid)" != "$ssid" ]; then
    echo "push.sh: REFUSED — this PC's Wi-Fi is not on unit $unit's network, so 192.168.77.1 may be another cat; attach with cat.sh $unit state first (fail closed)" >&2
    exit 1
  fi
  live=$("${SSH[@]}" "curl -fsS --max-time 10 'http://192.168.77.1/cgi-bin/tc-api?op=state'" 2>/dev/null </dev/null | jq -r '.cat // empty' || true)
  [ "$live" = "$name" ] || { echo "push.sh: REFUSED — the cat at 192.168.77.1 is not unit $unit (identity mismatch; fail closed)" >&2; exit 1; }
}

t0=$SECONDS
echo "== push -> unit B: ${dests[*]}"
assert_unit push
# tar streams preserve mode; owner is forced to root (busybox tar restores what the archive says)
[ ${#rom_paths[@]} -eq 0 ] || tar -C files --owner=0 --group=0 --numeric-owner -cf - "${rom_paths[@]}" \
  | "${SSH[@]}" 'tar -xf - -C /'
[ ${#web_paths[@]} -eq 0 ] || tar -C web --owner=0 --group=0 --numeric-owner \
      --transform "s,^,www/travelcat/," -cf - "${web_paths[@]}" \
      | "${SSH[@]}" 'tar -xf - -C /'

# restart only what the files belong to, once each — asserted again before each restart
for s in $services; do
  assert_unit "restart $s"
  echo "== restarting $s"
  "${SSH[@]}" "/etc/init.d/$s restart" </dev/null >/dev/null
done

# smoke: op=state answers from unit B, and every restarted service is up
assert_unit smoke
for s in $services; do
  case $s in
    firewall|network) "${SSH[@]}" "/etc/init.d/$s reload" >/dev/null 2>&1 </dev/null || : ;;   # reloads have no status
    *) if "${SSH[@]}" "/etc/init.d/$s status" </dev/null >/dev/null 2>&1 \
       || "${SSH[@]}" "pgrep -f $s" </dev/null >/dev/null; then :; else
         echo "push.sh: smoke RED — service $s is not up after restart" >&2; exit 1; fi ;;
  esac
done

# drift stamps: on the router (append) and a local mirror for the release summary
assert_unit drift
tree=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
stamp=$(jq -cn --arg at "$(date -u +%FT%TZ)" --arg tree "$tree" --argjson files "$(printf '%s\n' "${dests[@]}" | jq -R . | jq -s .)" \
  '{at: $at, tree: $tree, files: $files}')
printf '%s\n' "$stamp" | "${SSH[@]}" 'mkdir -p /etc/travelcat; cat >> /etc/travelcat/dev-drift.list'
mkdir -p build
printf '%s\n' "$stamp" > "build/dev-drift-unit-$unit.json"
HELD=0; tools/dev/unit-lease.sh release "$unit"

echo "== push green in $((SECONDS - t0))s (drift stamped on the router; an OTA replaces these files)"
