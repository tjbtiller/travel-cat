#!/usr/bin/env bash
# simulate-firstboot.sh — run a built image's own first-boot code on the build host.
#
# The image's squashfs is extracted into a bubblewrap sandbox and its MIPS binaries
# run under qemu-user: board_detect + config_generate (preinit), `wifi config` with a
# canned radio inventory, the ieee80211 hotplug chain, uci_apply_defaults lifted
# verbatim from the image's /etc/init.d/boot, and tc-api as a CGI. Every run starts
# from the pristine ROM rootfs, which is exactly the state after a factory reset.
# What this cannot prove (real radios, netifd, LEDs, buttons) is listed in
# docs/IMAGE-MANIFEST.md. No hardware, no root; secrets are compared, never printed.
#
# Usage:
#   tools/simulate-firstboot.sh boot <image.bin> [identity.tar.gz]   first boot of that image
#   tools/simulate-firstboot.sh validate <image.bin>...              official 25.12.6 sysupgrade validator
#   tools/simulate-firstboot.sh http <image.bin>                     boot, then serve it with its own uhttpd
#   tools/simulate-firstboot.sh ownerlogin [image.bin...]            its own dropbear, logged into per owner key type
#   tools/simulate-firstboot.sh public-identity                      stage-only normal vs public-identity overlays + boot both
#   tools/simulate-firstboot.sh all                                  everything, on images/ as built
#   (generic = the channel image: public identity in ROM; plus its identity-tar and no-identity cases)
# Needs: bwrap qemu-mipsel-static unsquashfs curl jq unshare.
#
# tools/simulate-tcstate.sh sources this file for the same namespace, sandbox and first-boot
# code: nothing here runs unless this file is the script being run (see the bottom).
#
# Guest processes are spawned through binfmt_misc, registered inside a private user
# + mount namespace (kernel >= 6.7), so every MIPS ELF the scripts exec runs under
# qemu with no root and nothing visible outside this shell.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PROFILE=cudy_tr1200-v1
OWRT=$(sed -n 's/^OPENWRT=//p' tools/build-image.sh)   # the pin decides which images exist
WORK=$PWD/build/sim
REF=images/upstream/openwrt-$OWRT-ramips-mt76x8-$PROFILE-squashfs-sysupgrade.bin
QEMU=$(command -v qemu-mipsel-static) || { echo "need qemu-mipsel-static (qemu-user-static)" >&2; exit 1; }

sim_prologue() {  # the namespace and the qemu registration everything below needs
  local t
  for t in bwrap unsquashfs curl jq unshare; do command -v "$t" >/dev/null || { echo "need $t" >&2; exit 1; }; done
  if [ -z "${TRAVELCAT_SIM_BINFMT:-}" ]; then
    exec unshare --user --map-root-user --mount --propagation private env TRAVELCAT_SIM_BINFMT=1 "$0" "$@"
  fi
  BINFMT=$(mktemp -d)
  trap 'umount "$BINFMT" 2>/dev/null; rmdir "$BINFMT" 2>/dev/null' EXIT
  mount -t binfmt_misc binfmt_misc "$BINFMT" || { echo "cannot mount binfmt_misc in a user namespace (needs kernel >= 6.7)" >&2; exit 1; }
  # MIPS32 little-endian ELF: match e_ident[0..6] plus e_type/e_machine; bytes 7, 8 and the
  # padding are don't-care (OpenWrt's ELF headers carry an ABI version byte there).
  printf '%s\n' ":qemu-mipsel:M::\x7f\x45\x4c\x46\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x08\x00:\xff\xff\xff\xff\xff\xff\xff\x00\x00\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:$(realpath "$QEMU"):OCF" > "$BINFMT/register"
}

sqfs_offset() {  # first "hsqs" in the image that is a valid squashfs superblock
  local off
  while read -r off; do
    unsquashfs -s -o "$off" "$1" >/dev/null 2>&1 && { echo "$off"; return 0; }
  done < <(grep -abo 'hsqs' "$1" | cut -d: -f1)
  echo "no squashfs in $1" >&2; return 1
}

extract_rootfs() {  # <image> <dest>
  rm -rf "$2"; mkdir -p "$2"
  # creating device nodes is the only thing that fails for a non-root unsquashfs
  unsquashfs -q -no-xattrs -d "$2" -o "$(sqfs_offset "$1")" "$1" >/dev/null 2>&1 || true
  [ -x "$2/bin/busybox" ] || { echo "extract failed: $1" >&2; exit 1; }
}

prepare_inputs() {
  mkdir -p "$WORK/fake-sys/class/ieee80211/phy0" "$WORK/fake-sys/class/ieee80211/phy1"
  printf '%s\n' 00:11:22:33:44:55 > "$WORK/fake-sys/class/ieee80211/phy0/macaddress"
  printf '%s\n' 00:11:22:33:44:56 > "$WORK/fake-sys/class/ieee80211/phy1/macaddress"
  # what wifi-detect.uc writes for the two TR1200 radios. Paths are illustrative;
  # only real hardware can produce this file, which is why it is canned here.
  cat > "$WORK/radios.json" <<'EOF'
{ "phy0": { "path": "platform/10300000.wmac",
            "info": { "antenna_rx": 3, "antenna_tx": 3, "radios": [],
                      "bands": { "2G": { "ht": true, "max_width": 40, "default_channel": 1 } } } },
  "phy1": { "path": "1e140000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0",
            "info": { "antenna_rx": 15, "antenna_tx": 15, "radios": [],
                      "bands": { "5G": { "ht": true, "vht": true, "max_width": 80, "default_channel": 36 } } } } }
EOF
}

sandbox() {  # sandbox <root> <guest-script> [bwrap options...]  — image binaries under qemu
  local root=$1 script=$2; shift 2
  bwrap --die-with-parent --new-session \
    --bind "$root" / --proc /proc --dev /dev --tmpfs /tmp \
    --setenv PATH /usr/sbin:/usr/bin:/sbin:/bin \
    --ro-bind "$QEMU" /qemu --ro-bind "$script" /guest.sh --ro-bind "$WORK/fake-sys" /sys \
    --chdir / "$@" \
    /qemu -L / /bin/busybox sh /guest.sh
}
run_guest() {  # run_guest <root> <guest-script> [args...]  — isolated, no network
  local images=()
  [ -d "$PWD/images" ] && images=(--ro-bind "$PWD/images" /images)   # `all` reads its identity tar from there
  sandbox "$@" --unshare-all --ro-bind "$WORK/radios.json" /inputs-radios.json "${images[@]}"
}

guest_lib() {  # shared guest-side helpers, prepended to every guest script
  cat <<'EOF'
PASS=0; FAIL=0
ck() {  # ck <label> <got> <want> [secret]
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  PASS $1"
  else
    FAIL=$((FAIL+1))
    if [ "$4" = secret ]; then echo "  FAIL $1 (value hidden)"
    else echo "  FAIL $1: got '$2' want '$3'"; fi
  fi
}
newroot() {  # what procd/preinit hand the boot scripts
  umask 022
  mkdir -p /tmp/sysinfo /tmp/.uci /var/run /var/lock /var/log /var/tmp /tmp/resolv.conf.d
  chmod 0700 /tmp/.uci; touch /var/log/wtmp /var/log/lastlog
  echo cudy,tr1200-v1 > /tmp/sysinfo/board_name
  echo "Cudy TR1200 v1" > /tmp/sysinfo/model
}
EOF
}

guest_boot() {  # first boot; $1 = identity tar to unpack first (stage2 of `sysupgrade -f`), or empty
  guest_lib
  echo "IDENTITY='$1'"
  cat <<'EOF'
newroot
[ -s /etc/travelcat/unit.conf ] && ROM_ID=yes || ROM_ID=no
[ -n "$IDENTITY" ] && tar -C / -xzf "$IDENTITY"
if [ -s /etc/travelcat/unit.conf ]; then MODE=identity; . /etc/travelcat/unit.conf; else MODE=generic; fi
PUBLIC=no; [ -s /etc/travelcat/identity-override.conf ] && PUBLIC=yes
if [ "$PUBLIC" = yes ]; then
  if [ -z "$IDENTITY" ]; then
    # the channel image cold: ROM identity is the generic public one
    ck "public-identity ROM boots the generic identity" "$TC_SSID/$TC_HOSTNAME/$TC_CAT_NAME" "Unit A express/unit-a/Travel Cat"
  fi
  ovr_ssid=$(sed -n "s/^TC_SSID='\(.*\)'$/\1/p" /etc/travelcat/identity-override.conf)
  [ -z "$IDENTITY" ] && ck "identity-override.conf agrees with the ROM unit.conf" "$ovr_ssid" "$TC_SSID"
fi
if [ "$ROM_ID" = yes ]; then EXP=rom; elif [ -n "$IDENTITY" ]; then EXP=overlay; else EXP=none; fi
case $EXP in rom|overlay) EXP_WANT=identity;; *) EXP_WANT=generic;; esac
ck "identity source ($EXP) decides the mode" "$MODE" "$EXP_WANT"
if [ "$MODE" = identity ]; then EXP_SSID=$TC_SSID; EXP_ENC=none; EXP_STATE=enabled; EXP_HOST=$TC_HOSTNAME; EXP_LAN=192.168.77.1/24
else EXP_SSID=OpenWrt; EXP_ENC=none; EXP_STATE=disabled; EXP_HOST=OpenWrt; EXP_LAN=192.168.1.1/24; fi

echo "[1/5] preinit: board_detect + config_generate (image's own scripts)"
/bin/board_detect /tmp/board.json >/dev/null && mv /tmp/board.json /etc/board.json
/bin/config_generate >/dev/null
if [ "$MODE" = identity ]; then
  ck "board.json system.hostname"       "$(jq -r .system.hostname /etc/board.json)" "$TC_HOSTNAME"
  ck "board.json network.lan.ipaddr"    "$(jq -r .network.lan.ipaddr /etc/board.json)" 192.168.77.1
  ck "board.json wlan.defaults.ssid"    "$(jq -r .wlan.defaults.ssids.all.ssid /etc/board.json)" "$TC_SSID"
  ck "board.json wlan.defaults.no key"  "$(jq '.wlan.defaults.ssids.all | has("key")' /etc/board.json)" false
  ck "board.json wlan.defaults.enc"     "$(jq -r .wlan.defaults.ssids.all.encryption /etc/board.json)" none
  ck "board.json wlan.defaults.country" "$(jq -r .wlan.defaults.country /etc/board.json)" US
else
  # stock board.json has no hostname (config_generate falls back to "OpenWrt")
  ck "board.json untouched by 90-travelcat-identity" \
     "$(jq -c '{sys:.system.hostname,lan:.network.lan.ipaddr,wlan:(.wlan.defaults//null)}' /etc/board.json)" \
     '{"sys":null,"lan":null,"wlan":null}'
fi
ck "no credentials baked (no root password is in the image)" "$(jq 'has("credentials")' /etc/board.json)" false
ck "the root posture ships in the image: 63-travelcat-root + the owner key list" "$([ -e /etc/uci-defaults/63-travelcat-root ] && [ -s /etc/travelcat/owner-ssh.pubkey ] && echo present || echo missing)" present
ck "system hostname" "$(uci -q get system.@system[0].hostname)" "$EXP_HOST"
ck "lan proto"       "$(uci -q get network.lan.proto)" static
ck "lan ipaddr CIDR" "$(uci -q get network.lan.ipaddr)" "$EXP_LAN"

echo "[2/5] wifi config: real wifi-detect.uc + real mac80211.uc, canned radio inventory"
ucode /usr/share/hostap/wifi-detect.uc
ck "wlan.defaults survive wifi-detect cleanup" "$(jq '(.wlan.defaults.ssids.all.ssid // null) != null' /etc/board.json)" \
   "$([ "$MODE" = identity ] && echo true || echo false)"
[ -f /etc/config/wireless ] || touch /etc/config/wireless
jq '.wlan += input' /etc/board.json /inputs-radios.json > /etc/board.json.new && mv /etc/board.json.new /etc/board.json
ucode /lib/wifi/mac80211.uc | uci -q batch
ck "two radios generated" "$(uci show wireless | grep -c '=wifi-device')" 2
for r in radio0 radio1; do
  ck "$r AP ssid"       "$(uci -q get wireless.default_$r.ssid)" "$EXP_SSID"
  ck "$r AP encryption" "$(uci -q get wireless.default_$r.encryption)" "$EXP_ENC"
  ck "$r AP no key option" "$(uci -q show wireless | grep -c "wireless\.default_${r}\.key=")" 0
  ck "$r AP state"      "$([ "$(uci -q get wireless.default_$r.disabled)" = 1 ] && echo disabled || echo enabled)" "$EXP_STATE"
  ck "$r country"       "$(uci -q get wireless.$r.country)" "$([ "$MODE" = identity ] && echo US || echo '')"
done

echo "[3/5] ieee80211 hotplug chain via the image's hotplug-call (stock scripts, then ours)"
for phy in phy0 phy1; do
  ACTION=add DEVPATH=/devices/virtual/ieee80211/$phy HOTPLUG_TYPE=ieee80211 /sbin/hotplug-call ieee80211 2>/dev/null
done
ck "ieee80211w=0 on both APs" "$(uci -q get wireless.default_radio0.ieee80211w)/$(uci -q get wireless.default_radio1.ieee80211w)" \
   "$([ "$MODE" = identity ] && echo 0/0 || echo /)"
ck "AP identity intact after hotplug" "$(uci -q get wireless.default_radio1.ssid)" "$EXP_SSID"

echo "[4/5] uci_apply_defaults, lifted verbatim from the image's /etc/init.d/boot"
eval "$(sed -n '/^uci_apply_defaults() {/,/^}/p' /etc/init.d/boot)"
uci_apply_defaults >/dev/null 2>/tmp/uad.err; cd /
if [ "$MODE" = identity ]; then
  ck "travel.cat A record"   "$(uci -q get dhcp.@dnsmasq[0].address)" /travel.cat/192.168.77.1
  ck "DHCPv4 server on lan"  "$(uci -q get dhcp.lan.dhcpv4)" server
  ck "uhttpd http only"      "$(uci -q get uhttpd.main.listen_http)|$(uci -q get uhttpd.main.listen_https)" "0.0.0.0:80|"
  ck "dropbear bound to lan" "$(uci -q get dropbear.@dropbear[0].Interface)" lan
else
  ck "generic: no travel.cat"   "$(uci -q get dhcp.@dnsmasq[0].address)" ""
  ck "generic: dropbear unbound" "$(uci -q get dropbear.@dropbear[0].Interface)" ""
fi
ck "60-travelcat-identity consumed" "$([ -e /etc/uci-defaults/60-travelcat-identity ] && echo present || echo removed)" removed
ck "70-travelcat-migrate consumed" "$([ -e /etc/uci-defaults/70-travelcat-migrate ] && echo present || echo removed)" removed
ck "travelcat schema stamp" "$(uci -q get travelcat.config.schema)" 2
ck "61-travelcat-net consumed" "$([ -e /etc/uci-defaults/61-travelcat-net ] && echo present || echo removed)" removed
ck "63-travelcat-root consumed" "$([ -e /etc/uci-defaults/63-travelcat-root ] && echo present || echo removed)" removed
ck "no root password: the blank field is now a lock token" "$(awk -F: '$1 == "root" { print ($2 == "" ? "blank" : $2); exit }' /etc/shadow)" '*travelcat-key-only'
ck "/etc/shadow is still 0600 after the lock" "$(ls -l /etc/shadow | cut -c1-10)" "-rw-------"   # the image's BusyBox has no stat applet
ck "dropbear offers no password auth" "$(uci -q get dropbear.@dropbear[0].PasswordAuth)/$(uci -q get dropbear.@dropbear[0].RootPasswordAuth)" off/off
ck "root ssh is the image's owner key list, exactly (0600, nothing added)" "$(cmp -s /etc/travelcat/owner-ssh.pubkey /etc/dropbear/authorized_keys && echo same || echo differs)/$(ls -l /etc/dropbear/authorized_keys | cut -c1-10)/$(grep -c '^ssh-' /etc/dropbear/authorized_keys)" "same/-rw-------/$(grep -c '^ssh-' /etc/travelcat/owner-ssh.pubkey)"
ck "an RSA key is among them (the image's dropbear verifies RSA only: an ed25519-only list is a cat with no way in)" "$([ "$(grep -c '^ssh-rsa ' /etc/dropbear/authorized_keys)" -ge 1 ] && echo yes || echo no)" yes
ck "firewall software flow offload on, hw off" "$(uci -q get firewall.@defaults[0].flow_offloading)/$(uci -q get firewall.@defaults[0].flow_offloading_hw)" "1/0"
ck "hardened forwardings (kill-switch toggles)" "$(uci -q get firewall.lan_wan.enabled)/$(uci -q get firewall.lan_vpn.enabled)" "1/0"
ck "vpn zone present" "$(uci -q get firewall.zone_vpn.name)/$(uci -q get firewall.zone_vpn.masq)" "vpn/1"
ck "DNS lock redirects + DoT block" "$(uci -q get firewall.dns_lock_udp.src_dport)/$(uci -q get firewall.block_dot.dest_port)/$(uci -q get firewall.block_dot.target)" "53/853/REJECT"
ck "wan inbound ping rule removed" "$(uci -q show firewall | grep -c 'Allow-Ping')" 0
ck "dnsmasq cache 4096" "$(uci -q get dhcp.@dnsmasq[0].cachesize)" 4096
ck "wifi legacy 802.11b rates off" "$(uci -q get wireless.radio0.legacy_rates)/$(uci -q get wireless.radio1.legacy_rates)" "0/0"
ck "AP DTIM period 3" "$(uci -q get wireless.default_radio0.dtim_period)/$(uci -q get wireless.default_radio1.dtim_period)" "3/3"
ck "/luci/ target exists" "$([ -e /www/luci ] && echo yes || echo no)" yes
ck "extroot tools baked (block, e2fsprogs, sfdisk)" "$([ -x /sbin/block ] && echo 1 || echo 0)$([ -x /usr/sbin/mke2fs ] && echo 1 || echo 0)$([ -x /usr/sbin/e2fsck ] && echo 1 || echo 0)$([ -x /usr/sbin/sfdisk ] && echo 1 || echo 0)" 1111
ck "extroot kmods baked (usb-storage, uas, ext4, tun)" "$(ls /lib/modules/*/usb-storage.ko /lib/modules/*/uas.ko /lib/modules/*/ext4.ko /lib/modules/*/tun.ko 2>/dev/null | wc -l | tr -d ' ')" 4
ck "preinit module lists cover usb-storage + ext4" "$([ -e /etc/modules-boot.d/usb-storage ] && [ -e /etc/modules-boot.d/30-fs-ext4 ] && echo yes || echo no)" yes
ck "fstab baked option (a): anon_mount 0, delay_root 5, label fallback" "$(uci -q get fstab.global.anon_mount)/$(uci -q get fstab.global.delay_root)/$(uci -q get fstab.extroot.label)/$(uci -q get fstab.extroot.target)/$(uci -q get fstab.extroot.enabled)" "0/5/travelcat-extroot//overlay/1"
ck "fstab baked media label mount: travelcat-media -> /srv/media noatime enabled" "$(uci -q get fstab.media.label)/$(uci -q get fstab.media.target)/$(uci -q get fstab.media.options)/$(uci -q get fstab.media.enabled)" "travelcat-media//srv/media/noatime/1"
ck "library services baked in ROM (ksmbd/lighttpd/minidlna/wsdd2)" "$([ -f /etc/init.d/ksmbd ] && [ -f /etc/init.d/lighttpd ] && [ -f /etc/init.d/minidlna ] && [ -f /etc/init.d/wsdd2 ] && [ -f /etc/init.d/tc-media ] && echo yes || echo no)" yes
ck "library service boot links removed (started only by tc-media)" "$(ls /etc/rc.d/S??ksmbd /etc/rc.d/S??lighttpd /etc/rc.d/S??minidlna /etc/rc.d/S??wsdd2 2>/dev/null | wc -l | tr -d ' ')" 0
ck "library defaults: no stick => no library action / no writes" "$(uci -q get travelcat.config.library_enabled)/$( [ -e /srv/media/.travelcat ] && echo dirty || echo clean)" "/clean"
ck "baked /etc/config/fstab entry does not mark storage configured on a stickless boot" "$(uci -q get travelcat.config.storage_enabled)" ""
ck "sysupgrade keep list: cat state + per-unit identity, never image metadata" "$(grep -v '^#' /lib/upgrade/keep.d/travelcat 2>/dev/null | tr '\n' ' ')" "/etc/config/travelcat /etc/travelcat/ota-state.json /etc/travelcat/storage-state.json /etc/travelcat/library.auth /etc/travelcat/extras-state.json /etc/travelcat/unit.conf /etc/travelcat/unit.json "
ck "sysupgrade keep list: never an image file (the whole directory, the stamp, the key, the blocklist)" "$(grep -v '^#' /lib/upgrade/keep.d/travelcat 2>/dev/null | grep -E '^/etc/travelcat/?$|^/etc/travelcat/(version\.json|ota\.pubkey|blocklist-fallback)' | tr '\n' ' ')" ""
ck "sysupgrade keep list: the updater's memory rides over" "$(grep -c -x /etc/travelcat/ota-state.json /lib/upgrade/keep.d/travelcat 2>/dev/null)" 1
ck "sysupgrade keep list: storage flags state rides over" "$(grep -c -x /etc/travelcat/storage-state.json /lib/upgrade/keep.d/travelcat 2>/dev/null)" 1
ck "sysupgrade keep list: the per-unit identity rides over" "$(grep -c -x -E '/etc/travelcat/unit\.(conf|json)' /lib/upgrade/keep.d/travelcat 2>/dev/null)" 2

echo "[5/5] tc-api as CGI"
state() { REQUEST_METHOD=GET QUERY_STRING=op=state /www/cgi-bin/tc-api 2>/dev/null | tail -n 1; }
s=$(state)
ck "state is JSON"          "$(echo "$s" | jq -r 'type' 2>/dev/null)" object
ck "walkthrough_done=false" "$(echo "$s" | jq -r .walkthrough_done)" false
if [ "$MODE" = identity ]; then
  ck "state cat name"  "$(echo "$s" | jq -r .cat)" "$TC_CAT_NAME"
  ck "state hostname"  "$(echo "$s" | jq -r .hostname)" "$TC_HOSTNAME"
fi
ck "state dns/tier defaults" "$(echo "$s" | jq -r '"\(.dns_profile)/\(.tier)"')" adguard/simple
ck "state storage defaults (no stick, not configured)" "$(echo "$s" | jq -r '"\(.storage.present)/\(.storage.extroot.state)/\(.storage.extroot.configured)/\(.storage.extras.tailscale.state)"')" "false/none/false/not_installed"
ck "first boot runs no storage action" "$([ -e /var/run/travelcat/storage.status ] && echo yes || echo no)" no
r=$(REQUEST_METHOD=POST QUERY_STRING=op=walkthrough.done /www/cgi-bin/tc-api 2>/dev/null | tail -n 1)
ck "POST walkthrough.done queued" "$r" '{"ok":true,"queued":true}'
/usr/bin/tc-state drain   # the CGI runs unprivileged: only the engine commits uci
ck "walkthrough_done in uci"  "$(uci -q get travelcat.config.walkthrough_done)" 1
ck "spool empty again"        "$(ls /var/run/travelcat/cmd 2>/dev/null | wc -l)" 0
ck "no tmpfs walkthrough flag" "$([ -e /var/run/travelcat/walkthrough.done ] && echo yes || echo no)" no

echo "evidence (uci, keys stripped):"
for p in wireless system network dhcp uhttpd dropbear travelcat firewall; do uci show "$p" 2>/dev/null; done \
  | grep -v -e '\.key=' -e 'dhcpv6\|ra_\|\.ra=' -e '=dhcp$\|dhcp\.[a-z0-9]*=dhcp\|\.interface=\|\.start=\|\.limit=\|\.leasetime=\|\.domain=\|odhcpd\|rpcd\|\.log_' \
  | sed 's/^/    /'
[ "$FAIL" -eq 0 ] || { echo "uci_apply_defaults stderr (tail):"; tail -n 15 /tmp/uad.err | sed 's/^/    /'; }
echo "RESULT $MODE ($EXP): pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
EOF
}

guest_reboot() {  # second boot of an already-booted root: fresh tmpfs, state must persist
  guest_lib
  cat <<'EOF'
newroot
# Durable truth is uci in /etc/config (survives the tmpfs wipe). tc-api now serves
# tc-state's cached state.json, so run the engine's boot pass before reading the API.
ck "walkthrough_done durable in uci" "$(uci -q get travelcat.config.walkthrough_done)" 1
ck "flag lives in /etc/config (flash), not tmpfs" "$(grep -c "walkthrough_done '1'" /etc/config/travelcat)" 1
TC_TICK=1 /usr/bin/tc-state >/dev/null 2>&1 &
p=$!
i=0; while [ ! -s /var/run/travelcat/state.json ] && [ $i -lt 15 ]; do sleep 1; i=$((i+1)); done
kill $p 2>/dev/null; wait $p 2>/dev/null
ck "engine publishes cached state.json on boot" "$([ -s /var/run/travelcat/state.json ] && echo yes || echo no)" yes
s=$(REQUEST_METHOD=GET QUERY_STRING=op=state /www/cgi-bin/tc-api 2>/dev/null | tail -n 1)
ck "walkthrough_done survives reboot (fresh tmpfs)" "$(echo "$s" | jq -r .walkthrough_done)" true
eval "$(sed -n '/^uci_apply_defaults() {/,/^}/p' /etc/init.d/boot)"
uci_apply_defaults 2>/dev/null; cd /
ck "second uci_apply_defaults finds nothing of ours" "$([ -e /etc/uci-defaults/60-travelcat-identity ] || [ -e /etc/uci-defaults/63-travelcat-root ] || [ -e /etc/uci-defaults/70-travelcat-migrate ] && echo present || echo removed)" removed
ck "root stays locked: the token is in /etc/shadow (flash), not tmpfs" "$(awk -F: '$1 == "root" { print ($2 == "" ? "blank" : "locked"); exit }' /etc/shadow)" locked
s=$(REQUEST_METHOD=GET QUERY_STRING=op=state /www/cgi-bin/tc-api 2>/dev/null | tail -n 1)
ck "walkthrough_done still true" "$(echo "$s" | jq -r .walkthrough_done)" true
echo "RESULT reboot: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
EOF
}

do_boot() {  # <label> <image> [identity tar, sandbox path]
  echo "== first boot: $1"
  extract_rootfs "$2" "$WORK/$1/root"
  guest_boot "${3:-}" > "$WORK/guest-boot.sh"
  run_guest "$WORK/$1/root" "$WORK/guest-boot.sh"
}

do_identity_profiles() {  # normal vs --public-identity staged overlays (no image rebuild); boot both over unit-A rootfs
  local srcJson=identities/unit-A.json srcConf=identities/unit-A.conf
  local before real_ssid accent_src pub ovr pubjson bad=0 prof ovl out
  echo "== identity build profiles (build-image.sh --stage-only; no image rebuild)"
  if [ ! -s "$srcJson" ] || [ ! -s "$srcConf" ]; then
    echo "  FAIL identities/unit-A.{json,conf} missing"; return 1
  fi
  before=$(sha256sum "$srcJson" "$srcConf")
  real_ssid=$(jq -r '.ssid // empty' "$srcJson")
  accent_src=$(jq -r '.accent // empty' "$srcJson")
  rm -rf "$WORK/identity" "$WORK/overlay-normal" "$WORK/overlay-public"
  mkdir -p "$WORK"
  tools/build-image.sh --stage-only A >/dev/null
  cp -a build/overlay-A "$WORK/overlay-normal"
  tools/build-image.sh --public-identity --stage-only A >/dev/null
  cp -a build/overlay-A "$WORK/overlay-public"

  if cmp -s "$WORK/overlay-normal/etc/travelcat/unit.conf" "$srcConf"; then
    echo "  PASS normal stage bakes local identity"
  else echo "  FAIL normal stage unit.conf differs from identities/unit-A.conf"; bad=$((bad+1)); fi
  if [ ! -e "$WORK/overlay-normal/etc/travelcat/identity-override.conf" ]; then
    echo "  PASS normal stage has no public override"
  else echo "  FAIL normal stage unexpectedly has identity-override.conf"; bad=$((bad+1)); fi
  if diff -q <(jq -S 'del(.root_password)' "$srcJson") <(jq -S . "$WORK/overlay-normal/etc/travelcat/unit.json") >/dev/null; then
    echo "  PASS normal stage unit.json matches local identity"
  else echo "  FAIL normal stage unit.json differs from local identity"; bad=$((bad+1)); fi

  pub=$( . "$WORK/overlay-public/etc/travelcat/unit.conf"; printf '%s|%s|%s|%s' "${TC_UNIT:-}" "${TC_CAT_NAME:-}" "${TC_SSID:-}" "${TC_HOSTNAME:-}" )
  ovr=$( . "$WORK/overlay-public/etc/travelcat/identity-override.conf"; printf '%s|%s|%s|%s' "${TC_UNIT:-}" "${TC_CAT_NAME:-}" "${TC_SSID:-}" "${TC_HOSTNAME:-}" )
  if [ "$pub" = "A|Travel Cat|Unit A express|unit-a" ] && [ "$ovr" = "A|Travel Cat|Unit A express|unit-a" ]; then
    echo "  PASS public stage bakes generic unit.conf + identity-override.conf (Travel Cat / Unit A express / unit-a)"
  else echo "  FAIL public stage identity mismatch: unit.conf=$pub override=$ovr"; bad=$((bad+1)); fi
  pubjson=$(jq -c '{unit,cat_name,ssid,hostname,accent,root_password:has("root_password")}' "$WORK/overlay-public/etc/travelcat/unit.json")
  if [ "$pubjson" = "{\"unit\":\"A\",\"cat_name\":\"Travel Cat\",\"ssid\":\"Unit A express\",\"hostname\":\"unit-a\",\"accent\":\"$accent_src\",\"root_password\":false}" ]; then
    echo "  PASS public stage unit.json is generic with accent preserved"
  else echo "  FAIL public stage unit.json: $pubjson"; bad=$((bad+1)); fi
  if ! grep -Fq "$real_ssid" "$WORK/overlay-public/etc/travelcat/unit.conf" "$WORK/overlay-public/etc/travelcat/unit.json" "$WORK/overlay-public/etc/travelcat/identity-override.conf" 2>/dev/null; then
    echo "  PASS public stage carries no local SSID"
  else echo "  FAIL public stage still carries the local identity"; bad=$((bad+1)); fi
  if [ "$(sha256sum "$srcJson" "$srcConf")" = "$before" ]; then
    echo "  PASS identities/unit-A.{json,conf} untouched by staging"
  else echo "  FAIL identities/unit-A.* changed"; bad=$((bad+1)); fi

  extract_rootfs "$A" "$WORK/identity/root"
  for prof in normal public; do
    ovl=$WORK/overlay-$prof
    cp -a "$WORK/identity/root" "$WORK/identity/$prof"
    rm -f "$WORK/identity/$prof/etc/travelcat/identity-override.conf"
    cp -a "$ovl/." "$WORK/identity/$prof/"
    guest_boot "" > "$WORK/guest-boot-id-$prof.sh"
    out=$WORK/identity/boot-$prof.log
    if run_guest "$WORK/identity/$prof" "$WORK/guest-boot-id-$prof.sh" > "$out" 2>&1; then :; fi
    if grep -q "RESULT identity (rom): pass=.* fail=0" "$out" && grep -q "PASS state cat name" "$out"; then
      echo "  PASS $prof-identity overlay first boot checks pass"
    else
      echo "  FAIL $prof-identity overlay boot"; grep -E 'FAIL|RESULT' "$out" | head -10 | sed 's/^/      /'; bad=$((bad+1))
    fi
    if [ "$prof" = public ]; then
      if grep -qF "wireless.default_radio0.ssid='Unit A express'" "$out" \
         && grep -qF "system.@system[0].hostname='unit-a'" "$out"; then
        echo "  PASS public-identity boot: SSID Unit A express, hostname unit-a"
      else echo "  FAIL public-identity boot did not show generic SSID/hostname"; bad=$((bad+1)); fi
    else
      if grep -qF "wireless.default_radio0.ssid='$real_ssid'" "$out"; then
        echo "  PASS normal overlay boot uses local identity"
      else echo "  FAIL normal overlay boot did not use local identity"; bad=$((bad+1)); fi
    fi
  done
  return "$bad"
}

do_stock() {  # <generic image> with its identity files removed: the stock behaviour the hooks must leave alone
  local root="$WORK/generic-stock/root"
  echo "== first boot: generic image with no identity files (stock behaviour)"
  extract_rootfs "$1" "$root"
  rm -f "$root/etc/travelcat/unit.conf" "$root/etc/travelcat/unit.json" "$root/etc/travelcat/identity-override.conf"
  guest_boot "" > "$WORK/guest-boot.sh"
  run_guest "$root" "$WORK/guest-boot.sh"
}

do_validate() {  # <image>... — inside the OFFICIAL 25.12.6 rootfs: its validator is what hop 3 runs
  local root="$WORK/official/root" binds=() names="" img
  echo "== sysupgrade validator (official 25.12.6 rootfs, board cudy,tr1200-v1)"
  extract_rootfs "$REF" "$root"
  for img in "$@"; do binds+=(--ro-bind "$PWD/$img" "/images/$(basename "$img")"); names="$names /images/$(basename "$img")"; done
  {
    guest_lib; echo "newroot"; echo "for img in$names; do"
    cat <<'EOF'
  /usr/libexec/validate_firmware_image "$img" > /tmp/valid.json 2>/tmp/err
  ck "$(basename "$img"): valid/forceable" \
     "$(jsonfilter -i /tmp/valid.json -e '@.valid')/$(jsonfilter -i /tmp/valid.json -e '@.forceable')" true/true
  echo "        $(tr '\n' ';' </tmp/err | cut -c1-200)"
done
echo "RESULT validate: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
EOF
  } > "$WORK/guest-validate.sh"
  sandbox "$root" "$WORK/guest-validate.sh" --unshare-all --dir /images "${binds[@]}"
}

do_http() {  # <image> — boot it, then serve with the image's own uhttpd; curl from the host
  local root="$WORK/http/root" port pid code bad=0 i
  echo "== http: the booted image served by its own uhttpd, fetched as travel.cat"
  extract_rootfs "$1" "$root"
  guest_boot "" > "$WORK/guest-boot.sh"
  run_guest "$root" "$WORK/guest-boot.sh" | tail -n 1
  while :; do port=$(( 20000 + RANDOM % 40000 )); (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null || break; done
  echo "exec /usr/sbin/uhttpd -f -h /www -r travel.cat -x /cgi-bin -p 127.0.0.1:$port" > "$WORK/guest-http.sh"
  sandbox "$root" "$WORK/guest-http.sh" --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try \
    > "$WORK/http.log" 2>&1 &
  pid=$!
  trap 'kill $pid 2>/dev/null || true' EXIT
  local res=(--resolve "travel.cat:$port:127.0.0.1" -s)
  for ((i = 0; i < 150; i++)); do curl "${res[@]}" -o /dev/null "http://travel.cat:$port/" && break; sleep 0.2; done
  get() { curl "${res[@]}" -o "$WORK/body" -w '%{http_code}' "http://travel.cat:$port$1"; }
  ok() { if [ "$2" = "$3" ]; then echo "  PASS $1 -> $2"; else echo "  FAIL $1 -> $2 (want $3)"; bad=$((bad+1)); fi; }
  code=$(get /);                              ok "/ (redirect)" "$code" 200;  echo "      points at /travelcat/: $(grep -c '/travelcat/' "$WORK/body")"
  code=$(get /travelcat/);                    ok "/travelcat/ (PWA index)" "$code" 200; echo "      $(stat -c %s "$WORK/body") bytes, apple-mobile-web-app-title present: $(grep -c apple-mobile-web-app-title "$WORK/body")"
  bid=$(jq -r .build_id "$root/etc/travelcat/version.json" 2>/dev/null || true)
  ok "/travelcat/ shell assets are build-stamped (cache-bust)" "$(grep -o 'app\.css?v=[0-9]*' "$WORK/body" | head -1)/$(grep -o 'app\.js?v=[0-9]*' "$WORK/body" | head -1)" "app.css?v=$bid/app.js?v=$bid"
  code=$(get /travelcat/js/app.js);           ok "/travelcat/js/app.js" "$code" 200
  code=$(get /travelcat/icons/icon-192.png);  ok "/travelcat/icons/icon-192.png" "$code" 200
  code=$(get '/cgi-bin/tc-api?op=state');     ok "/cgi-bin/tc-api?op=state" "$code" 200; echo "      $(jq -c '{walkthrough_done,cat}' "$WORK/body" 2>/dev/null || echo 'not JSON')"
  code=$(get /luci/);                         ok "/luci/ reaches LuCI (not 404)" "$([ "$code" = 404 ] && echo 404 || echo served)" served; echo "      status $code"
  kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true; trap - EXIT
  echo "RESULT http: $( [ "$bad" -eq 0 ] && echo all-served || echo "$bad failed")"
  [ "$bad" -eq 0 ]
}

do_ownerlogin() {  # <image>... — does the image let the owner in? Its own dropbear runs in the sandbox the way it
                   # runs on the cat (key-only: -s -g) and its own dbclient logs in with a throwaway key of every
                   # TYPE the image's owner list bakes. The laptop's private halves are OpenSSH format, which
                   # dbclient cannot read: those are proved on the cat (e2e/run-e2e.sh owner-login). A type the
                   # image cannot verify is said, not failed — the list may carry one for a build that can — but
                   # none verified is what locked the owner out on 2026-12-19, and fails. The RSA host key is made
                   # by the image's own dropbearkey (seconds under qemu) and kept for the next run;
                   # it doubles as the throwaway RSA identity, so there is no second keygen. Host loopback, like `http`.
  local img name root port out bad=0 list n hk
  hk=$WORK/ownerlogin/dropbear_rsa_host_key; mkdir -p "$WORK/ownerlogin"
  for img in "$@"; do
    name=$(basename "$img" .bin); root="$WORK/ownerlogin/$name"
    echo "== ownerlogin: $name — the owner key list it bakes, against its own dropbear"
    extract_rootfs "$img" "$root"
    list=$root/etc/travelcat/owner-ssh.pubkey
    n=$(grep -c -v -E '^[[:space:]]*(#|$)' "$list" 2>/dev/null || true); n=${n:-0}
    if [[ -s $list && $n -gt 0 ]] && out=$(ssh-keygen -lf "$list" 2>&1) && [[ $(wc -l <<<"$out") -eq $n ]]; then
      echo "  PASS every line of the owner list is a public key:"; sed 's/^/        /' <<<"$out"
    else echo "  FAIL owner-ssh.pubkey is not a list of public keys ($(tail -n 1 <<<"${out:-no list}")"; bad=$((bad + 1)); continue; fi
    while :; do port=$(( 20000 + RANDOM % 40000 )); (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null || break; done
    mkdir -p "$root/etc/dropbear"
    [[ -s $hk ]] && cp "$hk" "$root/etc/dropbear/dropbear_rsa_host_key"
    { guest_lib; echo "PORT=$port"; cat <<'EOF'
umask 077; mkdir -p /var/run /tmp; HOME=/tmp
if [ ! -s /etc/dropbear/dropbear_rsa_host_key ]; then
  echo "  (the image's own dropbearkey generates its RSA host key)"
  /usr/bin/dropbearkey -t rsa -f /etc/dropbear/dropbear_rsa_host_key >/dev/null 2>&1 \
    || { echo "  FAIL dropbearkey could not generate the host key"; echo "RESULT ownerlogin: pass=0 fail=1"; exit 1; }
fi
/usr/sbin/dropbear -p 127.0.0.1:$PORT -s -g -E -P /tmp/dropbear.pid 2>/tmp/dropbear.log &
i=0; while [ "$(netstat -ltn 2>/dev/null | grep -c ":$PORT ")" -lt 1 ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done   # this BusyBox sleep takes whole seconds
ck "the image's dropbear listens, key-only (-s -g)" "$(netstat -ltn 2>/dev/null | grep -c ":$PORT ")" 1
login() {  # login <identity file> → "ok" when the session ran `echo ok`; else dbclient's last word
  out=$(/usr/bin/dbclient -y -p "$PORT" -i "$1" root@127.0.0.1 'echo ok' 2>&1)
  if echo "$out" | grep -qx ok; then echo ok; else echo "$out" | tail -n 1 | cut -c1-90; fi
}
good=0; inert=0
for t in $(cut -d' ' -f1 /etc/travelcat/owner-ssh.pubkey | grep -v '^#' | sort -u); do
  case $t in
    ssh-rsa)             k=/etc/dropbear/dropbear_rsa_host_key; gen="" ;;   # the host key is an RSA key too
    ssh-ed25519)         k=/tmp/k-ed25519; gen="-t ed25519" ;;
    ecdsa-sha2-nistp256) k=/tmp/k-ecdsa; gen="-t ecdsa -s 256" ;;
    *)                   k=""; gen="" ;;
  esac
  if [ -n "$gen" ] && ! /usr/bin/dropbearkey $gen -f "$k" >/tmp/keygen.out 2>&1; then
    echo "NOTE $t: this image's dropbear cannot verify it ($(head -n 1 /tmp/keygen.out | cut -c1-60)): the line is inert here, kept for a build that can"
    inert=$((inert + 1)); continue
  fi
  if [ -z "$k" ]; then echo "NOTE $t: no throwaway key of this type can be made here — not tested"; inert=$((inert + 1)); continue; fi
  /usr/bin/dropbearkey -y -f "$k" 2>/dev/null | grep "^$t " > /etc/dropbear/authorized_keys
  r=$(login "$k")
  ck "$t: a key of this type, authorized, logs in (the image's dbclient → the image's dropbear)" "$r" ok
  [ "$r" = ok ] && good=$((good + 1))
done
cat /etc/travelcat/owner-ssh.pubkey > /etc/dropbear/authorized_keys; chmod 0600 /etc/dropbear/authorized_keys   # the cat as it boots
r=$(login /etc/dropbear/dropbear_rsa_host_key)   # a key the image does not authorize: refused by auth, not by a dead port
case $r in *"No auth methods"*) r=yes ;; *) r="no ($r)" ;; esac
ck "a key that is not in the image's owner list is refused" "$r" yes
ck "at least one owner key type the image bakes is verified by its own dropbear" "$([ "$good" -ge 1 ] && echo yes || echo "no: $inert type(s) inert")" yes
echo "evidence (the dropbear that answered):"; grep -E 'Pubkey auth succeeded|Exit before auth' /tmp/dropbear.log | cut -c1-110 | sed 's/^/    /'
echo "RESULT ownerlogin: pass=$PASS fail=$FAIL"
EOF
    } > "$WORK/guest-ownerlogin.sh"
    out=$(sandbox "$root" "$WORK/guest-ownerlogin.sh" --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try 2>&1)
    [[ -s $root/etc/dropbear/dropbear_rsa_host_key ]] && cp "$root/etc/dropbear/dropbear_rsa_host_key" "$hk"
    sed 's/^/  /' <<<"$out"
    grep -q 'RESULT ownerlogin: pass=[0-9]* fail=0' <<<"$out" || bad=$((bad + 1))
  done
  return "$bad"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
A=images/travelcat-$OWRT-unit-A-sysupgrade.bin
B=images/travelcat-$OWRT-unit-B-sysupgrade.bin
G=images/travelcat-$OWRT-unit-generic-sysupgrade.bin
sim_prologue "$@"
BAD=0
case "${1:-all}" in
  boot)    [ $# -ge 2 ] || { echo "usage: $0 boot <image> [identity.tar.gz]" >&2; exit 2; }
           mkdir -p "$WORK"; prepare_inputs; do_boot "$(basename "$2" .bin)" "$2" "${3:-}" ;;
  validate) [ $# -ge 2 ] || { echo "usage: $0 validate <image>..." >&2; exit 2; }
           mkdir -p "$WORK"; do_validate "${@:2}" ;;
  http)    mkdir -p "$WORK"; prepare_inputs; do_http "${2:-$A}" ;;
  ownerlogin) mkdir -p "$WORK"; if [ $# -ge 2 ]; then do_ownerlogin "${@:2}"; else do_ownerlogin "$A" "$B" "$G"; fi ;;
  public-identity) mkdir -p "$WORK"; prepare_inputs; do_identity_profiles ;;
  all)
    mkdir -p "$WORK"; prepare_inputs
    do_boot unit-A "$A" || BAD=$((BAD+1))
    do_boot unit-B "$B" || BAD=$((BAD+1))
    do_boot generic "$G" || BAD=$((BAD+1))
    do_boot generic-plus-identity-A "$G" /images/travelcat-identity-A.tar.gz || BAD=$((BAD+1))
    do_stock "$G" || BAD=$((BAD+1))
    do_identity_profiles || BAD=$((BAD+1))
    echo "== reboot: unit-A"
    guest_reboot > "$WORK/guest-reboot.sh"
    run_guest "$WORK/unit-A/root" "$WORK/guest-reboot.sh" || BAD=$((BAD+1))
    do_validate "$A" "$B" "$G" "$REF" || BAD=$((BAD+1))
    do_http "$A" || BAD=$((BAD+1))
    do_ownerlogin "$A" "$B" "$G" || BAD=$((BAD+1))
    echo "== simulation: $([ "$BAD" -eq 0 ] && echo GREEN || echo "$BAD step(s) FAILED")"
    [ "$BAD" -eq 0 ]
    ;;
  *) echo "usage: $0 [boot <image> [identity.tar.gz] | validate <image>... | http <image> | ownerlogin [image...] | public-identity | all]" >&2; exit 2 ;;
esac
fi
