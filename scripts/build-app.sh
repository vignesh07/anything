#!/bin/bash
# Builds build/Anything.app: the UI app plus the sandboxed renderer XPC service.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG" --arch arm64
BIN="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"
APP="build/Anything.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN/Anything" "$APP/Contents/MacOS/Anything"
cp Support/App-Info.plist "$APP/Contents/Info.plist"
# A pool of identical renderers, each its own sandboxed process, so one bad file
# cannot take every window down. Ad-hoc signatures; the entitlements are what put
# each process in its sandbox.
for SUFFIX in "" 2 3; do
    ID="app.anything.Anything.Renderer$SUFFIX"
    XPC="$APP/Contents/XPCServices/$ID.xpc"
    mkdir -p "$XPC/Contents/MacOS"
    cp "$BIN/AnythingRenderer" "$XPC/Contents/MacOS/AnythingRenderer"
    sed "s/app.anything.Anything.Renderer/$ID/" Support/Renderer-Info.plist > "$XPC/Contents/Info.plist"
    codesign --force --sign - -o runtime --entitlements Support/Renderer.entitlements "$XPC"
done
codesign --force --sign - -o runtime --entitlements Support/App.entitlements "$APP"
echo "Built $APP"
