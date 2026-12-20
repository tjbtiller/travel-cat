#!/usr/bin/env bash
# ota-lib.sh — what the OTA host tools share: settings, signing, the channel (docs/OTA.md).
# Sourced by publish-ota.sh, promote-ota.sh and watch-upstream.sh; nothing runs when sourced.
#
# Settings come from ~/.config/travel-cat/ota.conf (never from the repo) and may be overridden by
# the environment. Only signing touches the secret key.

OTA_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=tools/tls-lib.sh
. "$OTA_ROOT/tools/tls-lib.sh"   # tls_assert_no_privkey: no upload carries a TLS private key
OTA_STATE=${XDG_STATE_HOME:-$HOME/.local/state}/travel-cat-ota
: "${TC_OTA_KEY:=$HOME/.config/travel-cat/ota/release.sec}"
: "${TC_OTA_UPLOAD:=none}"                 # none (stage only) | github | rsync
: "${TC_OTA_GITHUB_REPO:=tjbtiller/travel-cat}"
: "${TC_OTA_RSYNC_DEST:=}"                 # a static https webroot, served at TC_OTA_URL
: "${TC_OTA_SOAK_HOURS:=72}"
: "${TC_OTA_AUTO_PROMOTE:=1}"
[[ -f $HOME/.config/travel-cat/ota.conf ]] && . "$HOME/.config/travel-cat/ota.conf"
# shellcheck disable=SC2034  # the watcher reads these
TC_UPSTREAM_AUTO=${TC_UPSTREAM_AUTO:-1}
TC_UPSTREAM_BASE=${TC_UPSTREAM_BASE:-main}
TC_UPSTREAM_PUSH=${TC_UPSTREAM_PUSH:-0}
: "${TC_OTA_URL:=https://github.com/$TC_OTA_GITHUB_REPO/releases/download}"

ota_die() { echo "ERROR: $*" >&2; exit 1; }
ota_log() { echo "== $*"; }
ota_usign() { "$OTA_ROOT/tools/ota-usign" "$@"; }
: "${TC_OTA_PUBKEY:=$OTA_ROOT/keys/ota.pubkey}"   # what a staged manifest is checked against (tests override)
ota_need_key() { [[ -s $TC_OTA_KEY ]] || ota_die "no release key at $TC_OTA_KEY — tools/ota-keygen.sh (docs/OTA.md §Keys)"; }

# ota_read_image <image> <file-in-image> -> the file's bytes
ota_read_image() {
  local img=$1 f=$2 off
  while read -r off; do
    if unsquashfs -s -o "$off" "$img" >/dev/null 2>&1; then
      unsquashfs -q -cat -o "$off" "$img" "$f" 2>/dev/null; return
    fi
  done < <(grep -abo 'hsqs' "$img" | cut -d: -f1)
  ota_die "no squashfs in $img"
}

# ota_stage_release <out-dir> <notes> <image>... -> manifest.json + manifest.json.sig + the images, one
# immutable directory per build (v<build_id>). An image is its own unit's entry; written UNIT=<image>
# it is THAT unit's entry instead (the channel stages the generic image for every unit), and an image
# staged for several units is copied once. A public-identity (generic, keyless) image is named
# travelcat-<version>-<openwrt>-generic-sysupgrade.bin; a real-identity image keeps its unit's name.
# The manifest carries each image's own stamp; TC_OTA_BUILD_ID (tests only: the same image standing in
# for a newer one) and TC_OTA_URL override.
# Staging is local: a real-identity image (it carries the TLS key) may be staged for a bench
# channel — only the upload refuses it.
ota_stage_release() {
  local out=$1 notes=$2 spec img own unit name ver="" units='{}'
  rm -rf "$out"; mkdir -p "$out"
  for spec in "${@:3}"; do
    img=$spec unit=""
    [[ $spec =~ ^[A-Za-z0-9]=(.*)$ ]] && { unit=${spec%%=*}; img=${BASH_REMATCH[1]}; }
    own=$(ota_read_image "$img" etc/travelcat/unit.json | jq -r '.unit // empty')
    [[ -n $own ]] || ota_die "$img has no unit identity"
    unit=${unit:-$own}
    if [ -z "$ver" ]; then
      ver=$(ota_read_image "$img" etc/travelcat/version.json | jq -c --argjson b "${TC_OTA_BUILD_ID:-0}" 'if $b > 0 then .build_id = $b else . end') \
        || ota_die "$img carries no /etc/travelcat/version.json"
      [[ -n $ver ]] || ota_die "$img carries no /etc/travelcat/version.json"
    fi
    if ota_read_image "$img" etc/travelcat/identity-override.conf >/dev/null 2>&1; then
      name="travelcat-$(jq -r .version <<<"$ver")-$(jq -r .openwrt <<<"$ver")-generic-sysupgrade.bin"
    else
      name="travelcat-$(jq -r .version <<<"$ver")-$(jq -r .openwrt <<<"$ver")-unit-$own-sysupgrade.bin"
    fi
    [[ -s $out/$name ]] || cp "$img" "$out/$name"
    units=$(jq -c --arg u "$unit" --arg f "$name" --arg s "$(sha256sum "$out/$name" | cut -d' ' -f1)" \
                 --argjson n "$(stat -c %s "$out/$name")" '.[$u] = {file: $f, sha256: $s, size: $n}' <<<"$units")
  done
  jq -n --argjson v "$ver" --argjson units "$units" --arg notes "$notes" --arg url "$TC_OTA_URL" \
     '{schema: 1, product: "travel-cat", board: "cudy,tr1200-v1", path: ("v" + ($v.build_id | tostring)),
       version: $v.version, build_id: $v.build_id, commit: $v.commit, openwrt: $v.openwrt, date: $v.date,
       notes: $notes, min_build: 0, url: $url, units: $units}' > "$out/manifest.json"
  ota_need_key
  ota_usign -S -s "$TC_OTA_KEY" -m "$out/manifest.json" -x "$out/manifest.json.sig" >/dev/null
  ota_usign -V -q -p "${TC_OTA_PUBKEY:-$OTA_ROOT/keys/ota.pubkey}" -m "$out/manifest.json" -x "$out/manifest.json.sig" \
    || ota_die "the manifest's signature does not verify against keys/ota.pubkey"
}

# ota_release_dir <build_id>
ota_release_dir() { echo "$OTA_ROOT/build/ota/v$1"; }

# ota_upload_release <release-dir> <build_id> <version> <openwrt> — a release is published once
ota_upload_release() {
  local dir=$1 id=$2
  case $TC_OTA_UPLOAD in
  none) ota_log "upload disabled (TC_OTA_UPLOAD=none): the release is staged in $dir" ;;
  github|rsync)
    # The one choke point every upload passes through (publish-ota.sh, the watcher, both channels):
    # an image carrying a TLS private key is public the moment it lands. Refused before any network,
    # and by its own return — never by the caller's errexit, which an `if` around this call suspends.
    tls_assert_no_privkey "$dir"/travelcat-*.bin || return 1
    ota_upload_keyless "$dir" "$id" "$3" "$4" ;;
  *) ota_die "unknown TC_OTA_UPLOAD '$TC_OTA_UPLOAD'" ;;
  esac
}

# ota_upload_keyless <release-dir> <build_id> <version> <openwrt> — the upload itself, a release already checked
ota_upload_keyless() {
  local dir=$1 id=$2
  case $TC_OTA_UPLOAD in
  github)
    if gh release view "v$id" --repo "$TC_OTA_GITHUB_REPO" >/dev/null 2>&1; then
      ota_log "v$id is already on github.com/$TC_OTA_GITHUB_REPO — releases are immutable, nothing uploaded"
    else
      printf 'Travel Cat v%s — OpenWrt %s (build %s)\n\n%s\n' "$3" "$4" "$id" "$(jq -r .notes "$dir/manifest.json")" > "$dir/RELEASE.md"
      gh release create "v$id" --repo "$TC_OTA_GITHUB_REPO" --latest=false \
         --title "Travel Cat v$3 (OpenWrt $4)" --notes-file "$dir/RELEASE.md" \
         "$dir/manifest.json" "$dir/manifest.json.sig" "$dir"/travelcat-*.bin >/dev/null
      ota_log "uploaded v$id to github.com/$TC_OTA_GITHUB_REPO"
    fi ;;
  rsync)
    [[ -n $TC_OTA_RSYNC_DEST ]] || ota_die "TC_OTA_UPLOAD=rsync needs TC_OTA_RSYNC_DEST"
    rsync -a --chmod=F644 "$dir/manifest.json" "$dir/manifest.json.sig" "$dir"/travelcat-*.bin "$TC_OTA_RSYNC_DEST/v$id/"
    ota_log "uploaded v$id to $TC_OTA_RSYNC_DEST/v$id/" ;;
  esac
}

# ota_set_pointer <release-dir> <channel> — from now on the channel hands out this manifest
ota_set_pointer() {
  local dir=$1 ch=$2 tmp
  ota_usign -V -q -p "${TC_OTA_PUBKEY:-$OTA_ROOT/keys/ota.pubkey}" -m "$dir/manifest.json" -x "$dir/manifest.json.sig" \
    || ota_die "$dir/manifest.json is not signed by keys/ota.pubkey"
  tmp=$(mktemp -d); cp "$dir/manifest.json" "$tmp/latest.json"; cp "$dir/manifest.json.sig" "$tmp/latest.json.sig"
  case $TC_OTA_UPLOAD in
  none)
    mkdir -p "$OTA_ROOT/build/ota/$ch"; cp "$tmp"/latest.* "$OTA_ROOT/build/ota/$ch/"
    ota_log "upload disabled: the $ch pointer is staged in $OTA_ROOT/build/ota/$ch/latest.json" ;;
  github)
    gh release view "$ch" --repo "$TC_OTA_GITHUB_REPO" >/dev/null 2>&1 ||
      gh release create "$ch" --repo "$TC_OTA_GITHUB_REPO" --latest=false --title "Travel Cat — $ch channel" \
         --notes "The '$ch' channel's latest.json lives here: devices fetch releases/download/$ch/latest.json. Keep this release." >/dev/null
    gh release upload "$ch" "$tmp/latest.json" "$tmp/latest.json.sig" --clobber --repo "$TC_OTA_GITHUB_REPO" >/dev/null
    ota_log "$ch now hands out build $(jq -r .build_id "$tmp/latest.json") (v$(jq -r .version "$tmp/latest.json"))" ;;
  rsync)
    [[ -n $TC_OTA_RSYNC_DEST ]] || ota_die "TC_OTA_UPLOAD=rsync needs TC_OTA_RSYNC_DEST"
    rsync -a --chmod=F644 "$tmp/latest.json" "$tmp/latest.json.sig" "$TC_OTA_RSYNC_DEST/$ch/"
    ota_log "$ch now hands out build $(jq -r .build_id "$tmp/latest.json") on $TC_OTA_RSYNC_DEST/$ch/" ;;
  *) ota_die "unknown TC_OTA_UPLOAD '$TC_OTA_UPLOAD'" ;;
  esac
  rm -rf "$tmp"
}
