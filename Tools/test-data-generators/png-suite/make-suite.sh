#!/bin/bash
# make-suite.sh OUTPUT_DIR: PngSuite's files, and pixels.tsv, what libpng makes of each (pixels.c). For BytesImage's tests.
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
out="${1:?usage: make-suite.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
tar -xzf "$here/../../../TestData/png-suite-download/PngSuite-2017jul19.tgz" -C "$out"
prefix="$(brew --prefix libpng)"
program="$(mktemp -d)/pixels"
trap 'rm -f "$program"; rmdir "$(dirname "$program")"' EXIT
clang -O2 -I"$prefix/include" "$here/pixels.c" -L"$prefix/lib" -lpng16 -lz -o "$program"
"$program" "$out"/*.png > "$out/pixels.tsv"
