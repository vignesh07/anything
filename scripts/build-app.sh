#!/bin/bash
# Builds build/Anything.app: the UI app plus the sandboxed renderer XPC service.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
# UNIVERSAL=1 builds for Apple silicon and Intel together; otherwise for Apple silicon, which is quicker.
# SIGN_IDENTITY names a certificate to sign with ("Developer ID Application: ..."); otherwise the
# signature is ad hoc, which runs on this Mac and no other.
ARCHS=(--arch arm64)
[ "${UNIVERSAL:-0}" = 1 ] && ARCHS=(--arch arm64 --arch x86_64)
SIGN="${SIGN_IDENTITY:--}"
STAMP=()
[ "$SIGN" != "-" ] && STAMP=(--timestamp)
swift build -c "$CONFIG" "${ARCHS[@]}"
BIN="$(swift build -c "$CONFIG" "${ARCHS[@]}" --show-bin-path)"
APP="build/Anything.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN/Anything" "$APP/Contents/MacOS/Anything"
cp Support/App-Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# A pool of identical renderers, each its own sandboxed process, so one bad file
# cannot take every window down. Ad-hoc signatures; the entitlements are what put
# each process in its sandbox. The thumbnailers are the same program under other
# names: pictures nobody opened are decoded apart from the files somebody did.
for NAME in Renderer Renderer2 Renderer3 Thumbnailer Thumbnailer2 Thumbnailer3; do
    ID="app.anything.Anything.$NAME"
    XPC="$APP/Contents/XPCServices/$ID.xpc"
    mkdir -p "$XPC/Contents/MacOS"
    cp "$BIN/AnythingRenderer" "$XPC/Contents/MacOS/AnythingRenderer"
    sed "s/app.anything.Anything.Renderer/$ID/" Support/Renderer-Info.plist > "$XPC/Contents/Info.plist"
    codesign --force --sign "$SIGN" ${STAMP[@]+"${STAMP[@]}"} -o runtime --entitlements Support/Renderer.entitlements "$XPC"
done
codesign --force --sign "$SIGN" ${STAMP[@]+"${STAMP[@]}"} -o runtime --entitlements Support/App.entitlements "$APP"
echo "Built $APP"
