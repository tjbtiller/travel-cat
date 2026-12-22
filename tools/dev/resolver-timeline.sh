#!/bin/sh
# resolver-timeline.sh — READ-ONLY: the resolver's first minutes after a boot, as the cat itself sees them.
#
# NOT part of the image and started by nothing at boot. It is a bench script: copy it to a cat and run it
# there, as root, right after a boot — by hand over the owner's guarded path (the unit lease and the
# identity check of tools/dev/push.sh apply; no other lane's router is touched):
#
#     scp tools/dev/resolver-timeline.sh root@<the cat>:/tmp/        (or push.sh's path)
#     sh /tmp/resolver-timeline.sh [seconds]        default 600; one line a second on stdout, a summary at the end
#
# What only a real unit can say (docs/DESIGN.md §3; tools/simulate-tcstate.sh `resolver` and `settle` are the
# simulator's picture — under qemu, not on a 580 MHz core):
#   • the resolver on :53 — its pid and start time, once a second. A new pair is a restart, and the
#     seconds between two pairs are the seconds in which the cat's own names had no resolver.
#   • who else is listening: 5300/5301/5302 (the helpers behind the resolver) and 5353 (the DoH proxy)
#   • whether 127.0.0.1 answers the cat's own names (travel.cat and the trusted https name) and a public
#     name, each second, with the image's own nslookup
#   • memory: MemAvailable and the resolver's RSS
#   • the ubus events that make procd reload or restart dnsmasq — config.change (a uci commit: which
#     package), interface.* (netifd), procd's own `service` events — and the logread lines of dnsmasq,
#     https-dns-proxy and tc-state that name a DNS decision
# It writes nothing: no uci, no service call, no signal. Its own two notes under /tmp/resolver-timeline.*
# are all it creates; remove them afterwards. It prints no name, SSID or key: log lines are selected by
# DNS words, and anything the engine quoted (an SSID, a network's name) is blanked before it is printed.
#
# Reading the summary: own names should answer from the first seconds and at every probe; public names
# from the first moment the uplink is up; "resolver restarts" should be 0 (earlier firmware restarted
# the resolver at every forwarder, probe-pin and blocklist change). A blocked name is one more lookup,
# by hand: nslookup <a name on the blocklist> 127.0.0.1 should print `Address: 0.0.0.0` (the image's small
# nslookup prints each address as "Address: <ip>", and no address line at all for a miss). With no uplink, one more
# by hand: nslookup -type=AAAA travel.cat 127.0.0.1 prints "Non-authoritative answer:" and no error line — the
# resolver answers its own names in both families itself (earlier firmware forwarded that question, and with nothing
# to answer it the image's own resolver library failed the whole lookup, A record or not).
set -u
SECS=${1:-600}
RUN=/tmp/resolver-timeline.$$
OWN1=travel.cat
OWN2=$(sed -n "s/^.*address='\/\([^/]*\)\/192.168.77.1'.*$/\1/p" /etc/config/dhcp 2>/dev/null | head -n 1)   # the trusted https name, as pinned
PUB=example.com
MASK() { sed -e "s/'[^']*'/'(name)'/g" -e 's/"[^"]*"/"(…)"/g'; }   # nothing the engine quoted reaches the output
now() { cut -d' ' -f1 /proc/uptime; }

# ---- the listeners under watch ---------------------------------------------------------------------------
ubus listen 'config.change' 'interface.*' 'service' 2>/dev/null \
  | while IFS= read -r line; do echo "$(now) $line"; done > "$RUN.ubus" &
UBUS_PID=$!
logread -f 2>/dev/null \
  | grep --line-buffered -E 'dnsmasq|https-dns-proxy|tc-state' \
  | grep --line-buffered -E 'started, version|reading |read /etc/hosts|using nameserver|listening|blocklist|signpost|forgets|private DNS|engine started| -> |exiting|cannot|failed' \
  | while IFS= read -r line; do echo "$(now) $(echo "$line" | MASK)"; done > "$RUN.log" &
LOG_PID=$!
trap 'kill $UBUS_PID $LOG_PID 2>/dev/null' EXIT INT TERM

# ---- one line per second ---------------------------------------------------------------------------------
# The resolver is the dnsmasq whose config is the generated /var/etc/dnsmasq.conf.*. Where /etc/init.d/tc-dns
# ships (docs/DESIGN.md §3), three more dnsmasq processes stand behind it (configs: /etc/travelcat/dns/*.conf);
# they are listed, and their starts counted apart, because a helper's start is by design and the resolver's is not.
kind() {   # <pid> -> resolver | blocker | selector | forwarder | proxy | other
	case "$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null)" in
	*/var/etc/dnsmasq.conf.*) echo resolver ;;
	*travelcat/dns/blocker.conf*) echo blocker ;;
	*travelcat/dns/selector.conf*) echo selector ;;
	*travelcat/dns/forwarder.conf*) echo forwarder ;;
	*https-dns-proxy*) echo proxy ;;
	*) echo other ;;
	esac
}
res_pid() {   # the resolver's pid, or nothing
	for rp in $(pidof dnsmasq 2>/dev/null); do
		[ "$(kind "$rp")" = resolver ] && { echo "$rp"; return 0; }
	done
}
answer() {   # 1 = answered, 0 = not. The image's small nslookup prints each address as "Address: <ip>" (a space);
	local n   # its own server line is "Address:<tab>…", and a miss prints no address line at all
	n=$(/usr/bin/nslookup "$1" 127.0.0.1 2>/dev/null | grep -c '^Address: ')
	[ "${n:-0}" -gt 0 ] && echo 1 || echo 0
}
i=0 pair="" prev_pair="" restarts=0 own_fail=0 pub_fail=0 own_first="" pub_first=""
start_count() { cut -d' ' -f1 "/proc/$1/stat" 2>/dev/null; }   # a process's start time: with the pid, the pair that
seen=""                                                      # tells a process apart from the one before it
listen() { netstat -lntu 2>/dev/null | awk '{ print $4 }' | grep -E '^127\.0\.0\.1:(53|5300|5301|5302|5353)$' | sed 's/^127\.0\.0\.1://' | sort | tr '\n' ','; }
echo "# t=<seconds since boot> resolver=<pid@start | none> listening=<ports on 127.0.0.1> helpers=<other dnsmasq pids by kind> own=<travel.cat,trusted https name: ok|MISS> public=<ok|MISS> mem_avail_kib=<n> resolver_rss_kib=<n>"
while [ "$i" -lt "$SECS" ]; do
	t=$(now)
	p=$(res_pid)
	if [ -n "$p" ]; then
		pair="$p@$(start_count "$p")"
		rss=$(awk '/^VmRSS:/ { print $2 }' "/proc/$p/status" 2>/dev/null)
	else
		pair=""; rss=""
	fi
	if [ -n "$pair" ] && [ -n "$prev_pair" ] && [ "$pair" != "$prev_pair" ]; then restarts=$((restarts + 1)); fi
	[ -z "$pair" ] || prev_pair=$pair
	helpers=""
	for hp in $(pidof dnsmasq 2>/dev/null); do
		k=$(kind "$hp"); [ "$k" = resolver ] || helpers="$helpers $k"
		case " $seen " in *" $hp@$(start_count "$hp") "*) ;; *) seen="$seen $hp@$(start_count "$hp"):$k";; esac
	done
	o1=$(answer "$OWN1"); o2=1; [ -n "$OWN2" ] && o2=$(answer "$OWN2")
	pub=$(answer "$PUB")
	if [ "$o1" = 1 ] && [ "$o2" = 1 ]; then own=ok; [ -n "$own_first" ] || own_first=$t; else own=MISS; own_fail=$((own_fail + 1)); fi
	if [ "$pub" = 1 ]; then public=ok; [ -n "$pub_first" ] || pub_first=$t; else public=MISS; pub_fail=$((pub_fail + 1)); fi
	mem=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)
	echo "t=${t%.*} resolver=${pair:-none} listening=$(listen) helpers=${helpers:- none} own=$own public=$public mem_avail_kib=${mem:-?} resolver_rss_kib=${rss:-?}"
	i=$((i + 1))
done

# ---- summary ---------------------------------------------------------------------------------------------
echo "# --- summary (seconds since boot)"
echo "# own names first answered: ${own_first:-never}; probes missed: $own_fail of $SECS"
echo "# public names first answered: ${pub_first:-never}; probes missed: $pub_fail of $SECS (expected while there is no uplink)"
echo "# resolver restarts seen (a new pid or start time): $restarts"
echo "# other starts seen (pid@start:kind) — helpers' starts are by design:"
for s in $seen; do echo "#   $s"; done
echo "# procd: service events; config.change events by package:"
grep -E '"(config\.change|service)"' "$RUN.ubus" 2>/dev/null | awk '{ t=$1; $1=""; print "#" t $0 }' | MASK | cut -c1-220 | head -n 60
echo "# the log, as it named a DNS decision (each resolver 'started' after the first is a restart; each 'read /etc/hosts' a reload —"
echo "#  and every reload has a cause beside it: 'forgets the answers' (a new state or path), 'signpost' (the pins), 'blocklist' (the route)):"
MASK < "$RUN.log" 2>/dev/null | cut -c1-220 | head -n 80
echo "# notes kept: $RUN.ubus $RUN.log — remove them with: rm -f $RUN.ubus $RUN.log"
