#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_APP="${1:-$ROOT_DIR/dist/Shepot.app}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

say() {
    printf 'Shepot: %s\n' "$*"
}

fail() {
    printf 'Shepot: %s\n' "$*" >&2
    exit 1
}

validate_output_app_path() {
    local output="$1"
    local parent base

    [[ -n "$output" ]] || fail "Output app path is empty."
    [[ "$output" == *.app ]] || fail "Output app path must end with .app."

    parent="$(dirname "$output")"
    base="$(basename "$output")"

    [[ "$base" != "." && "$base" != ".." ]] || fail "Output app path is not specific enough."
    [[ "$output" != "/" && "$parent" != "/" ]] || fail "Refusing to write directly under /."
    [[ "$output" != "$HOME" && "$parent" != "$HOME" ]] || fail "Refusing to replace the home directory."
    [[ "$output" != "/Applications" && "$parent" != "/Applications" ]] || fail "Refusing to write directly under /Applications."
    [[ "$output" != "$ROOT_DIR" && "$parent" != "$ROOT_DIR" ]] || fail "Refusing to replace the repository root."
}

running_under_rosetta() {
    [[ "$(/usr/bin/uname -m)" == "x86_64" ]] || return 1
    [[ "$(/usr/sbin/sysctl -in sysctl.proc_translated 2>/dev/null || true)" == "1" ]]
}

[[ "$(/usr/bin/uname -s)" == "Darwin" ]] || fail "macOS is required."
if running_under_rosetta; then
    say "Restarting the build natively for Apple Silicon..."
    exec /usr/bin/arch -arm64 /bin/bash "$0" "$@"
fi
[[ "$(/usr/bin/uname -m)" == "arm64" ]] || fail "An Apple Silicon Mac (M1 or newer) is required."
validate_output_app_path "$OUTPUT_APP"
command -v xcodebuild >/dev/null 2>&1 || fail "xcodebuild is missing. Install Xcode."
command -v codesign >/dev/null 2>&1 || fail "codesign is missing. Run: xcode-select --install"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/shepot-build.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_APP="$STAGE_DIR/Shepot.app"

# Xcode builds the bundle and copies its resources; signing happens below so
# local installs keep their existing identity.
say "Building the release app..."
BUILD_LOG="$ROOT_DIR/build/xcodebuild-release.log"
mkdir -p "$ROOT_DIR/build"
if ! xcodebuild build \
    -project "$ROOT_DIR/Shepot.xcodeproj" -scheme Shepot -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$ROOT_DIR/build/DerivedData" \
    CODE_SIGNING_ALLOWED=NO >"$BUILD_LOG" 2>&1; then
    grep -E 'error:' "$BUILD_LOG" >&2 || tail -n 40 "$BUILD_LOG" >&2
    fail "Xcode build failed; full log: $BUILD_LOG"
fi
BUILT_APP="$ROOT_DIR/build/DerivedData/Build/Products/Release/Shepot.app"
[[ -x "$BUILT_APP/Contents/MacOS/Shepot" ]] || fail "The Xcode build did not produce $BUILT_APP"
ditto "$BUILT_APP" "$STAGE_APP"

case "${SHEPOT_RUNTIME_MODE:-download}" in
    embedded)
        bash "$ROOT_DIR/scripts/prepare-runtime-asset.sh"
        cp "$ROOT_DIR/dist/speech-runtime/Shepot-SpeechRuntime.tar.gz" "$STAGE_APP/Contents/Resources/"
        ;;
    download) ;; # The app downloads the runtime when an extra model is chosen.
    *) fail "Invalid SHEPOT_RUNTIME_MODE" ;;
esac
SIGN_ARGS=(--force --sign "$SIGN_IDENTITY" --options runtime)
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    SIGN_ARGS+=(--timestamp=none)
    say "Development ad-hoc build: macOS permissions will not survive reinstalling it."
else
    SIGN_ARGS+=(--timestamp)
fi

# Inside-out, as Sparkle documents: nested helpers keep their own (empty)
# entitlements; only the app itself gets the microphone entitlements.
say "Signing the app..."
SPARKLE="$STAGE_APP/Contents/Frameworks/Sparkle.framework"
if [[ -d "$SPARKLE" ]]; then
    codesign "${SIGN_ARGS[@]}" "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
    codesign "${SIGN_ARGS[@]}" --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE/Versions/B/Autoupdate"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE/Versions/B/Updater.app"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE"
fi
codesign "${SIGN_ARGS[@]}" --entitlements "$ROOT_DIR/Apps/macOS/Shepot.entitlements" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

mkdir -p "$(dirname "$OUTPUT_APP")"
rm -rf "$OUTPUT_APP"
mv "$STAGE_APP" "$OUTPUT_APP"
trap - EXIT
rm -rf "$STAGE_DIR"

say "Built $OUTPUT_APP"
