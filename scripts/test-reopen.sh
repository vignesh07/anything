#!/bin/bash
# Quits the app and starts it again, to check the one thing that cannot be checked inside a
# single run: that a place outside the sandbox, opened once, can be returned to after the app
# has quit and lost its access. The places are made here, outside the app's container; the app
# is handed them the way Finder hands over a file, and remembers them under a name of the
# test's own, so the user's recent places are left alone.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$PWD/build/Anything.app"
OUT="$HOME/Library/Containers/app.anything.Anything/Data/tmp"
KEY=ReopenTestPlaces
DIR="$(mktemp -d)"
trap 'pkill -x Anything 2>/dev/null; rm -rf "$DIR"; defaults delete app.anything.Anything $KEY 2>/dev/null' EXIT
mkdir "$DIR/reopen-place"
echo "left here" > "$DIR/reopen-place/reopen-inside.txt"
echo "a note to come back to" > "$DIR/reopen-note.txt"
FAILED=0

# Starts the app from nothing with the given arguments and waits for what its window shows.
launch() {
    pkill -x Anything 2>/dev/null || true; sleep 1.5
    rm -f "$OUT"/dump-reopen-*.txt "$OUT"/dump-Anything.txt
    open -a "$APP" "$@" -RecentPlacesKey $KEY -Dump 1
    sleep 5
}
# expect <what> <dump file> <text the dump must contain>...
expect() {
    local what="$1" file="$OUT/$2"; shift 2
    for text in "$@"; do
        if ! grep -q -- "$text" "$file" 2>/dev/null; then
            echo "FAIL  $what  [wanted '$text' in $(basename "$file"): $(tr '\n' '|' < "$file" 2>/dev/null || echo missing)]"
            FAILED=1; return
        fi
    done
    echo "PASS  $what"
}

defaults delete app.anything.Anything $KEY 2>/dev/null || true
launch "$DIR/reopen-place" --args
expect "a folder handed to the app is listed" dump-reopen-place.txt "view: FolderContentView" "rows: 1"
launch --args
expect "after quitting, launching with nothing returns to that folder" dump-reopen-place.txt "view: FolderContentView" "rows: 1" "sidebar: reopen-inside.txt"
launch "$DIR/reopen-note.txt" --args
expect "a file handed to the app is shown" dump-reopen-note.txt.txt "view: TextRowsView"
launch --args
expect "after quitting, launching with nothing returns to that file" dump-reopen-note.txt.txt "view: TextRowsView" "1 line"
launch --args -ReopenLastLocation NO
expect "with the preference off, the window opens empty and lists both places" dump-Anything.txt "view: MessageView" "sidebar: $(basename "$HOME"), Desktop, Documents, Downloads, Pictures, reopen-note.txt, reopen-place"
rm -rf "$DIR/reopen-note.txt" "$DIR/reopen-place"
launch --args
expect "with the last place deleted, the window opens empty" dump-Anything.txt "view: MessageView"
launch --args
expect "and a place that could not be returned to is no longer listed" dump-Anything.txt "view: MessageView" "sidebar: $(basename "$HOME"), Desktop, Documents, Downloads, Pictures$"

[ $FAILED = 0 ] && echo "PASS  places are returned to across launches" || { echo "FAIL"; exit 1; }
