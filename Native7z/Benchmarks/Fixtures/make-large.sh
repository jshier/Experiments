#!/bin/bash
# Builds the native7z-large set into OUTPUT_DIR (default: the repository's TestData/native7z-large, where
# `Tools/test-data fetch native7z-large` puts it): one large LZMA folder no worker can split (7-Zip's LZMA, one
# thread), for Native7z's reading of a big packed stream (read-ahead, cold and warm) and its benchmarks.
#
# The content is 192 MiB of a real file from its 256th MiB on, the VTK mesh in rar-corpora's
# zenodo-rar5-solid/local3b_kf5_15_utm_vtk.rar (text numbers, compressing about 5:1; its first megabytes compress
# 40:1, too little to read), taken out with rar-references' `unrar`. Writes vtk.7z, vtk.7z.slt (`7zz l -slt`), and vtk.sha256 (the content's SHA-256).
#
# It writes and deletes only inside the repository's TestData/: OUTPUT_DIR must be there, and the work directory is
# OUTPUT_DIR/.work (removed on exit).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/native7z-large}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
in_testdata "$work"
rm -rf "$work"
mkdir "$work"
trap 'rm -rf "$work"' EXIT
umask 022
export TZ=UTC
sevenzip=$(command -v 7zz) || { echo "error: 7zz isn't installed (brew install sevenzip)" >&2; exit 2; }
unrar="$TESTDATA_ROOT/rar-references/unrar"
rar="$TESTDATA_ROOT/rar-corpora/zenodo-rar5-solid/local3b_kf5_15_utm_vtk.rar"
[[ -x "$unrar" ]] || { echo "error: no $unrar (Tools/test-data fetch rar-references)" >&2; exit 2; }
[[ -f "$rar" ]] || { echo "error: no $rar (Tools/test-data fetch rar-corpora)" >&2; exit 2; }
"$sevenzip" i | head -2 | tail -1 > "$out/VERSION"

offset=$((256 << 20)) size=$((192 << 20))
slice="$work/vtk.txt"
in_testdata "$slice"
# `dd` closes the pipe after OFFSET + SIZE bytes, so `unrar` ends on SIGPIPE: its status is the size check below.
{ "$unrar" p -inul "$rar" || true; } | dd bs=1m iflag=fullblock skip=$((offset >> 20)) count=$((size >> 20)) of="$slice" 2> /dev/null
[[ $(stat -f %z "$slice") -eq $size ]] || { echo "error: $rar gave fewer than $size bytes" >&2; exit 1; }
touch -t 202003230532 "$slice"

in_testdata "$out/vtk.7z"
rm -f "$out/vtk.7z"
(cd "$work" && "$sevenzip" a -bd -m0=LZMA:d=32m -mmt=1 -mtc=off -mta=off "$out/vtk.7z" vtk.txt > /dev/null)
"$sevenzip" l -slt "$out/vtk.7z" > "$out/vtk.7z.slt"
shasum -a 256 "$slice" | perl -ane 'print "$F[0]\n"' > "$out/vtk.sha256"
