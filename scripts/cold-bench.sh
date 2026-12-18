#!/bin/bash
# Cold-cache benchmark: flushes the disk cache before every measurement, so each
# tool reads the file from disk. Needs sudo for `purge`; run it in a real terminal.
#   scripts/cold-bench.sh <big-file> [needle] [path-to-ripgrep]
set -uo pipefail
cd "$(dirname "$0")/.."
FILE="${1:?usage: cold-bench.sh <big-file> [needle] [path-to-ripgrep]}"
NEEDLE="${2:-UNIQUE-NEEDLE-zqx}"
RG="${3:-$(command -v rg || true)}"
BENCH="$(swift build -c release --arch arm64 --show-bin-path)/AnythingBench"
[ -x "$BENCH" ] || swift build -c release --arch arm64 --product AnythingBench
GB=$(python3 -I -c "import os,sys;print(os.path.getsize(sys.argv[1])/1e9)" "$FILE")
sudo -v || exit 1
now() { python3 -I -c 'import time;print(time.time())'; }
cold() { # label, command...
    local label="$1"; shift
    sudo purge
    local s; s=$(now); "$@" >/dev/null 2>&1; local e; e=$(now)
    python3 -I -c "print('%-44s %7.0f ms  %5.2f GB/s' % ('$label', ($e-$s)*1000, $GB/($e-$s)))"
}
printf "File: %s (%.2f GB). Every line below starts from an empty disk cache.\n" "$FILE" "$GB"
sudo purge
ANYTHING_COLD=1 "$BENCH" "$FILE" "$NEEDLE" | awk '/index pass 1/ {printf "%-44s %7.0f ms  %5.2f GB/s\n", "Anything: index every line", $4, $6}'
sudo purge
ANYTHING_COLD=1 ANYTHING_ONLY=find "$BENCH" "$FILE" "$NEEDLE" | awk '/find pass 1/ {printf "%-44s %7.0f ms  %5.2f GB/s\n", "Anything: case-insensitive search", $4, $6}'
[ -n "$RG" ] && cold "ripgrep: case-insensitive search (-i -F)" "$RG" -c -i -F "$NEEDLE" "$FILE"
[ -n "$RG" ] && cold "ripgrep: count lines" "$RG" -c "" "$FILE"
cold "wc -l" /usr/bin/wc -l "$FILE"
cold "grep -c -F" /usr/bin/grep -c -F "$NEEDLE" "$FILE"
