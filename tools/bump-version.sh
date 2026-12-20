#!/usr/bin/env bash
# bump-version.sh — the product version shown to people (VERSION; docs/OTA.md). It is NOT what
# orders updates — the build stamp's build_id is — it is what the PWA shows and what a release
# is called. Commits the one-line change on the current branch.
#
# Usage: tools/bump-version.sh [major|minor|patch|X.Y.Z]      default: patch
set -euo pipefail
cd "$(dirname "$0")/.."
cur=$(tr -d '[:space:]' < VERSION)
[[ $cur =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "VERSION is not semver: '$cur'" >&2; exit 1; }
IFS=. read -r ma mi pa <<<"$cur"
case "${1:-patch}" in
major) new=$((ma + 1)).0.0 ;;
minor) new=$ma.$((mi + 1)).0 ;;
patch) new=$ma.$mi.$((pa + 1)) ;;
[0-9]*.[0-9]*.[0-9]*) new=$1 ;;
*) echo "usage: $0 [major|minor|patch|X.Y.Z]" >&2; exit 2 ;;
esac
printf '%s\n' "$new" > VERSION
git add VERSION
git commit -q -m "chore(release): Travel Cat v$new" -m "Co-Authored-By: omp"
echo "VERSION $cur -> $new (committed $(git rev-parse --short HEAD)); next: tools/publish-ota.sh"
