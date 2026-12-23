#!/bin/bash
# make-archives.sh OUTPUT_DIR: each compactpro-samples archive without its MacBinary or BinHex wrapper, at OUTPUT_DIR/NAME, and
# for those lsar (unar 1.10.x) reads, `TZ=UTC lsar -j -e macintosh` at OUTPUT_DIR/NAME.json: dates are then the stored local times read as UTC, and names
# Mac Roman (its guess is Japanese for two). For
# NativeStuffIt's and BytesCompression's tests: names, sizes, methods, CRCs, Finder info, dates, and folders without lsar
# installed. Needs `Tools/test-data fetch compactpro-samples` first. Writes only inside the repository's TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
samples="$TESTDATA_ROOT/compactpro-samples"
[[ -d "$samples" ]] || { echo "make-archives: run Tools/test-data fetch compactpro-samples first" >&2; exit 2; }
for tool in lsar unar jq; do
    command -v "$tool" > /dev/null || { echo "make-archives: needs $tool (brew install unar jq)" >&2; exit 2; }
done
out="${1:?usage: make-archives.sh OUTPUT_DIR}"
in_testdata "$out"
cd "$samples"
count=0
while IFS= read -r -d '' file; do
    file="${file#./}"
    case "$file" in .*) continue ;; esac
    name="${file//\//-}"
    name="${name%.hqx}"
    in_testdata "$out/$name"
    if [[ "$file" == *.hqx ]]; then
        unar -q -nr -o "$out/$name.unwrapped" "$file" > /dev/null
        # The one file inside, moved beside the others.
        find "$out/$name.unwrapped" -type f -exec mv {} "$out/$name" \;
        rmdir "$out/$name.unwrapped"
    elif [[ "$(xxd -p -l 1 "$file")" == 01 ]]; then
        cp "$file" "$out/$name" # Published bare.
    else
        # MacBinary: a 128-byte header, the data fork's size at 83.
        size="$((16#$(xxd -p -s 83 -l 4 "$file")))"
        dd if="$file" of="$out/$name" bs=128 skip=1 status=none
        [[ "$size" -ge "$(stat -f %z "$out/$name")" ]] || truncate -s "$size" "$out/$name"
    fi
    json="$(TZ=UTC lsar -j -e macintosh "$out/$name" 2> /dev/null)" || continue
    [[ "$(jq -r '.lsarFormatName // ""' <<< "$json")" == "Compact Pro" ]] || continue
    jq '{format: .lsarFormatName, entries: [.lsarContents[] | del(.XADIndex)]}' <<< "$json" > "$out/$name.json"
    count=$((count + 1))
done < <(find . -type f -print0 | sort -z)
echo "make-archives: $count archives" >&2
