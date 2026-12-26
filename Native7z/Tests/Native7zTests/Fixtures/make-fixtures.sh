#!/bin/bash
# Builds the 7z fixtures for Native7z's tests into OUTPUT_DIR (default: the repository's TestData/native7z-formats,
# where `Tools/test-data fetch native7z-formats` puts them), with 7-Zip's own `7zz` (Homebrew's sevenzip) and Perl.
# Run from anywhere.
#
# For each archive NAME.7z it writes NAME.slt (`7zz l -slt`) and NAME.manifest (the tree `7zz x` extracts, by
# manifest.pl: type, mode, size, mtime, SHA-256 or link target), made at generation time: the tests compare their
# extraction with 7-Zip's item by item. Encrypted archives use the password `secret`.
#
# It writes and deletes only inside the repository's TestData/: OUTPUT_DIR must be there, and the work directory is
# OUTPUT_DIR/.work (removed on exit).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/native7z-formats}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
in_testdata "$work"
if [[ -d "$work" ]]; then chmod -R u+w "$work"; fi
rm -rf "$work"
mkdir "$work"
cleanup() {
    if [[ -d "$work" ]]; then
        chmod -R u+w "$work"
        rm -rf "$work"
    fi
}
trap cleanup EXIT
umask 022
export TZ=UTC
sevenzip=$(command -v 7zz) || { echo "error: 7zz isn't installed (brew install sevenzip)" >&2; exit 2; }
"$sevenzip" i | head -2 | tail -1 > "$out/VERSION"

perl "$here/make-trees.pl" "$work"

# record NAME [PASSWORD]: NAME.slt, and NAME.manifest from 7-Zip's own extraction.
record() {
    local name="$1" password="${2:-}" extracted="$work/extracted-$1"
    "$sevenzip" l -slt ${password:+"-p$password"} "$out/$name.7z" > "$out/$name.slt"
    in_testdata "$extracted"
    mkdir "$extracted"
    "$sevenzip" x -bd -snld20 -y ${password:+"-p$password"} "-o$extracted" "$out/$name.7z" > /dev/null
    perl "$here/manifest.pl" "$extracted" > "$out/$name.manifest"
    chmod -R u+w "$extracted"
    rm -rf "$extracted"
}

# make NAME SOURCE [PASSWORD] -- 7zz OPTIONS...: NAME.7z of the tree work/SOURCE (its contents, not the directory).
make() {
    local name="$1" source="$2" password="$3"
    shift 4
    in_testdata "$out/$name.7z"
    rm -f "$out/$name.7z"
    (cd "$work/$source" && "$sevenzip" a -bd -snl ${password:+"-p$password"} "$@" "$out/$name.7z" . > /dev/null)
    record "$name" "$password"
}

# Every coder over the sample tree (solid, LZMA2, is 7-Zip's default).
make lzma2 sample "" --
make lzma2-nonsolid sample "" -- -ms=off
make lzma2-fast sample "" -- -mx=1
make lzma sample "" -- -m0=LZMA
make lzma-eos sample "" -- -m0=LZMA:eos
make ppmd sample "" -- -m0=PPMd
make ppmd-order32 sample "" -- -m0=PPMd:mem=64m:o=32 -ms=off
make bzip2 sample "" -- -m0=BZip2
make bzip2-mt sample "" -- -m0=BZip2 -mmt=4 -mx=9
make deflate sample "" -- -m0=Deflate
make deflate64 sample "" -- -m0=Deflate64
make copy sample "" -- -m0=Copy
make copy-plain-header sample "" -- -m0=Copy -mhc=off
make lzma2-plain-header sample "" -- -mhc=off
make times sample "" -- -mtc=on -mta=on
make solid-blocks sample "" -- -ms=e

# The filters, over code.
for filter in BCJ BCJ2 ARM ARMT ARM64 PPC SPARC IA64 RISCV Delta:4; do
    name=$(echo "$filter" | tr '[:upper:]' '[:lower:]' | tr -d ':')
    make "filter-$name" exe "" -- "-mf=$filter"
done
make filter-swap2 exe "" -- -m0=Swap2 -m1=LZMA2
make filter-swap4 exe "" -- -m0=Swap4 -m1=LZMA2
make filter-bcj-lzma exe "" -- -m0=BCJ -m1=LZMA
make filter-bcj2-ppmd exe "" -- -mf=BCJ2 -m0=PPMd -ms=off

# Encryption: data only, then the header too, over several coders.
make aes sample secret -- -mhe=off
make aes-header sample secret -- -mhe=on
make aes-nonsolid sample secret -- -mhe=on -ms=off
# A folder per file, the header plain: workers starting together all need the folders' one key.
make aes-data-nonsolid sample secret -- -mhe=off -ms=off
make aes-copy sample secret -- -m0=Copy -mhe=on
make aes-ppmd sample secret -- -m0=PPMd -mhe=off
make aes-bcj2 exe secret -- -mf=BCJ2 -mhe=on

# Every other coder behind AES, and every filter: the cipher gives each its input in other pieces than a file does.
make aes-lzma sample secret -- -m0=LZMA -mhe=on
make aes-bzip2 sample secret -- -m0=BZip2 -mmt=4 -mhe=on
make aes-deflate sample secret -- -m0=Deflate -mhe=on
make aes-deflate64 sample secret -- -m0=Deflate64 -mhe=on
for filter in BCJ ARM ARMT ARM64 PPC SPARC IA64 RISCV Delta:4; do
    name=$(echo "$filter" | tr '[:upper:]' '[:lower:]' | tr -d ':')
    make "aes-filter-$name" exe secret -- "-mf=$filter" -mhe=on
done
make aes-filter-swap2 exe secret -- -m0=Swap2 -m1=LZMA2 -mhe=on
make aes-filter-swap4 exe secret -- -m0=Swap4 -m1=LZMA2 -mhe=on
# A folder per file, of every size around a block of the cipher's: what's packed ends anywhere in the last one.
for coder in Copy LZMA LZMA2 PPMd BZip2 Deflate Deflate64; do
    name=$(echo "$coder" | tr '[:upper:]' '[:lower:]')
    make "sizes-$name" sizes "" -- "-m0=$coder" -ms=off
    make "aes-sizes-$name" sizes secret -- "-m0=$coder" -ms=off -mhe=off
done
# A long password beyond ASCII and beyond 16 bits (`Fixtures.longPassword`): the key is made from its UTF-16.
long_password='pässwörd 日本語 😀 Ελληνικά, forty-odd characters of it'
LC_ALL=en_US.UTF-8 make aes-password small "$long_password" -- -mhe=on

# LZMA2 in several dictionary-reset blocks (7-Zip's multithreaded encoder): 1 MiB dictionary, 4 threads.
mkdir -p "$work/blocks"
cat "$work/sample/text/odd.txt" "$work/sample/binary/random.bin" "$work/sample/text/odd.txt" "$work/sample/text/odd.txt" \
    "$work/sample/text/lorem.txt" > "$work/blocks/mixed.bin"
make lzma2-blocks blocks "" -- -md=1m -mmt=4
make aes-lzma2-blocks blocks secret -- -md=1m -mmt=4 -mhe=on

# Every filter over several such blocks (256 KiB dictionary, 1 MiB blocks), alone and behind AES.
for filter in BCJ BCJ2 ARM ARMT ARM64 PPC SPARC IA64 RISCV Delta:4 Delta:7; do
    name=$(echo "$filter" | tr '[:upper:]' '[:lower:]' | tr -d ':')
    make "blocks-$name" dense "" -- "-mf=$filter" -m0=LZMA2:d=256k:c=1m -mmt=4
    make "aes-blocks-$name" dense secret -- "-mf=$filter" -m0=LZMA2:d=256k:c=1m -mmt=4 -mhe=on
done
for filter in Swap2 Swap4; do
    name=$(echo "$filter" | tr '[:upper:]' '[:lower:]')
    make "blocks-$name" dense "" -- "-m0=$filter" -m1=LZMA2:d=256k:c=1m -mmt=4
    make "aes-blocks-$name" dense secret -- "-m0=$filter" -m1=LZMA2:d=256k:c=1m -mmt=4 -mhe=on
done

# An update archive with an anti item (7-Zip's deletion marker): two.txt was in the base, not on disk.
mkdir -p "$work/anti"
printf 'one\n' > "$work/anti/one.txt"
printf 'two\n' > "$work/anti/two.txt"
in_testdata "$work/anti-base.7z"
(cd "$work/anti" && "$sevenzip" a -bd "$work/anti-base.7z" one.txt two.txt > /dev/null)
rm "$work/anti/two.txt"
in_testdata "$out/anti.7z"
rm -f "$out/anti.7z"
(cd "$work/anti" && "$sevenzip" u -bd "$work/anti-base.7z" -u- "-up0q3r2x2y2z0w2!$out/anti.7z" '*' > /dev/null)
"$sevenzip" l -slt "$out/anti.7z" > "$out/anti.slt"

# No entries at all (an empty directory's contents).
mkdir -p "$work/nothing"
make empty nothing "" --

# Several volumes (refused).
for volume in "$out"/multi.7z.*; do
    if [[ -e "$volume" ]]; then in_testdata "$volume" && rm -f "$volume"; fi
done
(cd "$work/sample/text" && "$sevenzip" a -bd -v200k "$out/multi.7z" . > /dev/null)

# Small archives, for the sweeps over every cut and every byte.
make small small "" --
make small-ppmd small "" -- -m0=PPMd
make small-bcj2 small "" -- -mf=BCJ2
make small-copy small "" -- -m0=Copy -mhc=off
make small-aes-header small secret -- -mhe=on

# The benchmarks' archives: 1,000 and 4,000 small files, solid and not (listings only: the benchmarks check
# themselves against these trees' sizes).
for count in 1000 4000; do
    for solid in on off; do
        in_testdata "$out/bench-$count-solid-$solid.7z"
        rm -f "$out/bench-$count-solid-$solid.7z"
        (cd "$work/bench$count" && "$sevenzip" a -bd "-ms=$solid" "$out/bench-$count-solid-$solid.7z" . > /dev/null)
    done
done

# Dictionaries over the LZMA decoders' old 256 MiB default (2026-12-10): 300 MiB of zeros (about 45 KB packed) with a
# 512 MiB dictionary; decoding needed more window than the limit once the output passed 260 MiB.
mkdir -p "$work/zeros"
head -c $((300 << 20)) /dev/zero > "$work/zeros/zeros.bin"
make lzma-md512m zeros "" -- -m0=LZMA -md=512m
make lzma2-md512m zeros "" -- -m0=LZMA2 -md=512m

# The bulk tests' archives: many small files, solid and not.
make many many "" --
make many-nonsolid many "" -- -ms=off

# A file over 4 GiB (4.5 GiB: a 1 MiB block of text repeated), read from standard input, and its SHA-256.
big() { perl -e 'my $block = join("", map { sprintf("%07d big block line\n", $_) } 0 .. 47662); $block = substr($block, 0, 1 << 20); print $block for 1 .. 4608;'; }
in_testdata "$out/big.7z"
rm -f "$out/big.7z"
big | "$sevenzip" a -bd -mx=1 -sibig.bin "$out/big.7z" > /dev/null
big | shasum -a 256 | cut -d' ' -f1 > "$out/big.sha256"
"$sevenzip" l -slt "$out/big.7z" > "$out/big.slt"
