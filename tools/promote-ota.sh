#!/usr/bin/env bash
# promote-ota.sh — point a channel at a build that is already on the channel (docs/OTA.md).
# A release is published once and never changed; a channel only chooses which release devices
# take. beta -> stable after a soak is the usual move (watch-upstream.sh does it by itself).
#
# Usage: tools/promote-ota.sh <build_id> <stable|beta>
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/ota-lib.sh

[[ ${2:-} == stable || ${2:-} == beta ]] || ota_die "usage: $0 <build_id> <stable|beta>"
[[ $1 =~ ^[0-9]{12}$ ]] || ota_die "build_id is 12 digits (the v<build_id> of the release)"
dir=$(ota_release_dir "$1")
if [ ! -s "$dir/manifest.json" ]; then   # not staged here any more: take the channel's own copy
  [ "$TC_OTA_UPLOAD" = github ] || ota_die "$dir is gone and the channel is not github"
  rm -rf "$dir"; mkdir -p "$dir"
  gh release download "v$1" --repo "$TC_OTA_GITHUB_REPO" --dir "$dir" --pattern 'manifest.*' >/dev/null
fi
ota_set_pointer "$dir" "$2"
rm -f "$OTA_STATE/beta.json"
