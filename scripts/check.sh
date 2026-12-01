#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

bash -n uninstall.sh scripts/build-app.sh scripts/check.sh scripts/install-local.sh scripts/prepare-runtime-asset.sh scripts/self-test.sh
plutil -lint Apps/macOS/Info.plist Apps/macOS/Shepot.entitlements
xmllint --noout appcast.xml

app_version="$(plutil -extract CFBundleShortVersionString raw -o - Apps/macOS/Info.plist)"

grep -q 'com.apple.security.device.audio-input' Apps/macOS/Shepot.entitlements
grep -q 'com.apple.security.device.microphone' Apps/macOS/Shepot.entitlements

# Sparkle refuses unsigned updates; both keys must ship in every build.
feed_url="$(plutil -extract SUFeedURL raw -o - Apps/macOS/Info.plist)"
[[ "$feed_url" == "https://raw.githubusercontent.com/kuziukov/shepot/main/appcast.xml" ]] || {
    printf 'Unexpected SUFeedURL: %s\n' "$feed_url" >&2
    exit 1
}
[[ "$(plutil -extract SUPublicEDKey raw -o - Apps/macOS/Info.plist)" =~ ^[A-Za-z0-9+/]{43}=$ ]] || {
    printf 'SUPublicEDKey is missing or malformed.\n' >&2
    exit 1
}

grep -q 'Restarting the build natively for Apple Silicon' scripts/build-app.sh
grep -q 'validate_output_app_path "$OUTPUT_APP"' scripts/build-app.sh

settings_save_handler="$(sed -n '/@objc private func saveSettingsClicked/,/private func captureAISettingsFields/p' Apps/macOS/Sources/ControlPanel/ControlPanelApp.swift)"
grep -Fq 'settingsWindow?.performClose(sender)' <<<"$settings_save_handler" || {
    printf 'Settings save handler must close the settings window after a successful save.\n' >&2
    exit 1
}

git diff --check
printf 'Shepot checks passed (v%s).\n' "$app_version"
