#!/bin/bash
# make-manifests.sh OUTPUT_DIR: `lsar -j` (unar 1.10.x) on every sample of the stuffit-samples set that lsar reads as
# a StuffIt archive (classic, StuffIt 5, StuffIt X; not the wrapped ones), with `TZ=UTC`: dates are then the stored
# local times read as UTC (XADMaster applies the zone's offset today, so a fixed zone makes them exact). One JSON per
# sample at OUTPUT_DIR/PATH.json, for NativeStuffIt's listing tests (names, sizes, methods, CRCs, Finder info, dates)
# without lsar installed. Needs `Tools/test-data fetch stuffit-samples` first. Writes only inside the repository's
# TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
samples="$TESTDATA_ROOT/stuffit-samples"
[[ -d "$samples" ]] || { echo "make-manifests: run Tools/test-data fetch stuffit-samples first" >&2; exit 2; }
command -v lsar > /dev/null || { echo "make-manifests: needs lsar (brew install unar)" >&2; exit 2; }
out="${1:?usage: make-manifests.sh OUTPUT_DIR}"
in_testdata "$out"
count=0
cd "$samples"
while IFS= read -r -d '' file; do
    file="${file#./}"
    case "$file" in *.txt|*.tsv|*.md) continue ;; esac
    json="$(TZ=UTC lsar -j "$file" 2> /dev/null)" || continue
    format="$(jq -r '.lsarFormatName // ""' <<< "$json")"
    case "$format" in StuffIt|"StuffIt 5"|"StuffIt X") ;; *) continue ;; esac
    in_testdata "$out/$file.json"
    mkdir -p "$(dirname "$out/$file.json")"
    jq '{format: .lsarFormatName, entries: [.lsarContents[] | del(.XADDataOffset, .XADDataLength, .XADIndex)]}' <<< "$json" > "$out/$file.json"
    count=$((count + 1))
done < <(find . -type f -print0 | sort -z)
echo "make-manifests: $count manifests" >&2
