#!/bin/bash
# Build the Debug app with Xcode and run its command-line self-tests.
# Never launches the app itself; the self-tests run as a plain process.
#
#   scripts/self-test.sh                  run "all"
#   scripts/self-test.sh corrections ...  run the named suites
#   scripts/self-test.sh --build-only     build and print the executable path
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/build/DerivedData"
BIN="$DERIVED/Build/Products/Debug/Shepot.app/Contents/MacOS/Shepot"

LOG="$ROOT/build/xcodebuild-debug.log"
mkdir -p "$ROOT/build"
if ! xcodebuild build \
    -project "$ROOT/Shepot.xcodeproj" -scheme Shepot -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO >"$LOG" 2>&1; then
    grep -E 'error:' "$LOG" >&2 || tail -n 40 "$LOG" >&2
    printf 'Debug build failed; full log: %s\n' "$LOG" >&2
    exit 1
fi

if [[ "${1:-}" == "--build-only" ]]; then
    printf '%s\n' "$BIN"
    exit 0
fi

(( $# )) || set -- all
for suite in "$@"; do
    "$BIN" --self-test "$suite"
done
