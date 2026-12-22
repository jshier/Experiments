#!/bin/bash
# Builds the split archives for NativeZip's SplitTests into OUTPUT_DIR (default: the repository's TestData/nativezip-split,
# where `Tools/test-data fetch nativezip-split` puts them): sets with disk numbers from Info-ZIP's zip (`-s`), and sets
# cut without looking from 7-Zip (`-v`), with manifest.tsv (each file's path, size, and SHA-256) of the tree they hold.
# Needs macOS's zip and 7zz. Run from anywhere.
#
# It writes and deletes only inside the repository's TestData/.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/nativezip-split}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
in_testdata "$work"
rm -rf "$work"
mkdir -p "$work/tree/many" "$work/random"
trap 'rm -rf "$work"' EXIT

# The tree: text over several parts, random bytes over more, and files smaller than a part, so parts end inside entries,
# between them, and (7-Zip's) inside headers. One fixed time.
perl -e '
    use strict; srand(20261222); my $dir = shift;
    my @words = qw(split archive volume part disk header offset entry payload stream block of the a in to and);
    my $text = sub { my $t = ""; $t .= $words[int rand @words] . (rand() < 0.1 ? "\n" : " ") while length $t < $_[0]; substr($t, 0, $_[0]) };
    my $put = sub { open(my $f, ">:raw", "$dir/$_[0]") or die; print $f $_[1]; close $f };
    $put->("text.txt", $text->(1_200_000));
    $put->("random.bin", pack("C*", map { int rand 256 } 1 .. 300_000));
    $put->("empty", "");
    $put->(sprintf("many/%03d.txt", $_), $text->(50 + int rand 4000)) for 1 .. 120;
' "$work/tree"
find "$work/tree" -exec touch -h -t 202612220000 {} +
(cd "$work/tree" && find . -type f | sort | while read -r file; do
    printf '%s\t%s\t%s\n' "${file#./}" "$(stat -f %z "$file")" "$(shasum -a 256 "$file" | cut -d' ' -f1)"
done) > "$out/manifest.tsv"

fresh() { in_testdata "$out/$1.zip"; rm -f "$out/$1".z* ; }
# Info-ZIP: NAME.z01, …, NAME.zip, each record naming a disk and an offset in it.
info_zip() { fresh "$1"; (cd "$work/tree" && zip -q -r -X -s 64k "${@:2}" "$out/$1.zip" .); }
info_zip deflated
info_zip stored -0
info_zip encrypted -P secret
# ZIP64 records, whose fields name disks of their own.
info_zip zip64 -fz
# One part of a set that needed no more: the marker it starts with says so.
in_testdata "$out/one.zip"
rm -f "$out/one.zip"
(cd "$work/tree" && zip -q -r -X -s 1g "$out/one.zip" many)
# More disks than two digits number: NAME.z99, NAME.z100, ….
perl -e 'srand(7); print pack("L*", map { int rand 2**32 } 1 .. 1_700_000)' > "$work/random/random.bin"
touch -t 202612220000 "$work/random/random.bin"
fresh hundred
(cd "$work/random" && zip -q -0 -X -s 64k "$out/hundred.zip" random.bin)

# 7-Zip: NAME.zip.001, …, cut anywhere.
seven_zip() { fresh "$1"; (cd "$work/tree" && 7zz a -bd -tzip "${@:2}" "$out/$1.zip" . > /dev/null); }
seven_zip raw -v70001b
seven_zip raw-aes -v70001b -mem=AES256 -psecret
seven_zip raw-stored -v70001b -mx=0
