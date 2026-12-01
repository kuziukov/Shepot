#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/shepot-release.XXXXXX")"
trap 'rm -r "$WORK"' EXIT
SHEPOT_RELEASE_BUILD=1 SHEPOT_RUNTIME_MODE=download bash "$ROOT/scripts/build-app.sh" "$WORK/Shepot.app"
codesign --verify --deep --strict "-R=certificate leaf = H\"$(cat "$ROOT/release-signing.sha1")\"" "$WORK/Shepot.app"
mkdir -p "$ROOT/dist"
ditto -c -k --sequesterRsrc --keepParent "$WORK/Shepot.app" "$WORK/Shepot.zip"
mv "$WORK/Shepot.zip" "$ROOT/dist/Shepot.zip"
[[ "$(stat -f%z "$ROOT/dist/Shepot.zip")" -lt 67108864 ]] || { printf 'Bridge update exceeds old updater limit\n' >&2; exit 1; }
SHEPOT_RELEASE_BUILD=1 SHEPOT_RUNTIME_MODE=embedded bash "$ROOT/scripts/build-app.sh" "$WORK/Shepot.app"
ditto -c -k --sequesterRsrc --keepParent "$WORK/Shepot.app" "$WORK/Shepot-full.zip"
mv "$WORK/Shepot-full.zip" "$ROOT/dist/Shepot-full.zip"
shasum -a 256 "$ROOT/dist/Shepot.zip"
printf 'Archive prepared locally. Nothing published; update version and manifests only for a tested release.\n'
