#!/bin/bash
# Works the app hard on a real folder and watches it from outside.
#   scripts/soak.sh <folder> [seconds]
# The app drives itself (see Sources/Anything/Soak.swift) while this samples, twice a second,
# the memory of the app and all its helpers, the window server's memory and processor time, and
# how much memory the system has free. It prints the highest of each and what the app says of
# itself. Nothing is captured from the screen, and no file is read by this script.
set -uo pipefail
cd "$(dirname "$0")/.."
DIR="${1:?usage: soak.sh <folder> [seconds]}"
SECONDS_TO_RUN="${2:-60}"
APP="$PWD/build/Anything.app"
[ -d "$APP" ] || { echo "build the app first: scripts/build-app.sh"; exit 1; }
pgrep -x Anything >/dev/null && { echo "Anything is already running; quit it first"; exit 1; }
REPORT="$HOME/Library/Containers/app.anything.Anything/Data/tmp/soak.txt"
rm -f "$REPORT"
open -n -a "$APP" "$DIR" --args -Soak "$SECONDS_TO_RUN"
sleep 2
PEAK=0; WS_MEM=0; WS_CPU=0; LOW_FREE=100; SAMPLES=0; PEAK_AT=""
while pgrep -x Anything >/dev/null; do
    TOTAL=0
    for PID in $(pgrep -x Anything; pgrep -x AnythingRenderer); do
        KB=$(ps -o rss= -p "$PID" 2>/dev/null | tr -d ' ')
        TOTAL=$((TOTAL + ${KB:-0}))
    done
    WS=$(ps -axo rss=,pcpu=,comm= | awk '/WindowServer$/ {print int($1/1024), int($2); exit}')
    FREE=$(memory_pressure 2>/dev/null | awk -F': ' '/free percentage/ {print int($2)}')
    [ $((TOTAL / 1024)) -gt "$PEAK" ] && { PEAK=$((TOTAL / 1024)); PEAK_AT=$(sed -n 3p "$REPORT" 2>/dev/null); }
    [ "${WS%% *}" -gt "$WS_MEM" ] 2>/dev/null && WS_MEM=${WS%% *}
    [ "${WS##* }" -gt "$WS_CPU" ] 2>/dev/null && WS_CPU=${WS##* }
    [ -n "$FREE" ] && [ "$FREE" -lt "$LOW_FREE" ] && LOW_FREE=$FREE
    SAMPLES=$((SAMPLES + 1))
    # A guard for the machine: this exists to find out what goes wrong, not to let it.
    if [ $((TOTAL / 1024)) -gt "${SOAK_LIMIT_MB:-8000}" ] || { [ -n "$FREE" ] && [ "$FREE" -lt 20 ]; }; then
        echo "STOPPED: $((TOTAL / 1024)) MB resident, $FREE% of memory free, while: $(sed -n 3p "$REPORT" 2>/dev/null)"
        ps -axo rss=,comm= | awk '/Anything/ {printf "  %6d MB %s\n", $1/1024, $2}' | sed 's|/.*/||'
        pkill -x Anything; pkill -x AnythingRenderer
        break
    fi
    [ "$SAMPLES" -gt $((SECONDS_TO_RUN * 2 + 60)) ] && { echo "the app did not finish; stopping it"; pkill -x Anything; break; }
    sleep 0.5
done
echo "--- what the app says"
cat "$REPORT" 2>/dev/null || echo "no report was written"
echo "--- seen from outside, over $SAMPLES samples"
echo "resident memory of the app and its helpers at its highest: $PEAK MB ($PEAK_AT)"
echo "window server at its highest: $WS_MEM MB, $WS_CPU% of a processor"
echo "least memory the system had free: $LOW_FREE%"
