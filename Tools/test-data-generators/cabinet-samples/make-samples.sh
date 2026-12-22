#!/bin/bash
# make-samples.sh OUTPUT_DIR: the 154 cabinets inside Microsoft's DirectX redistributable of June 2010 (the
# cabinet-packages set: an IExpress program, itself a cabinet), as OUTPUT_DIR/NAME.cab, and OUTPUT_DIR/manifest.tsv: every
# file of each as cabextract extracts it with TZ=UTC (the stored local times read as UTC), one a line, tab-separated:
# cabinet, mode, seconds since 1970, size, SHA-256, name. 87 are LZX (2 MiB windows), 67 MSZIP. 7-Zip's extraction of
# each is checked to hold the same bytes. Needs Homebrew's cabextract and sevenzip. Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
package="$TESTDATA_ROOT/cabinet-packages/directx_Jun2010_redist.exe"
[[ -f "$package" ]] || { echo "make-samples: run Tools/test-data fetch cabinet-packages first" >&2; exit 2; }
for tool in cabextract 7zz; do
    command -v "$tool" > /dev/null || { echo "make-samples: needs $tool (brew install cabextract sevenzip)" >&2; exit 2; }
done
out="${1:?usage: make-samples.sh OUTPUT_DIR}"
in_testdata "$out"
export TZ=UTC LC_ALL=C
umask 022
work="$out/work"
in_testdata "$work"
mkdir -p "$work/package"
cabextract -q -d "$work/package" "$package"
in_testdata "$out/manifest.tsv"
: > "$out/manifest.tsv"
count=0
while IFS= read -r -d '' cabinet; do
    name="$(basename "$cabinet")"
    in_testdata "$out/$name"
    mv "$cabinet" "$out/$name"
    mkdir "$work/one" "$work/other"
    cabextract -q -d "$work/one" "$out/$name" 2> /dev/null
    7zz x -y -bd -o"$work/other" "$out/$name" > /dev/null
    (cd "$work/one" && find . -type f -print0 | sort -z | while IFS= read -r -d '' file; do
        file="${file#./}"
        cmp -s "$file" "$work/other/$file" || { echo "make-samples: cabextract and 7zz differ on $file of $name" >&2; exit 1; }
        printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$(stat -f '%OLp%t%m%t%z' "$file")" "$(shasum -a 256 < "$file" | cut -c1-64)" "$file" "" | sed $'s/\t$//'
    done) >> "$out/manifest.tsv"
    rm -r "$work/one" "$work/other"
    count=$((count + 1))
done < <(find "$work/package" -type f -iname '*.cab' -print0 | sort -z)
rm -r "$work"
echo "make-samples: $count cabinets" >&2
