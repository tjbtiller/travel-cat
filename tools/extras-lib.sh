#!/usr/bin/env bash
# extras-lib.sh — what the private extras channel's host tools share: settings, packing, signing
# (docs-private/EXTRAS-CHANNEL.md, on the private track). Sourced by publish-extras.sh and the
# simulators; nothing runs when sourced.
#
# The channel is a static tree on HTTPS, nothing more:
#   manifest.json + manifest.json.sig   every extra the owner offers, right now
#   <name>-<version>.tar.gz             one bundle per extra and version
# It is signed with the SAME release key and the SAME signature format as the firmware channel
# (ota-lib.sh), so every cat already trusts it and nothing new is baked into an image except the
# channel's address. The public firmware channel keeps carrying base firmware only: this tree,
# the payloads and anything that names them stay on the private track — never in the GitHub
# repository, never in a GitHub release.
#
# Settings come from ~/.config/travel-cat/ota.conf (never from the repo) and may be overridden by
# the environment. Only signing touches the secret key.

EXTRAS_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=tools/ota-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/ota-lib.sh"
: "${TC_EXTRAS_UPLOAD:=none}"                 # none (stage only) | rsync
: "${TC_EXTRAS_RSYNC_DEST:=}"                 # a static https webroot, served at TC_EXTRAS_URL
: "${TC_EXTRAS_URL:=https://store.tyler-browning.com/travelcat/extras}"
: "${EXTRAS_BUILD:=$EXTRAS_ROOT/build/extras}"   # one directory per extra: its archive, signature, entry.json
EXTRAS_CHANNEL=$EXTRAS_ROOT/build/extras-channel  # the tree that is uploaded: manifest + signature + archives
extras_die() { echo "ERROR: $*" >&2; exit 1; }
extras_name_ok() { [[ $1 =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; }
extras_version_ok() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ && $1 != *..* ]]; }

# extras_pack <payload-root> <name> -> the archive's bytes on stdout.
#   The payload root holds the extra's own directories, root-relative — exactly what tc-extras
#   unpacks, and exactly what an image would carry under files/:
#     usr/lib/travelcat/extras/<name>/…   code       etc/travelcat/extras/<name>/…   bundled defaults
#     www/travelcat/extras/<name>/…       served at /travelcat/extras/<name>/
#   Plain files and directories only: the client refuses links and special files, so the packer
#   refuses them first. Anything else in the root belongs to another extra and is not packed.
extras_pack() {
  local root=$1 name=$2 d members=() stray
  extras_name_ok "$name" || extras_die "extra name '$name' must be [a-z][a-z0-9_-]{0,31}"
  for d in usr/lib/travelcat/extras etc/travelcat/extras www/travelcat/extras; do
    [[ -d $root/$d/$name ]] && members+=("$d/$name")
  done
  [[ ${#members[@]} -gt 0 ]] || extras_die "$root holds none of $name's directories (usr/lib|etc|www/travelcat/extras/$name)"
  stray=$(find "${members[@]/#/$root/}" ! -type d ! -type f 2>/dev/null)
  [[ -z $stray ]] || extras_die "$name carries something that is not a plain file or a directory: $stray"
  tar -czf - --numeric-owner --owner=0 --group=0 --mtime=@0 -C "$root" "${members[@]}"
}

# extras_verify <payload-root> <name> <archive>: what the client will refuse, refused here — with the reason
extras_verify() {
  local bad; bad=$(tar -tzf "$3" | { grep -v -E "^(usr/lib/travelcat/extras|etc/travelcat/extras|www/travelcat/extras)/$2(/|$)" || true; })
  [[ -z $bad ]] || extras_die "the archive holds members outside $2's own directories: $bad"
}

# extras_stage <payload-root> <name> <version> <notes> [min-build] -> $EXTRAS_BUILD/<name>/: the archive,
# its usign signature, and entry.json — the manifest's line for this extra (sha256, size, and the
# archive's own signature as the signature file's second line, which is all the client needs).
extras_stage() {
  local root=$1 name=$2 ver=$3 notes=$4 min=${5:-0} out
  out=$EXTRAS_BUILD/$name
  extras_version_ok "$ver" || extras_die "version '$ver' must be [A-Za-z0-9][A-Za-z0-9._-]{0,31}"
  [[ $min =~ ^[0-9]+$ ]] || extras_die "min build must be a number (the firmware build_id an extra needs)"
  ota_need_key
  rm -rf "$out"; mkdir -p "$out"
  extras_pack "$root" "$name" > "$out/$name-$ver.tar.gz"
  extras_verify "$root" "$name" "$out/$name-$ver.tar.gz"
  ota_usign -S -s "$TC_OTA_KEY" -m "$out/$name-$ver.tar.gz" -x "$out/$name-$ver.sig" >/dev/null
  jq -n --arg name "$name" --arg version "$ver" --arg file "$name-$ver.tar.gz" \
        --arg sha256 "$(sha256sum "$out/$name-$ver.tar.gz" | cut -d' ' -f1)" \
        --argjson size "$(stat -c %s "$out/$name-$ver.tar.gz")" --arg signature "$(sed -n 2p "$out/$name-$ver.sig")" \
        --arg notes "$notes" --argjson min "$min" \
     '{$name, $version, $file, $sha256, $size, $signature, min_build: $min, notes: $notes}' > "$out/entry.json"
  ota_log "staged $name $ver: $(stat -c %s "$out/$name-$ver.tar.gz") bytes, sha256 $(jq -r .sha256 "$out/entry.json" | cut -c1-12)…"
}

# extras_manifest <out-dir> -> manifest.json + manifest.json.sig + every staged archive: the channel tree.
#   Every $EXTRAS_BUILD/<name>/entry.json is one line of it. An extra leaves the channel by
#   deleting its directory; nothing else is ever edited by hand — the manifest is always rebuilt.
extras_manifest() {
  local out=$1 tmp; tmp=$(mktemp)
  [[ -n $TC_EXTRAS_URL && $TC_EXTRAS_URL =~ ^(https|http):// ]] || extras_die "TC_EXTRAS_URL must be the channel's http(s) base address"
  [[ $TC_EXTRAS_URL =~ github\.com|githubusercontent\.com|github\.io ]] && extras_die "the extras channel never lives on GitHub — TC_EXTRAS_URL points at $TC_EXTRAS_URL"
  for e in "$EXTRAS_BUILD"/*/entry.json; do
    [[ -f $e ]] || continue
    local n v f; n=$(jq -r .name "$e"); v=$(jq -r .version "$e"); f=$(jq -r .file "$e")
    [[ $f == "$n-$v.tar.gz" ]] || { rm -f "$tmp"; extras_die "entry $n: payload file '$f' must be version-named $n-$v.tar.gz (immutable at the edge)"; }
    jq -c '{(.name): del(.name)}' "$e" >> "$tmp"
  done
  [[ -s $tmp ]] || { rm -f "$tmp"; extras_die "nothing staged under $EXTRAS_BUILD — tools/publish-extras.sh stage first"; }
  mkdir -p "$out"
  jq -s --arg url "$TC_EXTRAS_URL" --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     '{schema: 1, product: "travel-cat-extras", date: $date, url: (if $url == "" then null else $url end),
       extras: (reduce .[] as $e ({}; . + $e))}' "$tmp" > "$out/manifest.json"
  rm -f "$tmp"
  ota_need_key
  ota_usign -S -s "$TC_OTA_KEY" -m "$out/manifest.json" -x "$out/manifest.json.sig" >/dev/null
  ota_usign -V -q -p "${TC_OTA_PUBKEY:-$EXTRAS_ROOT/keys/ota.pubkey}" -m "$out/manifest.json" -x "$out/manifest.json.sig" \
    || extras_die "the manifest's signature does not verify against keys/ota.pubkey"
  local a; for a in "$EXTRAS_BUILD"/*/*.tar.gz; do [[ -f $a ]] && cp -f "$a" "$out/"; done
  ota_log "channel tree in $out: $(jq -r '.extras | keys | join(" ")' "$out/manifest.json") — manifest signed by the release key"
}

# extras_upload <channel-dir> — to the private webroot, never anywhere public
extras_upload() {
  local dir=$1
  [[ -s $dir/manifest.json && -s $dir/manifest.json.sig ]] || extras_die "$dir holds no signed manifest"
  case $TC_EXTRAS_UPLOAD in
  none) ota_log "upload disabled (TC_EXTRAS_UPLOAD=none): the channel is staged in $dir" ;;
  rsync)
    [[ -n $TC_EXTRAS_RSYNC_DEST ]] || extras_die "TC_EXTRAS_UPLOAD=rsync needs TC_EXTRAS_RSYNC_DEST"
    # Payloads are version-named and IMMUTABLE at the edge: never overwrite a published archive.
    local a
    for a in "$dir"/*.tar.gz; do
      [[ -f $a ]] || continue
      rsync -rlt --ignore-existing --chmod=F644 "$a" "$TC_EXTRAS_RSYNC_DEST/" \
        || extras_die "rsync payload $(basename "$a") to $TC_EXTRAS_RSYNC_DEST failed"
    done
    rsync -rlt --chmod=F644 "$dir/manifest.json" "$dir/manifest.json.sig" "$TC_EXTRAS_RSYNC_DEST/" \
      || extras_die "rsync manifest to $TC_EXTRAS_RSYNC_DEST failed"
    ota_log "uploaded the channel to $TC_EXTRAS_RSYNC_DEST (payloads immutable; manifest refreshed)" ;;
  *) extras_die "unknown TC_EXTRAS_UPLOAD '$TC_EXTRAS_UPLOAD'" ;;
  esac
}
