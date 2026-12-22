#!/bin/bash
# Writes appcast.xml, the feed Sparkle reads to learn of a new version, for one disk image.
#   scripts/appcast.sh <Anything-x.y.z.dmg> [url of the disk image]
# The image is signed with the update key kept in the login keychain (account "anything"), which
# is what lets an installed copy trust it. Run this on the image that was notarized and stapled:
# stapling changes the file, and the signature is of the file.
set -euo pipefail
cd "$(dirname "$0")/.."
DMG="${1:?usage: appcast.sh <disk image> [url]}"
TOOLS=.build/artifacts/sparkle/Sparkle/bin
[ -x "$TOOLS/sign_update" ] || swift package resolve
MOUNT=$(hdiutil attach -nobrowse -readonly "$DMG" | grep -o "/Volumes/.*" | tail -1)
PLIST="$MOUNT/Anything.app/Contents/Info.plist"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")
MINIMUM=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$PLIST")
hdiutil detach "$MOUNT" -quiet
URL="${2:-https://github.com/vignesh07/anything/releases/download/v$VERSION/Anything-$VERSION.dmg}"
SIGNED=$("$TOOLS/sign_update" --account anything "$DMG")
OUT="${APPCAST:-appcast.xml}"
cat > "$OUT" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
    <channel>
        <title>Anything</title>
        <link>https://github.com/vignesh07/anything</link>
        <item>
            <title>Anything $VERSION</title>
            <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
            <sparkle:version>$BUILD</sparkle:version>
            <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>$MINIMUM</sparkle:minimumSystemVersion>
            <sparkle:releaseNotesLink>https://github.com/vignesh07/anything/releases/tag/v$VERSION</sparkle:releaseNotesLink>
            <enclosure url="$URL" $SIGNED type="application/octet-stream"/>
        </item>
    </channel>
</rss>
XML
echo "wrote $OUT for Anything $VERSION (build $BUILD)"
