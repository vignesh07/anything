#!/bin/bash
# Makes the app as it would be given to other people: built for Apple silicon and Intel, signed
# with a Developer ID, checked, and packed into a disk image.
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" scripts/release.sh
# Without SIGN_IDENTITY the build is signed ad hoc, which is enough to check that everything
# else works but will not open on another Mac.
#
# Notarization is the last step and is not done here. Once this has run with a Developer ID:
#   xcrun notarytool store-credentials anything-notary     (once; asks for an Apple ID and an app-specific password)
#   xcrun notarytool submit build/Anything.dmg --keychain-profile anything-notary --wait
#   xcrun stapler staple build/Anything.dmg
set -euo pipefail
cd "$(dirname "$0")/.."
UNIVERSAL=1 ./scripts/build-app.sh
APP=build/Anything.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
echo "--- what was built"
lipo -archs "$APP/Contents/MacOS/Anything"
codesign --verify --deep --strict "$APP" && echo "signature: valid"
codesign -dv "$APP" 2>&1 | grep -E "Authority|TeamIdentifier|Signature=" | head -3
echo "--- the sandbox each part runs in"
for PART in "$APP" "$APP"/Contents/XPCServices/*.xpc; do
    printf "%-46s %s\n" "$(basename "$PART")" "$(codesign -d --entitlements - "$PART" 2>/dev/null | grep -o 'com.apple.security[a-z.\-]*' | sed 's/com.apple.security.//' | tr '\n' ' ')"
done
DMG="build/Anything-$VERSION.dmg"
rm -f "$DMG"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Anything $VERSION" -srcfolder "$STAGE" -format UDZO "$DMG"
# The image is signed too, so that what is notarized and stapled is the thing people download.
[ -n "${SIGN_IDENTITY:-}" ] && codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"
echo "--- made $DMG ($(du -h "$DMG" | cut -f1))"
[ -n "${SIGN_IDENTITY:-}" ] || echo "signed ad hoc: set SIGN_IDENTITY to sign it for other Macs"
