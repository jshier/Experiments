#!/bin/bash
# Builds the PPMd (method 98) archives for NativeZip's PPMdTests, BytesCompression's PPMdITests, and their benchmarks into
# OUTPUT_DIR (default: the repository's TestData/nativezip-ppmd, where `Tools/test-data fetch nativezip-ppmd` puts them). All are 7-Zip's.
#
#   o2-x5.zip … o16-x9.zip   text.txt and binary.bin at every order with 1 MB of memory, which they fill;
#                            -mx=5 starts a full model again, -mx=9 cuts it off
#   m1-x5.zip … m256-x9.zip  large.txt (9 MB) at order 16 with 1, 4, 32, and 256 MB
#   speed-o6-x5.zip          large.txt at order 6 with 16 MB, for the benchmarks
#   small.zip                a file of a byte, and text.txt
#   tiny.zip                 tiny-0.txt … tiny-7.txt at order 4: they never fill 1 MB, so with a header saying more they decode the same
#   stream.zip               text.txt written to a pipe: its sizes and CRC-32 in a data descriptor
#   zipcrypto.zip, aes256.zip   both files, encrypted (password: secret)
#   split.zip.001 …          both files, in 20,000-byte volumes
#   freeze.zip               o8-x5.zip with its first entry's restoration method changed to 2, which 7-Zip refuses
#   vectors.tsv              archive, entry, size, and SHA-256 of what 7-Zip extracts
#
# It writes and deletes only inside the repository's TestData/, its work directory being OUTPUT_DIR/.work (removed on exit).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/nativezip-ppmd}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
in_testdata "$work"
rm -rf "$work"
mkdir "$work"
trap 'rm -rf "$work"' EXIT

perl "$here/make-inputs.pl" "$work"
TZ=UTC touch -t 202612290000 "$work"/*
cd "$work"

# make ARCHIVE ORDER MEGABYTES LEVEL FILE…
make() {
    local archive="$out/$1.zip" order="$2" memory="$3" level="$4"
    shift 4
    rm -f "$archive"
    7zz a -bso0 -bsp0 -tzip -mx="$level" -mm=PPMd -mo="$order" -mmem="${memory}m" -mtc=off "${extra[@]:+${extra[@]}}" "$archive" "$@"
}
extra=()
for order in $(seq 2 16); do
    for level in 5 9; do
        make "o$order-x$level" "$order" 1 "$level" text.txt binary.bin
    done
done
for memory in 1 4 32 256; do
    for level in 5 9; do
        make "m$memory-x$level" 16 "$memory" "$level" large.txt
    done
done
make speed-o6-x5 6 16 5 large.txt
make small 8 1 5 one.txt text.txt
make tiny 4 1 5 tiny-*.txt
extra=(-psecret -mem=ZipCrypto)
make zipcrypto 8 1 9 text.txt binary.bin
extra=(-psecret -mem=AES256)
make aes256 8 1 9 text.txt binary.bin
rm -f "$out"/split.zip.*
extra=(-v20000b)
make split 8 1 9 text.txt binary.bin
rm -f "$out/stream.zip"
7zz a -bsp0 -tzip -mm=PPMd -mo=8 -mmem=1m -mtc=off -so stream.zip text.txt 2> /dev/null | cat > "$out/stream.zip"

# The header is 16 bits, the method its top 4: the byte after a local header's 30, its name's 8 (text.txt), and its extra field's.
cp "$out/o8-x5.zip" "$out/freeze.zip"
perl -e '
    open my $file, "+<:raw", $ARGV[0] or die "$ARGV[0]: $!\n";
    read $file, my $header, 30;
    my ($signature, $name, $extra) = (unpack "V v5 V3 v2", $header)[0, 9, 10];
    die "not a local header\n" unless $signature == 0x04034B50;
    seek $file, 30 + $name + $extra + 1, 0;
    read $file, my $byte, 1;
    seek $file, -1, 1;
    print $file chr(ord($byte) & 0x0F | 0x20);
' "$out/freeze.zip"

for archive in "$out"/*.zip "$out/split.zip.001"; do
    name=$(basename "$archive")
    [[ "$name" == freeze.zip ]] && continue
    for file in $(7zz l -ba -slt -psecret "$archive" | perl -ne '$path = $1 if /^Path = (.*)/; print "$path\n" if /^Method = .*PPMd/'); do
        rm -f extracted
        7zz x -bso0 -bsp0 -so -psecret "$archive" "$file" > extracted
        cmp extracted "$file"
        printf '%s\t%s\t%s\t%s\n' "$name" "$file" "$(stat -f %z extracted)" "$(shasum -a 256 extracted | cut -d ' ' -f 1)"
    done
done > "$work/vectors.tsv"
{ printf 'archive\tentry\tsize\tsha256\n'; cat "$work/vectors.tsv"; } > "$out/vectors.tsv"
