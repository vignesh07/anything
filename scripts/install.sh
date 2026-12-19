#!/bin/bash
# Builds the app and puts it in /Applications, so that Finder offers it under Open With for any
# file or folder and it can be started without this folder. Run again to update it.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh
pkill -x Anything 2>/dev/null || true
DEST="/Applications/Anything.app"
rm -rf "$DEST"
cp -R build/Anything.app "$DEST"
# Tell Launch Services about it now, not whenever it next looks.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
echo "Installed $DEST"
