#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

bash -n scripts/build-app.sh scripts/check.sh scripts/install-local.sh scripts/prepare-runtime-asset.sh scripts/release.sh scripts/self-test.sh
plutil -lint Shepot/Info.plist Shepot/Shepot.entitlements
xmllint --noout appcast.xml

app_version="$(plutil -extract CFBundleShortVersionString raw -o - Shepot/Info.plist)"

grep -q 'com.apple.security.device.audio-input' Shepot/Shepot.entitlements
grep -q 'com.apple.security.device.microphone' Shepot/Shepot.entitlements

# Sparkle refuses unsigned updates; both keys must ship in every build.
feed_url="$(plutil -extract SUFeedURL raw -o - Shepot/Info.plist)"
[[ "$feed_url" == "https://raw.githubusercontent.com/kuziukov/shepot/main/appcast.xml" ]] || {
    printf 'Unexpected SUFeedURL: %s\n' "$feed_url" >&2
    exit 1
}
[[ "$(plutil -extract SUPublicEDKey raw -o - Shepot/Info.plist)" =~ ^[A-Za-z0-9+/]{43}=$ ]] || {
    printf 'SUPublicEDKey is missing or malformed.\n' >&2
    exit 1
}

grep -q 'Restarting the build natively for Apple Silicon' scripts/build-app.sh
grep -q 'validate_output_app_path "$OUTPUT_APP"' scripts/build-app.sh

git diff --check
printf 'Shepot checks passed (v%s).\n' "$app_version"
