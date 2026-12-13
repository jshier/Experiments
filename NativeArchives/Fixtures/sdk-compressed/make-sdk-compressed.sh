#!/bin/bash
# Builds the sdk-compressed set into OUTPUT_DIR (default: the repository's TestData/sdk-compressed, where
# `Tools/test-data fetch sdk-compressed` puts it): the sdk-shaped set's tar (its sdk.tar.gz, decompressed) as one
# single compressed file per codec the archive layer reads as a `compressedFile`, so each decoder has a real-sized
# input (about 90 MB out) and the extracted tree is the same for every one: sdk-shaped's sdk.tar.gz.json.
#
# The files:
#   sdk.tar             the tar itself (`/usr/bin/gzip -dc sdk.tar.gz`)
#   sdk.tar.bz2         `/usr/bin/bzip2 -9`
#   sdk.tar.xz          Homebrew's `xz -6` (xz's default preset)
#   sdk.tar.lzma        Homebrew's `xz --format=lzma -6` (.lzma, LZMA-alone: no magic, known by its extension)
#   sdk.tar.zst         Homebrew's `zstd -19`
#   sdk.tar.lz4         Homebrew's `lz4 -9`
#   sdk.tar.lzfse       `compression_tool -encode -a lzfse` (macOS)
#   sdk.tar.Z           `/usr/bin/compress -c` (LZW)
#   sdk.tar.br          Homebrew's `brotli -q 9` (Brotli has no magic: known by its extension)
#   sdk.tar.lz          lzip, one member (`lzip-members.pl`: xz's raw LZMA1 at preset 6 in lzip's header and trailer)
#   sdk-members.tar.lz  lzip, a member per 16 MiB of the tar, as plzip splits (decoded in parallel)
#   tools.tsv           each file: the command that made it, its size
#   versions.tsv        xz's, zstd's, lz4's, brotli's, and macOS's versions
#
# Decompressing each one gives sdk.tar byte for byte (checked here with the same tools). The codecs' output depends on
# the tools' versions, so a new xz, zstd, lz4, or brotli makes different files with the same contents (lzip: `xz
# --format=lzip -dc`).
#
# It writes and deletes only inside the repository's TestData/: OUTPUT_DIR must be there. Needs the sdk-shaped set,
# Homebrew's xz, zstd, lz4, and brotli, and macOS's gzip, bzip2, compress, and compression_tool. About 320 MB, a minute.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
experiments=$(git -C "$here" rev-parse --show-toplevel)
# shellcheck source=SCRIPTDIR/../../../Tools/lib/testdata.sh
source "$experiments/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/sdk-compressed}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)

source_archive="$TESTDATA_ROOT/sdk-shaped/sdk.tar.gz"
[[ -f "$source_archive" ]] || { echo "make-sdk-compressed: needs the sdk-shaped set (Tools/test-data fetch sdk-shaped)" >&2; exit 2; }
for tool in xz zstd lz4 brotli; do
    command -v "$tool" > /dev/null || { echo "make-sdk-compressed: needs $tool (brew install $tool)" >&2; exit 2; }
done

tar_file="$out/sdk.tar"
in_testdata "$tar_file"
/usr/bin/gzip -dc "$source_archive" > "$tar_file"

tsv="$out/tools.tsv"
in_testdata "$tsv"
printf 'file\tcommand\tbytes\n' > "$tsv"
printf 'sdk.tar\tgzip -dc sdk-shaped/sdk.tar.gz\t%s\n' "$(stat -f %z "$tar_file")" >> "$tsv"

# make NAME 'COMMAND' COMPRESS... -- DECOMPRESS...: COMPRESS reads sdk.tar on stdin and writes NAME on stdout;
# DECOMPRESS must give sdk.tar back.
make() {
    local name="$1" description="$2" target="$out/$1" compress=() decompress=()
    shift 2
    while [[ "$1" != "--" ]]; do compress+=("$1"); shift; done
    shift
    decompress=("$@")
    in_testdata "$target"
    "${compress[@]}" < "$tar_file" > "$target"
    cmp -s "$tar_file" <("${decompress[@]}" < "$target") || {
        echo "make-sdk-compressed: $name doesn't decompress to sdk.tar" >&2; exit 1
    }
    printf '%s\t%s\t%s\n' "$name" "$description" "$(stat -f %z "$target")" >> "$tsv"
}

make sdk.tar.bz2 'bzip2 -9' /usr/bin/bzip2 -9 -c -- /usr/bin/bzip2 -dc
make sdk.tar.xz 'xz -6' xz -6 -c -- xz -dc
make sdk.tar.lzma 'xz --format=lzma -6' xz --format=lzma -6 -c -- xz --format=lzma -dc
make sdk.tar.zst 'zstd -19' zstd -q -19 -c -- zstd -q -dc
make sdk.tar.lz4 'lz4 -9' lz4 -q -9 -c -- lz4 -q -dc
make sdk.tar.lzfse 'compression_tool -encode -a lzfse' /usr/bin/compression_tool -encode -a lzfse -- \
    /usr/bin/compression_tool -decode -a lzfse
make sdk.tar.Z 'compress -c' /usr/bin/compress -c -- /usr/bin/uncompress -c
make sdk.tar.br 'brotli -q 9' brotli -q 9 -c -- brotli -dc
make sdk.tar.lz 'lzip-members.pl (one member)' "$here/lzip-members.pl" -- xz --format=lzip -dc
make sdk-members.tar.lz 'lzip-members.pl 16777216' "$here/lzip-members.pl" 16777216 -- xz --format=lzip -dc

versions="$out/versions.tsv"
in_testdata "$versions"
{
    printf 'xz\t%s\n' "$(xz --version | head -1)"
    printf 'zstd\t%s\n' "$(zstd --version)"
    printf 'lz4\t%s\n' "$(lz4 --version 2>&1 | head -1)"
    printf 'brotli\t%s\n' "$(brotli --version)"
    printf 'macos\t%s %s\n' "$(sw_vers -productVersion)" "$(sw_vers -buildVersion)"
} > "$versions"
