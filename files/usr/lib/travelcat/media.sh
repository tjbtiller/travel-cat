#!/bin/sh
# media.sh — Travel Cat Library (mini-NAS) read-only probe + shared helpers.
#
# Layout A (owner decision): one ext4 data partition labelled travelcat-media mounted at
# /srv/media, hot-pluggable, no extroot pivot.  media_probe() is strictly READ-ONLY: it
# reads sysfs, the mounts table, /etc/config/travelcat, the index summary and the worker
# status files.  It never mounts, formats or writes anything.
#
# Test hooks (set by tools/simulate-tcstate.sh; absent on the device):
#   TC_SIM_SYSFS   alternate /sys root
#   TC_SIM_MOUNTS  alternate /proc/mounts file
#   TC_SIM_FSTAB   alternate /etc/config/fstab file
#   TC_MEDIA_ROOT  alternate library root (default /srv/media)

MEDIA_LABEL=travelcat-media
MEDIA_MIN_SECTORS=2097152        # 1 GiB
MEDIA_SHARE=TravelCat
MEDIA_DIRS="Photos Music Videos Files Backups Shared"
MEDIA_MAX_FILE=4294967296        # 4 GiB per file
MEDIA_RESERVE=268435456          # leave 256 MB free
MEDIA_INDEX_MAX=20000            # index cap
MEDIA_STATUS_MAX_AGE=900

media_root() { printf '%s' "${TC_MEDIA_ROOT:-/srv/media}"; }
media_label() { printf '%s' "$MEDIA_LABEL"; }
media_status_file() { printf '%s' "${RUN:-/var/run/travelcat}/library.status"; }
media_counts_file() { printf '%s/.travelcat/library.counts' "$(media_root)"; }
media_index_file() { printf '%s/.travelcat/library.json' "$(media_root)"; }
media_playlists_file() { printf '%s/.travelcat/playlists.json' "$(media_root)"; }
media_log() { logger -t "${MEDIA_LOG_TAG:-tc-media}" "$*" 2>/dev/null || true; }

media_device_ok() { printf '%s' "$1" | grep -qE '^sd[a-z]$'; }
media_category_ok() {
	case "$1" in Photos|Music|Videos|Files|Backups|Shared) return 0 ;; esac
	return 1
}

# A single path component: UTF-8/printable, no control chars, no '/', no dotfile, <=255 bytes.
media_name_ok() {
	local n=$1
	[ -n "$n" ] || return 1
	case "$n" in .|..|.*) return 1 ;; esac
	case "$n" in */*|*\\*) return 1 ;; esac
	printf '%s' "$n" | grep -q '[[:cntrl:]]' && return 1
	[ "$(printf '%s' "$n" | wc -c | tr -d ' ')" -le 255 ] || return 1
	return 0
}

# Relative path under the library root: no leading /, no empty/dot/dotdot/dotfile segments,
# first segment must be one of the user-visible categories.
media_relpath_ok() {
	local p=$1 rest seg count=0
	[ -n "$p" ] || return 1
	case "$p" in /*|*/|*//*|*\\*) return 1 ;; esac
	printf '%s' "$p" | grep -q '[[:cntrl:]]' && return 1
	[ "$(printf '%s' "$p" | wc -c | tr -d ' ')" -le 1024 ] || return 1
	rest=$p
	while :; do
		seg=${rest%%/*}
		count=$((count + 1))
		media_name_ok "$seg" || return 1
		[ "$count" -gt 1 ] || media_category_ok "$seg" || return 1
		case "$rest" in */*) rest=${rest#*/} ;; *) break ;; esac
	done
	return 0
}

media_relpath_dir_ok() {   # directory path (may be a top-level category)
	local p=$1 rest seg count=0
	[ -n "$p" ] || return 1
	case "$p" in /*|*/|*//*|*\\*) return 1 ;; esac
	printf '%s' "$p" | grep -q '[[:cntrl:]]' && return 1
	[ "$(printf '%s' "$p" | wc -c | tr -d ' ')" -le 1024 ] || return 1
	rest=$p
	while :; do
		seg=${rest%%/*}
		count=$((count + 1))
		media_name_ok "$seg" || return 1
		[ "$count" -gt 1 ] || media_category_ok "$seg" || return 1
		case "$rest" in */*) rest=${rest#*/} ;; *) break ;; esac
	done
	return 0
}

media_path_kind() {   # extension -> image|video|audio|other
	local ext=${1##*.}
	[ "$ext" = "$1" ] && { echo other; return; }
	ext=$(printf '%s' "$ext" | tr 'A-Z' 'a-z')
	case "$ext" in
	jpg|jpeg|png|gif|webp|heic|heif|bmp|tif|tiff|svg|avif|jxl) echo image ;;
	mp4|m4v|mov|webm|mkv|avi|wmv|flv|3gp|mpg|mpeg|ts|ogv) echo video ;;
	mp3|m4a|aac|flac|ogg|oga|opus|wav|wma|aiff|aif|alac|amr) echo audio ;;
	*) echo other ;;
	esac
}

# ---- password material (no secret ever printed by callers) -----------------------------------------
media_b64_encode() {   # stdin -> base64 (printable ASCII input; no external base64 applet needed)
	awk '
	BEGIN {
		chars = ""
		for (i = 32; i <= 126; i++) chars = chars sprintf("%c", i)
		b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	}
	{ s = s $0 }
	END {
		n = length(s); out = ""
		for (i = 1; i <= n; i += 3) {
			c1 = substr(s, i, 1); v1 = ord(c1)
			c2 = (i + 1 <= n) ? substr(s, i + 1, 1) : ""; v2 = (c2 != "") ? ord(c2) : 0
			c3 = (i + 2 <= n) ? substr(s, i + 2, 1) : ""; v3 = (c3 != "") ? ord(c3) : 0
			o1 = int(v1 / 4)
			o2 = (v1 % 4) * 16 + int(v2 / 16)
			o3 = (v2 % 16) * 4 + int(v3 / 64)
			o4 = v3 % 64
			out = out substr(b64, o1 + 1, 1) substr(b64, o2 + 1, 1)
			out = out (c2 != "" ? substr(b64, o3 + 1, 1) : "=")
			out = out (c3 != "" ? substr(b64, o4 + 1, 1) : "=")
		}
		printf "%s", out
	}
	function ord(ch,    i) {
		i = index(chars, ch)
		if (i > 0) return i + 31
		if (ch == "\t") return 9
		return 63
	}'
}

media_rand_hex() {   # $1 bytes -> hex; only /dev/urandom + hexdump/date fallback
	local n=${1:-8}
	head -c "$n" /dev/urandom 2>/dev/null | hexdump -v -e '/1 "%02x"' 2>/dev/null | tr -d ' \n' || true
}

media_gen_password() {
	local a b
	a=$(media_rand_hex 4); b=$(media_rand_hex 4)
	[ -n "$a" ] && [ -n "$b" ] || a=$(date +%s | sha256sum | cut -c1-8)
	printf 'tc-%s-%s' "${a:-0000}" "${b:-0000}"
}

media_hash_password() {   # $1 plain -> sha256$salt$hex
	local pw=$1 salt h
	salt=$(media_rand_hex 8); [ -n "$salt" ] || salt=$(date +%s | sha256sum | cut -c1-16)
	h=$(printf '%s%s' "$salt" "$pw" | sha256sum | cut -d' ' -f1)
	printf 'sha256$%s$%s' "$salt" "$h"
}

media_hash_with_salt() {   # $1 stored (sha256$salt$hex), $2 plain -> 0 match
	local stored=$1 pw=$2 rest salt want got
	[ "${stored#sha256\$}" != "$stored" ] || return 1
	rest=${stored#sha256\$}
	salt=${rest%%\$*}
	want=${rest#*\$}
	[ -n "$salt" ] && [ -n "$want" ] || return 1
	got=$(printf '%s%s' "$salt" "$pw" | sha256sum | cut -d' ' -f1)
	[ "$got" = "$want" ]
}

media_token_of_password() {   # sha256(base64("family:"+pw)) — lets tc-api verify Basic without base64 decoding
	local pw=$1 b64
	b64=$(printf 'family:%s' "$pw" | media_b64_encode)
	printf '%s' "$b64" | sha256sum | cut -d' ' -f1
}

media_password_valid() {   # 6..63 printable ASCII
	local pw=$1 n
	n=$(printf '%s' "$pw" | wc -c | tr -d ' ')
	[ "$n" -ge 6 ] && [ "$n" -le 63 ] || return 1
	printf '%s' "$pw" | LC_ALL=C grep -q '[^ -~]' && return 1
	return 0
}

media_password_set_cfg() {   # print uci library_password (raw hash) to stdout
	uci -q get travelcat.config.library_password 2>/dev/null || true
}

media_cfg_password_set() {
	local h
	h=$(media_password_set_cfg)
	[ -n "$h" ]
}

media_mounts_file() { printf '%s' "${TC_SIM_MOUNTS:-/proc/mounts}"; }

media_mounted_at_root() {   # 0 when the mounts file carries /srv/media on a /dev/sd*
	local mounts mp fstype src rest target
	mounts=$(media_mounts_file)
	target=$(media_root)
	[ -r "$mounts" ] || return 1
	while read -r src mp fstype rest; do
		[ "$mp" = "$target" ] || continue
		case "$src" in /dev/sd*) return 0 ;; esac
	done < "$mounts"
	return 1
}

media_file_size() {   # apparent size without stat applet (BusyBox ls uses fstat; sparse-safe)
	local f=$1
	[ -f "$f" ] || { printf '0'; return; }
	ls -l "$f" 2>/dev/null | awk 'NR == 1 { print $5 + 0 }'
}
media_file_mtime() {
	local f=$1
	[ -e "$f" ] || { printf '0'; return; }
	date -r "$f" +%s 2>/dev/null || printf '0'
}
media_size_le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !((a + 0) <= (b + 0)) }'; }
media_free_covers() { awk -v f="$1" -v s="$2" -v r="$3" 'BEGIN { exit !((f + 0) >= (s + 0) + (r + 0)) }'; }

media_free_bytes() {   # free bytes on the library root (0 when unknown)
	local df_out avail target
	target=$(media_root)
	df_out=$(df -Pk "$target" 2>/dev/null | tail -n 1)
	set -- $df_out
	avail=${4:-0}
	case "$avail" in ''|*[!0-9]*) avail=0 ;; esac
	printf '%s' $((avail * 1024))
}

media_index_count() {
	local f c=0
	f=$(media_counts_file)
	if [ -r "$f" ]; then
		while IFS='=' read -r k v; do
			[ "$k" = files ] || continue
			case "$v" in ''|*[!0-9]*) v=0 ;; esac
			c=$v
		done < "$f"
	fi
	printf '%s' "$c"
}

# ---- read-only probe -------------------------------------------------------------------------------
# Sets md_* (never st_*). Run after storage_probe so st_present/st_device/st_model/st_size/st_mounted
# are available; if not, it computes the USB stick record itself.
media_read_status() {
	local f line k v
	md_status_busy="" md_status_error="" md_status_ts="" md_status_device=""
	f=$(media_status_file)
	[ -r "$f" ] || return 0
	while IFS= read -r line; do
		case "$line" in *=*) ;; *) continue ;; esac
		k=${line%%=*}; v=${line#*=}
		case "$k" in
		busy) md_status_busy=$v ;;
		error) md_status_error=$v ;;
		ts) md_status_ts=$v ;;
		device) md_status_device=$v ;;
		esac
	done < "$f"
}

media_probe() {
	local root cfg_en cfg_dlna cfg_pw label_file="" line sz mt rel kind f
	local counts bcounts
	root=$(media_root)
	md_root=$root
	md_configured=0 md_mounted=0 md_mode=none md_busy="" md_error=""
	md_free=0 md_total=0 md_used=0
	md_files=0 md_photos=0 md_songs=0 md_videos=0 md_other=0 md_truncated=0
	md_scan_state=idle md_scan_last=0
	md_password_set=0 md_dlna=1 md_share=$MEDIA_SHARE
	md_svc_smb=0 md_svc_dlna=0 md_svc_webdav=0
	md_upload_error=""

	# reuse the storage probe record when the shared state is loaded; otherwise read it here
	if [ -z "${st_device+x}" ] || [ -z "${st_present+x}" ]; then
		st_present=0 st_device="" st_model="" st_size=0 st_mounted=0 st_overlay_active=0
		local sysblock devdir name removable devpath size model
		sysblock="$(storage_sysfs 2>/dev/null || printf '%s' "${TC_SIM_SYSFS:-/sys}")/block"
		if [ -d "$sysblock" ]; then
			for devdir in "$sysblock"/sd*; do
				[ -d "$devdir" ] || continue
				name=${devdir##*/}
				media_device_ok "$name" || continue
				removable=$(cat "$devdir/removable" 2>/dev/null)
				[ "$removable" = 1 ] || continue
				devpath=$(readlink -f "$devdir/device" 2>/dev/null)
				case "$devpath" in *"/usb"*) ;; *) continue ;; esac
				size=$(cat "$devdir/size" 2>/dev/null)
				case "$size" in ''|*[!0-9]*) continue ;; esac
				model=$(cat "$devdir/device/model" 2>/dev/null | storage_clean_model 2>/dev/null || cat "$devdir/device/model" 2>/dev/null | tr -cd 'A-Za-z0-9 ._+():/-' | cut -c1-64)
				[ -n "$model" ] || model=$(cat "$devdir/device/vendor" 2>/dev/null | tr -cd 'A-Za-z0-9 ._+():/-' | cut -c1-64)
				st_present=1 st_device=$name st_model=$model st_size=$((size * 512))
				break
			done
		fi
		if [ -r "$(media_mounts_file)" ]; then
			while read -r src mp rest; do
				case "$src" in
				"/dev/$st_device"|"/dev/$st_device"[0-9]*)
					[ "$mp" = "$root" ] || st_mounted=1
					[ "$mp" = /overlay ] && st_overlay_active=1 ;;
				esac
			done < "$(media_mounts_file)"
		fi
	fi

	cfg_en=$(uci -q get travelcat.config.library_enabled 2>/dev/null || true)
	case "$cfg_en" in 1) md_configured=1 ;; *) md_configured=0 ;; esac
	cfg_dlna=$(uci -q get travelcat.config.library_dlna 2>/dev/null || true)
	case "$cfg_dlna" in 0) md_dlna=0 ;; *) md_dlna=1 ;; esac
	cfg_pw=$(uci -q get travelcat.config.library_password 2>/dev/null || true)
	[ -n "$cfg_pw" ] && md_password_set=1 || md_password_set=0

	md_cat=${cat_name:-}
	if [ -z "$md_cat" ] && [ -r /etc/travelcat/unit.json ]; then
		md_cat=$(jq -r '.cat_name // empty' /etc/travelcat/unit.json 2>/dev/null || true)
	fi
	[ -n "$md_cat" ] || md_cat="Travel Cat"
	md_dlna_name="$md_cat Library"

	media_mounted_at_root && md_mounted=1

	if [ "$md_mounted" = 1 ]; then
		df_out=$(df -Pk "$root" 2>/dev/null | tail -n 1)
		set -- $df_out
		md_total=$((${2:-0} * 1024))
		md_used=$((${3:-0} * 1024))
		md_free=$((${4:-0} * 1024))
	fi

	# index summary (cheap file, written by tc-media scan)
	counts=$(media_counts_file)
	if [ -r "$counts" ]; then
		while IFS='=' read -r k v; do
			case "$v" in ''|*[!0-9]*) v=0 ;; esac
			case "$k" in
			files) md_files=$v ;;
			photos) md_photos=$v ;;
			songs) md_songs=$v ;;
			videos) md_videos=$v ;;
			other) md_other=$v ;;
			truncated) md_truncated=$v ;;
			last) md_scan_last=$v ;;
			esac
		done < "$counts"
	fi
	[ -f "${RUN:-/var/run/travelcat}/library.scanning" ] && md_scan_state=scanning || md_scan_state=idle

	# services markers (tc-media writes these while the services are up)
	if [ "$md_mounted" = 1 ]; then
		local svc="${RUN:-/var/run/travelcat}/media.svc"
		[ -f "$svc/ksmbd" ] && md_svc_smb=1
		[ -f "$svc/lighttpd" ] && md_svc_webdav=1
		[ -f "$svc/minidlna" ] && [ "$md_dlna" = 1 ] && md_svc_dlna=1
	fi

	media_read_status
	if [ -f "${RUN:-/var/run/travelcat}/library.notice" ]; then
		md_upload_error=$(head -n 1 "${RUN:-/var/run/travelcat}/library.notice" 2>/dev/null | tr '\n\r\t' '   ' | cut -c1-200)
	fi

	if [ "$md_status_busy" = format ] && ! media_status_stale "$md_status_ts"; then
		md_mode=formatting md_busy=format
	elif [ -n "$md_status_error" ]; then
		md_mode=error md_error=$md_status_error
	elif [ "$md_mounted" = 1 ]; then
		md_mode=active
	elif [ "$md_configured" = 1 ]; then
		if [ "$st_present" = 1 ]; then md_mode=paused; else md_mode=missing; fi
	elif [ "$st_present" = 1 ]; then
		label_file=$(storage_block_info "/dev/${st_device}1" 2>/dev/null || true)
		label_file=$(storage_block_field "$label_file" LABEL 2>/dev/null || true)
		if [ "$st_mounted" = 1 ] || [ "$st_overlay_active" = 1 ]; then
			md_mode=paused
		elif [ "$label_file" = "$MEDIA_LABEL" ]; then
			md_mode=paused
		elif [ "$st_size" -lt $((MEDIA_MIN_SECTORS * 512)) ]; then
			md_mode=error md_error="That USB stick is too small — use a stick of at least 1 GB."
		else
			md_mode=offer
		fi
	else
		md_mode=none
	fi
}

media_status_stale() {   # $1 ts
	local ts=${1:-} now_s
	case "$ts" in ''|*[!0-9]*) return 0 ;; esac
	now_s=$(date +%s)
	[ $((now_s - ts)) -gt "$MEDIA_STATUS_MAX_AGE" ]
}

# Adds storage.library to the current jshn document (called from storage_publish_into).
media_publish_into() {
	json_add_object library
	json_add_string mode "$md_mode"
	json_add_boolean configured "$md_configured"
	json_add_boolean mounted "$md_mounted"
	if [ "$st_present" = 1 ]; then
		json_add_string device "$st_device"
		if [ -n "$st_model" ]; then json_add_string model "$st_model"; else json_add_null model; fi
		json_add_int size "$st_size"
	else
		json_add_null device
		json_add_null model
		json_add_int size 0
	fi
	json_add_int total "$md_total"
	json_add_int used "$md_used"
	json_add_int free "$md_free"
	json_add_int files "$md_files"
	json_add_int photos "$md_photos"
	json_add_int songs "$md_songs"
	json_add_int videos "$md_videos"
	json_add_int other "$md_other"
	json_add_boolean truncated "$md_truncated"
	json_add_boolean password_set "$md_password_set"
	json_add_boolean dlna "$md_dlna"
	json_add_string share "$MEDIA_SHARE"
	json_add_string dlna_name "$md_dlna_name"
	json_add_object scan
	json_add_string state "$md_scan_state"
	json_add_int last "$md_scan_last"
	json_close_object
	json_add_object services
	json_add_boolean smb "$md_svc_smb"
	json_add_boolean dlna "$md_svc_dlna"
	json_add_boolean webdav "$md_svc_webdav"
	json_add_string smb_addr "travel.cat"
	json_add_string webdav_addr "http://travel.cat:8081/dav"
	json_close_object
	if [ -n "$md_busy" ]; then json_add_string busy "$md_busy"; else json_add_null busy; fi
	if [ -n "$md_error" ]; then json_add_string error "$md_error"; else json_add_null error; fi
	if [ -n "$md_upload_error" ]; then json_add_string upload_error "$md_upload_error"; else json_add_null upload_error; fi
	json_close_object
}
