#!/bin/bash
# Thumbnail benchmark: Anything's thumbnailer against the two tools macOS ships, on the same files.
#   scripts/thumb-bench.sh <folder-of-pictures> [pixels]
# Read the comparison with care. Neither tool does quite the same job:
#   sips      decodes, scales, then also encodes each result and writes it to disk, one file at a time.
#   qlmanage  asks Quick Look, which keeps a cache of its own: a second run is not a first run.
# Anything's figures are the decode alone, to pixels in memory, without the sandbox or the trip
# between processes; `Anything --selftest` reports the rate through both.
set -uo pipefail
cd "$(dirname "$0")/.."
DIR="${1:?usage: thumb-bench.sh <folder-of-pictures> [pixels]}"
PX="${2:-320}"
swift build -c release --arch arm64 --product AnythingBench >/dev/null || exit 1
BENCH="$(swift build -c release --arch arm64 --show-bin-path)/AnythingBench"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
FILES=()
while IFS= read -r -d '' f; do FILES+=("$f"); done < <(find "$DIR" -maxdepth 1 -type f ! -name '.*' -print0)
N=${#FILES[@]}
[ "$N" -gt 0 ] || { echo "no files in $DIR"; exit 1; }
now() { python3 -I -c 'import time;print(time.time())'; }
timed() { # label, command...
    local label="$1"; shift
    local s; s=$(now); "$@" >/dev/null 2>&1; local e; e=$(now)
    python3 -I -c "print('%-52s %7.0f ms  %7.0f /s' % ('$label', ($e-$s)*1000, $N/($e-$s)))"
}
"$BENCH" --thumbs "$DIR" "$PX"
echo
echo "$N files, each tool run once over all of them:"
mkdir -p "$OUT/sips" "$OUT/ql"
timed "sips -Z $PX (decodes, encodes and writes)" /usr/bin/sips -Z "$PX" "${FILES[@]}" --out "$OUT/sips"
timed "qlmanage -t -s $PX (Quick Look, with its cache)" /usr/bin/qlmanage -t -s "$PX" -o "$OUT/ql" "${FILES[@]}"
