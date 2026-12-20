#!/bin/sh
# vpn.sh — WireGuard profile plumbing for tc-state (sourced; no secrets leave root-owned files).
#
# Profiles are saved as OpenWrt netifd wireguard interfaces (network.wg_<id>, type
# wireguard) plus one metadata section in travelcat (config vpn 'vpn_<id>': provider,
# name, iface, active, endpoint, country). /etc/config/network is root 0600; tc-api
# never reads it. The private key is never logged or put in an action spool.
#
# Operations implemented here (called by tc-state's action drain):
#   vpn.import   {provider, name, config}     paste/upload a WireGuard .conf text
#   vpn.mullvad.setup {account, country?}     router-generated key via api.mullvad.net/wg
#   vpn.connect  {id}                         select profile + kill switch, bring it up
#   vpn.disconnect {}                         stop VPN, restore LAN->WAN forwarding
#   vpn.forget   {id}                         remove profile + keys + firewall membership
# State helpers: vpn_poll_result / vpn_enforce / vpn_publish_into (jshn).

WG_BIN=${WG_BIN:-$(command -v wg 2>/dev/null || true)}
VPN_TIMEOUT=${TC_VPN_TIMEOUT:-45}      # seconds ONLINE without a handshake before a connect is a terminal failure
case $VPN_TIMEOUT in ''|*[!0-9]*) VPN_TIMEOUT=45 ;; esac
[ "$VPN_TIMEOUT" -ge 1 ] 2>/dev/null || VPN_TIMEOUT=45

vpn_log() { logger -t tc-state "$*"; }

vpn_set_error() { [ -d "$RUN" ] || mkdir -p "$RUN"; printf '%s\n' "$1" > "$RUN/vpn.error"; rm -f "$RUN/vpn.failed"; }
vpn_clear_error() { rm -f "$RUN/vpn.error" "$RUN/vpn.failed"; }
vpn_set_connect_failed() { # $1 profile id, $2 plain reason
	[ -d "$RUN" ] || mkdir -p "$RUN"
	printf '%s\n' "$2" > "$RUN/vpn.error"
	printf '%s\n' "$1" > "$RUN/vpn.failed"
}

# vpn.action — result marker for the last vpn.import so paste/upload can correlate the
# outcome: status busy|done|error, id (request id), type import, profile_id, error text.
vpn_action_write() { # $1 status, $2 type, $3 id, $4 profile_id, $5 error
	[ -d "$RUN" ] || mkdir -p "$RUN"
	local tmp=$RUN/vpn.action.tmp
	{
		printf 'id=%s\n' "$3"
		printf 'type=%s\n' "$2"
		printf 'status=%s\n' "$1"
		printf 'profile_id=%s\n' "$4"
		printf 'error=%s\n' "$5"
	} > "$tmp" 2>/dev/null && mv -f "$tmp" "$RUN/vpn.action"
}
vpn_action_id() { # $1 spool file -> request id (client body request_id, tc-api id, else filename)
	local v
	v=$(body "$1" request_id 2>/dev/null)
	[ -n "$v" ] || v=$(jsonfilter -i "$1" -e '@.id' 2>/dev/null)
	[ -n "$v" ] || v=$(basename "$1" .json)
	printf '%s' "$v" | tr -cd 'A-Za-z0-9._-' | cut -c1-64
}

vpn_cfg_commit() { uci commit travelcat && chmod 0644 /etc/config/travelcat; }

vpn_key_ok() { printf '%s' "$1" | grep -qE '^[A-Za-z0-9+/]{43}=$'; }

vpn_cidr_ok() { # $1 = space-separated list of IPv4/IPv6 CIDRs; 1..128 prefix
	local a ip p
	[ -n "$1" ] || return 1
	for a in $1; do
		case $a in */*) ip=${a%/*}; p=${a#*/} ;; *) return 1 ;; esac
		case $p in ''|*[!0-9]*) return 1 ;; esac
		[ "$p" -le 128 ] 2>/dev/null || return 1
		case $ip in
		*:*) printf '%s' "$ip" | grep -qE '^[0-9a-fA-F:]+$' || return 1 ;;
		*)   [ "$p" -le 32 ] || return 1
		     printf '%s' "$ip" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1 ;;
		esac
	done
	return 0
}

# Parse a WireGuard .conf into key=value lines (comments stripped, CR stripped).
# Only the first [Peer] block is used; unknown keys (DNS, Table, PreUp, ...) are ignored
# on purpose: the router owns DNS (its own DoH/profiles) and never runs config hooks.
vpn_parse_conf() { # $1 = conf file, $2 = parsed out
	awk '
	function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
	{
		sub(/\r$/, "")
		line = $0
		sub(/#.*/, "", line)
		line = trim(line)
		if (line == "") next
		if (substr(line, 1, 1) == "[") {
			if (line == "[Interface]") { sec = "if"; next }
			if (line == "[Peer]") { sec = "peer"; peer++; if (peer > 1) { print "error=many-peers"; exit 1 } next }
			print "error=unknown-section"; exit 1
		}
		eq = index(line, "=")
		if (!eq) { print "error=bad-line"; exit 1 }
		k = trim(substr(line, 1, eq - 1))
		v = trim(substr(line, eq + 1))
		if (sec == "if") {
			if (k == "PrivateKey") priv = v
			else if (k == "Address") addr = v
			else if (k == "MTU") mtu = v
			else if (k == "ListenPort") listen = v
		} else if (sec == "peer") {
			if (k == "PublicKey") pub = v
			else if (k == "PresharedKey") psk = v
			else if (k == "Endpoint") ep = v
			else if (k == "AllowedIPs") allowed = v
			else if (k == "PersistentKeepalive") ka = v
		}
	}
	END {
		print "priv=" priv
		print "addr=" addr
		print "mtu=" mtu
		print "listen=" listen
		print "pub=" pub
		print "psk=" psk
		print "ep=" ep
		print "allowed=" allowed
		print "ka=" ka
	}
	' "$1" > "$2"
}

# vpn_store_profile id provider name country priv addr mtu listen pub psk ephost eport allowed ka active
vpn_store_profile() {
	local id=$1 provider=$2 name=$3 country=$4 priv=$5 addr=$6 mtu=$7 listen=$8 pub=$9 psk=${10} \
		ephost=${11} eport=${12} allowed=${13} ka=${14} active=${15}
	local iface="wg_$id" a
	uci -q delete "network.$iface"
	uci -q delete "network.${iface}_peer"
	uci set "network.$iface=interface"
	uci set "network.$iface.proto=wireguard"
	uci set "network.$iface.private_key=$priv"
	uci set "network.$iface.addresses=$addr"
	[ -n "$mtu" ] && uci set "network.$iface.mtu=$mtu"
	[ -n "$listen" ] && uci set "network.$iface.listen_port=$listen"
	uci set "network.$iface.metric=10"      # beats trm_wwan's 100 for the default route
	uci set "network.$iface.auto=0"         # tc-state brings it up after the uplink is ONLINE
	uci set "network.${iface}_peer=wireguard_$iface"
	uci set "network.${iface}_peer.public_key=$pub"
	[ -n "$psk" ] && uci set "network.${iface}_peer.preshared_key=$psk"
	uci set "network.${iface}_peer.endpoint_host=$ephost"
	uci set "network.${iface}_peer.endpoint_port=$eport"
	for a in $allowed; do uci add_list "network.${iface}_peer.allowed_ips=$a"; done
	uci set "network.${iface}_peer.route_allowed_ips=1"
	uci set "network.${iface}_peer.persistent_keepalive=$ka"
	uci commit network
	chmod 0600 /etc/config/network 2>/dev/null

	uci -q delete "travelcat.vpn_$id"
	uci set "travelcat.vpn_$id=vpn"
	uci set "travelcat.vpn_$id.provider=$provider"
	uci set "travelcat.vpn_$id.name=$name"
	uci set "travelcat.vpn_$id.iface=$iface"
	uci set "travelcat.vpn_$id.active=$active"
	uci set "travelcat.vpn_$id.endpoint=$ephost:$eport"
	[ -n "$country" ] && uci set "travelcat.vpn_$id.country=$country"
	vpn_cfg_commit

	if [ "$(uci -q get firewall.zone_vpn 2>/dev/null)" = zone ]; then
		uci -q del_list firewall.zone_vpn.network="$iface" 2>/dev/null || true
		uci add_list firewall.zone_vpn.network="$iface"
		uci commit firewall
		/etc/init.d/firewall reload >/dev/null 2>&1   # pick up the new zone member
	fi
}

# vpn_resolve_id <name> <fixed-id-or-empty> — sets VPN_ID (reuses a profile with the same name)
vpn_resolve_id() {
	local name=$1 fixed=${2:-} s base n=1 id
	if [ -n "$fixed" ]; then
		VPN_ID=$fixed
		return 0
	fi
	for s in $(uci -q show travelcat 2>/dev/null | sed -n 's/^travelcat\.\(vpn_[^.]*\)=vpn$/\1/p'); do
		if [ "$(uci -q get "travelcat.$s.name")" = "$name" ]; then
			VPN_ID=${s#vpn_}
			return 0
		fi
	done
	base=$(printf '%s' "$name" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9' | cut -c1-12)
	[ -n "$base" ] || base=vpn
	id=$base
	while uci -q get "travelcat.vpn_$id" >/dev/null 2>&1 || uci -q get "network.wg_$id" >/dev/null 2>&1; do
		n=$((n + 1))
		id="${base}${n}"
	done
	VPN_ID=$id
}

# vpn_import_config <provider> <name> <conf-file> [country]
vpn_import_config() {
	local provider=$1 name=$2 conf=$3 country=${4:-} parsed="$RUN/vpn.parsed"
	local priv addr mtu listen pub psk ep allowed ka ep_host ep_port active=0 id
	vpn_parse_conf "$conf" "$parsed" || { vpn_set_error "Could not read that VPN file"; return 1; }
	[ -z "$(sed -n 's/^error=//p' "$parsed" | head -n 1)" ] ||
		{ vpn_set_error "That VPN file is not a valid WireGuard config"; return 1; }
	priv=$(sed -n 's/^priv=//p' "$parsed")
	addr=$(sed -n 's/^addr=//p' "$parsed" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')
	mtu=$(sed -n 's/^mtu=//p' "$parsed")
	listen=$(sed -n 's/^listen=//p' "$parsed")
	pub=$(sed -n 's/^pub=//p' "$parsed")
	psk=$(sed -n 's/^psk=//p' "$parsed")
	ep=$(sed -n 's/^ep=//p' "$parsed")
	allowed=$(sed -n 's/^allowed=//p' "$parsed" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')
	ka=$(sed -n 's/^ka=//p' "$parsed")
	rm -f "$parsed"

	vpn_key_ok "$priv" || { vpn_set_error "That VPN file has no valid private key"; return 1; }
	vpn_key_ok "$pub" || { vpn_set_error "That VPN file has no valid server key"; return 1; }
	if [ -n "$psk" ]; then vpn_key_ok "$psk" || { vpn_set_error "That VPN file has a bad pre-shared key"; return 1; }; fi
	vpn_cidr_ok "$addr" || { vpn_set_error "That VPN file has no valid address"; return 1; }
	vpn_cidr_ok "$allowed" || { vpn_set_error "That VPN file has no valid AllowedIPs"; return 1; }
	case $ep in
	\[*\]:*) ep_host=${ep#\[}; ep_host=${ep_host%%\]*}; ep_port=${ep##*\]:} ;;
	*:*:*) vpn_set_error "That VPN file's endpoint is not valid"; return 1 ;;
	*:*) ep_host=${ep%:*}; ep_port=${ep#*:} ;;
	*) vpn_set_error "That VPN file has no server endpoint"; return 1 ;;
	esac
	printf '%s' "$ep_host" | grep -qE '^([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|[0-9a-fA-F:]+)$' ||
		{ vpn_set_error "That VPN file's server address is not valid"; return 1; }
	case $ep_port in ''|*[!0-9]*) vpn_set_error "That VPN file's server port is not valid"; return 1 ;; esac
	[ "$ep_port" -ge 1 ] && [ "$ep_port" -le 65535 ] || { vpn_set_error "That VPN file's server port is not valid"; return 1; }
	if [ -n "$mtu" ]; then
		case $mtu in ''|*[!0-9]*) vpn_set_error "Bad MTU in VPN file"; return 1 ;; esac
		[ "$mtu" -ge 1280 ] && [ "$mtu" -le 1500 ] || { vpn_set_error "Bad MTU in VPN file"; return 1; }
	fi
	if [ -n "$listen" ]; then
		case $listen in ''|*[!0-9]*) vpn_set_error "Bad listen port in VPN file"; return 1 ;; esac
	fi
	[ -n "$ka" ] || ka=25
	case $ka in ''|*[!0-9]*) vpn_set_error "Bad keepalive in VPN file"; return 1 ;; esac
	[ "$ka" -le 65535 ] || { vpn_set_error "Bad keepalive in VPN file"; return 1; }

	vpn_resolve_id "$name"
	id=$VPN_ID
	active=$(uci -q get "travelcat.vpn_$id.active" 2>/dev/null)
	[ "$active" = 1 ] || active=0
	vpn_store_profile "$id" "$provider" "$name" "$country" "$priv" "$addr" "$mtu" "$listen" \
		"$pub" "$psk" "$ep_host" "$ep_port" "$allowed" "$ka" "$active"
	vpn_clear_error
	vpn_log "vpn profile added: '$name' (wg_$id)"
	return 0
}

# ---- Mullvad: router-generated key -> api.mullvad.net/wg -> relay list ----------------
vpn_mullvad_start() { # account country(or empty); result lands in $RUN/mullvad.result
	local account=$1 country=$2 w
	w="$RUN/mullvad.$$"
	(
		umask 077
		mkdir -p "$w"
		trap 'rm -rf "$w"' EXIT INT TERM HUP
		fail() { printf '{"ok":false,"error":"%s"}\n' "$1" > "$w/result"; mv -f "$w/result" "$RUN/mullvad.result"; rm -f "$RUN/mullvad.busy"; exit 0; }
		[ -n "$WG_BIN" ] && [ -x "$WG_BIN" ] || fail "VPN tools missing (firmware needs wireguard-tools)"
		command -v curl >/dev/null 2>&1 || fail "curl missing"
		command -v jq >/dev/null 2>&1 || fail "jq missing"
		priv=$("$WG_BIN" genkey 2>/dev/null) || fail "Could not generate VPN key"
		pub=$(printf '%s' "$priv" | "$WG_BIN" pubkey 2>/dev/null) || fail "Could not generate VPN key"
		vpn_key_ok "$priv" && vpn_key_ok "$pub" || fail "Could not generate VPN key"
		printf '%s' "$account" > "$w/account"
		printf '%s' "$pub" > "$w/pubkey"
		resp=$(curl -fsS -m 25 -X POST 'https://api.mullvad.net/wg' \
			--data-urlencode "account@$w/account" --data-urlencode "pubkey@$w/pubkey" 2>/dev/null) || resp=""
		resp=$(printf '%s' "$resp" | tr -d '\r\n')
		case $resp in
		*[!0-9a-fA-F:.,/]*|'') fail "Mullvad account number was not accepted" ;;
		esac
		case $resp in
		*.*|*:*) ;;
		*) fail "Mullvad did not return a tunnel address" ;;
		esac
		curl -fsS -m 25 -o "$w/relays" 'https://api.mullvad.net/public/relays/wireguard/v1/' 2>/dev/null ||
			fail "Could not fetch Mullvad server list"
		pick=""
		if [ -n "$country" ]; then
			pick=$(jq -r --arg c "$country" '
				[.countries[] | select(.code == $c) | .cities[].relays[]
				 | {ip: .ipv4_addr_in, key: .public_key, country: $c}] | .[0] //
				{city: "", ip: "", key: ""}
				| "\(.ip) \(.key) \(.country)"' "$w/relays" 2>/dev/null)
		else
			for c in us ca gb de nl se fr jp au; do
				pick=$(jq -r --arg c "$c" '
					[.countries[] | select(.code == $c) | .cities[].relays[]
					 | {ip: .ipv4_addr_in, key: .public_key, country: $c}] | .[0] // empty
					| "\(.ip) \(.key) \(.country)"' "$w/relays" 2>/dev/null)
				[ -n "$pick" ] && break
			done
			if [ -z "$pick" ]; then
				pick=$(jq -r '[.countries[0].cities[0].relays[0] | {ip: .ipv4_addr_in, key: .public_key, country: ""}]
					| .[0] | "\(.ip) \(.key) \(.country)"' "$w/relays" 2>/dev/null)
			fi
		fi
		set -- $pick
		rip=${1:-} rkey=${2:-} rcountry=${3:-}
		[ -n "$rip" ] && [ -n "$rkey" ] || fail "No Mullvad server available for that country"
		vpn_key_ok "$rkey" || fail "Could not read Mullvad server key"
		case $rip in ''|*[!0-9a-fA-F:.]*) fail "Could not read Mullvad server address" ;; esac
		case $rcountry in ''|*[!a-z]*) rcountry="" ;; esac
		addr=$(printf '%s' "$resp" | tr ',' ' ')
		vpn_cidr_ok "$addr" || fail "Mullvad returned an unusable address"
		printf '{"ok":true,"country":"%s","endpoint_host":"%s","endpoint_port":"51820","public_key":"%s","address":"%s","private_key":"%s"}\n' \
			"$rcountry" "$rip" "$rkey" "$addr" "$priv" > "$w/result"
		mv -f "$w/result" "$RUN/mullvad.result"
		rm -f "$RUN/mullvad.busy"
	) >/dev/null 2>&1 &
	VPN_MULLVAD_PID=$!
}

vpn_mullvad_result() { # consume $RUN/mullvad.result once (called every tick)
	local f="$RUN/mullvad.result" ok err country eph epp pub addr priv active
	[ -f "$f" ] || return 0
	ok=$(jsonfilter -i "$f" -e '@.ok' 2>/dev/null)
	if [ "$ok" = true ]; then
		country=$(jsonfilter -i "$f" -e '@.country' 2>/dev/null)
		eph=$(jsonfilter -i "$f" -e '@.endpoint_host' 2>/dev/null)
		epp=$(jsonfilter -i "$f" -e '@.endpoint_port' 2>/dev/null)
		pub=$(jsonfilter -i "$f" -e '@.public_key' 2>/dev/null)
		addr=$(jsonfilter -i "$f" -e '@.address' 2>/dev/null)
		priv=$(jsonfilter -i "$f" -e '@.private_key' 2>/dev/null)
		active=$(uci -q get travelcat.vpn_mullvad.active 2>/dev/null)
		[ "$active" = 1 ] || active=0
		if vpn_key_ok "$priv" && vpn_key_ok "$pub" && vpn_cidr_ok "$addr" && [ -n "$eph" ]; then
			vpn_store_profile mullvad mullvad "Mullvad VPN" "$country" "$priv" "$addr" "" "" \
				"$pub" "" "$eph" "${epp:-51820}" "0.0.0.0/0 ::/0" 25 "$active"
			vpn_clear_error
			vpn_log "vpn profile added: 'Mullvad VPN' (wg_mullvad)"
		else
			vpn_set_error "Mullvad returned an incomplete configuration"
			vpn_log "vpn setup failed: incomplete Mullvad response"
		fi
	else
		err=$(jsonfilter -i "$f" -e '@.error' 2>/dev/null)
		[ -n "$err" ] || err="Mullvad setup failed"
		vpn_set_error "$err"
		vpn_log "vpn setup failed: $err"
	fi
	rm -f "$f" "$RUN/mullvad.busy"
}

vpn_profiles() { uci -q show travelcat 2>/dev/null | sed -n 's/^travelcat\.\(vpn_[^.]*\)=vpn$/\1/p'; }
vpn_active_id() {
	local s
	for s in $(vpn_profiles); do
		[ "$(uci -q get "travelcat.$s.active")" = 1 ] && { echo "${s#vpn_}"; return 0; }
	done
	return 1
}
vpn_iface_of() { local i; i=$(uci -q get "travelcat.vpn_$1.iface" 2>/dev/null); echo "${i:-wg_$1}"; }
vpn_iface_up() {
	ubus -t 3 -S call "network.interface.$1" status 2>/dev/null | jsonfilter -q -e '@.up' 2>/dev/null | grep -q '^true$'
}
vpn_handshake_ok() { # $1 iface: interface up and a handshake in the last 180 s (wg may be absent on old images)
	if [ -n "$WG_BIN" ] && [ -x "$WG_BIN" ]; then
		"$WG_BIN" show "$1" latest-handshakes 2>/dev/null |
			awk -v now="$(date +%s)" '$2 > 0 && now - $2 < 180 { ok = 1 } END { exit !ok }'
	else
		vpn_iface_up "$1"
	fi
}
vpn_ifdown_all() {
	local s iface
	for s in $(vpn_profiles); do
		iface=$(vpn_iface_of "${s#vpn_}")
		[ -n "$iface" ] || continue
		ifdown "$iface" >/dev/null 2>&1 || true
	done
}

# Kill switch: while any profile is active, LAN forwards only into the VPN zone.
# $1 = 1 (VPN active) | 0 (normal)
vpn_firewall_set() {
	local want_wan=1 want_vpn=0 cur_wan cur_vpn ch=0
	[ "$1" = 1 ] && { want_wan=0; want_vpn=1; }
	[ "$(uci -q get firewall.lan_wan)" = forwarding ] || return 0   # pre-hardening config: degrade quietly
	cur_wan=$(uci -q get firewall.lan_wan.enabled)
	case $cur_wan in 0) ;; *) cur_wan=1 ;; esac
	cur_vpn=$(uci -q get firewall.lan_vpn.enabled)
	case $cur_vpn in 1) ;; *) cur_vpn=0 ;; esac
	[ "$cur_wan" = "$want_wan" ] || { uci set "firewall.lan_wan.enabled=$want_wan"; ch=1; }
	[ "$cur_vpn" = "$want_vpn" ] || { uci set "firewall.lan_vpn.enabled=$want_vpn"; ch=1; }
	if [ "$ch" = 1 ]; then
		uci commit firewall
		/etc/init.d/firewall reload >/dev/null 2>&1
		if [ "$1" = 1 ]; then vpn_log "VPN kill switch on (LAN -> VPN only)"; else vpn_log "firewall normal (LAN -> WAN)"; fi
	fi
}

# Called every tick after the state machine: kill switch, bring-up on ONLINE, status flags.
vpn_enforce() {
	local active iface now_s name s
	active=$(vpn_active_id 2>/dev/null || true)
	vpn_active_id_cur=$active
	if [ -n "$active" ]; then
		# The kill switch arms once ONLINE: while a captive portal is in play the LAN must
		# reach the portal's sign-in page (there is no internet to leak yet).
		if [ "$state" = ONLINE ]; then vpn_firewall_set 1; else vpn_firewall_set 0; fi
		iface=$(vpn_iface_of "$active")
		if [ "$state" = ONLINE ] && ! vpn_iface_up "$iface"; then
			now_s=$(date +%s)
			[ -n "${vpn_bring_at:-}" ] || vpn_bring_at=0
			if [ -z "${vpn_bring_id:-}" ] || [ "$vpn_bring_id" != "$active" ] || [ $((now_s - vpn_bring_at)) -ge 30 ]; then
				vpn_bring_at=$now_s vpn_bring_id=$active
				ifup "$iface" >/dev/null 2>&1 || true
			fi
		fi
		if vpn_iface_up "$iface"; then vpn_up=1; else vpn_up=0; fi
		if [ "$vpn_up" = 1 ] && vpn_handshake_ok "$iface"; then vpn_connected=1; else vpn_connected=0; fi
		if [ "$vpn_connected" = 1 ]; then
			vpn_connect_at=0 vpn_connect_id=""
		elif [ "$state" = ONLINE ]; then
			# Terminal failure: if no handshake arrives within VPN_TIMEOUT while ONLINE, stop
			# retrying, release the kill switch, clear the active flag and surface a plain reason.
			now_s=$(date +%s)
			if [ "${vpn_connect_at:-0}" = 0 ] || [ "${vpn_connect_id:-}" != "$active" ]; then
				vpn_connect_at=$now_s vpn_connect_id=$active
			elif [ $((now_s - vpn_connect_at)) -ge "$VPN_TIMEOUT" ]; then
				name=$(uci -q get "travelcat.vpn_$active.name" 2>/dev/null)
				[ -n "$name" ] || name=$active
				vpn_log "vpn connect timed out: $active"
				for s in $(vpn_profiles); do
					[ "${s#vpn_}" = "$active" ] && uci set "travelcat.$s.active=0"
				done
				vpn_cfg_commit
				ifdown "$iface" >/dev/null 2>&1 || true
				vpn_firewall_set 0
				vpn_set_connect_failed "$active" "The VPN did not connect in time — check the VPN details and try again."
				vpn_active_id_cur="" vpn_up=0 vpn_connected=0 vpn_bring_id=""
				vpn_connect_at=0 vpn_connect_id=""
			fi
		else
			vpn_connect_at=0 vpn_connect_id=""   # portal/offline: pause the countdown
		fi
	else
		vpn_firewall_set 0
		vpn_up=0 vpn_connected=0 vpn_bring_id=""
		vpn_connect_at=0 vpn_connect_id=""
	fi
}

# ---- action handlers (called by tc-state drain_actions with the spool body file) ----
# Import is two-phase: the action writes a pending job + busy action marker, the next tick
# (or drain) parses/commits it and publishes done(profile_id) or error(plain message), so a
# UI holding the request_id can correlate busy → done/error without guessing from profiles.
act_vpn_import() {
	local f=$1 provider name cfg aid
	aid=$(vpn_action_id "$f")
	provider=$(body "$f" provider)
	case $provider in wireguard|mullvad) ;; *) provider=wireguard ;; esac
	name=$(body "$f" name)
	[ -n "$name" ] || name="My VPN"
	cfg=$(body "$f" config)
	[ -d "$RUN" ] || mkdir -p "$RUN"
	if [ "$(printf '%s' "$cfg" | wc -c)" -le 8192 ]; then
		printf '%s\n' "$cfg" > "$RUN/vpn.import.cfg.$$" && chmod 0600 "$RUN/vpn.import.cfg.$$" &&
			mv -f "$RUN/vpn.import.cfg.$$" "$RUN/vpn.import.cfg"
		rm -f "$RUN/vpn.import.toolarge"
	else
		: > "$RUN/vpn.import.toolarge"
		rm -f "$RUN/vpn.import.cfg"
	fi
	printf '%s' "$provider" > "$RUN/vpn.import.provider.$$" && mv -f "$RUN/vpn.import.provider.$$" "$RUN/vpn.import.provider"
	printf '%s' "$name" > "$RUN/vpn.import.name.$$" && mv -f "$RUN/vpn.import.name.$$" "$RUN/vpn.import.name"
	printf '%s' "$aid" > "$RUN/vpn.import.id.$$" && mv -f "$RUN/vpn.import.id.$$" "$RUN/vpn.import.id"
	vpn_action_write busy import "$aid" "" ""
	vpn_log "vpn import queued: $aid"
}

vpn_process_pending() {   # finish the pending vpn.import job written by act_vpn_import
	[ -f "$RUN/vpn.import.id" ] || return 0
	local aid name provider failmsg conf
	aid=$(cat "$RUN/vpn.import.id" 2>/dev/null); rm -f "$RUN/vpn.import.id"
	name=$(cat "$RUN/vpn.import.name" 2>/dev/null); rm -f "$RUN/vpn.import.name"
	provider=$(cat "$RUN/vpn.import.provider" 2>/dev/null); rm -f "$RUN/vpn.import.provider"
	if [ -f "$RUN/vpn.import.toolarge" ]; then
		rm -f "$RUN/vpn.import.toolarge" "$RUN/vpn.import.cfg"
		failmsg="That file is too big to be a WireGuard config."
		vpn_set_error "$failmsg"
		vpn_action_write error import "$aid" "" "$failmsg"
		vpn_log "action refused: vpn.import config too large"
		return 0
	fi
	[ -f "$RUN/vpn.import.cfg" ] || {
		failmsg="Could not read that VPN file — try again."
		vpn_set_error "$failmsg"
		vpn_action_write error import "$aid" "" "$failmsg"
		vpn_log "action refused: vpn.import ($failmsg)"
		return 0
	}
	if ! text_ok "$name" 32; then
		rm -f "$RUN/vpn.import.cfg"
		failmsg="That VPN name is not valid — keep it short."
		vpn_set_error "$failmsg"
		vpn_action_write error import "$aid" "" "$failmsg"
		vpn_log "action refused: vpn.import bad name"
		return 0
	fi
	case $provider in wireguard|mullvad) ;; *) provider=wireguard ;; esac
	conf="$RUN/vpn.conf.$$"
	mv -f "$RUN/vpn.import.cfg" "$conf" 2>/dev/null || cp "$RUN/vpn.import.cfg" "$conf" 2>/dev/null
	rm -f "$RUN/vpn.import.cfg"
	chmod 0600 "$conf" 2>/dev/null
	if [ -s "$conf" ] && vpn_import_config "$provider" "$name" "$conf"; then
		vpn_action_write done import "$aid" "$VPN_ID" ""
	else
		failmsg=$(head -n 1 "$RUN/vpn.error" 2>/dev/null)
		[ -n "$failmsg" ] || failmsg="That VPN file could not be imported — check it and try again."
		vpn_set_error "$failmsg"
		vpn_action_write error import "$aid" "" "$failmsg"
		vpn_log "action refused: vpn.import ($failmsg)"
	fi
	rm -f "$conf"
}

act_vpn_mullvad_setup() {
	local f=$1 account country now_s
	account=$(body "$f" account)
	country=$(body "$f" country)
	# strip spaces/dashes users paste from the account page
	account=$(printf '%s' "$account" | tr -cd '0-9')
	case $account in ''|*[!0-9]*) vpn_set_error "Enter your 16-digit Mullvad account number"; return ;; esac
	[ "${#account}" -eq 16 ] || { vpn_set_error "Enter your 16-digit Mullvad account number"; return; }
	country=$(printf '%s' "$country" | tr 'A-Z' 'a-z' | tr -cd 'a-z')
	[ "${#country}" -le 2 ] || country=""
	vpn_clear_error
	now; now_s=$UP
	echo "$now_s" > "$RUN/mullvad.busy"
	vpn_mullvad_start "$account" "$country"
	vpn_log "mullvad setup started"
}

act_vpn_connect() {
	local f=$1 id s found=0
	id=$(body "$f" id)
	[ -n "$id" ] || { vpn_log "action refused: vpn.connect needs an id"; return; }
	for s in $(vpn_profiles); do
		[ "${s#vpn_}" = "$id" ] && found=1
	done
	[ "$found" = 1 ] || { vpn_log "action refused: vpn.connect unknown profile"; return; }
	if [ "$(uci -q get travelcat.config.tailscale 2>/dev/null)" = 1 ]; then
		vpn_set_error "Disconnect Tailscale before using a VPN."
		vpn_log "action refused: vpn.connect while Tailscale is enabled"
		return
	fi
	for s in $(vpn_profiles); do
		if [ "${s#vpn_}" = "$id" ]; then uci set "travelcat.$s.active=1"; else uci set "travelcat.$s.active=0"; fi
	done
	vpn_cfg_commit
	vpn_clear_error
	vpn_bring_id=""
	vpn_connect_at=0 vpn_connect_id=""   # vpn_enforce starts the terminal-failure countdown once ONLINE
	vpn_firewall_set 1
	[ "$state" = ONLINE ] && { ifup "$(vpn_iface_of "$id")" >/dev/null 2>&1 || true; }
	vpn_log "vpn connect requested: $id"
}

act_vpn_disconnect() {
	local s
	[ "$(vpn_active_id 2>/dev/null || true)" = "" ] || {
		for s in $(vpn_profiles); do
			[ "$(uci -q get "travelcat.$s.active")" = 1 ] && uci set "travelcat.$s.active=0"
		done
		vpn_cfg_commit
	}
	vpn_ifdown_all
	vpn_clear_error
	vpn_firewall_set 0
	vpn_bring_id=""
	vpn_connect_at=0 vpn_connect_id=""
	vpn_active_id_cur="" vpn_connected=0 vpn_up=0
	vpn_log "vpn disconnected"
}

act_vpn_forget() {
	local f=$1 id s iface
	id=$(body "$f" id)
	[ -n "$id" ] || { vpn_log "action refused: vpn.forget needs an id"; return; }
	[ "$(uci -q get "travelcat.vpn_$id")" = vpn ] || { vpn_log "action refused: vpn.forget unknown profile"; return; }
	if [ "$(uci -q get "travelcat.vpn_$id.active")" = 1 ]; then
		act_vpn_disconnect "$f"
	fi
	iface=$(vpn_iface_of "$id")
	ifdown "$iface" >/dev/null 2>&1 || true
	uci -q delete "network.$iface"
	uci -q delete "network.${iface}_peer"
	uci commit network
	chmod 0600 /etc/config/network 2>/dev/null
	uci -q del_list firewall.zone_vpn.network="$iface" 2>/dev/null || true
	uci commit firewall
	uci -q delete "travelcat.vpn_$id"
	vpn_cfg_commit
	vpn_clear_error
	[ "${vpn_connect_id:-}" = "$id" ] && { vpn_connect_at=0 vpn_connect_id=""; }
	[ -d /var/run/travelcat ] && /etc/init.d/firewall reload >/dev/null 2>&1 || true
	vpn_log "vpn profile removed: $id"
}

# vpn_publish_into — adds the vpn object to the current jshn document (publish()).
vpn_publish_into() {
	local s id name provider active app endp cty err busy=0 failed_id="" state_s=off k v
	local a_id="" a_type="" a_status="idle" a_profile="" a_err=""
	if [ -f "$RUN/mullvad.busy" ]; then
		read -r busy_t _ < "$RUN/mullvad.busy" 2>/dev/null
		case $busy_t in ''|*[!0-9]*) busy_t=0 ;; esac
		[ $((UP - busy_t)) -lt 120 ] && busy=1
	fi
	err=""
	[ -f "$RUN/vpn.error" ] && err=$(head -n 1 "$RUN/vpn.error" 2>/dev/null)
	[ -f "$RUN/vpn.failed" ] && failed_id=$(head -n 1 "$RUN/vpn.failed" 2>/dev/null)
	if [ "$vpn_connected" = 1 ]; then state_s=connected
	elif [ -n "${vpn_active_id_cur:-}" ]; then state_s=connecting
	elif [ -n "$err" ]; then state_s=error
	fi
	if [ -f "$RUN/vpn.action" ]; then
		while IFS='=' read -r k v; do
			case $k in
			id) a_id=${v:-} ;;
			type) a_type=${v:-} ;;
			status) a_status=${v:-idle} ;;
			profile_id) a_profile=${v:-} ;;
			error) a_err=${v:-} ;;
			esac
		done < "$RUN/vpn.action"
	fi
	json_add_object vpn
	json_add_boolean connected "$vpn_connected"
	json_add_boolean busy "$busy"
	if [ -n "$err" ]; then json_add_string error "$err"; else json_add_null error; fi
	if [ -n "${vpn_active_id_cur:-}" ]; then json_add_string active "$vpn_active_id_cur"; else json_add_null active; fi
	json_add_string state "$state_s"
	if [ -n "$failed_id" ]; then json_add_string failed_id "$failed_id"; else json_add_null failed_id; fi
	json_add_object action
	if [ -n "$a_id" ]; then json_add_string id "$a_id"; else json_add_null id; fi
	if [ -n "$a_type" ]; then json_add_string type "$a_type"; else json_add_null type; fi
	json_add_string status "$a_status"
	if [ -n "$a_profile" ]; then json_add_string profile_id "$a_profile"; else json_add_null profile_id; fi
	if [ -n "$a_err" ]; then json_add_string error "$a_err"; else json_add_null error; fi
	json_close_object
	json_add_array profiles
	for s in $(vpn_profiles); do
		id=${s#vpn_}
		name=$(uci -q get "travelcat.$s.name")
		provider=$(uci -q get "travelcat.$s.provider")
		active=$(uci -q get "travelcat.$s.active")
		case $active in 1) ;; *) active=0 ;; esac
		app=0
		[ "$active" = 1 ] && [ "$id" = "${vpn_active_id_cur:-}" ] && [ "${vpn_connected:-0}" = 1 ] && app=1
		endp=$(uci -q get "travelcat.$s.endpoint")
		cty=$(uci -q get "travelcat.$s.country")
		json_add_object ''
		json_add_string id "$id"
		json_add_string provider "${provider:-wireguard}"
		json_add_string name "${name:-$id}"
		json_add_boolean active "$active"
		json_add_boolean connected "$app"
		if [ -n "$endp" ]; then json_add_string endpoint "$endp"; else json_add_null endpoint; fi
		if [ -n "$cty" ]; then json_add_string country "$cty"; else json_add_null country; fi
		json_close_object
	done
	json_close_array
	json_close_object
}
