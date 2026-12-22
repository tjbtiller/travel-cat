#!/usr/bin/env bash
# build-image.sh — assemble Travel Cat firmware with the official OpenWrt ImageBuilder.
#
# One recipe, three images (all in images/, gitignored):
#   A        per-unit image, identity in ROM: re-arms after ANY reset (the product image)
#   B        same, for the other unit
#   generic  the channel image: the generic public identity in ROM (Travel Cat / Unit A express /
#            unit-a) as unit.conf + identity-override.conf, always. A kept/real unit.conf wins over
#            it, so a unit adopting this image by OTA keeps its name. A cat flashed with it cold
#            boots generic; its identity tar re-arms it only until a reset (NOT reset-proof):
#              sysupgrade -n -f travelcat-identity-<A|B>.tar.gz <generic image>
#
# The trusted https origin (DESIGN §install, tools/tls-lib.sh): every image carries the cert; the
# private key rides ONLY a real-identity image (A, B) — local, flashed by cable, never uploaded
# (the publish guard refuses it). A public-identity build (generic, --public-identity) carries no
# key and serves https once a pair is on the cat: kept across an upgrade, or pushed with
# tools/tls-push.sh. Both are checked on the built image, not only on the overlay.
#
# Usage: tools/build-image.sh [--public-identity] [--stage-only] [--no-proof] [A|B|generic|all]
#   default target: all. --public-identity (or TC_PUBLIC_IDENTITY=1) bakes the generic public
#   identity (Travel Cat / Unit A express / unit-a, or B) into the A/B builds too, without
#   touching identities/unit-*.json; accents are preserved from the local identity when present.
#   --stage-only builds just build/overlay-<unit> for inspection/tests (no ImageBuilder run, no
#   images/ changes).
# Needs: make curl tar zstd jq sha256sum; network for the ImageBuilder + package indexes.
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/tls-lib.sh                    # the trusted origin's pair: the cert in every image, the key in a real-identity ROM only
PUBLIC_IDENTITY=${TC_PUBLIC_IDENTITY:-0}
STAGE_ONLY=0

OPENWRT=25.12.6
TARGET=ramips/mt76x8
PROFILE=cudy_tr1200-v1
# DESIGN-named components + what the overlay itself needs (jq for tc-api, curl for the
# probe/speed chip and the blocklist/VPN fetchers). travelmate pulls neither dnsmasq-full
# nor coreutils-nohup. wireguard-tools + kmod-wireguard give the VPN profiles their netifd
# wireguard proto (pulls ip-tiny + crypto/udptunnel kmods: ~215 KB compressed total).
# USB extroot + Tailscale prerequisites (docs/EXTROOT-TAILSCALE.md §1/§6, ~1.28 MiB):
# block-mount lives in the target ramips/mt76x8 index (not mipsel_24kc) — the ImageBuilder
# resolves all target/feed indexes for PACKAGES. kmod-tun is baked so Tailscale never
# needs a kernel module on the stick; tailscale/adguardhome stay on extroot (too big for
# the 15.5 MiB firmware partition). files/etc/config/fstab bakes option (a): a label
# fallback so the first boot after a keep-config sysupgrade mounts the labelled stick.
# Library MVP (docs/EXTRAS-STORAGE-MUSIC.md): SMB (ksmbd+wsdd2), WebDAV/Range HTTP
# (lighttpd + webdav_min), DLNA (minidlna + libffmpeg-mini pinned so the virtual
# libffmpeg cannot pull libffmpeg-full). All baked into ROM, started only by tc-media.
# lighttpd-mod-auth + -authn_file: the generated conf loads mod_auth/mod_authn_file (WebDAV writes
# need the family password); without them lighttpd refuses to start at all (bench session 15).
# lighttpd-mod-mbedtls (18,310 B apk / 37,739 B installed; the three mbedtls libraries it links are
# already in the image through libmbedtls21): the Library's TLS listener (docs/DESIGN.md §install).
# Of lighttpd's TLS modules it is the only one that brings no library of its own: -openssl needs
# libopenssl3 (1.76 MB apk, 4.58 MB installed), and -gnutls, -nss and -wolfssl each need their own.
PACKAGES="travelmate https-dns-proxy jq curl uhttpd uhttpd-mod-ubus luci luci-app-travelmate luci-app-https-dns-proxy wireguard-tools kmod-wireguard block-mount e2fsprogs kmod-usb-storage kmod-usb-storage-uas kmod-fs-ext4 kmod-tun sfdisk ksmbd-server kmod-fs-ksmbd wsdd2 lighttpd lighttpd-mod-auth lighttpd-mod-authn_file lighttpd-mod-mbedtls lighttpd-mod-webdav_min minidlna libffmpeg-mini-any"

BASE="https://downloads.openwrt.org/releases/$OPENWRT/targets/$TARGET"
IB_FILE="openwrt-imagebuilder-$OPENWRT-ramips-mt76x8.Linux-x86_64.tar.zst"
IB_DL=imagebuilder/dl
IB_DIR=imagebuilder/ib
BUILD=build
OUT=images

ensure_imagebuilder() {
  [ -f "$IB_DIR/Makefile" ] && return
  echo "== staging ImageBuilder $OPENWRT"
  mkdir -p "$IB_DL"
  curl -fsSL --retry 3 -o "$IB_DL/sha256sums" "$BASE/sha256sums"
  [ -f "$IB_DL/$IB_FILE" ] || curl -fL --retry 3 -o "$IB_DL/$IB_FILE" "$BASE/$IB_FILE"
  ( cd "$IB_DL" && grep -F " *$IB_FILE" sha256sums | sha256sum -c - )
  rm -rf "$IB_DIR" "$IB_DIR.tmp"
  mkdir "$IB_DIR.tmp"
  tar --zstd -xf "$IB_DL/$IB_FILE" -C "$IB_DIR.tmp" --strip-components=1
  mv "$IB_DIR.tmp" "$IB_DIR"
}

public_identity_values() {   # <A|B> -> PI_CAT/PI_SSID/PI_HOST/PI_ACCENT (accent stays from the local identity)
  local unit=$1 accent=""
  PI_CAT="Travel Cat"
  case "$unit" in
    A) PI_SSID="Unit A express"; PI_HOST="unit-a"; PI_ACCENT="marmalade" ;;
    B) PI_SSID="Unit B express"; PI_HOST="unit-b"; PI_ACCENT="honey" ;;
    *) echo "no public identity for unit '$unit'" >&2; return 1 ;;
  esac
  # No support contact in a public-identity build: that image is uploaded, and who to ask is the
  # owner's own name and number. A cat keeps its real unit.conf/unit.json across an upgrade to it
  # (keep.d/travelcat), so a named cat stays named; an unnamed one says "the person who gave you
  # Travel Cat" (docs/DESIGN.md §5).
  PI_SUPPORT=""
  if [ -s "identities/unit-$unit.json" ]; then
    accent=$(jq -r '.accent // empty' "identities/unit-$unit.json" 2>/dev/null || true)
    [ -z "$accent" ] || PI_ACCENT=$accent
  fi
}

# stage_overlay <dir> <A|B|generic>
stage_overlay() {
  local dir=$1 unit=$2 pub=$PUBLIC_IDENTITY
  if [ "$unit" = generic ]; then pub=1; unit=A; fi   # the generic image is the channel build: always the public identity
  rm -rf "$dir"
  mkdir -p "$dir/www/travelcat" "$dir/srv/media"
  cp -a files/. "$dir/"
  cp -a web/. "$dir/www/travelcat/"          # PWA is served from /www/travelcat (DESIGN §7)
  # Root access is key-only (files/etc/uci-defaults/63-travelcat-root): an image with no owner key
  # would have no way in as root at all.
  grep -q -E '^(ssh|ecdsa)-[A-Za-z0-9@.-]+ [A-Za-z0-9+/=]+' "$dir/etc/travelcat/owner-ssh.pubkey" 2>/dev/null \
    || { echo "files/etc/travelcat/owner-ssh.pubkey carries no public key — the image would have no root access" >&2; exit 1; }
  # This firmware's dropbear verifies RSA keys only: an ed25519/ecdsa-only list leaves no way in.
  grep -q '^ssh-rsa ' "$dir/etc/travelcat/owner-ssh.pubkey" 2>/dev/null \
    || { echo "files/etc/travelcat/owner-ssh.pubkey has no ssh-rsa key — add one (dropbear verifies RSA only)" >&2; exit 1; }
  # The trusted origin's pair: the cert, and the key only in a real-identity image (which is never
  # uploaded). A missing, expired or mismatched pair fails the build here, never uhttpd on the cat.
  if [ "$pub" = 1 ]; then tls_stage "$dir" 0; else tls_stage "$dir" 1; fi
  # Cache-bust the shell per build: uhttpd serves static files with no Cache-Control and
  # squashfs mtimes are fixed, so a phone can keep an older app.js across reflashes unless
  # the asset URL changes. __BUILD_ID__ is stamped here so HTML reloads fetch the new JS/CSS.
  sed -i "s/__BUILD_ID__/$BUILD_ID/g" "$dir/www/travelcat/index.html" "$dir/www/travelcat/sw.js"
  # OTA (docs/OTA.md): the release key's public half and this build's stamp are the image's own
  # (never carried over by an upgrade, see files/lib/upgrade/keep.d/travelcat).
  mkdir -p "$dir/etc/travelcat"
  install -m 644 keys/ota.pubkey "$dir/etc/travelcat/ota.pubkey"
  stamp_version "$dir"
  if [ "$pub" = 1 ]; then
    public_identity_values "$unit"
    # The generic public identity plus a plain fallback override read first by the identity
    # hooks; an existing/kept unit.conf wins over it. Local identities/ stay real.
    printf "TC_UNIT=%s\nTC_CAT_NAME='%s'\nTC_SSID='%s'\nTC_HOSTNAME='%s'\nTC_SUPPORT='%s'\n" \
      "$unit" "$PI_CAT" "$PI_SSID" "$PI_HOST" "$PI_SUPPORT" > "$dir/etc/travelcat/unit.conf"
    {
      echo "# public-identity build override fallback (read before unit.conf; a kept unit.conf wins)"
      printf "TC_UNIT=%s\nTC_CAT_NAME='%s'\nTC_SSID='%s'\nTC_HOSTNAME='%s'\nTC_SUPPORT='%s'\n" \
        "$unit" "$PI_CAT" "$PI_SSID" "$PI_HOST" "$PI_SUPPORT"
    } > "$dir/etc/travelcat/identity-override.conf"
    jq -n --arg unit "$unit" --arg cat "$PI_CAT" --arg ssid "$PI_SSID" --arg host "$PI_HOST" --arg accent "$PI_ACCENT" \
      --arg support "$PI_SUPPORT" \
      '{travelcat_unit_v1_marker: true, unit: $unit, cat_name: $cat, ssid: $ssid, hostname: $host, accent: $accent,
        support: $support}' > "$dir/etc/travelcat/unit.json"
    chmod 600 "$dir/etc/travelcat/unit.conf" "$dir/etc/travelcat/unit.json" "$dir/etc/travelcat/identity-override.conf"
  else
    install -m 600 "identities/unit-$unit.conf" "$dir/etc/travelcat/unit.conf"
    # identities/ carry no root_password (no root password exists — SSH is key-only, FLASH-CHEAT §4); strip any legacy field
    jq 'del(.root_password)' "identities/unit-$unit.json" > "$dir/etc/travelcat/unit.json"
    chmod 600 "$dir/etc/travelcat/unit.json"
  fi
}

# BUILD_ID orders releases: UTC to the minute, so every image built by one run of this script
# carries the same number and no two runs share one (docs/OTA.md). TC_BUILD_ID overrides it.
BUILD_ID=${TC_BUILD_ID:-$(date -u +%Y%m%d%H%M)}

stamp_version() {   # <dir> -> /etc/travelcat/version.json: what tc-ota compares and the PWA shows
  local dirty=""
  [ -z "$(git status --porcelain --untracked-files=no 2>/dev/null)" ] || dirty=-dirty
  [[ $BUILD_ID =~ ^[0-9]{12}$ ]] || { echo "BUILD_ID must be 12 digits (UTC yyyymmddHHMM): '$BUILD_ID'" >&2; exit 1; }
  jq -n --arg v "$(cat VERSION)" --argjson b "$BUILD_ID" \
        --arg c "$(git rev-parse --short HEAD 2>/dev/null || echo unknown)$dirty" --arg o "$OPENWRT" \
        --arg d "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{product: "travel-cat", version: $v, build_id: $b, commit: $c, openwrt: $o,
          target: "ramips/mt76x8", profile: "cudy_tr1200-v1", date: $d}' > "$dir/etc/travelcat/version.json"
}

build_one() {
  local unit=$1 stage="$BUILD/overlay-$1" bin="$BUILD/out-$1" ident=$1
  # "unit-A"/"unit-B" on purpose: the two images differ only by identity and must
  # never be told apart by memory. Profile is in the image metadata (board: cudy_tr1200-v1).
  local name="travelcat-$OPENWRT-unit-$1-sysupgrade" pub=$PUBLIC_IDENTITY
  if [ "$unit" = generic ]; then pub=1; fi
  if [ "$unit" != generic ] && { [ ! -s "identities/unit-$unit.conf" ] || [ ! -s "identities/unit-$unit.json" ]; }; then
    echo "identities/unit-$unit.{conf,json} missing — run tools/gen-identity.sh first" >&2
    exit 1
  fi
  echo "== building $unit"
  stage_overlay "$stage" "$unit"
  rm -rf "$bin"
  make -C "$IB_DIR" image PROFILE="$PROFILE" PACKAGES="$PACKAGES" \
       FILES="$PWD/$stage" BIN_DIR="$PWD/$bin"
  mkdir -p "$OUT"
  cp "$bin/"*-squashfs-sysupgrade.bin "$OUT/$name.bin"
  cp "$bin/"*.manifest "$OUT/$name.manifest"
  if [ "$pub" = 1 ]; then
    # a public-identity image is publishable: the image itself carries no private key, whatever
    # found its way into the squashfs
    tls_assert_no_privkey "$OUT/$name.bin"
  else
    # a real-identity ROM is this cat's https from its first boot: exactly its TLS key, beside the cert
    tls_assert_pair_baked "$OUT/$name.bin"
    chmod 600 "$OUT/$name.bin"   # it holds the private key: a local file, for a cable
    rm -rf "$bin"                # and the build tree keeps no second copy of it
  fi
  if [ "$ident" != generic ]; then
    # identity tar for `sysupgrade -f` onto the generic image; byte-reproducible like the image
    tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner -cf - \
        -C "$stage" etc/travelcat/unit.conf etc/travelcat/unit.json | gzip -n -9 > "$OUT/travelcat-identity-$unit.tar.gz"
  fi
  echo "   $(stat -c '%s' "$OUT/$name.bin") bytes  $OUT/$name.bin"
}

# official 25.12.6 images for the stock->OpenWrt hops, verified against the release's sha256sums
ensure_upstream() {
  local f
  mkdir -p "$OUT/upstream"
  [ -s "$OUT/upstream/upstream-sha256sums" ] || curl -fsSL --retry 3 -o "$OUT/upstream/upstream-sha256sums" "$BASE/sha256sums"
  for f in openwrt-$OPENWRT-ramips-mt76x8-$PROFILE-squashfs-sysupgrade.bin \
           openwrt-$OPENWRT-ramips-mt76x8-$PROFILE-initramfs-kernel.bin; do
    [ -s "$OUT/upstream/$f" ] || curl -fL --retry 3 -o "$OUT/upstream/$f" "$BASE/$f"
  done
  ( cd "$OUT/upstream" && sha256sum -c upstream-sha256sums --ignore-missing --quiet )
}

targets=all
while [ $# -gt 0 ]; do
  case "$1" in
    --public-identity) PUBLIC_IDENTITY=1 ;;
    --stage-only) STAGE_ONLY=1 ;;
    --no-proof) NO_PROOF=1 ;;
    all|A|B|generic) targets=$1 ;;
    *) echo "usage: $0 [--public-identity] [--stage-only] [--no-proof] [A|B|generic|all]" >&2; exit 2 ;;
  esac
  shift
done
case "$PUBLIC_IDENTITY" in
  1|true|TRUE|yes|on) PUBLIC_IDENTITY=1 ;;
  ''|0|false|FALSE|no|off) PUBLIC_IDENTITY=0 ;;
  *) echo "TC_PUBLIC_IDENTITY must be 1 or 0" >&2; exit 2 ;;
esac
case "$targets" in
  all) list="A B generic" ;;
  A|B|generic) list=$targets ;;
esac
if [ "$STAGE_ONLY" = 1 ]; then
  for t in $list; do
    [ "$t" = generic ] || [ "$PUBLIC_IDENTITY" = 1 ] || { [ -s "identities/unit-$t.conf" ] && [ -s "identities/unit-$t.json" ]; } || {
      echo "identities/unit-$t.{conf,json} missing — run tools/gen-identity.sh first" >&2; exit 1; }
    [ ! "$PUBLIC_IDENTITY" = 1 ] || [ -s "identities/unit-$t.json" ] || [ "$t" = generic ] || {
      echo "identities/unit-$t.json missing — public identity needs its accent" >&2; exit 1; }
    stage_overlay "$BUILD/overlay-$t" "$t"
    echo "== staged $t -> $BUILD/overlay-$t (public_identity=$PUBLIC_IDENTITY)"
  done
  exit 0
fi
ensure_imagebuilder
ensure_upstream
for t in $list; do build_one "$t"; done
( cd "$OUT" && sha256sum travelcat-* > SHA256SUMS )
echo "== $OUT/SHA256SUMS"
cat "$OUT/SHA256SUMS"

# ---- the proof -------------------------------------------------------------------------------------------
# One proof per shipped artifact: the FULL matrix runs on the images this run built, exactly
# once, and the result plus the image sha256s is build/proof/<build-id>.json. tools/publish-ota
# requires that receipt (and verifies the images on disk still hash-match it) instead of
# re-running suites — a publish without a matching green receipt is refused. The dev loop never
# comes through here: edit -> tools/dev/push.sh, land -> tools/dev/land.sh; only a release builds.
if [ "${NO_PROOF:-0}" != 1 ]; then
  mkdir -p build/proof
  body=build/proof/.$BUILD_ID.body.json
  echo "== full matrix on the built images (one proof: build/proof/$BUILD_ID.json)"
  t_proof=$SECONDS
  if [ -x tools/dev/verify.sh ]; then
    # the tiered verifier's full tier (perf/sim-fast's slot wrapper parallelizes inside); the
    # artifact is the HEAD tree, so the receipt names it rather than "the last commit". It writes
    # the check entries; the receipt around them is assembled below, as for the direct suites.
    tools/dev/verify.sh --full --base "$(git rev-parse HEAD)" --head "$(git rev-parse HEAD)" --receipt "$body"
    jq -c '.checks[]' "$body" > "$body.checks"
    rm -f "$body"
  else
    # the suites directly, behind one flock, until perf/sim-fast lands
    # per-suite lock, taken with --close: the suite and its guests NEVER inherit the lock's
    # file description, so an orphaned guest cannot hold the proof lock after the run.
    # Every suite runs once (+ one red-scenario rerun) even if an earlier suite is red: the
    # receipt reports every red, so one flake never leaves the other suites unobserved.
    # Both attempts are kept with stderr (2>&1): a sim's guest says on stderr why a server is
    # not there — uhttpd's `bind(): Address in use` — and the first attempt's log was stdout only
    # (build 202612212208: eleven 000s, and nothing in that log naming their cause).
    : > "$body.checks"
    mkdir -p "build/proof-logs/$BUILD_ID"
    for check in "firstboot:tools/simulate-firstboot.sh all" \
                 "tcstate:tools/simulate-tcstate.sh" \
                 "ota:tools/simulate-ota.sh" \
                 "web:node tools/simulate-web.mjs" \
                 "e2e:tools/e2e/selftest-abort.sh"; do
      name=${check%%:*}; cmd=${check#*:}
      echo "== proof check: $name"
      t_c=$SECONDS; rc=0
      out=$(flock --close -w 3600 "$PWD/build/.tc-fullproof.lock" sh -c "$cmd </dev/null 2>&1") || rc=$?   # the suite's exit code is the truth; one that cannot run is red
      printf '%s\n' "$out" > "build/proof-logs/$BUILD_ID/$name.1.log"; tail -3 "build/proof-logs/$BUILD_ID/$name.1.log"
      # the receipt entry: rc, best-effort counts (null when absent), ok = rc == 0 — parsing
      # can never be fatal (tools/dev/proof-check.sh; a count-less summary once killed this step)
      entry=$(tools/dev/proof-check.sh "$name" "$rc" "$((SECONDS - t_c))" <<<"$out" | jq -c '. + {decided: "first"}')
      if [ "$rc" -ne 0 ]; then
        # one timing flake costs one rerun OF THE FAILED SCENARIOS ONLY (the suite's own RESULT
        # lines name them; a suite without RESULT lines reruns whole), never the whole matrix —
        # the rerun decides, and the receipt records both attempts. The suite list continues:
        # every suite runs, every red is reported.
        # WHICH stages failed, and WHICH a simulator takes, is tools/dev/proof-rerun.sh's one answer (its
        # extraction is never fatal: a red suite that names no RESULT line once ended this step under set -e)
        mapfile -t failed < <(tools/dev/proof-rerun.sh --failed <<<"$out")
        rc_cmd=$(tools/dev/proof-rerun.sh "$name" "$cmd" ${failed[@]+"${failed[@]}"})
        case $name in firstboot) what="the whole suite (stages: ${failed[*]:-none} — a firstboot stage cannot be rerun alone)" ;; *) what="${failed[*]:-the whole suite}" ;; esac
        echo "== $name red (rc $rc) — one rerun of: $what"
        t_r=$SECONDS; rc=0
        out=$($rc_cmd 2>&1 </dev/null) || rc=$?
        printf '%s\n' "$out" > "build/proof-logs/$BUILD_ID/$name.2.log"; tail -3 "build/proof-logs/$BUILD_ID/$name.2.log"
        entry=$(jq -cn --argjson e "$entry" --argjson e2 "$(tools/dev/proof-check.sh "$name" "$rc" "$((SECONDS - t_r))" <<<"$out")" \
          '$e + {first: {rc: $e.rc, pass: $e.pass, fail: $e.fail}, rerun: {rc: $e2.rc, pass: $e2.pass, fail: $e2.fail, seconds: $e2.seconds}, decided: "rerun", ok: $e2.ok}')
        [ "$rc" -eq 0 ] && echo "== $name green on the rerun — a timing flake, both attempts in the receipt"
      fi
      printf '%s\n' "$entry" >> "$body.checks"
      [ "$rc" -eq 0 ] || echo "FULL MATRIX RED on $name (rc $rc, rerun also red) — logs: build/proof-logs/$BUILD_ID/$name.{1,2}.log" >&2
    done
  fi
  # the receipt around those entries — tier, ok (every suite's exit code was 0, a red suite after
  # its scenario rerun included), build id, commit, every built image's sha256 — is assembled in
  # ONE place, on the entries as recorded; a red set writes none and stops the build there
  read -r -a proof_targets <<< "$list"
  tools/dev/proof-receipt.sh "$PWD" "$BUILD_ID" --proof-seconds "$((SECONDS - t_proof))" "${proof_targets[@]}"
  echo "== proof green: build/proof/$BUILD_ID.json ($((SECONDS - t_proof))s)"
fi
