#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="/Applications/Shepot.app"
LEGACY_AGENT_LABEL="com.kuziukov.shepot.agent"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/shepot-local-install.XXXXXX")"
STAGED_APP="$WORK_DIR/Shepot.app"
INCOMING="/Applications/.Shepot.incoming.$$"
BACKUP="/Applications/.Shepot.previous.$$"

cleanup() {
    rm -rf "$WORK_DIR" "$INCOMING"
}
trap cleanup EXIT

identity="${SHEPOT_SIGN_IDENTITY:-}"
# Keep the installed identity: Apple Development for local builds, Developer ID
# once a release from scripts/release.sh is installed.
if [[ -z "$identity" && -d "$APP_PATH" ]]; then
    identity="$(codesign -dv --verbose=4 "$APP_PATH" 2>&1 \
        | sed -En 's/^Authority=((Apple Development|Developer ID Application):.*)$/\1/p' \
        | head -n 1)"
fi
if [[ -z "$identity" ]]; then
    identity="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Apple Development:.*\)"/\1/p' \
        | head -n 1)"
fi
if [[ -z "$identity" ]]; then
    printf 'Shepot: no Apple Development signing identity was found.\n' >&2
    printf 'Set SHEPOT_SIGN_IDENTITY explicitly; ad-hoc local installs are disabled because they reset macOS permissions.\n' >&2
    exit 1
fi

SIGN_IDENTITY="$identity" "$ROOT_DIR/scripts/build-app.sh" "$STAGED_APP"

codesign --verify --deep --strict "$STAGED_APP"
identifier="$(codesign -d --verbose=4 "$STAGED_APP" 2>&1 \
    | sed -n 's/^Identifier=//p')"
[[ "$identifier" == "com.kuziukov.shepot" ]] || {
    printf 'Shepot: unexpected bundle identifier: %s\n' "$identifier" >&2
    exit 1
}
if [[ -d "$APP_PATH" ]]; then
    installed_requirement="$(codesign -d -r- "$APP_PATH" 2>&1 | tail -n 1)"
    staged_requirement="$(codesign -d -r- "$STAGED_APP" 2>&1 | tail -n 1)"
    [[ "$installed_requirement" == "$staged_requirement" ]] || {
        printf 'Shepot: refusing to change the installed signing identity because that would reset macOS permissions.\n' >&2
        exit 1
    }
fi

# Builds before the login item ran from a KeepAlive LaunchAgent, which would
# restart the old binary mid-replacement.
launchctl bootout "gui/$(id -u)/$LEGACY_AGENT_LABEL" >/dev/null 2>&1 || true
was_running=0
if pgrep -f "$APP_PATH/Contents/MacOS/Shepot" >/dev/null 2>&1; then
    was_running=1
    pkill -f "$APP_PATH/Contents/MacOS/Shepot" >/dev/null 2>&1 || true
fi

ditto "$STAGED_APP" "$INCOMING"
codesign --verify --deep --strict "$INCOMING"

if [[ -e "$APP_PATH" ]]; then
    mv "$APP_PATH" "$BACKUP"
fi
if ! mv "$INCOMING" "$APP_PATH"; then
    if [[ -e "$BACKUP" ]]; then
        mv "$BACKUP" "$APP_PATH"
    fi
    exit 1
fi
rm -rf "$BACKUP"

if [[ "$was_running" == 1 ]]; then
    # Hidden, without the settings window, as at login.
    open -g "$APP_PATH" --args --background
    printf 'Shepot: installed one signed app at %s and restarted it.\n' "$APP_PATH"
else
    printf 'Shepot: installed one signed app at %s; open it to start dictation.\n' "$APP_PATH"
fi
