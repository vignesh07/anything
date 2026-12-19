#!/bin/bash
# Opens a deliberately hostile HTML page in the built app while a local server
# records every request. The page tries scripts, images, stylesheets, frames,
# media, fetch, redirects and form posts. Passing means the server saw nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$PWD/build/Anything.app"
LOG="$(mktemp)"
python3 -I scripts/hit-logger.py "$LOG" & SERVER=$!
trap 'kill $SERVER 2>/dev/null; pkill -x Anything 2>/dev/null; rm -f "$LOG"; defaults delete app.anything.Anything TestRecentPlaces 2>/dev/null' EXIT
sleep 1
curl -s -o /dev/null http://127.0.0.1:8765/control
grep -q "/control" "$LOG" || { echo "FAIL  the logging server is not recording"; exit 1; }
: > "$LOG"
pkill -x Anything 2>/dev/null || true; sleep 1.5
# The page must actually be rendered for this test to mean anything.
# The page is remembered under a name of the test's own, so it is not what the app reopens for the user.
open -a "$APP" "$PWD/Tests/Fixtures/hostile.html" --args -WebRendering always -RecentPlacesKey TestRecentPlaces
sleep 7
if [ -s "$LOG" ]; then echo "FAIL  the page reached the network:"; cat "$LOG"; exit 1; fi
echo "PASS  hostile page made no network requests"
