#!/bin/bash
# Makes the archives Native7z is timed on against 7-Zip (Native7z/compare) into OUTPUT_DIR (default: the repository's
# TestData/native7z-speed, where `Tools/test-data fetch native7z-speed` puts them), with Homebrew's `7zz` and, for
# Zstandard, Brotli, and LZ4, the native7z-zstd set's 7-Zip-zstd. Two trees, with each coder, plain (NAME.7z) and
# encrypted (NAME-aes.7z, password `secret`, the header too):
#
#   large-CODER   three files in one folder: 64 MB of text, 48 MB of macOS' own programs, 16 MB of random bytes
#   files-CODER   4,000 files of 1 to 3 KB, a folder each (`-ms=off`)
#   code-FILTER   the 48 MB of programs through a filter and LZMA2
#   blocks-…      large-'s files in blocks of 4 MB or less, which can be decoded side by side: LZMA2 alone (blocks-plain) and
#                 behind each kind of filter, and the added coders behind BCJ
#   one-file      one file of 2 GB, with 7-Zip's own settings: blocks of 128 MB, each more than a decoder may have waiting for the file's writer
#
# It writes and deletes only inside the repository's TestData/.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/native7z-speed}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
in_testdata "$work"
if [[ -d "$work" ]]; then chmod -R u+w "$work"; fi
rm -rf "$work"
mkdir "$work"
cleanup() { if [[ -d "$work" ]]; then chmod -R u+w "$work" && rm -rf "$work"; fi; }
trap cleanup EXIT
umask 022
export TZ=UTC
sevenzip=$(command -v 7zz) || { echo "error: 7zz isn't installed (brew install sevenzip)" >&2; exit 2; }
added="$TESTDATA_ROOT/native7z-zstd/7zz-zstd"
[[ -x "$added" ]] || { echo "error: no $added (Tools/test-data fetch native7z-zstd)" >&2; exit 2; }
"$sevenzip" i | head -2 | tail -1 > "$out/VERSION"

# The trees. Text: 4,000 made-up words, the common ones more often. Code: the largest programs of /usr/bin and
# /usr/libexec, x86-64 and ARM64, in the order of their names, up to 48 MB.
perl "$here/../../Tests/Native7zTests/Fixtures/make-trees.pl" "$work"
mkdir "$work/large" "$work/code"
perl -e '
    use strict; srand(20261225);
    my @words = map { join "", map { chr(97 + int rand 26) } 1 .. 2 + int rand 8 } 1 .. 4000;
    my $n = 0; while ($n < 64_000_000) { my $line = join(" ", map { $words[int(rand() ** 2 * @words)] } 1 .. 12) . "\n"; print $line; $n += length $line }
' > "$work/large/text.txt"
perl -e '
    use strict;
    my @paths = grep { -f $_ && !-l $_ && -r $_ && -s $_ > 200_000 } map { glob "$_/*" } "/usr/bin", "/usr/libexec", "/usr/sbin";
    my $left = 48_000_000;
    for my $path (@paths) {
        last if $left <= 0;
        open my $file, "<:raw", $path or next;
        read $file, my $bytes, $left; $left -= length $bytes; print $bytes;
    }
    die "only ", 48_000_000 - $left, " bytes of programs\n" if $left > 0;
' > "$work/code/code.bin"
perl -e '
    use strict; my $state = 0x9E3779B9; my $words = "";
    for (1 .. 4_000_000) { $state ^= ($state << 13) & 0xFFFFFFFF; $state ^= $state >> 17; $state ^= ($state << 5) & 0xFFFFFFFF; $words .= pack "V", $state }
    print $words;
' > "$work/large/random.bin"
cp -c "$work/code/code.bin" "$work/large/code.bin"
# (The same 128 MB again are farther back than the dictionary reaches: nothing is made smaller by them.)
mkdir "$work/one"
for _ in {1..16}; do cat "$work/large/text.txt" "$work/large/code.bin" "$work/large/random.bin"; done > "$work/one/one.bin"
find "$work/large" "$work/code" "$work/one" -exec touch -t 202612250000 {} +

# make TOOL NAME TREE OPTIONS...: NAME.7z and NAME-aes.7z.
make() {
    local tool="$1" name="$2" tree="$3" kind
    shift 3
    for kind in "" -aes; do
        in_testdata "$out/$name$kind.7z"
        rm -f "$out/$name$kind.7z"
        (cd "$work/$tree" && "$tool" a -bd ${kind:+-psecret -mhe=on} "$@" "$out/$name$kind.7z" . > /dev/null)
    done
}

# LZMA, PPMd, and Deflate take a thread or two each: side by side.
coders=(LZMA PPMd Deflate Deflate64 Copy)
running=()
for coder in "${coders[@]}"; do
    name=$(echo "$coder" | tr '[:upper:]' '[:lower:]')
    make "$sevenzip" "large-$name" large "-m0=$coder" -mmt=2 &
    running+=($!)
done
for one in "${running[@]}"; do wait "$one"; done
make "$sevenzip" large-lzma2 large
make "$sevenzip" one-file one
make "$sevenzip" large-bzip2 large -m0=BZip2
for coder in zstd brotli lz4; do make "$added" "large-$coder" large "-m0=$coder"; done
for filter in BCJ BCJ2 ARM64 Delta:4; do
    make "$sevenzip" "code-$(echo "$filter" | tr '[:upper:]' '[:lower:]' | tr -d ':')" code "-mf=$filter"
done
make "$sevenzip" blocks-plain large -m0=LZMA2:d=1m -mf=off -mmt=8
for filter in BCJ BCJ2 ARM64 Delta:4; do
    make "$sevenzip" "blocks-$(echo "$filter" | tr '[:upper:]' '[:lower:]' | tr -d ':')" large "-mf=$filter" -md=1m -mmt=8
done
for coder in zstd brotli lz4; do make "$added" "blocks-$coder-bcj" large -mf=BCJ "-m0=$coder"; done
for coder in LZMA2 LZMA PPMd BZip2 Deflate Copy; do
    make "$sevenzip" "files-$(echo "$coder" | tr '[:upper:]' '[:lower:]')" bench4000 "-m0=$coder" -ms=off
done
for coder in zstd brotli lz4; do make "$added" "files-$coder" bench4000 "-m0=$coder" -ms=off; done
