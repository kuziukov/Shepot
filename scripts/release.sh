#!/bin/bash
# Publish the version in Shepot/Info.plist: archive, export with Developer ID,
# notarize, wrap in a notarized DMG, add it to appcast.xml with the EdDSA key
# from the login Keychain, create the GitHub release and push the appcast.
#
#   scripts/release.sh               full release (asks before publishing)
#   scripts/release.sh --no-publish  stop after the notarized DMG and appcast
#
# One-time setup is described in docs/releasing.md.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TEAM_ID="3DX8D7L7Y6"
REPOSITORY="kuziukov/shepot"
NOTARY_PROFILE="${SHEPOT_NOTARY_PROFILE:-shepot}"
SPARKLE_ACCOUNT="shepot"
PUBLISH=1
[[ "${1:-}" == "--no-publish" ]] && PUBLISH=0

say() { printf 'Shepot release: %s\n' "$*"; }
fail() { printf 'Shepot release: %s\n' "$*" >&2; exit 1; }

VERSION="$(plutil -extract CFBundleShortVersionString raw -o - Shepot/Info.plist)"
BUILD="$(plutil -extract CFBundleVersion raw -o - Shepot/Info.plist)"
TAG="v$VERSION"
OUT="$ROOT/build/release/$VERSION"
DERIVED="$ROOT/build/DerivedData-release"

# MARK: Preconditions — all checked before anything is built or uploaded.

[[ -z "$(git status --porcelain)" ]] || fail "The working tree has uncommitted changes."
if [[ "$PUBLISH" == 1 ]]; then
    [[ "$(git rev-parse --abbrev-ref HEAD)" == "main" ]] || fail "Publish from main."
    git fetch --quiet origin main --tags
    [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || fail "main is not in sync with origin/main."
    ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null \
        || fail "$TAG already exists; bump CFBundleShortVersionString and CFBundleVersion."
fi
security find-identity -v -p codesigning | grep -q "Developer ID Application: .*($TEAM_ID)" \
    || fail "No \"Developer ID Application\" certificate for team $TEAM_ID in the Keychain."
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
    || fail "No notarytool credentials named \"$NOTARY_PROFILE\" (xcrun notarytool store-credentials)."
security find-generic-password -s "https://sparkle-project.org" -a "$SPARKLE_ACCOUNT" >/dev/null 2>&1 \
    || fail "The Sparkle EdDSA key (account \"$SPARKLE_ACCOUNT\") is not in the login Keychain."
if [[ "$PUBLISH" == 1 ]]; then
    command -v gh >/dev/null 2>&1 || fail "gh is missing (brew install gh)."
    gh auth status >/dev/null 2>&1 || fail "gh is not signed in (gh auth login)."
fi

rm -rf "$OUT"
mkdir -p "$OUT"
say "releasing $VERSION ($BUILD) into $OUT"

# MARK: Archive and export with Developer ID.

say "archiving..."
xcodebuild archive \
    -project Shepot.xcodeproj -scheme Shepot -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
    -archivePath "$OUT/Shepot.xcarchive" >"$OUT/archive.log" 2>&1 \
    || { grep -E 'error:' "$OUT/archive.log" >&2 || tail -n 40 "$OUT/archive.log" >&2; fail "Archive failed; log: $OUT/archive.log"; }

cat >"$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>teamID</key><string>$TEAM_ID</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>Developer ID Application</string>
</dict>
</plist>
EOF

say "exporting with Developer ID..."
xcodebuild -exportArchive -archivePath "$OUT/Shepot.xcarchive" \
    -exportOptionsPlist "$OUT/ExportOptions.plist" -exportPath "$OUT/export" >"$OUT/export.log" 2>&1 \
    || { grep -E 'error:' "$OUT/export.log" >&2 || tail -n 40 "$OUT/export.log" >&2; fail "Export failed; log: $OUT/export.log"; }
APP="$OUT/export/Shepot.app"
codesign --verify --deep --strict "$APP"
[[ "$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")" == "$VERSION" ]] \
    || fail "The exported app does not carry version $VERSION."

# MARK: Notarize the app, then the DMG that carries it.

notarize() {
    say "notarizing $(basename "$1")..."
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait >"$OUT/notary-$(basename "$1").log" 2>&1 \
        && grep -q "status: Accepted" "$OUT/notary-$(basename "$1").log" \
        || { cat "$OUT/notary-$(basename "$1").log" >&2; fail "Notarization of $(basename "$1") was not accepted."; }
}

ditto -c -k --keepParent "$APP" "$OUT/Shepot-notarize.zip"
notarize "$OUT/Shepot-notarize.zip"
xcrun stapler staple "$APP"

DMG_NAME="Shepot-$VERSION.dmg"
DMG="$OUT/updates/$DMG_NAME"
mkdir -p "$OUT/dmg" "$OUT/updates"
ditto "$APP" "$OUT/dmg/Shepot.app"
ln -s /Applications "$OUT/dmg/Applications"
say "building $DMG_NAME..."
hdiutil create -volname "Shepot" -srcfolder "$OUT/dmg" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
codesign --sign "Developer ID Application" --timestamp "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature -v "$DMG"

# MARK: Add the DMG to the Sparkle feed.

GENERATE_APPCAST="$(find "$DERIVED/SourcePackages/artifacts" -path '*Sparkle/bin/generate_appcast' -type f | head -n 1)"
[[ -x "$GENERATE_APPCAST" ]] || fail "Sparkle's generate_appcast was not found in $DERIVED."
NOTES="$ROOT/docs/release-notes/$VERSION.md"
[[ -f "$NOTES" ]] && cp "$NOTES" "$OUT/updates/Shepot-$VERSION.md"
cp appcast.xml "$OUT/updates/appcast.xml"
say "updating appcast.xml..."
"$GENERATE_APPCAST" --account "$SPARKLE_ACCOUNT" \
    --download-url-prefix "https://github.com/$REPOSITORY/releases/download/$TAG/" \
    --link "https://github.com/$REPOSITORY" \
    --versions "$BUILD" --maximum-versions 0 --maximum-deltas 0 --embed-release-notes \
    "$OUT/updates"
grep -q "$DMG_NAME" "$OUT/updates/appcast.xml" || fail "appcast.xml has no entry for $DMG_NAME."
cp "$OUT/updates/appcast.xml" appcast.xml

if [[ "$PUBLISH" == 0 ]]; then
    git checkout -- appcast.xml
    say "stopped before publishing: $DMG and $OUT/updates/appcast.xml are ready."
    exit 0
fi

# MARK: Publish. Release assets are immutable; a fix ships as a new version.

printf 'Publish Shepot %s (%s) to github.com/%s? Type the version to confirm: ' "$VERSION" "$BUILD" "$REPOSITORY"
read -r answer
[[ "$answer" == "$VERSION" ]] || { git checkout -- appcast.xml; fail "Not published."; }

NOTES_ARGS=(--generate-notes)
[[ -f "$NOTES" ]] && NOTES_ARGS=(--notes-file "$NOTES")
gh release create "$TAG" "$DMG" --repo "$REPOSITORY" --target main --title "Shepot $VERSION" "${NOTES_ARGS[@]}"
git add appcast.xml
git commit -q -m "chore(release): publish $TAG"
git push --quiet origin main
say "published $TAG; Sparkle offers it from appcast.xml on main."
