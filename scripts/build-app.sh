#!/bin/bash
# Builds build/Anything.app: the UI app plus the sandboxed renderer XPC service.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG" --arch arm64
BIN="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"
APP="build/Anything.app"
XPC="$APP/Contents/XPCServices/app.anything.Anything.Renderer.xpc"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$XPC/Contents/MacOS"
cp "$BIN/Anything" "$APP/Contents/MacOS/Anything"
cp Support/App-Info.plist "$APP/Contents/Info.plist"
cp "$BIN/AnythingRenderer" "$XPC/Contents/MacOS/AnythingRenderer"
cp Support/Renderer-Info.plist "$XPC/Contents/Info.plist"
# Ad-hoc signatures; entitlements are what put each process in its sandbox.
codesign --force --sign - -o runtime --entitlements Support/Renderer.entitlements "$XPC"
codesign --force --sign - -o runtime --entitlements Support/App.entitlements "$APP"
echo "Built $APP"
