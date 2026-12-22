#!/bin/bash
# make-large.sh OUTPUT_DIR: large cabinets for comparing whole programs (`Unwrap/Scripts/compare-cli`, `Tools/compare-runs`):
#
#   lzx.cab, mszip.cab, quantum.cab   dickens, mozilla, ooffice, and samba (Silesia, 89 MB) in one folder of each method,
#                                     LZX and Quantum with 2 MiB windows, LZX with E8 translation
#   small-10000.cab                   10,000 files of 1-3 KB of text in 100 directories, one MSZIP folder
#   folders.cab                       eight files of 4 MB of text, a folder each, MSZIP and LZX in turn
#
# No tool here writes LZX or Quantum, or several folders: `cabinet-pack` (NativeCab's Fixtures/CabinetPack), over the encoders
# NativeCab's tests use, does. 7-Zip and cabextract are checked to extract what was packed. Needs `Tools/corpus fetch`,
# Homebrew's sevenzip and cabextract, and a release build of cabinet-pack (made here, some minutes the first time).
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
root="$(cd "$here/../../.." && pwd)"
corpus="${CORPUS_DIR:-$HOME/Scratch/corpus.noindex}/silesia"
files=("$corpus/dickens" "$corpus/mozilla" "$corpus/ooffice" "$corpus/samba")
for file in "${files[@]}"; do
    [[ -f "$file" ]] || { echo "make-large: no $file: run Tools/corpus fetch" >&2; exit 2; }
done
for tool in cabextract 7zz; do
    command -v "$tool" > /dev/null || { echo "make-large: needs $tool (brew install cabextract sevenzip)" >&2; exit 2; }
done
out="${1:?usage: make-large.sh OUTPUT_DIR}"
in_testdata "$out"
swift build --package-path "$root/NativeCab" -c release -j 8 --product cabinet-pack >&2
pack="$(swift build --package-path "$root/NativeCab" -c release --show-bin-path)/cabinet-pack"
for name in lzx mszip quantum small-10000 folders; do
    in_testdata "$out/$name.cab"
done
expected="$(cat "${files[@]}" | shasum -a 256)"
for method in lzx mszip quantum; do
    "$pack" "$method" "$out/$method.cab" "${files[@]}"
    [[ "$(7zz x -so "$out/$method.cab" 2> /dev/null | shasum -a 256)" == "$expected" ]] || { echo "make-large: 7zz reads $method.cab otherwise" >&2; exit 1; }
    [[ "$(cabextract -q -p "$out/$method.cab" | shasum -a 256)" == "$expected" ]] || { echo "make-large: cabextract reads $method.cab otherwise" >&2; exit 1; }
done
for name in small-10000 folders; do
    "$pack" "$name" "$out/$name.cab"
    [[ "$(7zz x -so "$out/$name.cab" 2> /dev/null | shasum -a 256)" == "$(cabextract -q -p "$out/$name.cab" | shasum -a 256)" ]] \
        || { echo "make-large: 7zz and cabextract differ on $name.cab" >&2; exit 1; }
done
