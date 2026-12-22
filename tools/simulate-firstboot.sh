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
# uhttpd is started the way the image starts it (the `http` stage; uhttpd_record below): the image's own
# /etc/init.d/uhttpd builds the command from the root's own /etc/config/uhttpd and hands it to procd, and
# the stage runs exactly that. ONE rewrite, printed and asserted on every serve: the operands of -p and -s,
# the cat's :80 and :443, become picked loopback ports (no unprivileged host can bind them). Nothing else
# differs, and no command line for uhttpd is built by hand anywhere. A hand-built line (-x /cgi-bin) stood
# in for the init script while release 202612212208's config made the init script build one that executed
# no CGI at all on the router.
#
# Usage:
#   tools/simulate-firstboot.sh boot <image.bin> [identity.tar.gz]   first boot of that image
#   tools/simulate-firstboot.sh validate <image.bin>...              official 25.12.6 sysupgrade validator
#   tools/simulate-firstboot.sh http <image.bin>                     boot, then its own uhttpd, started by its own init script
#   tools/simulate-firstboot.sh ownerlogin [image.bin...]            its own dropbear, logged into per owner key type
#   tools/simulate-firstboot.sh selftest                            the rules for the sims' own server ports, no simulator
#   tools/simulate-firstboot.sh public-identity                      stage-only normal vs public-identity overlays + boot both
#   tools/simulate-firstboot.sh identity-tool                        gen-identity.sh's own rules for a support contact
#   tools/simulate-firstboot.sh all                                  everything, on images/ as built
#   (generic = the channel image: public identity in ROM; plus its identity-tar and no-identity cases)
#
# The trusted https origin (DESIGN §install), per image: a real-identity ROM carries the pair and
# serves https from its first boot; a public-identity (channel) image carries the cert and no key,
# serves http only, and serves https once the owner's push (tools/tls-push.sh, run here against the
# sandbox) puts a pair on it. Images built from a throwaway pair (TLS_DIR elsewhere, TLS_ISSUER_RE
# set) are trusted through TRAVELCAT_SIM_CA=<ca.pem>; otherwise curl's system store decides, which
# on a real build IS public trust. The staging steps need what tools/build-image.sh needs: the pair.
# Needs: bwrap qemu-mipsel-static unsquashfs curl jq unshare ss; openssl for the throwaway pairs.
#
# tools/simulate-tcstate.sh sources this file for the same namespace, sandbox and first-boot
# code: nothing here runs unless this file is the script being run (see the bottom).
#
# Guest processes are spawned through binfmt_misc, registered inside a private user
# + mount namespace (kernel >= 6.7), so every MIPS ELF the scripts exec runs under
# qemu with no root and nothing visible outside this shell.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tools/tls-lib.sh                    # the trusted origin's helpers: the name, and which staged files are keys

PROFILE=cudy_tr1200-v1
OWRT=$(sed -n 's/^OPENWRT=//p' tools/build-image.sh)   # the pin decides which images exist
WORK=$PWD/build/sim
REF=images/upstream/openwrt-$OWRT-ramips-mt76x8-$PROFILE-squashfs-sysupgrade.bin
QEMU=$(command -v qemu-mipsel-static) || { echo "need qemu-mipsel-static (qemu-user-static)" >&2; exit 1; }

sim_prologue() {  # the namespace and the qemu registration everything below needs
  local t
  for t in bwrap unsquashfs curl jq unshare ss; do command -v "$t" >/dev/null || { echo "need $t (iproute2: what the sims' own servers listen on)" >&2; exit 1; }; done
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

overlay_links() {  # <root>: the boot link the ImageBuilder makes for every overlay init script (its START= line). An
  local f n s   # image built before the script was there lacks it, and the staged overlay carries the script only:
  for f in files/etc/init.d/*; do   # without this the boot never ran it (staged over an image, the ImageBuilder did not)
    [ -f "$f" ] || continue
    n=${f##*/}
    s=$(sed -n 's/^START=\([0-9][0-9]*\).*/\1/p' "$f" 2>/dev/null | head -n 1)
    [ -n "$s" ] || continue
    ln -sf "../init.d/$n" "$1/etc/rc.d/$(printf 'S%02d%s' "$s" "$n")"
  done
}
lift_fns() {  # lift_fns <tc-state> <name…>: each named function, from its own "name() {" line to its own close — a
  local src=$1 tmp bad=""; shift   # one-liner closes on its own line; then bash -n per function: a broken lift is the
  tmp=$(mktemp) || return 1        # harness's fault, named here, before any guest runs (a sed range ran on and lifted
  awk -v names="$*" '              # the next function came whole, and the eval died on unexpected else before
    BEGIN { n = split(names, a, " "); for (i = 1; i <= n; i++) want[a[i]] = 1 }
    !infn && $1 ~ /^[A-Za-z_][A-Za-z0-9_]*\(\)$/ {
      nm = substr($1, 1, length($1) - 2)
      if (!(nm in want)) next
      depth = gsub(/\{/, "{") - gsub(/\}/, "}"); printed[nm] = 1; out = outfile "." nm
      print > out
      if (depth > 0) infn = 1   # else: a one-liner — opened and closed on this line, nothing more to swallow
      next
    }
    infn {
      depth += gsub(/\{/, "{") - gsub(/\}/, "}"); print > out
      if (depth <= 0) infn = 0
    }
    END { for (nm in want) if (!(nm in printed)) { printf "lift_fns: %s is not in %s\n", nm, outfile > "/dev/stderr"; exit 1 } }
  ' outfile="$tmp" "$src" || { rm -f "$tmp".*; return 1; }
  for n in "$@"; do
    [ -s "$tmp.$n" ] || { echo "lift_fns: '$n' not found in $src" >&2; rm -f "$tmp".*; return 1; }
    bash -n "$tmp.$n" 2> "$tmp.err" || { echo "lift_fns: '$n' does not parse as lifted from $src — the harness lifted it wrong:" >&2; head -n 3 "$tmp.err" >&2; rm -f "$tmp".* "$tmp.err"; return 1; }
    # a lift that ran past the function's own close swallowed the next one: a multiline body ends at its close
    if [ "$(wc -l < "$tmp.$n")" -gt 1 ] && ! case "$(tail -n 1 "$tmp.$n")" in "}"|"} "*) true ;; *) false ;; esac; then
      echo "lift_fns: '$n' does not end at its own close — the lift ran past it (a dropped brace upstream?):" >&2
      tail -n 2 "$tmp.$n" >&2 | cut -c1-160
      rm -f "$tmp".* "$tmp.err"; return 1
    fi
  done
  for n in "$@"; do cat "$tmp.$n"; done
  rm -f "$tmp".* "$tmp.err"
}
extract_rootfs() {  # <image> <dest>
  rm -rf "$2"; mkdir -p "$2"
  # creating device nodes is the only thing that fails for a non-root unsquashfs
  unsquashfs -q -no-xattrs -d "$2" -o "$(sqfs_offset "$1")" "$1" >/dev/null 2>&1 || true
  [ -x "$2/bin/busybox" ] || { echo "extract failed: $1" >&2; exit 1; }
  # TRAVELCAT_SIM_PACKAGES=<dir> unpacks the feed packages in it (*.apk) into the root as the next build would
  # carry them: for proving, on an image that predates a package, what that package will do. apk v3 unpacks them
  # (TRAVELCAT_SIM_APK, default the ImageBuilder's staging_dir/host/bin/apk); dependencies are not checked —
  # they are the image's.
  if [ -n "${TRAVELCAT_SIM_PACKAGES:-}" ]; then
    local apk=${TRAVELCAT_SIM_APK:-$PWD/imagebuilder/ib/staging_dir/host/bin/apk} pkgs
    pkgs=("$TRAVELCAT_SIM_PACKAGES"/*.apk)
    [ -x "$apk" ] && [ -e "${pkgs[0]}" ] || { echo "TRAVELCAT_SIM_PACKAGES needs *.apk files in it and apk v3 at TRAVELCAT_SIM_APK ($apk)" >&2; exit 1; }
    "$apk" extract --allow-untrusted --destination "$2" "${pkgs[@]}" >/dev/null
  fi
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

guest_boot() {  # first boot; $1 = identity tar to unpack first (stage2 of `sysupgrade -f`), or empty.
                # $2 = key | keyless, or empty for what the image's identity class promises: a public-identity
                # image (identity-override.conf in ROM) carries no TLS key, a real-identity one carries the pair.
                # $3 = 1 when the root under test carries THIS tree's files/ (the staged overlay, or an image built
                # from it): the clock and schema checks are enforced. 0 = an image as built before them — said, not
                # failed; tcstate's and ota's staging, which overlay this tree, are where those checks are made.
                # $4 = 1 when the image's OWN tc-media loads mod_mbedtls (the Library's TLS listener), so the image
                # must carry that module: an image is judged whole. 0 = not this image's to prove.
  guest_lib
  echo "IDENTITY='$1'"
  echo "TLS_WANT='${2:-}'"
  echo "ENFORCE_CLOCK='${3:-0}'"
  echo "ROM_TLS='${4:-0}'"
  cat <<'EOF'
newroot
[ -s /etc/travelcat/unit.conf ] && ROM_ID=yes || ROM_ID=no
[ -n "$IDENTITY" ] && tar -C / -xzf "$IDENTITY"
if [ -s /etc/travelcat/unit.conf ]; then MODE=identity; . /etc/travelcat/unit.conf; else MODE=generic; fi
PUBLIC=no; [ -s /etc/travelcat/identity-override.conf ] && PUBLIC=yes
[ -n "$TLS_WANT" ] || { TLS_WANT=key; [ "$PUBLIC" = yes ] && TLS_WANT=keyless; }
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
  ck "pinned LAN names (fallback + trusted https name)" "$(uci -q get dhcp.@dnsmasq[0].address)" "/travel.cat/192.168.77.1 /travelcat.tyler-browning.com/192.168.77.1"
  ck "…answered by the resolver itself in both families: address_as_local writes a local= line beside each record (AAAA a local NODATA, nothing forwarded)" "$(uci -q get dhcp.@dnsmasq[0].address_as_local)" 1
  ck "DHCPv4 server on lan"  "$(uci -q get dhcp.lan.dhcpv4)" server
  ck "uhttpd http on"   "$(uci -q get uhttpd.main.listen_http)" "0.0.0.0:80"
  ck "dropbear bound to lan" "$(uci -q get dropbear.@dropbear[0].Interface)" lan
else
  ck "generic: only the trusted name pinned (no travel.cat)" "$(uci -q get dhcp.@dnsmasq[0].address)" "/travelcat.tyler-browning.com/192.168.77.1"
  ck "generic: dropbear unbound" "$(uci -q get dropbear.@dropbear[0].Interface)" ""
fi
ck "trusted https name pinned in both modes" "$(uci -q get dhcp.@dnsmasq[0].address | grep -c travelcat.tyler-browning.com)" 1
# uhttpd executes CGI under ONE prefix: its init script reads the option and hands procd `uhttpd -x <it>`. A list
# there — release 202612212208 had /cgi-bin and the seven probe paths — is ONE argument "/cgi-bin /generate_204 …":
# no URL begins with it, and tc-api's and LuCI's source is served instead of running. 65-travelcat-portal makes the
# record the one option again on every image, whatever a kept config carried (it runs on the stock image too: no
# identity gate). `uci export` is what tells the shapes apart: `uci get` hands back a one-entry list and an option
# as the same string.
ck "uhttpd's CGI prefix is the one option /cgi-bin — never a list, which is one bogus -x argument that executes nothing" \
   "$(set -- $(uci -q export uhttpd | grep -E '^[[:space:]]*(option|list)[[:space:]]+cgi_prefix[[:space:]]'); echo "$#:[$1][$2][$3]")" "3:[option][cgi_prefix]['/cgi-bin']"
ck "…no cgi_prefix list entry is left" "$(uci -q export uhttpd | grep -c -E '^[[:space:]]*list[[:space:]]+cgi_prefix[[:space:]]')" 0
ck "65-travelcat-portal consumed (it ran on this image, identity or not)" "$([ -e /etc/uci-defaults/65-travelcat-portal ] && echo present || echo removed)" removed
# the first-run signpost (tc-state owns the probe-hostname pins and the answers at runtime): each probe PATH in the
# docroot is a link the image ships to /var/run/travelcat/portal, a tmpfs directory tc-state fills while the pins
# are up — so the path exists exactly as long as the signpost does. A ROM from before it carries none of this:
# named as such here, asserted whenever the links are present (a newer image, or this tree's overlay staged).
if [ -L /www/generate_204 ]; then
  ck "the OS probes' paths lead to the signpost's page: each is a link to /var/run/travelcat/portal" \
     "$(for p in generate_204 gen_204 hotspot-detect.html connecttest.txt ncsi.txt success.txt canonical.html; do [ "$(readlink /www/$p)" = /var/run/travelcat/portal ] && printf 1 || printf 0; done)" "1111111"
  ck "…and none exists now, with no engine up to fill that directory: nothing answers a probe until the signpost does" \
     "$(for p in generate_204 gen_204 hotspot-detect.html connecttest.txt ncsi.txt success.txt canonical.html; do [ -e /www/$p ] && printf 1 || printf 0; done)" "0000000"
  ck "…and the page sends the phone to the app: its refresh, and a link to tap" "$(grep -c 'http://travel.cat/' /usr/lib/travelcat/portal.html)" 2
else
  echo "  NOTE this ROM predates the signpost's answers in the docroot (no /www/generate_204 link): asserted with this tree's files/ staged (tools/simulate-tcstate.sh)"
fi
# The trusted https origin (DESIGN §install): the cert is in every image; the private key only in a
# real-identity ROM. TLS_WANT is what the image's identity class promises, never what is found here.
ck "the cert is in the image" "$(head -c 27 /etc/travelcat/tls/fullchain.pem 2>/dev/null)" "-----BEGIN CERTIFICATE-----"
have=$([ -s /etc/travelcat/tls/privkey.pem ] && echo baked || echo "not baked")
want=$([ "$TLS_WANT" = key ] && echo baked || echo "not baked")
ck "the private key is where the image's identity class puts it ($TLS_WANT)" "$have" "$want"
ck "cert dir is 0700" "$(ls -ld /etc/travelcat/tls | cut -c1-10)" "drwx------"
ck "64-travelcat-tls consumed" "$([ -e /etc/uci-defaults/64-travelcat-tls ] && echo present || echo removed)" removed
if [ "$TLS_WANT" = key ]; then
  ck "baked key is 0600" "$(ls -l /etc/travelcat/tls/privkey.pem | cut -c1-10)" "-rw-------"
  ck "uhttpd serves the pair on 0.0.0.0:443, no http->https redirect" "$(uci -q get uhttpd.main.cert)|$(uci -q get uhttpd.main.key)|$(uci -q get uhttpd.main.listen_https)|$(uci -q get uhttpd.main.redirect_https)" "/etc/travelcat/tls/fullchain.pem|/etc/travelcat/tls/privkey.pem|0.0.0.0:443|0"
  ck "https is on from the first boot (tc-tls status)" "$(/usr/bin/tc-tls status 2>/dev/null | head -n 1)" active
else
  ck "no key: https is off — no listener, nothing of ours for uhttpd to load" "$(uci -q get uhttpd.main.cert)|$(uci -q get uhttpd.main.key)|$(uci -q get uhttpd.main.listen_https)" "||"
  ck "…until the owner pushes the pair (tc-tls status)" "$(/usr/bin/tc-tls status 2>/dev/null | head -n 1)" unprovisioned
fi
ck "firewall lets LAN reach 443" "$(uci -q get firewall.allow_travelcat_https.src)/$(uci -q get firewall.allow_travelcat_https.dest_port)/$(uci -q get firewall.allow_travelcat_https.target)" "lan/443/ACCEPT"
ck "60-travelcat-identity consumed" "$([ -e /etc/uci-defaults/60-travelcat-identity ] && echo present || echo removed)" removed
ck "70-travelcat-migrate consumed" "$([ -e /etc/uci-defaults/70-travelcat-migrate ] && echo present || echo removed)" removed
# The clock (docs/OTA.md §3.1): every cron line and the quiet hour are read in this zone, so it must not be the
# stock UTC. A POSIX rule, not a zonename: the image carries no zoneinfo package. /etc/init.d/system copies the
# rule to /tmp/TZ at every boot and every process reads it through /etc/TZ — so the proof uses the image's own
# date, exactly as cron's jobs and tc-ota will, after doing what that init script does with the rule.
if [ "$ENFORCE_CLOCK" = 1 ]; then
ck "travelcat schema stamp" "$(uci -q get travelcat.config.schema)" 3
ck "the cat's clock is US Mountain time: a POSIX rule with its daylight-saving dates" "$(uci -q get system.@system[0].timezone)" "MST7MDT,M3.2.0,M11.1.0"
ck "…with nothing left to overrule it: the stock zonename 'UTC' is gone (/etc/init.d/system follows a zonename whose zoneinfo file exists)" "$(uci -q get system.@system[0].zonename)" ""
else
echo "  NOTE the clock is this image's own, from before the zone and schema 3 (docs/OTA.md §3.1): with this tree's files/ staged over it, tools/simulate-tcstate.sh and tools/simulate-ota.sh make those checks"
fi
ck "the image's own system init hands the rule to every process (/tmp/TZ, read through /etc/TZ)" "$(sed -n 's/^[[:space:]]*\(echo "\$timezone" > \/tmp\/TZ\).*$/found/p' /etc/init.d/system)" found
ck "/etc/TZ leads to it" "$(readlink /etc/TZ)" /tmp/TZ
echo "$(uci -q get system.@system[0].timezone)" > /tmp/TZ
lh=$(date +%H); uh=$(date -u +%H); lh=${lh#0}; uh=${uh#0}
case "$(date +%Z)/$(( (lh - uh + 24) % 24 ))" in MST/17|MDT/18) tz=yes ;; *) tz=no ;; esac
[ "$ENFORCE_CLOCK" = 1 ] && ck "the image's own date keeps that zone now (MST or MDT: 7 or 6 hours behind UTC)" "$tz" yes
dst() { TZ='MST7MDT,M3.2.0,M11.1.0' date -d "@$1" +%Z 2>/dev/null; }   # noon UTC on 15 Jan / 1 Jul / 2 Nov 2026
ck "the image's own date reads the rule: standard in January, saving in July, standard again in November" "$(dst 1768478400)/$(dst 1782907200)/$(dst 1793620800)" "MST/MDT/MST"
ck "the image carries no zoneinfo package, so the rule is the whole zone (with one, a zonename could be set)" "$([ -d /usr/share/zoneinfo ] && echo present || echo absent)" absent
# the Library's TLS listener (docs/DESIGN.md §install): its module is a package of the image, so the image is
# judged whole — the image's own tc-media loads it, and then the module has to be there
if [ -f /usr/lib/lighttpd/mod_mbedtls.so ]; then
  ck "the image carries lighttpd's TLS module (the Library's files for the https app)" yes yes
elif [ "$ROM_TLS" = 1 ]; then
  ck "the image's tc-media loads mod_mbedtls, and the module is in the image" "missing: lighttpd-mod-mbedtls is not in PACKAGES" yes
else
  echo "  NOTE the Library's TLS listener is not proved on this image: it predates lighttpd-mod-mbedtls (tools/build-image.sh PACKAGES), and only this tree's files/ are staged over it"
fi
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
ck "the resolver takes one forwarder from a servers file and reads no resolv.conf of its own: nothing may rewrite its uci at runtime (noresolv / serversfile / forwarders left)" "$(uci -q get dhcp.@dnsmasq[0].noresolv)/$(uci -q get dhcp.@dnsmasq[0].serversfile)/$(uci -q show dhcp | grep -c -E 'doh_|list server')" "1//var/run/travelcat/dns-main.servers/0"
ck "the stock DoH service never boots — the proxy is the resolver's own to run: no boot links / dnsmasq off its menu / its instances gone" "$(ls /etc/rc.d | grep -c https-dns-proxy)/$(uci -q get https-dns-proxy.config.dnsmasq_config_update)/$(grep -c '^config https-dns-proxy' /etc/config/https-dns-proxy)" "0//0"
ck "what stands behind the resolver boots with it, behind it: S19dnsmasq, then S19tc-dns, whose three configs — blocker, forwarder, selector — each keep to loopback" \
   "$(ls /etc/rc.d | grep -E -c '^S19(dnsmasq|tc-dns)$')/$(ls /etc/init.d | grep -c '^tc-dns$')/$(ls /etc/travelcat/dns | tr '\n' ' ')$(cat /etc/travelcat/dns/*.conf | grep -c '^listen-address=127.0.0.1$')" \
   "2/1/blocker.conf forwarder.conf selector.conf 3"
ck "wifi legacy 802.11b rates off" "$(uci -q get wireless.radio0.legacy_rates)/$(uci -q get wireless.radio1.legacy_rates)" "0/0"
ck "AP DTIM period 3" "$(uci -q get wireless.default_radio0.dtim_period)/$(uci -q get wireless.default_radio1.dtim_period)" "3/3"
ck "/www/luci is not on the image (a link to the dispatcher, which nothing on this image can run, would be served as its source)" "$([ -e /www/luci ] || [ -L /www/luci ] && echo present || echo absent)" absent
ck "extroot tools baked (block, e2fsprogs, sfdisk)" "$([ -x /sbin/block ] && echo 1 || echo 0)$([ -x /usr/sbin/mke2fs ] && echo 1 || echo 0)$([ -x /usr/sbin/e2fsck ] && echo 1 || echo 0)$([ -x /usr/sbin/sfdisk ] && echo 1 || echo 0)" 1111
ck "extroot kmods baked (usb-storage, uas, ext4, tun)" "$(ls /lib/modules/*/usb-storage.ko /lib/modules/*/uas.ko /lib/modules/*/ext4.ko /lib/modules/*/tun.ko 2>/dev/null | wc -l | tr -d ' ')" 4
ck "preinit module lists cover usb-storage + ext4" "$([ -e /etc/modules-boot.d/usb-storage ] && [ -e /etc/modules-boot.d/30-fs-ext4 ] && echo yes || echo no)" yes
ck "fstab baked option (a): anon_mount 0, delay_root 5, label fallback" "$(uci -q get fstab.global.anon_mount)/$(uci -q get fstab.global.delay_root)/$(uci -q get fstab.extroot.label)/$(uci -q get fstab.extroot.target)/$(uci -q get fstab.extroot.enabled)" "0/5/travelcat-extroot//overlay/1"
ck "fstab baked media label mount: travelcat-media -> /srv/media noatime enabled" "$(uci -q get fstab.media.label)/$(uci -q get fstab.media.target)/$(uci -q get fstab.media.options)/$(uci -q get fstab.media.enabled)" "travelcat-media//srv/media/noatime/1"
ck "library services baked in ROM (ksmbd/lighttpd/minidlna/wsdd2)" "$([ -f /etc/init.d/ksmbd ] && [ -f /etc/init.d/lighttpd ] && [ -f /etc/init.d/minidlna ] && [ -f /etc/init.d/wsdd2 ] && [ -f /etc/init.d/tc-media ] && echo yes || echo no)" yes
ck "library service boot links removed (started only by tc-media)" "$(ls /etc/rc.d/S??ksmbd /etc/rc.d/S??lighttpd /etc/rc.d/S??minidlna /etc/rc.d/S??wsdd2 2>/dev/null | wc -l | tr -d ' ')" 0
ck "library defaults: no stick => no library action / no writes" "$(uci -q get travelcat.config.library_enabled)/$( [ -e /srv/media/.travelcat ] && echo dirty || echo clean)" "/clean"
ck "baked /etc/config/fstab entry does not mark storage configured on a stickless boot" "$(uci -q get travelcat.config.storage_enabled)" ""
ck "/sysupgrade keep list: cat state + identity + TLS pair + TV sources, never image metadata" "$(grep -v '^#' /lib/upgrade/keep.d/travelcat 2>/dev/null | tr '\n' ' ')" "/etc/config/travelcat /etc/travelcat/ota-state.json /etc/travelcat/storage-state.json /etc/travelcat/library.auth /etc/travelcat/tv-providers.json /etc/travelcat/extras-state.json /etc/travelcat/unit.conf /etc/travelcat/unit.json /etc/travelcat/tls/privkey.pem /etc/travelcat/tls/fullchain.pem "
ck "sysupgrade keep list: the TLS pair rides over — the key is in no image the channel carries" "$(grep -c -x -E '/etc/travelcat/tls/(privkey|fullchain)\.pem' /lib/upgrade/keep.d/travelcat 2>/dev/null)" 2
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
ck "state names who to ask: the identity's support contact, exactly as the identity carries it (null for a stock image)" "$(echo "$s" | jq -c '.support')" "$(jq -c '.support // null' /etc/travelcat/unit.json 2>/dev/null || echo null)"
ck "state dns/tier defaults" "$(echo "$s" | jq -r '"\(.dns_profile)/\(.tier)"')" adguard/simple
ck "state storage defaults (no stick, not configured)" "$(echo "$s" | jq -r '"\(.storage.present)/\(.storage.extroot.state)/\(.storage.extroot.configured)/\(.storage.extras.tailscale.state)"')" "false/none/false/not_installed"
ck "first boot runs no storage action" "$([ -e /var/run/travelcat/storage.status ] && echo yes || echo no)" no
r=$(REQUEST_METHOD=POST QUERY_STRING=op=walkthrough.done /www/cgi-bin/tc-api < /dev/null 2>/dev/null | tail -n 1)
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
ck "second uci_apply_defaults finds nothing of ours" "$([ -e /etc/uci-defaults/60-travelcat-identity ] || [ -e /etc/uci-defaults/63-travelcat-root ] || [ -e /etc/uci-defaults/64-travelcat-tls ] || [ -e /etc/uci-defaults/70-travelcat-migrate ] && echo present || echo removed)" removed
ck "root stays locked: the token is in /etc/shadow (flash), not tmpfs" "$(awk -F: '$1 == "root" { print ($2 == "" ? "blank" : "locked"); exit }' /etc/shadow)" locked
s=$(REQUEST_METHOD=GET QUERY_STRING=op=state /www/cgi-bin/tc-api 2>/dev/null | tail -n 1)
ck "walkthrough_done still true" "$(echo "$s" | jq -r .walkthrough_done)" true
echo "RESULT reboot: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
EOF
}

do_boot() {  # <label> <image> [identity tar, sandbox path]
  local romtls=0 romclock=0
  echo "== first boot: $1"
  extract_rootfs "$2" "$WORK/$1/root"
  # what the image's own overlay carries, before any staging: an image is judged whole, and only its own
  grep -q mod_mbedtls "$WORK/$1/root/usr/bin/tc-media" 2>/dev/null && romtls=1
  grep -q 'schema)" -lt 3' "$WORK/$1/root/etc/uci-defaults/70-travelcat-migrate" 2>/dev/null && romclock=1
  # this boot asserts the signpost's wiring whenever its root carries the docroot links (a current-tree
  # image or staging does) — the whole-suite guard refuses a run where nothing proved it
  if [ -L "$WORK/$1/root/www/generate_204" ]; then PORTAL_EXERCISED=1; fi
  guest_boot "${3:-}" "" "$romclock" "$romtls" > "$WORK/guest-boot.sh"
  run_guest "$WORK/$1/root" "$WORK/guest-boot.sh"
}

do_identity_tool() {  # tools/gen-identity.sh's own rules for a support contact, on a throwaway copy: identities/ is never touched
  local T=$WORK/identity-tool bad=0 rc pass=0
  rm -rf "$T"; mkdir -p "$T/tools" "$T/identities"; cp tools/gen-identity.sh "$T/tools/"
  echo "== identity tool: what a support contact may be"
  ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS $1 -> $2"; else echo "  FAIL $1 -> $2 (want $3)"; bad=$((bad+1)); fi; }
  local G="bash $T/tools/gen-identity.sh"
  run() { $G "$@" >"$T/out" 2>"$T/err"; rc=$?; }   # what a person at the terminal sees: the output and the exit code
  run --ssid-a "Sim Cat express" --support-a "Call or text Aunt Robin at 555-0100"
  ok "an instruction is refused — every surface would say 'Ask Call or text …'" "$rc/$(ls "$T/identities" | wc -l)/$(grep -c 'names who to ask' "$T/err")" "1/0/1"
  run --ssid-a "Sim Cat express" --support-a "555-0100"
  ok "…and so is a bare number" "$rc/$(ls "$T/identities" | wc -l)" "1/0"
  run --ssid-a "Sim Cat express" --ssid-b "Sim Cat two" --support-a "Aunt Robin · call or text 555-0100"
  ok "a name with how to reach it is written: the json, and the .conf twin the router's scripts source" \
     "$rc/$(jq -r '.support' "$T/identities/unit-A.json")/$(sed -n "s/^TC_SUPPORT='\(.*\)'$/\1/p" "$T/identities/unit-A.conf")/$(jq -r '.support' "$T/identities/unit-B.json")" \
     "0/Aunt Robin · call or text 555-0100/Aunt Robin · call or text 555-0100/"
  run --force
  ok "…--force alone keeps it: the owner's gift identity is not clobbered" "$(jq -r '.support' "$T/identities/unit-A.json")" "Aunt Robin · call or text 555-0100"
  run --force --support-a ""
  ok "…an explicit empty one clears it: every surface then names 'the person who gave you Travel Cat'" \
     "$rc/[$(jq -r '.support' "$T/identities/unit-A.json")]/$(grep -c 'No support contact was given' "$T/out")" "0/[]/1"
  run --force --support-a "Robin's number"
  ok "…an apostrophe is still refused (the .conf twin is sourced by a shell)" "$rc" 1
  echo "RESULT identity tool: pass=$pass fail=$bad"
  [ "$bad" -eq 0 ]
}

guest_stamp() {  # the clock step's stamp, on this tree's overlay, in three runs (STAMP_PHASE): it moves only once the
  guest_lib      # system config really holds the zone
  cat <<'EOF'
newroot
zone() { sed -n "s/^[[:space:]]*option[[:space:]]\{1,\}timezone[[:space:]]\{1,\}'\(.*\)'[[:space:]]*$/\1/p" /etc/config/system; }   # the file the next boot reads
stamp() { uci -q get travelcat.config.schema; }
migrate() { sh /etc/uci-defaults/70-travelcat-migrate; }
unstamp() { uci -q set travelcat.config.schema=2; uci -q commit travelcat; }
case "${STAMP_PHASE:-1}" in
1)	ck "after the first boot: the rule is in the system config, and stamped" "$(zone)/$(stamp)" "MST7MDT,M3.2.0,M11.1.0/3"
	# …back on the stock clock, unstamped: the cat the step still owes
	uci -q set system.@system[0].timezone=GMT0; uci -q commit system; unstamp ;;
2)	# a cat whose system config cannot be written (this run holds the file read-only): uci takes the change,
	# and cannot commit it
	migrate
	ck "…a zone write that does not take leaves the stamp where it was, to be tried again next boot" "$(zone)/$(stamp)" "GMT0/2" ;;
3)	migrate
	ck "…and the next boot, with a system config that can be written: Mountain time, stamped" "$(zone)/$(stamp)" "MST7MDT,M3.2.0,M11.1.0/3"
	uci -q set system.@system[0].timezone=EST5EDT,M3.2.0,M11.1.0; uci -q commit system; unstamp
	migrate
	ck "a zone someone chose is left alone — and stamped, so the step never looks again" "$(zone)/$(stamp)" "EST5EDT,M3.2.0,M11.1.0/3" ;;
esac
echo "RESULT clock stamp: pass=$PASS fail=$FAIL"
EOF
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
  # The private key is staged into exactly one of them: a real-identity image (local, flashed by cable)
  # carries the pair; a public-identity image (the channel's) carries the cert and no key.
  nk=$(tls_dir_privkeys "$WORK/overlay-normal"); pk=$(tls_dir_privkeys "$WORK/overlay-public")
  if [ "$nk" = etc/travelcat/tls/privkey.pem ] && [ -z "$pk" ] && [ -s "$WORK/overlay-public/etc/travelcat/tls/fullchain.pem" ]; then
    echo "  PASS the key is staged into the real-identity overlay only; the cert into both"
  else echo "  FAIL staged TLS material: real-identity=[$nk] public-identity=[$pk]"; bad=$((bad+1)); fi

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
  # Who to ask is the owner's own text: it rides a real-identity ROM, and never an uploaded image
  if [ -z "$(jq -r '.support // empty' "$WORK/overlay-public/etc/travelcat/unit.json")" ] \
     && grep -qx "TC_SUPPORT=''" "$WORK/overlay-public/etc/travelcat/unit.conf" \
     && grep -qx "TC_SUPPORT=''" "$WORK/overlay-public/etc/travelcat/identity-override.conf"; then
    echo "  PASS public stage carries no support contact (an uploaded image never names the owner)"
  else echo "  FAIL public stage carries a support contact: $(jq -c .support "$WORK/overlay-public/etc/travelcat/unit.json")"; bad=$((bad+1)); fi
  if [ "$(sha256sum "$srcJson" "$srcConf")" = "$before" ]; then
    echo "  PASS identities/unit-A.{json,conf} untouched by staging"
  else echo "  FAIL identities/unit-A.* changed"; bad=$((bad+1)); fi

  local romtls=0
  extract_rootfs "$A" "$WORK/identity/root"
  grep -q mod_mbedtls "$WORK/identity/root/usr/bin/tc-media" 2>/dev/null && romtls=1   # the image's own tc-media, before the overlay goes on
  for prof in normal public; do
    ovl=$WORK/overlay-$prof
    cp -a "$WORK/identity/root" "$WORK/identity/$prof"
    rm -f "$WORK/identity/$prof/etc/travelcat/identity-override.conf"
    cp -a "$ovl/." "$WORK/identity/$prof/"
    if [ -L "$WORK/identity/$prof/www/generate_204" ]; then PORTAL_EXERCISED=1; fi   # the overlay carries this tree's signpost: this boot asserts its wiring
    [ "$prof" != public ] || rm -f "$WORK/identity/$prof/etc/travelcat/tls/privkey.pem"   # that root came from the key-bearing unit-A image; the public build's own squashfs has no key
    guest_boot "" "" 1 "$romtls" > "$WORK/guest-boot-id-$prof.sh"   # this tree's overlay is on it: everything this tree ships is enforced
    out=$WORK/identity/boot-$prof.log
    if run_guest "$WORK/identity/$prof" "$WORK/guest-boot-id-$prof.sh" > "$out" 2>&1; then :; fi
    if grep -q "RESULT identity (rom): pass=.* fail=0" "$out" && grep -q "PASS state cat name" "$out"; then
      echo "  PASS $prof-identity overlay first boot checks pass"
    else
      echo "  FAIL $prof-identity overlay boot"; grep -E 'FAIL|RESULT' "$out" | head -10 | sed 's/^/      /'; bad=$((bad+1))
    fi
    # a first boot deletes its uci-defaults once they have run, as a real one does: the next image brings the step back
    cp -f files/etc/uci-defaults/70-travelcat-migrate "$WORK/identity/$prof/etc/uci-defaults/"
    guest_stamp > "$WORK/guest-stamp.sh"
    local phase extra
    for phase in 1 2 3; do   # 2: the system config is held read-only for that run — the zone write cannot commit
      extra=(--setenv STAMP_PHASE $phase)
      [ "$phase" != 2 ] || extra+=(--ro-bind "$WORK/identity/$prof/etc/config/system" /etc/config/system)
      run_guest "$WORK/identity/$prof" "$WORK/guest-stamp.sh" "${extra[@]}" > "$WORK/identity/stamp-$phase-$prof.log" 2>&1
    done
    sout=$WORK/identity/stamp-$prof.log; cat "$WORK/identity/stamp-"[123]"-$prof.log" > "$sout"
    if [ "$(grep -c '^  PASS' "$sout")" = 4 ] && ! grep -q '^  FAIL' "$sout"; then
      echo "  PASS $prof-identity: the clock step's stamp moves only once the system config really holds the zone"
    else echo "  FAIL $prof-identity clock stamp"; grep -E 'FAIL|RESULT' "$sout" | head -8 | sed 's/^/      /'; bad=$((bad+1)); fi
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
  # a stock unit is always waiting for setup — exactly when a phone needs the sign-in prompt —
  # so this boot proves the wiring like any other (release 202612212042 caught it not firing)
  if [ -L "$root/www/generate_204" ]; then PORTAL_EXERCISED=1; fi
  guest_boot "" keyless > "$WORK/guest-boot.sh"   # no identity-override.conf here by hand: still the generic, keyless image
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

sim_pair() {  # sim_pair <dir> [key file] [days] — a throwaway pair for the trusted name, signed by a CA made here that
              # stands in for $TLS_ISSUER_RE (it stays in <dir> as ca.pem + ca.key). Given a key, the cert is for
              # THAT key: a renewal of it, with days ahead — or, for another cat's key, a rotation nobody pushed.
              # Without one, a key is made the way the tools make it (openssl ecparam: two PEM blocks). Never a
              # real secret.
  local dir=$1 key=${2:-} days=${3:-30}
  mkdir -p "$dir"
  ( umask 077
    openssl ecparam -name prime256v1 -genkey -out "$dir/ca.key" 2>/dev/null
    openssl req -x509 -new -key "$dir/ca.key" -subj "/CN=$TLS_ISSUER_RE" -days $(( days + 1 )) -out "$dir/ca.pem"
    if [ -n "$key" ]; then cp "$key" "$dir/privkey.pem"; else openssl ecparam -name secp384r1 -genkey -out "$dir/privkey.pem" 2>/dev/null; fi
    openssl req -new -key "$dir/privkey.pem" -subj "/CN=$TLS_DOMAIN" -addext "subjectAltName=DNS:$TLS_DOMAIN" -out "$dir/csr.pem"
    openssl x509 -req -in "$dir/csr.pem" -CA "$dir/ca.pem" -CAkey "$dir/ca.key" -CAcreateserial -days "$days" -copy_extensions copy -out "$dir/leaf.pem" 2>/dev/null
    cat "$dir/leaf.pem" "$dir/ca.pem" > "$dir/fullchain.pem"
    rm -f "$dir/csr.pem" "$dir/leaf.pem" "$dir/ca.srl" )
}

sim_push_tls() {  # <root> — the owner's push, tools/tls-push.sh unchanged. "ssh" is a shim that keeps what a
                  # real one would hand the cat — the stream on its stdin, the command in its last argument — and
                  # the sim then runs exactly that in the rootfs. What lands is another pair from another CA, so
                  # it can be told from what was there. Nothing here is a real secret.
  local T=$WORK/tls-sim
  rm -rf "$T"; mkdir -p "$T/bin" "$T/pair"
  sim_pair "$T/pair"
  cat > "$T/bin/ssh" <<SW
#!/usr/bin/env bash
# ssh for the sims: stdin is what a real ssh would send the cat, the last argument what it would run there
cat > "$T/bundle.tgz"
printf '%s\n' "\${@: -1}" > "$T/on-the-cat.sh"
SW
  chmod 755 "$T/bin/ssh"
  ( set -o pipefail; TLS_DIR=$T/pair PATH="$T/bin:$PATH" tools/tls-push.sh 192.168.77.1 ) | sed 's/^/      /' || return 1   # the tool's own status, not the formatter's
  ok "the push is one stream: the two halves, landing beside their targets" "$(tar -tzf "$T/bundle.tgz" | LC_ALL=C sort | tr '\n' ' ')" "fullchain.pem.new privkey.pem.new "
  run_guest "$root" "$T/on-the-cat.sh" < "$T/bundle.tgz" | sed 's/^/      /p'
}

# ---- the sims' own servers, on this host's loopback ------------------------------------------------------------------
# A stand-alone server of a sim (the image's uhttpd, lighttpd or dropbear) listens on a port of the HOST's
# loopback: the sandbox shares the network, or curl could not reach it. Two rules about that port come from
# build 202612212208's red first boot — eleven FAILs of 000 on the generic image's http stage, a green rerun:
#  1. "nothing answers on this port" is not "this port is free". Every connection this host makes holds its
#     SOURCE port while it lives and for 60 s after (TIME_WAIT); it answers no connect the whole time and no
#     server can bind it. A connect cannot tell that port from a free one — the old pick asked exactly that —
#     and uhttpd binds nothing, says `bind(): Address in use`, and keeps running when a second listener did
#     bind. The kernel never hands out a port below its source-port range, so the pick is made there.
#  2. a server that is not answering is never read as answers of 000. It is waited for by its URL; silent, it
#     is a failure that names what it said and who holds its port — on stdout, where the proof keeps it.
sim_port() {  # -> a port for a sim's own server: outside the kernel's source-port range, nothing listening on it
  local lo hi base span p
  read -r lo hi < /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null || { lo=32768; hi=60999; }
  if [ "$lo" -ge 24000 ]; then base=20000; span=$((lo - 20000))          # below the range: 12768 ports on a stock kernel
  elif [ $((65535 - hi)) -ge 4096 ]; then base=$((hi + 1)); span=$((65535 - hi))   # above it
  else base=20000; span=40000; echo "   NOTE this host's source-port range is $lo-$hi: nothing outside it for the sims' servers, so a pick can land on a connection's own port (rule 1 does not hold on this host)"
  fi
  while :; do p=$(( base + RANDOM % span )); (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null || { echo "$p"; return; }; done
}

serve_wait() {  # serve_wait <log> <tries> <url> [curl args…] — 0 once the sim's server answers (a try is a request,
                # then 0.2 s); 3 when the server could not bind its port — it says so in <log>: the port was taken
                # between the pick and the bind, and the caller picks another; 1 when it stays silent for any
                # other reason, said here on stdout. HTTPD_PID, where the caller set it, ends the wait once the
                # server is gone.
  local log=$1 tries=$2 url=$3; shift 3
  local i rc=1 p said
  for ((i = 0; i < tries; i++)); do
    curl "$@" -o /dev/null "$url" && return 0
    grep -q -E 'Address (already )?in use' "$log" 2>/dev/null && { rc=3; break; }
    [ -z "${HTTPD_PID:-}" ] || kill -0 "$HTTPD_PID" 2>/dev/null || break
    sleep 0.2
  done
  p=${url##*:}; p=${p%%[!0-9]*}
  if [ "$rc" = 3 ]; then
    echo "   NOTE the server could not bind 127.0.0.1:$p — taken between the pick and the bind; another port. It said: $(grep -m 1 -E 'Address (already )?in use' "$log")"
    return 3
  fi
  said=$(grep -v '^$' "$log" 2>/dev/null | tail -n 4 | tr '\n' ';' | cut -c1-300) || true; [ -n "$said" ] || said='(nothing)'
  echo "  FAIL the simulator's own server never answered $url in $((tries / 5)) s — the sim's server on the host, not the image's"
  echo "       it said: $said"
  echo "       127.0.0.1:$p now: $(ss -tanH "sport = :$p" 2>/dev/null | tr -s ' ' | tr '\n' ';' || true)"
  return 1
}

sim_listening() {  # sim_listening <port>… -> what LISTENS on these loopback ports and as which process: "127.0.0.1:P[,127.0.0.1:S] pid N"
  local re="" p out
  for p in "$@"; do re+="${re:+|}$p"; done
  out=$(ss -ltnpH 2>/dev/null | grep -E "127\.0\.0\.1:($re) ") || true
  [ -n "$out" ] || { echo "nothing"; return; }
  echo "$(awk '{print $4}' <<<"$out" | paste -sd, -) pid $(sed -n 's/.*pid=\([0-9]*\).*/\1/p' <<<"$out" | head -n 1)"
}

sim_stop() {  # sim_stop <port>… — end the sim's server (HTTPD_PID) and wait until it is really gone: its process
              # has exited, and none of its ports answers. 1, said, when one still answers 5 s later.
  local i p
  [ -z "${HTTPD_PID:-}" ] || { kill "$HTTPD_PID" 2>/dev/null || true; wait "$HTTPD_PID" 2>/dev/null || true; }
  trap - EXIT
  for ((i = 0; i < 50; i++)); do
    for p in "$@"; do (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && { sleep 0.1; continue 2; }; done
    return 0
  done
  echo "  FAIL the sim's server still answers on 127.0.0.1:$(tr ' ' '\n' <<<"$*" | paste -sd, -) after it was stopped — a leftover of this run, not the image's"
  return 1
}

sim_selftest() {  # the two rules above, with no simulator — `all` runs it before its first stand-alone server
  local lo hi n p out rc pass=0 fail=0
  read -r lo hi < /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null || { lo=32768; hi=60999; }
  echo "== ports for the sims' own servers (selftest): outside the kernel's source-port range, and a silent server is never read as answers"
  cks() { if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS $1"; else fail=$((fail+1)); echo "  FAIL $1: got '$2' want '$3'"; fi; }
  cks "300 ports picked: every one outside the kernel's source-port range ($lo-$hi) — a connection's own port is never taken for a free one" \
      "$(for ((n = 0; n < 300; n++)); do p=$(sim_port); case "$p" in ''|*[!0-9]*) printf 'x' ;; esac; [ "$p" -gt "$hi" ] || [ "$p" -lt "$lo" ] || printf 'x'; done | wc -c | tr -d ' ')" 0
  rc=0; out=$(serve_wait /dev/null 3 "http://127.0.0.1:$(sim_port)/" </dev/null 2>&1) || rc=$?
  cks "a server that never answers is a named failure — what it said, what its port holds — never a row of 000s" "$rc/$(grep -c -E 'never answered|it said:|now:' <<<"$out")" "1/3"
  echo "RESULT ports: pass=$pass fail=$fail"
  [ "$fail" -eq 0 ]
}

# ---- uhttpd, as the image starts it -------------------------------------------------------------------------------------
# The http stage used to start uhttpd with a command line of its own (-f -h /www -r travel.cat -x /cgi-bin -p …). The
# image starts it another way: /etc/init.d/uhttpd reads /etc/config/uhttpd — as the first boot's uci-defaults left it —
# and hands procd one service record. Release 202612212208 made cgi_prefix a list of eight there, so the record carried
# ONE argument, `-x "/cgi-bin /generate_204 …"`: on the router no URL began with it, nothing under /cgi-bin executed
# (tc-api's and LuCI's SOURCE were served), and five suites stayed green on the hand-built line, which still said
# -x /cgi-bin. So the stage runs what the router runs, and builds no command of its own:
#  1. uhttpd_record: the image's own init script runs on the root's own config, the image's own rc.common and procd
#     library compose the record, and a shim on /bin/ubus keeps the JSON where procd would receive it;
#  2. the sandbox runs exactly the command the record names (guest-serve.sh reads it back, NUL-separated). ONE
#     rewrite, said on every serve and read back argument by argument (uhttpd_for_host): the operands of -p and -s
#     become the picked loopback ports. Anything else differing is a red line, and nothing is served;
#  3. with what a booting box has first: ubusd on its socket — the record names -u /ubus, and uhttpd exits
#     ("Unable to connect to ubus socket") without it. The hand-built line had no -u, so this never showed;
#  4. and rpcd, the image's own, whose objects LuCI's pages ask. Procd's own `system` object is the one thing no
#     sandbox has and LuCI's first page needs (`system board`, for the hostname in its title): it is seated by an
#     rpcd ucode script of this simulator's, in the image's own way of registering an object. Without it LuCI
#     executes and answers its own 500 page; with it, its login page.
BUILT=() SERVED=() REWRITTEN=""
uhttpd_record() {  # <root> -> BUILT=(…): the command the image's own init script hands procd for uhttpd
  local got
  mkdir -p "$WORK/http"
  cat > "$WORK/http/rpcd-system" <<'EOF'
// procd's `system` object, for a sandbox that has no procd: rpcd's ucode plugin registers what this returns, and
// LuCI's first page asks `system board` for the hostname it shows. Everything else that is procd's stays absent.
import { cursor } from 'uci';
import { readfile } from 'fs';

let board = {};
try { board = json(readfile('/etc/board.json')); } catch (e) {}

return {
	system: {
		board: {
			call: function() {
				return {
					hostname: cursor().get('system', '@system[0]', 'hostname'),
					model: board.system?.description,
					board_name: board.system?.board_name,
					release: { distribution: 'OpenWrt', version: '25.12.6', revision: 'r0', target: 'ramips/mt76x8', description: 'simulator' }
				};
			}
		}
	}
};
EOF
  cat > "$WORK/http/ubus-procd" <<'EOF'
#!/bin/sh
# ubus, where procd's seat is: the one call a starting service makes is kept — the JSON handed to `service set` —
# and nothing is run. Any other call is what it is on a box without ubusd: not answered.
[ "$1 $2 $3" = "call service set" ] && [ -n "${4:-}" ] || { echo "ubus: no procd here — only a service record is kept; got: $*" >&2; exit 4; }
printf '%s\n' "$4" > /tc-sim/procd.json
EOF
  cat > "$WORK/http/guest-init.sh" <<'EOF'
umask 022; mkdir -p /var/run /var/lock /var/log /var/tmp /tmp/.uci; chmod 0700 /tmp/.uci
/etc/init.d/uhttpd start; rc=$?
[ "$rc" = 0 ] || { echo "the image's own /etc/init.d/uhttpd start failed (rc $rc)" >&2; exit 1; }
[ -s /tc-sim/procd.json ] || { echo "the image's own /etc/init.d/uhttpd handed procd no service record" >&2; exit 1; }
EOF
  cat > "$WORK/http/guest-serve.sh" <<'EOF'
# what a booting box has when procd starts uhttpd: ubusd on its socket, then rpcd (the objects LuCI's pages ask,
# and procd's system, seated beside it) — then the command the record names, argument for argument
umask 022; mkdir -p /var/run/ubus /var/lock /tmp/.uci
/sbin/ubusd &
i=0; while [ ! -S /var/run/ubus/ubus.sock ] && [ "$i" -lt 5000 ]; do i=$((i + 1)); done
/sbin/rpcd &
while IFS= read -r -d '' a; do set -- "$@" "$a"; done < /tc-sim/argv
exec "$@"
EOF
  chmod 755 "$WORK/http/ubus-procd"
  rm -f "$WORK/http/procd.json"; : > "$WORK/http/procd.json"
  sandbox "$1" "$WORK/http/guest-init.sh" --unshare-all \
    --ro-bind "$WORK/http/ubus-procd" /bin/ubus --bind "$WORK/http/procd.json" /tc-sim/procd.json
  got=$(jq -r '.name + " " + ((.instances // {}) | length | tostring)' "$WORK/http/procd.json" 2>/dev/null) || got=""
  [ "$got" = "uhttpd 1" ] || { echo "  FAIL the image's own init script handed procd \"$got\", not one uhttpd instance"; return 1; }
  BUILT=(); mapfile -d '' -t BUILT < <(jq -j '.instances[].command[] | ., "\u0000"' "$WORK/http/procd.json")
}
uhttpd_for_host() {  # <http port> [<https port>] — BUILT -> SERVED, the -p and -s operands alone exchanged for loopback
                     # ports. REWRITTEN names the flags exchanged, and any other difference read back from the two
                     # arrays: the assertion serve() makes of every serve.
  local i n=${#BUILT[@]}
  SERVED=("${BUILT[@]}"); REWRITTEN=""
  for ((i = 1; i < n; i++)); do
    case "${BUILT[i-1]}" in
      -p) SERVED[i]="127.0.0.1:$1"; REWRITTEN+=" -p" ;;
      -s) SERVED[i]="127.0.0.1:$2"; REWRITTEN+=" -s" ;;
    esac
  done
  for ((i = 1; i < n; i++)); do   # where they differ, the record's argument before it is -p or -s
    [ "${SERVED[i]}" = "${BUILT[i]}" ] || case "${BUILT[i-1]}" in -p|-s) ;; *) REWRITTEN+=" (argument $i: ${BUILT[i]} -> ${SERVED[i]})" ;; esac
  done
  [ "${#SERVED[@]}" = "$n" ] && [ "${SERVED[0]}" = "${BUILT[0]}" ] || REWRITTEN+=" (not the record's own command)"
}
argv_line() { local a; for a in "$@"; do printf '%s ' "${a@Q}"; done; }

uhttpd_https_of() {  # <root> -> what uhttpd.main holds there: listener|cert|key, or "||" with https off
  { guest_lib; echo 'echo "$(uci -q get uhttpd.main.listen_https)|$(uci -q get uhttpd.main.cert)|$(uci -q get uhttpd.main.key)"'; } > "$WORK/guest-uhttpd.sh"
  run_guest "$1" "$WORK/guest-uhttpd.sh" | tail -n 1
}
uhttpd_start() {  # <root> <asserter> — the image's uhttpd, started as the image starts it, on ports picked here (port and
                  # sport, for the caller to read; https only where the root's own uci names it): the record is read
                  # (BUILT), the host's command made (SERVED) and asserted through <asserter>, the sandbox started
                  # (HTTPD_PID) and waited for. serve_wait's code comes back — 0 up, 3 a port it could not bind, 1
                  # silent — and 1 for no record at all, or a rewrite beyond the listen flags: nothing is started then.
  local root=$1 assert=$2 rc=0
  https=$(uhttpd_https_of "$root"); IFS='|' read -r l _ <<<"$https"   # the listener; the cert and key the record names itself
  uhttpd_record "$root" || return 1
  port=$(sim_port); [ -z "$l" ] || sport=$(sim_port)
  uhttpd_for_host "$port" "${sport:-}"
  echo "   the image's init script built: $(argv_line "${BUILT[@]}")"
  echo "   this host binds the listen ports of: $(argv_line "${SERVED[@]}")"
  "$assert" "uhttpd runs the command the image's own init script built from the root's own config — only the -p and -s operands are rewritten, every other argument byte-identical (${#BUILT[@]} arguments)" \
            "$REWRITTEN" " -p${l:+ -s}"
  [ "$REWRITTEN" = " -p${l:+ -s}" ] || return 1
  printf '%s\0' "${SERVED[@]}" > "$WORK/http/uhttpd.argv"
  sandbox "$root" "$WORK/http/guest-serve.sh" --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try \
    --ro-bind "$WORK/http/uhttpd.argv" /tc-sim/argv --ro-bind "$WORK/http/rpcd-system" /usr/share/rpcd/ucode/zz-procd-system \
    ${RUNBIND:+--bind "$RUNBIND" /var/run/travelcat} > "$WORK/http.log" 2>&1 &
  HTTPD_PID=$!; trap 'kill ${HTTPD_PID:-0} 2>/dev/null || true' EXIT   # a global: a trap outlives this function's locals
  serve_wait "$WORK/http.log" 150 "http://travel.cat:$port/" --resolve "travel.cat:$port:127.0.0.1" -s || rc=$?
  if [ "$rc" = 0 ] && [ -n "$l" ]; then
    serve_wait "$WORK/http.log" 150 "https://$TLS_DOMAIN:$sport/travelcat/" --resolve "$TLS_DOMAIN:$sport:127.0.0.1" -sk || rc=$?
  fi
  return "$rc"
}
uhttpd_exec_checks() {  # <asserter> — does /cgi-bin execute on $port? Two answers decide, and a script's own source
                        # fails both: tc-api's body is the state JSON, and /cgi-bin/luci is LuCI's own page. -> the failures
  local assert=$1 res=(--resolve "travel.cat:$port:127.0.0.1" -s) bad=0 code kind luci detail got
  code=$(curl "${res[@]}" -o "$WORK/body" -w '%{http_code} rc=%{exitcode} %{remote_ip}:%{remote_port}' "http://travel.cat:$port/cgi-bin/tc-api?op=state" 2>/dev/null) || true
  detail=${code#* }; code=${code%% *}; kind=$(jq -r 'if type == "object" and has("walkthrough_done") then "the state JSON" else "not the state JSON" end' "$WORK/body" 2>/dev/null) || kind="not the state JSON"
  echo "      $(jq -c '{walkthrough_done,cat}' "$WORK/body" 2>/dev/null || echo 'not JSON')"
  got="$code $kind"; "$assert" "/cgi-bin/tc-api?op=state executes — 200, and the body is the state JSON, never the script's source [$detail]" "$got" "200 the state JSON"
  [ "$got" = "200 the state JSON" ] || bad=$((bad + 1))
  code=$(curl "${res[@]}" -o "$WORK/body" -w '%{http_code} %{content_type} rc=%{exitcode} %{remote_ip}:%{remote_port}' "http://travel.cat:$port/cgi-bin/luci" 2>/dev/null) || true
  detail="rc=${code#*rc=}"; luci=${code% rc=*}; case "$(head -c 21 "$WORK/body" 2>/dev/null)" in '#!/usr/bin/env ucode') luci="$luci: the script's source" ;; esac
  grep -q 'id="luci_password"' "$WORK/body" 2>/dev/null || luci="$luci: not LuCI's login form"   # no root password is in any image: the login form is LuCI's first page
  "$assert" "/cgi-bin/luci is LuCI's own page — its login form, HTML (LuCI answers that page 403), never the script's source [$detail]" "$luci" "403 text/html; charset=UTF-8"
  [ "$luci" = "403 text/html; charset=UTF-8" ] || bad=$((bad + 1))
  return "$bad"
}
uhttpd_exec_proof() {  # <root> <asserter> — uhttpd on the command the image's own init script builds for <root>, asked
                       # whether /cgi-bin executes there (uhttpd_exec_checks, and the lines are <asserter>'s). A uhttpd
                       # that does not come up is one failed line of its own. The server is stopped again.
  local port sport https l rc=0 bad=0 RUNBIND=""
  uhttpd_start "$1" "$2" || rc=$?
  if [ "$rc" != 0 ]; then "$2" "uhttpd came up on the command the image's own init script built for this root" "serve_wait said $rc" 0; bad=$((bad + 1)); return "$bad"; fi
  uhttpd_exec_checks "$2" || bad=$?
  sim_stop "$port" ${sport:+"$sport"} || :
  return "$bad"
}
# The OS captive-portal probes' paths (the hostnames are tc-state's: PORTAL_PIN_HOSTS). While first-run is pending and
# the cat is offline, each is answered by the signpost's page: uhttpd redirects a directory URL to its trailing-slash
# form (302) and serves the page there (200). Any other time the path does not exist (404).
PROBE_PATHS='generate_204 gen_204 hotspot-detect.html connecttest.txt ncsi.txt success.txt canonical.html'
PROBE_PINNED='' PROBE_SILENT=''
for p in $PROBE_PATHS; do PROBE_PINNED+="${PROBE_PINNED:+ }$p:302>200"; PROBE_SILENT+="${PROBE_SILENT:+ }$p:404"; done
probe_answers() {  # <port> -> one word per probe path: "302>200" (to its directory, then the page), or the code alone
  local p a b out=""
  for p in $PROBE_PATHS; do
    a=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/$p" 2>/dev/null) || a=000
    b=""; [ "$a" != 302 ] || { b=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/$p/" 2>/dev/null) || b=000; b=">$b"; }
    out+="${out:+ }$p:$a$b"
  done
  echo "$out"
}

do_http() {  # <image> — boot it, then serve it with its own uhttpd, with the listeners its uci names; curl from the host
  local root="$WORK/http/root" port sport code bad=0 https l detail body answer LISTENING kept r n
  echo "== http: $1 — served by its own uhttpd: on http as travel.cat, and on https as $TLS_DOMAIN where it holds the pair"
  extract_rootfs "$1" "$root"
  guest_boot "" > "$WORK/guest-boot.sh"
  run_guest "$root" "$WORK/guest-boot.sh" | tail -n 1
  ok() { if [ "$2" = "$3" ]; then echo "  PASS $1 -> $2"; else echo "  FAIL $1 -> $2 (want $3)"; bad=$((bad+1)); fi; }
  bsize() { [ -s "$WORK/body" ] && echo " ($(stat -c %s "$WORK/body") bytes)" || echo ' (no body was received)'; }
  bcount() { local n; n=$(grep -c "$1" "$WORK/body" 2>/dev/null) || true; echo "${n:-0}"; }
  give_up() { echo "RESULT http: uhttpd never came up on the command the image's own init script built — what it said is above (this host's ports, or the image's own config)"; return 1; }
  serve() {   # the image's uhttpd, started as the image starts it (uhttpd_start, above): its own init script builds the
              # command from the root's own /etc/config/uhttpd — guest_boot asserted its listeners: :80, and https only
              # where tc-tls turned it on — and the sandbox runs exactly that, the listen operands alone exchanged for
              # picked loopback ports (the cat's :443 maps 1:1). Every serve picks its own ports; one uhttpd could not
              # bind is left for another (serve_wait), three times at most.
    local try rc want
    for try in 1 2 3; do
      rc=0; uhttpd_start "$root" ok || rc=$?
      [ "$rc" = 0 ] && break
      stop || return 1; [ "$rc" = 3 ] || return 1   # 3: taken between the pick and the bind — others, again. 1 is said
      [ "$try" = 3 ] || echo "   (uhttpd, try $try of 3: other ports)"
    done
    if [ "$rc" != 0 ]; then echo "  FAIL the simulator's uhttpd got no port it could bind in three tries — this host's ports, not the image's"; return 1; fi
    want=("$port"); [ -z "$l" ] || want+=("$sport")
    LISTENING=$(sim_listening "${want[@]}")
    ok "uhttpd — this sim's own server, pid ${LISTENING##*pid } — listens on exactly the ports it was given" \
       "$(tr ',' '\n' <<<"${LISTENING%% pid *}" | sort | paste -sd, -)" "$(printf '127.0.0.1:%s\n' "${want[@]}" | sort | paste -sd, -)"
    echo "   curl reaches it as http://travel.cat:$port${l:+ and https://$TLS_DOMAIN:$sport}: the names are pinned to 127.0.0.1 by --resolve, and every line below says who answered"
  }
  stop() { sim_stop "$port" ${sport:+"$sport"}; }
  http_checks() {
    local res=(--resolve "travel.cat:$port:127.0.0.1" -s) bid
    get() { rm -f "$WORK/body"; answer=$(curl "${res[@]}" -o "$WORK/body" -w '%{http_code} rc=%{exitcode} %{remote_ip}:%{remote_port}' "http://travel.cat:$port$1" || true)
            code=${answer%% *}; detail=${answer#* }; body=$(bsize); }   # "200 rc=0 127.0.0.1:23456": the code is the answer; the rest says how it was reached
    get /;                              ok "/ (redirect) [$detail]" "$code" 200;  echo "      points at /travelcat/: $(bcount '/travelcat/')$body"
    get /travelcat/;                    ok "/travelcat/ (PWA index) [$detail]" "$code" 200; echo "      $body, apple-mobile-web-app-title present: $(bcount apple-mobile-web-app-title)"
    # The image ships LuCI's files with no interpreter to run them (no ucode_prefix or lua_prefix that
    # resolves, no uhttpd-mod-ucode/-lua), so the app offers no LuCI row and no URL leads there. A /luci/
    # that merely answered 200 was once read as "reaches LuCI": it was the dispatcher's source, as a file.
    ok "/travelcat/ index has no LuCI row (no '/luci/' link, no 'Open LuCI')" "$(bcount '/luci/')/$(bcount 'Open LuCI')" 0/0
    bid=$(jq -r .build_id "$root/etc/travelcat/version.json" 2>/dev/null || true)
    ok "/travelcat/ shell assets are build-stamped (cache-bust)" "$(grep -o 'app\.css?v=[0-9]*' "$WORK/body" 2>/dev/null | head -1)/$(grep -o 'app\.js?v=[0-9]*' "$WORK/body" 2>/dev/null | head -1)" "app.css?v=$bid/app.js?v=$bid"
    get /travelcat/js/app.js;           ok "/travelcat/js/app.js [$detail]" "$code" 200
    get /travelcat/icons/icon-192.png;  ok "/travelcat/icons/icon-192.png [$detail]" "$code" 200
    uhttpd_exec_checks ok || :   # under /cgi-bin: tc-api executes, LuCI is LuCI's own page (their lines are theirs)
    get /luci/; loc=$(curl "${res[@]}" -o /dev/null -w '%{redirect_url}' "http://travel.cat:$port/luci/" || true)
    case "$code" in
      404) luci=absent ;;
      301|302|303|307|308) [ "$loc" = "http://travel.cat:$port/travelcat/" ] && luci=redirects-to-app || luci="redirects to '$loc'" ;;
      *) luci="is served" ;;
    esac
    ok "/luci/ is absent or redirects to the app [$detail]$body" \
       "$(case $luci in absent|redirects-to-app) echo ok ;; *) echo "$luci" ;; esac)" ok
  }
  signpost() {  # signpost <OFFLINE|ONLINE> <true|false: walkthrough done> -> "pins=N answers=… page=…": one pass of the
                # DNS worker's own work, with the image's portal code lifted verbatim from tc-state (as uci_apply_defaults
                # is from /etc/init.d/boot) and fed the state the engine publishes. What it writes goes to $RUNBIND —
                # bound as /var/run/travelcat into this sandbox and into uhttpd's, the one tmpfs the two share.
    { echo "STATE_JSON='{\"state\":\"$1\",\"walkthrough_done\":$2}'"; cat "$WORK/http/guest-signpost.sh"; } > "$WORK/http/guest-signpost-run.sh"
    sandbox "$root" "$WORK/http/guest-signpost-run.sh" --unshare-all --bind "$RUNBIND" /var/run/travelcat --bind "$PINSDIR" /tmp/hosts --ro-bind "$WORK/http/lifted-fns.sh" /lifted-fns.sh | tail -n 1
  }
  signpost_checks() {  # the first-run signpost, flipped under this running uhttpd: what uhttpd answers at the probe
                       # paths follows the DNS pins. Each line counts only what happens after its own flip.
    local got page
    got=$(signpost OFFLINE true)
    ok "setup done, offline: the worker pins no probe hostname and puts no answer in the docroot [$got]" "$got" "pins=0 answers=absent page=nopage"
    ok "…and uhttpd answers none of the seven probe paths" "$(probe_answers "$port")" "$PROBE_SILENT"
    got=$(signpost OFFLINE false)
    ok "setup pending, offline: the worker pins the nine probe hostnames and puts the signpost's page where every probe path leads [$got]" \
       "$got" "pins=9 answers=present page=present"
    ok "…and uhttpd answers every probe path with it: a redirect to the path's directory, then the page" "$(probe_answers "$port")" "$PROBE_PINNED"
    page=$(curl -s -L -o "$WORK/body" -w '%{http_code} %{content_type}' --resolve "connectivitycheck.gstatic.com:$port:127.0.0.1" "http://connectivitycheck.gstatic.com:$port/generate_204" || true)
    ok "…and the page a phone's sign-in prompt opens is the one that sends it to the app [$page]" "$(grep -c 'http://travel.cat/' "$WORK/body" 2>/dev/null)" 2
    got=$(signpost ONLINE false)
    ok "online, setup still pending: the worker lifts the pins and takes the page out of the docroot [$got]" "$got" "pins=0 answers=absent page=nopage"
    ok "…and the same uhttpd answers none of the probe paths: the probes pass through — no walled garden" "$(probe_answers "$port")" "$PROBE_SILENT"
  }
  https_checks() {  # <label> [<ca.pem>] — the trusted origin on this cat: chain and name are checked, never -k. With a CA
                    # given, that is what is trusted (a throwaway pair's); without one curl's system store, which on
                    # a real build IS public trust.
    local tag=$1 hca=()
    [ -z "${2:-}" ] || hca=(--cacert "$2")
    local hres=(--resolve "$TLS_DOMAIN:$sport:127.0.0.1" -s "${hca[@]}")   # serve() waited for the listener; nothing here waits again
    hcode() { curl "${hres[@]}" -o /dev/null -w '%{http_code}' "https://$TLS_DOMAIN:$sport$1" || true; }
    hget() { rm -f "$WORK/body"; answer=$(curl "${hres[@]}" -o "$WORK/body" -w '%{http_code} rc=%{exitcode} %{remote_ip}:%{remote_port}' "https://$TLS_DOMAIN:$sport$1" || true)
             code=${answer%% *}; detail=${answer#* }; body=$(bsize); }
    hget /travelcat/;                   ok "$tag: the https listener is up, and the chain + the name verify [$detail]" "$code" 200
    ok "…handing out the cert that is on the cat" "$(echo | openssl s_client -connect "127.0.0.1:$sport" -servername "$TLS_DOMAIN" 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null)" \
                                                 "$(openssl x509 -in "$root/etc/travelcat/tls/fullchain.pem" -noout -fingerprint -sha256)"
    ok "…https /travelcat/ (PWA index) [$detail]" "$code" 200; echo "      $body"
    ok "…the same shell the phone installs from" "$(bcount apple-mobile-web-app-title)" 1
    ok "…manifest + sw reachable" "$(hcode /travelcat/manifest.webmanifest)/$(hcode /travelcat/sw.js)" "200/200"
    hget '/cgi-bin/tc-api?op=state';    ok "…https /cgi-bin/tc-api?op=state [$detail]" "$code" 200
    ok "…executed here too: the body is the state JSON" \
       "$(jq -r 'if type == "object" and has("walkthrough_done") then "state JSON" else "not the state JSON" end' "$WORK/body" 2>/dev/null || echo "not the state JSON")" "state JSON"
  }
 
  RUNBIND=$WORK/http/run; rm -rf "$RUNBIND"; mkdir -p "$RUNBIND"   # the engine's /var/run/travelcat, shared by the sandboxes
  PINSDIR=$WORK/http/tmp-hosts; rm -rf "$PINSDIR"; mkdir -p "$PINSDIR"   # the cat's /tmp/hosts, as persistent across the worker's passes: the pins file lives here
  # The worker's portal functions, lifted on the host from this image's own tc-state — each from its own
  # "name() {" line to its own close, bash -n per function on the host (a one-liner's sed range ran on into the
  # next function and the guest's eval died on "unexpected else", leaving the signpost checks without a reading).
  # dns_reload rides along: portal_pins_assert reloads the resolver when the pins flip, and the guest has the image's own dnsmasq init to do it with
  lift_fns "$root/usr/bin/tc-state" portal_answers_on portal_answers_off portal_pins_present portal_pins_assert dns_reload \
    > "$WORK/http/lifted-fns.sh" || { ok "the worker's portal functions lift from this image's tc-state" lifted broken; bad=$((bad+1)); return 1; }
  cat > "$WORK/http/guest-signpost.sh" <<'EOF'
umask 022; mkdir -p /var/run /var/lock /var/tmp /tmp/.uci; chmod 0700 /tmp/.uci
eval "$(grep -E '^(RUN|DNSMASQ|PINS|PORTAL_[A-Z_]+)=' /usr/bin/tc-state)"   # the names the worker's portal code reads, dns_reload among its functions
eval "$(cat /lifted-fns.sh)"   # the functions, lifted and parsed on the host before this guest ran
STATE=$RUN/state.json; log() { echo "$*" >> "$RUN/signpost.log"; }
mkdir -p "$RUN"; printf '%s\n' "$STATE_JSON" > "$STATE"
state=$(jsonfilter -i "$STATE" -e '@.state')   # as the worker reads it each pass
portal_pins_present && portal_pins_on=1 || portal_pins_on=0   # as the worker starts: it never restarts dnsmasq to learn what it serves
portal_pins_assert
# the pins are the hosts file (DESIGN §2.3: the probe pins are an additional hosts file; uci holds none) — counted there
n=$(cat "$PINS" 2>/dev/null | grep -c "^$PORTAL_PIN_IP ")
echo "pins=$n answers=$([ -e "$PORTAL_ANSWERS" ] && echo present || echo absent) page=$([ -e "$PORTAL_ANSWERS/index.html" ] && echo present || echo nopage)"
EOF
 
  serve || { give_up; return 1; }; http_checks; signpost_checks
  if [ -n "$l" ]; then
    https_checks "the image's own pair" "${TRAVELCAT_SIM_CA:-}"
    stop || return 1
    do_media "$root" "${TRAVELCAT_SIM_CA:-}" || bad=$((bad+1))   # counted, not fatal: the stages after it still tell
    # A pair that has lost its key: https goes off in uci and http never does. (A kept config with no key
    # to load: the stock init would skip https too. tc-tls makes it explicit, and leaves nothing pointing
    # at this directory for a certificate generator to write a self-signed pair into.)
    { guest_lib; echo 'rm -f /etc/travelcat/tls/privkey.pem; /usr/bin/tc-tls configure >/dev/null 2>&1; echo "uci=$(uci -q get uhttpd.main.listen_https)|$(uci -q get uhttpd.main.cert) status=$(/usr/bin/tc-tls status | head -n 1)"'; } > "$WORK/guest-nokey.sh"
    ok "a key that vanished: https off in uci, the pair unprovisioned" "$(run_guest "$root" "$WORK/guest-nokey.sh" | tail -n 1)" "uci=| status=unprovisioned"
    serve || { give_up; return 1; }
    ok "…and the PWA still answers on http" "$(curl --resolve "travel.cat:$port:127.0.0.1" -s -o "$WORK/body" -w '%{http_code}' "http://travel.cat:$port/travelcat/")" 200
    ok "…while the port that served https before refuses" "$(curl --resolve "$TLS_DOMAIN:$sport:127.0.0.1" -s -o /dev/null -w '%{http_code}' --max-time 3 "https://$TLS_DOMAIN:$sport/travelcat/" 2>/dev/null; echo " rc=$?")" "000 rc=7"
    stop || return 1
  else
    ok "a cat with no key: its uhttpd was given no https listener" "$https" "||"
    stop || return 1
    do_media "$root" "" || bad=$((bad+1))
    echo "   the owner's push, exactly as it would reach the cat:"
    sim_push_tls "$root" || bad=$((bad+1))
    serve || { give_up; return 1; }; http_checks
    cat "${TRAVELCAT_SIM_CA:-/dev/null}" "$WORK/tls-sim/pair/ca.pem" > "$WORK/tls-sim/trust.pem"   # both CAs this run made
    https_checks "the pushed pair" "$WORK/tls-sim/trust.pem"
    stop || return 1
    do_media "$root" "$WORK/tls-sim/trust.pem" || bad=$((bad+1))
  fi
  # The config release 202612212208 left behind outlives it: sysupgrade keeps /etc/config, so its eight cgi_prefix
  # list lines rode the first broken unit's own rollback and would ride every later image. Here is that kept file on
  # this image's pristine ROM before its first boot — the way preinit lays a kept archive down; the uci-defaults run
  # on top of it (guest_boot asserts what they leave), and uhttpd is judged on the command its own init script builds.
  echo "== http, a kept config: /etc/config/uhttpd as release 202612212208 wrote it, on this image's first boot"
  kept="$WORK/http-kept/root"
  extract_rootfs "$1" "$kept"
  { guest_lib; cat <<'EOF'
newroot
uci -q delete uhttpd.main.cgi_prefix     # that release's own 65-travelcat-portal: its eight lines, as a cat that booted it keeps them
for p in /cgi-bin /generate_204 /gen_204 /hotspot-detect.html /connecttest.txt /ncsi.txt /success.txt /canonical.html; do
	uci add_list "uhttpd.main.cgi_prefix=$p"
done
uci commit uhttpd
EOF
  } > "$WORK/guest-kept.sh"
  run_guest "$kept" "$WORK/guest-kept.sh"
  r=$(run_guest "$kept" "$WORK/guest-boot.sh" | grep -E '^  FAIL|^RESULT')
  echo "$r" | tail -n 1
  case "$(echo "$r" | tail -n 1)" in *fail=0) ;; *) echo "$r" | grep -E '^  FAIL' | head -n 5; echo "  FAIL the first boot on the kept config is red (above)"; bad=$((bad + 1)) ;; esac
  n=0; uhttpd_exec_proof "$kept" ok || n=$?
  [ "$n" = 0 ] || bad=$((bad + n))
  echo "RESULT http from a kept config: $( [ "$n" = 0 ] && echo all-served || echo "$n failed")"
  echo "RESULT http: $( [ "$bad" -eq 0 ] && echo all-served || echo "$bad failed")"
  [ "$bad" -eq 0 ]
}

do_media() {  # <root> [<ca.pem>] — the Library's files by the image's OWN lighttpd, from the config its own tc-media
              # writes (DESIGN §install): plain http for the app at http://travel.cat or the LAN address, and TLS on
              # the trusted name for the app at its https address — with the pair that is on the cat, so a second
              # <ca.pem> says which CA to trust (as https_checks). No pair: there must be no TLS listener at all.
              # For the bench: lighttpd's drop to `http` (like uhttpd's) and its real LAN address and ports.
  local root=$1 ca=${2:-} conf sim mport sport bad=0 lighttpd_said verdict said
  if [ ! -f "$root/usr/lib/lighttpd/mod_mbedtls.so" ]; then
    echo "  NOTE the Library's media server is not run here: this image predates lighttpd-mod-mbedtls (only this tree's files/ are staged over it)"
    return 0
  fi
  # the Library's scripts as this tree carries them (an image as built predates them): the next build ships these
  cp -f files/usr/bin/tc-media files/usr/bin/tc-tls "$root/usr/bin/"
  echo "== library media: $1's own lighttpd + this tree's tc-media — http as travel.cat$( [ -s "$root/etc/travelcat/tls/privkey.pem" ] && echo " and TLS as $TLS_DOMAIN" )"
  ok() { if [ "$2" = "$3" ]; then echo "  PASS $1 -> $2"; else echo "  FAIL $1 -> $2 (want $3)"; bad=$((bad+1)); fi; }
  printf '/dev/sda1 /srv/media ext4 rw,noatime 0 0\n' > "$WORK/http/media.mounts"
  mkdir -p "$root/srv/media/Photos" "$root/srv/media/.travelcat/tmp"
  printf '{"library":true}\n' > "$root/srv/media/.travelcat/library.json"   # hidden files that are really there, to be refused:
  printf 'part\n' > "$root/srv/media/.travelcat/tmp/staged.part"
  printf 'hidden\n' > "$root/srv/media/Photos/.hidden.txt"
  printf 'x\n' > "$root/srv/media/.dotfile"
  echo iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg== | base64 -d > "$root/srv/media/Photos/a.png"
  printf 'a note\n' > "$root/srv/media/Photos/notes.txt"
  # the config, written by tc-media exactly as on a cat whose stick is mounted
  { guest_lib; cat <<'EOF'
printf 'SimFamily555\n' | /usr/bin/tc-media set-password --stdin >/dev/null 2>&1   # the family login, set the way an owner's cat sets it
TC_SIM_MOUNTS=/tc-sim/mounts /usr/bin/tc-media sync >/dev/null 2>&1
ck "tc-media wrote lighttpd's config for a mounted Library" "$([ -s /etc/lighttpd/lighttpd.conf ] && echo written || echo missing)" written
ck "…with the family login in it: writes are asked for it" "$(grep -c 'auth.require' /etc/lighttpd/lighttpd.conf)" 1
ck "…and lighttpd's own user is there, as on a cat before the stock init script's test: tc-media adds it first" "$(grep -c '^http:' /etc/passwd)" 1
EOF
  } > "$WORK/guest-media.sh"
  sandbox "$root" "$WORK/guest-media.sh" --unshare-all --ro-bind "$WORK/http/media.mounts" /tc-sim/mounts \
    --setenv TC_MEDIA_LIGHTTPD_SETTLE 1 2>&1 | sed 's/^/  /'
  conf=$root/etc/lighttpd/lighttpd.conf; sim=$root/etc/lighttpd/lighttpd.sim.conf
  ok "…:8081, and it loads the TLS module" "$(grep -c 'server.port = 8081' "$conf")/$(grep -c '"mod_mbedtls"' "$conf")" 1/1
  if [ -s "$root/etc/travelcat/tls/privkey.pem" ]; then
    ok "…the TLS listener on :8082 reads the cat's own two files (no copy of the key is made)" \
       "$(grep -c '^\$SERVER\["socket"\] == "192.168.77.1:8082" {$' "$conf")/$(grep -c '^	ssl.engine = "enable"$' "$conf")/$(grep -c '^	ssl.pemfile = "/etc/travelcat/tls/fullchain.pem"$' "$conf")/$(grep -c '^	ssl.privkey = "/etc/travelcat/tls/privkey.pem"$' "$conf")" 1/1/1/1
  else
    ok "…a cat with no pair gets no TLS listener" "$(grep -c 'ssl.engine' "$conf" || true)" 0
  fi
  mport=$(sim_port); sport=$(sim_port)
  media_simconf() {   # the sandbox's copy: loopback and free ports instead of the LAN address and 8081/8082, and no drop to `http`
    sed -e 's/^server\.bind = .*/server.bind = "127.0.0.1"/' -e "s/^server\.port = .*/server.port = $mport/" -e "s/:8082\"/:$sport\"/" \
        -e 's/== "192\.168\.77\.1:/== "127.0.0.1:/' \
        -e '/^server\.username = /d' -e '/^server\.groupname = /d' \
        -e 's#^server\.errorlog = .*#server.errorlog = "/tmp/lighttpd.error.log"#' -e 's#^server\.pid-file = .*#server.pid-file = "/tmp/lighttpd.pid"#' "$conf" > "$sim"
  }
  media_sync() {   # [guest script] — the image's own tc-media writes the config again (its checks printed)
    sandbox "$root" "${1:-$WORK/guest-media.sh}" --unshare-all --ro-bind "$WORK/http/media.mounts" /tc-sim/mounts \
      --setenv TC_MEDIA_LIGHTTPD_SETTLE 1 2>&1 | sed 's/^/  /'
    media_simconf
  }
  media_runs() {   # the image's own lighttpd on the config as it stands -> two lines: "up", or "down" (it exited within
                   # 5 s), and then what it said — a server that is not there has a reason, and the caller compares it
    local i out
    sandbox "$root" "$WORK/guest-media-run.sh" --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try > "$WORK/http/media-probe.log" 2>&1 &
    HTTPD_PID=$!
    for ((i = 0; i < 25; i++)); do kill -0 "$HTTPD_PID" 2>/dev/null || break; sleep 0.2; done
    if kill -0 "$HTTPD_PID" 2>/dev/null; then echo up; else echo down; fi
    kill "$HTTPD_PID" 2>/dev/null || true; wait "$HTTPD_PID" 2>/dev/null || true
    out=$(grep -v -E '^(server\.startup|server\.started|$)' "$WORK/http/media-probe.log" 2>/dev/null | head -n 2 | tr '\n' ';' | cut -c1-400) || true
    echo "${out:-(nothing)}"
  }
  # hidden files on the stick must be refused by the image's own lighttpd, and only by a rule it really applies:
  # the rule was a pattern with a doubled backslash, which lighttpd 1.4.85's parser does not fold — it never matched
  local FAMPW=SimFamily555 DOTS_SERVED="403 403 403 403 403 403 403 200 200 200"
  local dot_paths=(/.travelcat/library.json /.travelcat/tmp/staged.part /Photos/.hidden.txt /.dotfile /dav/.travelcat/library.json /Photos/%2ehidden.txt /Photos/../.travelcat/library.json)
  local open_paths=(/Photos/a.png /dav/Photos/notes.txt '/Photos/a.png?from=/.travelcat')
  media_rules() {   # <base> <curl args…> — every hidden path 403, every open one 200
    local b=$1 p out=""; shift
    for p in "${dot_paths[@]}"; do out+="$(curl "$@" -o /dev/null -w '%{http_code}' "$b$p" 2>/dev/null) "; done
    for p in "${open_paths[@]}"; do out+="$(curl "$@" -o /dev/null -w '%{http_code}' "$b$p" 2>/dev/null) "; done
    echo "${out% }"
  }
  media_login() {   # <tag> <base> <curl args…> — writes without the family login, or with a wrong one: refused; with it: stored
    local tag=$1 b=$2 a w f; shift 2
    rm -f "$root/srv/media/Photos/sim-anon-$tag.txt" "$root/srv/media/Photos/sim-wrong-$tag.txt" "$root/srv/media/Photos/sim-family-$tag.txt"   # a fresh create, every time
    a=$(curl "$@" -o /dev/null -w '%{http_code}' -X PUT --data hello "$b/dav/Photos/sim-anon-$tag.txt" 2>/dev/null)
    w=$(curl "$@" -o /dev/null -w '%{http_code}' -u 'family:nope' -X PUT --data hello "$b/dav/Photos/sim-wrong-$tag.txt" 2>/dev/null)
    f=$(curl "$@" -o /dev/null -w '%{http_code}' -u "family:$FAMPW" -X PUT --data hello "$b/dav/Photos/sim-family-$tag.txt" 2>/dev/null)
    echo "$a $w $f/$( [ "$(cat "$root/srv/media/Photos/sim-family-$tag.txt" 2>/dev/null)" = hello ] && echo stored || echo missing )$( { [ -e "$root/srv/media/Photos/sim-anon-$tag.txt" ] || [ -e "$root/srv/media/Photos/sim-wrong-$tag.txt" ]; } && echo '+leaked' || true )"
  }
  media_plain_checks() {   # the plain listener
    ok "…and hidden files on the stick stay private — directly, under .travelcat, through /dav, with an encoded dot, with a .. — while everything else is served" \
       "$(media_rules "http://travel.cat:$mport" "${m[@]}")" "$DOTS_SERVED"
    ok "…and writes need the family login: none without it or with a wrong one; the family's own is stored" "$(media_login plain "http://travel.cat:$mport" "${m[@]}")" "401 401 201/stored"
  }
  media_get() {   # <curl args…> <url> — one request from the host while the image's own lighttpd serves the sandbox copy: the status
    local url=${!#} out=000
    local -a cargs=("${@:1:$# - 1}")
    sandbox "$root" "$WORK/guest-media-run.sh" --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try > "$WORK/http/media-probe.log" 2>&1 &
    HTTPD_PID=$!
    serve_wait "$WORK/http/media-probe.log" 300 "$url" "${cargs[@]}" 1>&2 && out=$(curl "${cargs[@]}" -o "$WORK/body" -w '%{http_code}' "$url" 2>/dev/null || true)   # the reason goes to stderr: this runs in a substitution
    kill "$HTTPD_PID" 2>/dev/null || true; wait "$HTTPD_PID" 2>/dev/null || true
    echo "$out"
  }
  media_simconf
  # lighttpd's own config test, asked of the sandbox copy: the real one drops to `http`, which an unprivileged sandbox cannot
  echo 'mkdir -p /var/tmp; lighttpd -tt -f /etc/lighttpd/lighttpd.sim.conf >/dev/null 2>&1; echo "tt rc=$?"' > "$WORK/guest-media-tt.sh"
  ok "that config loads in the image's own lighttpd: every module it names is in the image" "$(sandbox "$root" "$WORK/guest-media-tt.sh" --unshare-all 2>&1 | sed -n 's/^tt rc=//p')" 0
  # /var/tmp: a cat's tmpfs has it; the sandbox's does not, and lighttpd checks its upload directories once per listener
  echo "mkdir -p /var/tmp 2>/dev/null; exec /usr/sbin/lighttpd -D -f /etc/lighttpd/lighttpd.sim.conf" > "$WORK/guest-media-run.sh"
  sandbox "$root" "$WORK/guest-media-run.sh" --ro-bind "$WORK/http/media.mounts" /tc-sim/mounts \
    --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try > "$WORK/http/media.log" 2>&1 &
  HTTPD_PID=$!; trap 'kill ${HTTPD_PID:-0} 2>/dev/null || true' EXIT
  local m=(--resolve "travel.cat:$mport:127.0.0.1" -s) t=(--resolve "$TLS_DOMAIN:$sport:127.0.0.1" -s)
  [ -z "$ca" ] || t+=(--cacert "$ca")
  serve_wait "$WORK/http/media.log" 300 "http://travel.cat:$mport/Photos/a.png" "${m[@]}" || { sim_stop "$mport" "$sport"; return 1; }
  ok "the app at http://travel.cat gets a Library photo from :8081" "$(curl "${m[@]}" -o "$WORK/body" -w '%{http_code} %{content_type}' "http://travel.cat:$mport/Photos/a.png")" "200 image/png"
  ok "…byte for byte the file on the stick" "$(cmp -s "$WORK/body" "$root/srv/media/Photos/a.png" && echo same || echo differs)" same
  ok "…a Range request is answered, as a video seek asks" "$(curl "${m[@]}" -H 'Range: bytes=0-7' -o /dev/null -w '%{http_code}' "http://travel.cat:$mport/Photos/a.png")" 206
  # the probe tc-media judges the endpoint by, asked of the image's own lighttpd: the product's own function with
  # nothing changed but the port. lighttpd 1.4.85 answers a PROPFIND only with a Depth header — 403 without one,
  # on any folder — so a probe that sends none marks a serving WebDAV as down (the cat showed webdav:false for it)
  { echo 'lan_ip() { echo 127.0.0.1; }'; sed -n '/^webdav_answers()/,/^}/p' "$root/usr/bin/tc-media" | sed "s/:8081\\//:$mport\\//"; echo 'webdav_answers; echo "probe rc=$?"'; } > "$WORK/guest-probe.sh"
  # the same sandbox flags as the server's: the network stays the host's, or loopback would not reach it
  ok "…and the probe tc-media judges the WebDAV endpoint by is answered by the image's own lighttpd" "$(sandbox "$root" "$WORK/guest-probe.sh" --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try 2>&1 | sed -n 's/^probe rc=//p')" 0
  media_plain_checks
  sim_stop "$mport" || return 1
  echo "        lighttpd said: $(grep -v -E '^(server\.startup|server\.started|$)' "$WORK/http/media.log" 2>/dev/null | head -n 2 | tr '\n' ';' | cut -c1-160)"
  if [ -s "$root/etc/travelcat/tls/privkey.pem" ]; then
    sandbox "$root" "$WORK/guest-media-run.sh" --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try > "$WORK/http/media-tls.log" 2>&1 &
    HTTPD_PID=$!; trap 'kill ${HTTPD_PID:-0} 2>/dev/null || true' EXIT
    serve_wait "$WORK/http/media-tls.log" 300 "https://$TLS_DOMAIN:$sport/Photos/a.png" "${t[@]}" || { sim_stop "$mport" "$sport"; return 1; }
    ok "the app at its https address gets the same photo over TLS: chain and name verified, never -k" "$(curl "${t[@]}" -o "$WORK/body" -w '%{http_code} %{content_type}' "https://$TLS_DOMAIN:$sport/Photos/a.png")" "200 image/png"
    ok "…byte for byte" "$(cmp -s "$WORK/body" "$root/srv/media/Photos/a.png" && echo same || echo differs)" same
    ok "…with the certificate that is on the cat" "$(echo | openssl s_client -connect "127.0.0.1:$sport" -servername "$TLS_DOMAIN" 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null)" \
                                                 "$(openssl x509 -in "$root/etc/travelcat/tls/fullchain.pem" -noout -fingerprint -sha256)"
    ok "…a text file too (the frame that previews it)" "$(curl "${t[@]}" -o "$WORK/body" -w '%{http_code}' "https://$TLS_DOMAIN:$sport/Photos/notes.txt")" 200
    ok "…and hidden files on the stick stay private over TLS too" "$(media_rules "https://$TLS_DOMAIN:$sport" "${t[@]}")" "$DOTS_SERVED"
    ok "…and writes over TLS need the family login as well" "$(media_login tls "https://$TLS_DOMAIN:$sport" "${t[@]}")" "401 401 201/stored"
    sim_stop "$mport" "$sport" || return 1
    echo "        lighttpd said: $(grep -v -E '^(server\.startup|server\.started|$)' "$WORK/http/media-tls.log" 2>/dev/null | head -n 2 | tr '\n' ';' | cut -c1-160)"
  else
    sandbox "$root" "$WORK/guest-media-run.sh" --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try > "$WORK/http/media-tls.log" 2>&1 &
    HTTPD_PID=$!; trap 'kill ${HTTPD_PID:-0} 2>/dev/null || true' EXIT
    serve_wait "$WORK/http/media-tls.log" 200 "http://travel.cat:$mport/Photos/a.png" "${m[@]}" || { sim_stop "$mport"; return 1; }
    ok "…and while there is no pair, :8081 serves the plain app all the same" "$(curl "${m[@]}" -o /dev/null -w '%{http_code}' "http://travel.cat:$mport/Photos/a.png")" 200
    media_plain_checks
    sim_stop "$mport" || return 1
  fi
  if [ -n "$ca" ] && [ -s "$root/etc/travelcat/tls/privkey.pem" ]; then   # the throwaway pair this run pushed — never the
    local keep=$WORK/http/fullchain.keep key=$WORK/http/privkey.keep pair=$root/etc/travelcat/tls   # real one: a pair lighttpd cannot serve
    cp "$pair/fullchain.pem" "$keep"; cp "$pair/privkey.pem" "$key"
    printf -- '-----BEGIN CERTIFICATE-----\nnot a real certificate\n-----END CERTIFICATE-----\n' > "$pair/fullchain.pem"
    printf 'not a key at all\n' > "$pair/privkey.pem"   # present: two files with the right first lines, nothing lighttpd could load
    media_sync
    ok "a pair that is only present gets no TLS listener: tc-tls verify does not vouch for it" "$(grep -c 'ssl.engine' "$conf" || true)" 0
    ok "…and :8081 serves the plain app all the same" "$(media_get "${m[@]}" "http://travel.cat:$mport/Photos/a.png")" 200
    cp "$keep" "$pair/fullchain.pem"; cp "$key" "$pair/privkey.pem"
    printf -- '-----BEGIN CERTIFICATE-----\nnot a certificate at all\n-----END CERTIFICATE-----\n' >> "$pair/fullchain.pem"   # a good pair whose chain file ends in a block that is no certificate
    media_sync
    ok "a good pair tc-tls verifies, but with a chain lighttpd cannot load: the listener is written (nothing here could know)" "$(grep -c 'ssl.engine' "$conf" || true)" 1
    said=$(media_runs); verdict=${said%%$'\n'*}; lighttpd_said=${said#*$'\n'}   # it ran in a substitution: the reason comes back on stdout
    ok "…and lighttpd 1.4.85 goes down on it — which would take :8081 with it, because its plugins refused the pair" \
       "$verdict: $(grep -c -E 'plugins failed|Going down' <<<"$lighttpd_said")" "down: 1"
    echo "        lighttpd said: $lighttpd_said"
    { echo 'mkdir -p /var/run/travelcat; cat /etc/travelcat/tls/fullchain.pem /etc/travelcat/tls/privkey.pem | sha256sum | cut -d " " -f1 > /var/run/travelcat/media.tlsbad'; cat "$WORK/guest-media.sh"; } > "$WORK/guest-media-refused.sh"
    media_sync "$WORK/guest-media-refused.sh"   # ^ the stamp cmd_sync writes once the daemon it started on that pair is gone
    ok "…so once lighttpd has refused it, the config is written without the listener — :8081 serves again" \
       "$(grep -c 'ssl.engine' "$conf" || true)/$(media_get "${m[@]}" "http://travel.cat:$mport/Photos/a.png")" 0/200
    cp "$keep" "$pair/fullchain.pem"
  fi
  echo "RESULT library media: $( [ "$bad" -eq 0 ] && echo served || echo "$bad failed")"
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
    port=$(sim_port)   # dropbear binds it inside its sandbox: the same rule as every sim's own server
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
BAD=0
if [ "${1:-}" = selftest ]; then sim_selftest; exit $?; fi   # no namespace, no qemu: the sims' port rules, on this host as it is
sim_prologue "$@"
case "${1:-all}" in
  boot)    [ $# -ge 2 ] || { echo "usage: $0 boot <image> [identity.tar.gz]" >&2; exit 2; }
           mkdir -p "$WORK"; prepare_inputs; do_boot "$(basename "$2" .bin)" "$2" "${3:-}" ;;
  validate) [ $# -ge 2 ] || { echo "usage: $0 validate <image>..." >&2; exit 2; }
           mkdir -p "$WORK"; do_validate "${@:2}" ;;
  http)    mkdir -p "$WORK"; prepare_inputs; do_http "${2:-$A}" ;;
  ownerlogin) mkdir -p "$WORK"; if [ $# -ge 2 ]; then do_ownerlogin "${@:2}"; else do_ownerlogin "$A" "$B" "$G"; fi ;;
  public-identity) mkdir -p "$WORK"; prepare_inputs; do_identity_profiles ;;
  identity-tool) mkdir -p "$WORK"; do_identity_tool ;;
  all)
    mkdir -p "$WORK"; prepare_inputs
    sim_selftest || BAD=$((BAD+1))   # the rules every stand-alone server below is started under
    do_boot unit-A "$A" || BAD=$((BAD+1))
    do_boot unit-B "$B" || BAD=$((BAD+1))
    do_boot generic "$G" || BAD=$((BAD+1))
    do_boot generic-plus-identity-A "$G" /images/travelcat-identity-A.tar.gz || BAD=$((BAD+1))
    do_stock "$G" || BAD=$((BAD+1))
    do_identity_profiles || BAD=$((BAD+1))
    do_identity_tool || BAD=$((BAD+1))
    echo "== reboot: unit-A"
    guest_reboot > "$WORK/guest-reboot.sh"
    run_guest "$WORK/unit-A/root" "$WORK/guest-reboot.sh" || BAD=$((BAD+1))
    do_validate "$A" "$B" "$G" "$REF" || BAD=$((BAD+1))
    do_http "$A" || BAD=$((BAD+1))
    do_http "$G" || BAD=$((BAD+1))   # the channel image: http only, then https once the owner's push lands
    do_ownerlogin "$A" "$B" "$G" || BAD=$((BAD+1))
    # the signpost's wiring must be PROVED by some boot in this run, never merely untested: a whole
    # suite over ROMs that predate the feature used to go green while proving nothing about it
    if [ -L files/www/generate_204 ] && [ "${PORTAL_EXERCISED:-0}" != 1 ]; then
      echo "  FAIL the tree carries the first-run signpost but no boot in this run proved its wiring — every image here predates it; prove against a current-tree image"
      BAD=$((BAD + 1))
    fi
    echo "== simulation: $([ "$BAD" -eq 0 ] && echo GREEN || echo "$BAD step(s) FAILED")"
    [ "$BAD" -eq 0 ]
    ;;
  *) echo "usage: $0 [boot <image> [identity.tar.gz] | validate <image>... | http <image> | ownerlogin [image...] | public-identity | selftest | all]" >&2; exit 2 ;;
esac
fi
