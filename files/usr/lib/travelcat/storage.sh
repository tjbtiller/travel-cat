#!/bin/sh
# storage.sh — USB extroot detection/state helpers for tc-state and tc-storage.
#
# storage_probe() is strictly READ-ONLY: it reads sysfs, /proc/mounts, /etc/config/fstab
# and the engine's status files, and runs only `readlink`, `cat`, `df`, `block info` and
# `uci get`. It never mounts, formats, partitions, labels or writes a file.
#
# Test hooks (set only by tools/simulate-tcstate.sh; absent on the device):
#   TC_SIM_SYSFS   alternate /sys root (expects $TC_SIM_SYSFS/block/sd*)
#   TC_SIM_MOUNTS  alternate /proc/mounts file
#   TC_SIM_FSTAB   alternate /etc/config/fstab file
#   TC_SIM_MTD     alternate /proc/mtd file

STORAGE_LABEL=travelcat-extroot
STORAGE_MIN_SECTORS=2097152     # 1 GiB (512-byte sectors)
STORAGE_STATUS_MAX_AGE=900      # a busy flag older than this is a crashed worker

storage_sysfs() { printf '%s' "${TC_SIM_SYSFS:-/sys}"; }
storage_mounts_file() { printf '%s' "${TC_SIM_MOUNTS:-/proc/mounts}"; }
storage_fstab_file() { printf '%s' "${TC_SIM_FSTAB:-/etc/config/fstab}"; }

storage_log() { logger -t "${STORAGE_LOG_TAG:-tc-state}" "$*"; }

storage_device_ok() {   # $1 -> 0 when ^sd[a-z]$
	printf '%s' "$1" | grep -qE '^sd[a-z]$'
}

storage_clean_model() {
	tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' |
		tr -cd 'A-Za-z0-9 ._+():/-' | cut -c1-64
}

# ---- worker lock liveness (shared by tc-storage acquire_lock and tc-state gates) ----------
# A lock is live only if its pid is alive AND /proc/<pid>/cmdline is actually a Travel Cat
# storage/state worker (guards pid reuse). Empty/unreadable pid = stale.
tc_lock_cmdline_ok() {
	local pid=$1
	case "$pid" in ''|*[!0-9]*) return 1 ;; esac
	[ -r "/proc/$pid/cmdline" ] || return 1
	grep -q -E 'tc-storage|tc-state' "/proc/$pid/cmdline" 2>/dev/null
}

tc_lock_live() {   # $1 = lock directory path
	local lock=$1 pid=""
	[ -d "$lock" ] || return 1
	read -r pid < "$lock/pid" 2>/dev/null || return 1
	case "$pid" in ''|*[!0-9]*) return 1 ;; esac
	kill -0 "$pid" 2>/dev/null || return 1
	tc_lock_cmdline_ok "$pid"
}

# storage_validate_device <dev> — validate the live sysfs record for a whole disk.
# Sets SV_SECTORS, SV_SIZE (bytes), SV_MODEL on success. Returns:
#   0 ok, 1 bad name, 2 missing, 3 not removable, 4 not USB, 5 bad size, 6 too small
storage_validate_device() {
	local dev=$1 sysblock d size removable devpath
	storage_device_ok "$dev" || return 1
	sysblock="$(storage_sysfs)/block"
	d="$sysblock/$dev"
	[ -d "$d" ] || return 2
	removable=$(cat "$d/removable" 2>/dev/null)
	[ "$removable" = 1 ] || return 3
	devpath=$(readlink -f "$d/device" 2>/dev/null)
	case "$devpath" in *"/usb"*) ;; *) return 4 ;; esac
	size=$(cat "$d/size" 2>/dev/null)
	case "$size" in ''|*[!0-9]*) return 5 ;; esac
	[ "$size" -ge "$STORAGE_MIN_SECTORS" ] || return 6
	SV_SECTORS=$size
	SV_SIZE=$((size * 512))
	SV_MODEL=$(cat "$d/device/model" 2>/dev/null | storage_clean_model)
	[ -n "$SV_MODEL" ] || SV_MODEL=$(cat "$d/device/vendor" 2>/dev/null | storage_clean_model)
	return 0
}

storage_device_mounted() {   # $1 = whole-disk name; 0 when any /dev/<dev>* is mounted
	local dev=$1 mounts src mp rest
	mounts=$(storage_mounts_file)
	[ -r "$mounts" ] || return 1
	while read -r src mp rest; do
		case "$src" in
		"/dev/$dev"|"/dev/$dev"[0-9]*) return 0 ;;
		esac
	done < "$mounts"
	return 1
}

storage_block_field() {   # $1 = `block info` output, $2 = UUID|LABEL|TYPE
	local tok v info=$1 key=$2
	# shellcheck disable=SC2086   # whitespace tokenisation of short read-only output
	for tok in $info; do
		case "$tok" in
		*"$key="*)
			v=${tok#*"$key="}
			v=$(printf '%s' "$v" | tr -d "'\"")
			[ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
			;;
		esac
	done
	return 1
}

storage_block_info() {   # $1 = /dev/...; prints `block info` output, empty if unavailable
	command -v block >/dev/null 2>&1 || return 0
	block info "$1" 2>/dev/null | head -n 4
}

# Parse the fstab file (read-only) for the enabled extroot mount target /overlay or /.
# Sets FB_HAS, FB_UUID, FB_LABEL, FB_DEVICE.
storage_read_fstab() {
	local f parsed line
	FB_HAS=0 FB_UUID="" FB_LABEL="" FB_DEVICE=""
	f=$(storage_fstab_file)
	[ -r "$f" ] || return 0
	parsed=$(sed -e 's/#.*//' -e "s/['\"]//g" "$f" 2>/dev/null | awk '
		function emit() {
			if (type == "mount" && (target == "/overlay" || target == "/") && enabled != "0") {
				print "has=1"
				print "uuid=" uuid
				print "label=" label
				print "device=" device
				found=1
			}
		}
		/^[ \t]*config[ \t]/ {
			emit()
			if (found) exit
			type=$2; target=""; enabled=""; uuid=""; label=""; device=""
			next
		}
		/^[ \t]*option[ \t]/ {
			k=$2; v=$0
			sub(/^[ \t]*option[ \t]+[^ \t]+[ \t]+/, "", v)
			sub(/[ \t]+$/, "", v)
			if (k == "target") target=v
			else if (k == "enabled") enabled=v
			else if (k == "uuid") uuid=v
			else if (k == "label") label=v
			else if (k == "device") device=v
		}
		END { if (!found) emit() }
	')
	[ -n "$parsed" ] || return 0
	while IFS= read -r line; do
		case "$line" in
		has=*) FB_HAS=${line#has=} ;;
		uuid=*) FB_UUID=${line#uuid=} ;;
		label=*) FB_LABEL=${line#label=} ;;
		device=*) FB_DEVICE=${line#device=} ;;
		esac
	done <<EOF
$parsed
EOF
}

storage_read_status_file() {   # $1 = file; sets SS_BUSY SS_NAME SS_STATE SS_AUTH SS_CONNECTED SS_ERROR SS_TS SS_DEVICE
	SS_BUSY="" SS_NAME="" SS_STATE="" SS_AUTH="" SS_CONNECTED=0 SS_ERROR="" SS_TS="" SS_DEVICE=""
	local f=$1 line k v
	[ -r "$f" ] || return 0
	while IFS= read -r line; do
		case "$line" in *=*) ;; *) continue ;; esac
		k=${line%%=*}; v=${line#*=}
		case "$k" in
		busy) SS_BUSY=$v ;;
		name) SS_NAME=$v ;;
		state) SS_STATE=$v ;;
		auth_url) SS_AUTH=$v ;;
		connected) SS_CONNECTED=$v ;;
		error) SS_ERROR=$v ;;
		ts) SS_TS=$v ;;
		device) SS_DEVICE=$v ;;
		esac
	done < "$f"
}

storage_status_stale() {   # $1 = ts; 0 when older than STORAGE_STATUS_MAX_AGE (or missing)
	local ts=${1:-} now_s
	case "$ts" in ''|*[!0-9]*) return 0 ;; esac
	now_s=$(date +%s)
	[ $((now_s - ts)) -gt "$STORAGE_STATUS_MAX_AGE" ]
}

storage_probe() {
	local sysblock mounts fstab devdir name removable devpath size model line
	local src mp fstype rest dev_mounted=0
	local ov_active=0 ov_dev="" ov_fstype="" ov_whole="" ov_armed=0 ov_err=0
	local fb_has=0 fb_uuid="" fb_label="" fb_device=""
	local flag enabled_cfg ts_flag ts_enabled_cfg state_file state_se=0
	local binfo buuid blabel match=0
	local st_status_file extras_status_file
	local df_out avail
	local stored_busy="" stored_dev="" stored_err="" stored_ts=""
	local ex_busy="" ex_name="" ex_state="" ex_auth="" ex_connected="" ex_error="" ex_ts=""

	sysblock="$(storage_sysfs)/block"
	mounts=$(storage_mounts_file)

	if [ -r "$mounts" ]; then
		while read -r src mp fstype rest; do
			[ "$mp" = /overlay ] || continue
			case "$src" in
			/dev/sd*)
				case "$fstype" in
				ext2|ext3|ext4|f2fs|btrfs|ntfs|ubifs)
					ov_active=1 ov_dev=$src ov_fstype=$fstype ;;
				esac ;;
			esac
		done < "$mounts"
	fi
	storage_read_fstab
	fb_has=$FB_HAS fb_uuid=$FB_UUID fb_label=$FB_LABEL fb_device=$FB_DEVICE

	flag=${storage_enabled-}
	if [ -z "$flag" ]; then
		flag=$(uci -q get travelcat.config.storage_enabled 2>/dev/null || true)
	fi
	case "$flag" in 1) ;; *) flag=0 ;; esac
	# A live extroot mount whose backing USB disk disappeared from sysfs is the half-dead
	# yank state: /overlay still appears mounted, but every write fails and /etc (dropbear keys,
	# uci) is unreadable. Read-only sysfs existence check only (no write test) — cheap enough
	# for every tick. Gated on extroot actually being configured (uci storage_enabled=1, or
	# storage-state.json carrying storage_enabled:true — not the baked fstab label fallback)
	# so a first-boot/factory unit never trips it. Never
	# matches a device letter: after sda→sdb re-enumeration the old mount is still dead until a
	# reboot, so the degraded state must stay true (the configured label/uuid is matched elsewhere).
	state_file=$(storage_state_file)
	if [ -s "$state_file" ] && grep -Eq '"storage_enabled"[[:space:]]*:[[:space:]]*true' "$state_file" 2>/dev/null; then state_se=1; fi
	if [ "$flag" = 1 ] || [ "$state_se" = 1 ]; then ov_armed=1; fi
	if [ "$ov_active" = 1 ] && [ "$ov_armed" = 1 ]; then
		ov_whole=${ov_dev##*/}
		ov_whole=${ov_whole%%[0-9]*}
		if ! storage_device_ok "$ov_whole" || [ ! -d "$sysblock/$ov_whole" ]; then
			ov_err=1
		fi
	fi
	st_overlay_degraded=$ov_err
	st_overlay_active=$ov_active st_overlay_armed=$ov_armed st_overlay_dev=$ov_dev st_overlay_fstype=$ov_fstype
	ts_flag=${tailscale_enabled-}
	if [ -z "$ts_flag" ]; then
		ts_flag=$(uci -q get travelcat.config.tailscale 2>/dev/null || true)
	fi
	case "$ts_flag" in 1) ;; *) ts_flag=0 ;; esac

	# --- removable USB mass-storage device (first valid one) ---
	st_present=0 st_device="" st_model="" st_size=0
	if [ -d "$sysblock" ]; then
		for devdir in "$sysblock"/sd*; do
			[ -d "$devdir" ] || continue
			name=${devdir##*/}
			storage_device_ok "$name" || continue
			removable=$(cat "$devdir/removable" 2>/dev/null)
			[ "$removable" = 1 ] || continue
			devpath=$(readlink -f "$devdir/device" 2>/dev/null)
			case "$devpath" in *"/usb"*) ;; *) continue ;; esac
			size=$(cat "$devdir/size" 2>/dev/null)
			case "$size" in ''|*[!0-9]*) continue ;; esac
			model=$(cat "$devdir/device/model" 2>/dev/null | storage_clean_model)
			[ -n "$model" ] || model=$(cat "$devdir/device/vendor" 2>/dev/null | storage_clean_model)
			st_present=1 st_device=$name st_model=$model st_size=$((size * 512))
			break
		done
	fi

	# a mounted partition of this disk (anything other than its own active /overlay extroot)
	st_mounted=0 st_library_stick=0 lib_mounted=0
	if [ "$st_present" = 1 ] && [ -r "$mounts" ]; then
		while read -r src mp fstype rest; do
			case "$src" in
			"/dev/$st_device"|"/dev/$st_device"[0-9]*)
				if [ "$ov_active" = 1 ] && [ "$mp" = /overlay ] && [ "$src" = "$ov_dev" ]; then continue; fi
				if [ "$mp" = "${TC_MEDIA_ROOT:-/srv/media}" ]; then lib_mounted=1; continue; fi
				dev_mounted=1 ;;
			esac
		done < "$mounts"
		st_mounted=$dev_mounted
		# the Library stick (Layout A) is mounted on purpose: not "in use", nothing to offer
		[ "$dev_mounted" = 0 ] && [ "$lib_mounted" = 1 ] && st_library_stick=1
	fi

	# --- configured? (user flag, active overlay, or an explicit uuid entry) ---
	st_pending_disable=0
	[ -f "$RUN/storage.pending_disable" ] && st_pending_disable=1
	st_configured=0
	if [ "$ov_active" = 1 ]; then
		if [ "$flag" = 0 ] && [ "$st_pending_disable" = 1 ]; then st_configured=0
		else st_configured=1
		fi
	elif [ "$flag" = 1 ]; then st_configured=1
	elif [ "$fb_has" = 1 ] && [ -n "$fb_uuid" ]; then st_configured=1
	fi

	st_fstab_uuid=$fb_uuid st_label=${fb_label:-$STORAGE_LABEL}

	# does the inserted stick look like the configured extroot? (read-only block info)
	if [ "$st_present" = 1 ] && [ "$ov_active" = 0 ] && [ "$st_configured" = 1 ]; then
		binfo=$(storage_block_info "/dev/${st_device}1")
		if [ -n "$binfo" ]; then
			buuid=$(storage_block_field "$binfo" UUID 2>/dev/null || true)
			blabel=$(storage_block_field "$binfo" LABEL 2>/dev/null || true)
			if [ -n "$fb_uuid" ] && [ "$buuid" = "$fb_uuid" ]; then match=1
			elif [ -n "$fb_label" ] && [ "$blabel" = "$fb_label" ]; then match=1
			fi
		else
			match=1   # sysfs says a stick is here; no block db to disprove it
		fi
	fi
	st_stick_match=$match

	# --- extroot uuid/label for state.json ---
	st_uuid=$fb_uuid
	if [ "$ov_active" = 1 ]; then
		binfo=$(storage_block_info "$ov_dev")
		if [ -n "$binfo" ]; then
			buuid=$(storage_block_field "$binfo" UUID 2>/dev/null || true)
			if [ -n "$buuid" ]; then st_uuid=$buuid; fi
		fi
	fi

	st_free=0
	if [ "$ov_active" = 1 ]; then
		df_out=$(df -Pk /overlay 2>/dev/null | tail -n 1)
		set -- $df_out
		avail=${4:-0}
		case "$avail" in ''|*[!0-9]*) avail=0 ;; esac
		st_free=$((avail * 1024))
	fi

	# --- worker status files (read-only) ---
	st_format_busy=0 st_install_busy=0 st_storage_error="" st_status_device=""
	st_status_file="$RUN/storage.status"
	if [ -r "$st_status_file" ]; then
		storage_read_status_file "$st_status_file"
		stored_busy=$SS_BUSY stored_dev=$SS_DEVICE stored_err=$SS_ERROR stored_ts=$SS_TS
		if [ "$stored_busy" = format ] && ! storage_status_stale "$stored_ts"; then st_format_busy=1; fi
		st_storage_error=$stored_err st_status_device=$stored_dev
	fi
	st_status_error_valid=0
	if [ -n "$st_storage_error" ] && [ "$st_present" = 1 ]; then
		if [ -z "$st_status_device" ] || [ "$st_status_device" = "$st_device" ]; then st_status_error_valid=1; fi
	fi
	# an "in use" worker error is a snapshot of the old mount state: once the stick is
	# unmounted the live probe can offer it again (a retry is also allowed from state error)
	if [ "$st_status_error_valid" = 1 ] && [ "$st_mounted" = 0 ] &&
	   [ "$st_storage_error" = "That USB stick is in use — unmount it first." ]; then
		st_status_error_valid=0
	fi
	if [ "$st_configured" = 0 ] && [ "$st_library_stick" = 1 ]; then st_status_error_valid=0; fi

	st_extras_busy="" st_ts_status="" st_ts_auth_url="" st_ts_connected=0
	st_ts_error="" st_ts_install_busy=0 st_ts_connect_busy=0
	extras_status_file="$RUN/extras.status"
	if [ -r "$extras_status_file" ]; then
		storage_read_status_file "$extras_status_file"
		if [ -z "$SS_NAME" ] || [ "$SS_NAME" = tailscale ]; then
			ex_busy=$SS_BUSY ex_state=$SS_STATE ex_auth=$SS_AUTH ex_connected=$SS_CONNECTED
			ex_error=$SS_ERROR ex_ts=$SS_TS
			if ! storage_status_stale "$ex_ts"; then
				case "$ex_busy" in
				install) st_ts_install_busy=1 st_extras_busy=install ;;
				connect) st_ts_connect_busy=1 ;;
				esac
			fi
			st_ts_status=$ex_state st_ts_auth_url=$ex_auth st_ts_error=$ex_error
			case "$ex_connected" in 1) st_ts_connected=1 ;; *) st_ts_connected=0 ;; esac
		fi
	fi

	# --- installed / running extras ---
	st_ts_installed=0
	if [ -x /usr/sbin/tailscaled ] || [ -x /usr/sbin/tailscale ] || [ -f /etc/init.d/tailscale ]; then
		st_ts_installed=1
	fi
	st_ts_enabled=$ts_flag
	st_agh_installed=0 st_agh_running=0
	if [ -x /usr/bin/AdGuardHome ] || [ -f /etc/init.d/adguardhome ]; then
		st_agh_installed=1
		pidof AdGuardHome >/dev/null 2>&1 && st_agh_running=1
	fi

	# published extras.tailscale.state
	st_ts_pub_state=not_installed
	if [ -n "$st_ts_error" ]; then
		st_ts_pub_state=error
	elif [ "$st_ts_installed" = 1 ]; then
		case "$st_ts_status" in
		connecting|needs_login|connected) st_ts_pub_state=$st_ts_status ;;
		error) st_ts_pub_state=installed ;;
		*)
			if [ "$st_ts_connected" = 1 ]; then st_ts_pub_state=connected
			else st_ts_pub_state=installed; fi ;;
		esac
		if [ "$st_ts_connect_busy" = 1 ] && [ "$st_ts_pub_state" != needs_login ] && [ "$st_ts_pub_state" != connected ]; then
			st_ts_pub_state=connecting
		fi
	fi

	# --- extroot state enum (none|offer|formatting|reboot_required|active|missing|error) ---
	st_busy=""
	st_error=""
	st_state=none
	if [ "$st_format_busy" = 1 ]; then
		st_state=formatting st_busy=format
	elif [ "$st_ts_install_busy" = 1 ]; then
		st_busy=install
	fi
	if [ "$st_state" != formatting ]; then
		if [ "$ov_active" = 1 ]; then
			if [ "$st_configured" = 1 ]; then st_state=active
			else st_state=reboot_required; fi
		elif [ "$st_configured" = 1 ]; then
			if [ "$st_present" = 1 ] && [ "$st_stick_match" = 1 ]; then st_state=reboot_required
			else st_state=missing; fi
	elif [ "$st_library_stick" = 1 ]; then
		:   # none: the stick is the Library's, shown under storage.library
	elif [ "$st_status_error_valid" = 1 ]; then
		st_state=error st_error=$st_storage_error
	elif [ "$st_present" = 1 ]; then
		if [ "$st_mounted" = 1 ]; then
			st_state=error st_error="That USB stick is in use — unmount it first."
		elif [ "$st_size" -lt $((STORAGE_MIN_SECTORS * 512)) ]; then
			st_state=error st_error="That USB stick is too small — use a stick of at least 1 GB."
		else st_state=offer; fi
	fi
	fi
}

# ---- desired storage/library flags on flash (keep.d) ---------------------------------------------
# The extroot pivot copies the current internal upper to the stick before the enable uci commit
# lands on the internal flash, so storage_enabled/library_enabled can vanish on the stick boot.
# This file records the desired flags; the post-boot resume path re-commits them from it.
storage_state_file() { printf '%s' "${STORAGE_STATE_FILE:-/etc/travelcat/storage-state.json}"; }

storage_state_get() {   # $1 = storage_enabled|library_enabled -> 1/0 (state file first, else uci)
	local f k=$1 v=""
	f=$(storage_state_file)
	if [ -s "$f" ] && jq -e --arg k "$k" 'type == "object" and has($k)' "$f" >/dev/null 2>&1; then
		v=$(jq -r --arg k "$k" '.[$k]' "$f" 2>/dev/null || true)
		case "$v" in true|1) echo 1 ;; *) echo 0 ;; esac
		return 0
	fi
	v=$(uci -q get "travelcat.config.$k" 2>/dev/null || true)
	case "$v" in 1|true) echo 1 ;; *) echo 0 ;; esac
}

storage_state_write() {   # <storage_enabled 0|1> <library_enabled 0|1> [file]
	local se=$1 le=$2 f sj=false lj=false
	f=${3:-$(storage_state_file)}
	[ "$se" = 1 ] && sj=true
	[ "$le" = 1 ] && lj=true
	mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
	jq -n --argjson s "$sj" --argjson l "$lj" '{schema: 1, storage_enabled: $s, library_enabled: $l}' > "$f.tmp.$$" 2>/dev/null &&
		chmod 0600 "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" || { rm -f "$f.tmp.$$"; return 1; }
}

storage_state_apply() {   # re-commit uci flags from storage-state.json (post-pivot / boot resume)
	local f s l cs cl changed=0
	f=$(storage_state_file)
	[ -s "$f" ] || return 0
	jq -e 'type == "object"' "$f" >/dev/null 2>&1 || return 0
	s=$(jq -r 'if has("storage_enabled") then (if .storage_enabled then "1" else "0" end) else "" end' "$f" 2>/dev/null || true)
	l=$(jq -r 'if has("library_enabled") then (if .library_enabled then "1" else "0" end) else "" end' "$f" 2>/dev/null || true)
	cs=$(uci -q get travelcat.config.storage_enabled 2>/dev/null || true)
	cl=$(uci -q get travelcat.config.library_enabled 2>/dev/null || true)
	case "$s" in
	1) [ "$cs" = 1 ] || { uci -q set travelcat.config.storage_enabled=1; changed=1; } ;;
	0) [ -z "$cs" ] || { uci -q delete travelcat.config.storage_enabled 2>/dev/null || true; changed=1; } ;;
	esac
	case "$l" in
	1) [ "$cl" = 1 ] || { uci -q set travelcat.config.library_enabled=1; changed=1; } ;;
	0) [ -z "$cl" ] || [ "$cl" = 0 ] || { uci -q set travelcat.config.library_enabled=0; changed=1; } ;;
	esac
	if [ "$changed" = 1 ]; then
		uci -q commit travelcat
		chmod 0644 /etc/config/travelcat 2>/dev/null || true
		storage_log "storage: re-asserted uci flags from $(basename "$f") (storage_enabled=${s:-unchanged} library_enabled=${l:-unchanged})"
	fi
	return 0
}

# ---- UCI writers (worker / disable action only; never called by probe) --------------------------
storage_uci() {   # uses STORAGE_CONFDIR when syncing the internal overlay
	if [ -n "${STORAGE_CONFDIR:-}" ]; then
		uci -c "$STORAGE_CONFDIR" "$@"
	else
		uci "$@"
	fi
}

storage_fstab_drop_extroot() {
	local s t again=1
	while [ "$again" = 1 ]; do
		again=0
		for s in $(storage_uci -q show fstab 2>/dev/null | sed -n 's/^fstab\.\([^.]*\)=mount$/\1/p'); do
			t=$(storage_uci -q get "fstab.$s.target")
			case "$t" in
			/overlay|/)
				storage_uci -q delete "fstab.$s"
				again=1
				break ;;
			esac
		done
	done
}

storage_fstab_globals() {
	if [ "$(storage_uci -q get fstab.global 2>/dev/null)" != global ]; then
		storage_uci set fstab.global=global
	fi
	storage_uci set fstab.global.anon_mount=0
	storage_uci set fstab.global.anon_swap=0
	storage_uci set fstab.global.auto_mount=1
	storage_uci set fstab.global.auto_swap=1
	storage_uci set fstab.global.delay_root=5
}

storage_fstab_write_enable() {   # $1 = uuid (may be empty)
	local uuid=$1
	storage_fstab_drop_extroot
	storage_fstab_globals
	storage_uci set fstab.extroot=mount
	[ -z "$uuid" ] || storage_uci set "fstab.extroot.uuid=$uuid"
	storage_uci set "fstab.extroot.label=$STORAGE_LABEL"
	storage_uci set fstab.extroot.target=/overlay
	storage_uci set fstab.extroot.options=noatime
	storage_uci set fstab.extroot.enabled=1
	storage_uci commit fstab
}

storage_fstab_write_disable() {
	storage_fstab_drop_extroot
	storage_fstab_globals
	storage_uci commit fstab
}

# When extroot is active, the running /etc/config lives on the USB upper; the next preinit
# reads /etc/config/fstab from the internal rootfs_data jffs2. Best-effort sync of that copy.
storage_sync_internal_disable() {
	local mtdnum src base
	local mnt=/mnt/tc-internal
	awk '/"rootfs_data"/ { gsub(/"/, "", $0); print $1 }' "${TC_SIM_MTD:-/proc/mtd}" 2>/dev/null |
		sed -n 's/^mtd\([0-9][0-9]*\):$/\1/p' | head -n 1 | {
		read -r mtdnum || true
		[ -n "$mtdnum" ] || { storage_log "storage: internal rootfs_data not found; disable applied to running overlay only"; exit 0; }
		src="/dev/mtdblock$mtdnum"
		mkdir -p "$mnt"
		if ! mount -t jffs2 "$src" "$mnt" 2>/dev/null; then
			storage_log "storage: could not mount internal overlay for disable"
			exit 0
		fi
		# rootfs_data is either the upper itself (etc/ at the mount root) or holds upper/ + work/
		# (OpenWrt 25.12 fstools, as the running /overlay does): the config dir is wherever uci files are
		base=""
		if [ -d "$mnt/upper/etc/config" ]; then base=$mnt/upper
		elif [ -d "$mnt/etc/config" ]; then base=$mnt
		fi
		if [ -n "$base" ]; then
			STORAGE_CONFDIR="$base/etc/config" storage_fstab_write_disable
			STORAGE_CONFDIR="$base/etc/config" storage_uci -q delete travelcat.config.storage_enabled
			STORAGE_CONFDIR="$base/etc/config" storage_uci -q delete travelcat.config.storage_extras 2>/dev/null || true
			STORAGE_CONFDIR="$base/etc/config" storage_uci commit travelcat 2>/dev/null || true
			chmod 0644 "$base/etc/config/travelcat" 2>/dev/null || true
		else
			storage_log "storage: internal overlay has no etc/config; uci flags not synced"
		fi
		if [ -n "$base" ] && [ -s /etc/travelcat/storage-state.json ]; then
			mkdir -p "$base/etc/travelcat" 2>/dev/null || true
			cp -f /etc/travelcat/storage-state.json "$base/etc/travelcat/storage-state.json" 2>/dev/null &&
				chmod 0600 "$base/etc/travelcat/storage-state.json" 2>/dev/null || true
		fi
		sync
		umount "$mnt" 2>/dev/null || true
		rmdir "$mnt" 2>/dev/null || true
	}
}

# storage_publish_into — adds the `storage` object to the current jshn document (publish()).
storage_publish_into() {
	json_add_object storage
	json_add_boolean present "$st_present"
	if [ "$st_present" = 1 ]; then
		json_add_string device "$st_device"
		if [ -n "$st_model" ]; then json_add_string model "$st_model"; else json_add_null model; fi
		json_add_int size "$st_size"
	else
		json_add_null device
		json_add_null model
		json_add_int size 0
	fi
	json_add_boolean degraded "${st_overlay_degraded:-0}"
	json_add_object extroot
	json_add_boolean configured "$st_configured"
	json_add_boolean active "$st_overlay_active"
	json_add_string state "$st_state"
	json_add_string label "$STORAGE_LABEL"
	if [ -n "$st_uuid" ]; then json_add_string uuid "$st_uuid"; else json_add_null uuid; fi
	json_add_int free "$st_free"
	if [ -n "$st_error" ]; then json_add_string error "$st_error"; else json_add_null error; fi
	if [ -n "$st_busy" ]; then json_add_string busy "$st_busy"; else json_add_null busy; fi
	json_close_object
	json_add_object extras
	json_add_object tailscale
	json_add_boolean installed "$st_ts_installed"
	json_add_boolean connected "$st_ts_connected"
	json_add_boolean enabled "$st_ts_enabled"
	json_add_string state "$st_ts_pub_state"
	if [ -n "$st_ts_auth_url" ]; then json_add_string auth_url "$st_ts_auth_url"; else json_add_null auth_url; fi
	if [ -n "$st_ts_error" ]; then json_add_string error "$st_ts_error"; else json_add_null error; fi
	json_close_object
	json_add_object adguardhome
	json_add_boolean installed "$st_agh_installed"
	json_add_boolean running "$st_agh_running"
	json_close_object
	json_close_object
	if command -v media_publish_into >/dev/null 2>&1; then
		media_publish_into
	fi
	json_close_object
}
