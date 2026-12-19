#!/bin/bash
# Adds up the memory of every process of a running Anything: the app, the renderers that hold open
# files and the renderers that make thumbnails. A thumbnail the app keeps is counted against the
# renderer that made it, so the app's own figure leaves them out and only the sum is fair.
#
# With a log file it waits for `--uitest-perf` to say it is holding still, and measures then:
#   build/Anything.app/Contents/MacOS/Anything --uitest --uitest-perf > perf.log & scripts/footprint.sh perf.log
# `footprint` stops a process while it looks, so it must not run while anything is being timed.
set -uo pipefail
if [ $# -gt 0 ]; then
    until grep -q "holding for an outside measurement" "$1" 2>/dev/null; do
        pgrep -x Anything >/dev/null || { echo "Anything is not running"; exit 1; }
        sleep 0.2
    done
fi
PIDS=$(pgrep -x Anything; pgrep -x AnythingRenderer)
[ -n "$PIDS" ] || { echo "Anything is not running"; exit 1; }
# One look at all of them together: a fraction of a second.
REPORT=$(footprint $(printf -- "-p %s " $PIDS) 2>/dev/null)
TOTAL=0
for PID in $PIDS; do
    NAME=$(ps -o command= -p "$PID" | sed -E 's/.*app\.anything\.Anything\.([A-Za-z0-9]+)\.xpc.*/\1/; s/.*MacOS\/Anything( .*)?$/App/')
    KB=$(echo "$REPORT" | awk -v pid="[$PID]:" '
        $2 == pid { mine = 1 }
        mine && /phys_footprint:/ { v = $2; if ($3 == "MB") v *= 1024; if ($3 == "GB") v *= 1048576; if ($3 == "B") v /= 1024; print int(v); exit }')
    [ -n "$KB" ] || continue
    printf "%-14s %5d MB\n" "$NAME" $((KB / 1024))
    TOTAL=$((TOTAL + KB))
done
printf "%-14s %5d MB\n" "All processes" $((TOTAL / 1024))
