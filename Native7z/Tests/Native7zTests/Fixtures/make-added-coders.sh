#!/bin/bash
# Builds the fixtures of 7-Zip's added coders (Zstandard, Brotli, LZ4) for Native7z's tests and benchmarks into OUTPUT_DIR
# (default: the repository's TestData/native7z-zstd, where `Tools/test-data fetch native7z-zstd` puts them), with 7-Zip-zstd
# (mcmilk/7-Zip-zstd, built from the native7z-zstd-source set: OUTPUT_DIR/7zz-zstd, kept as the tool to compare with) and
# py7zr, which writes the same coder IDs otherwise. Needs Xcode's clang and python3 (py7zr goes in a virtual environment that's
# removed). Each archive has 7-Zip-zstd's listing (NAME.slt) and extracted tree (NAME.manifest), as native7z-formats' have.
#
# It writes and deletes only inside the repository's TestData/.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/native7z-zstd}"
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

# The tool. Its makefile turns every warning into an error, which this clang doesn't pass: `-w`.
mkdir "$work/source"
tar xzf "$TESTDATA_ROOT/native7z-zstd-source/7-Zip-zstd-26.05-v1.5.7-R1.tar.gz" -C "$work/source" --strip-components 1
(cd "$work/source/CPP/7zip/Bundles/Alone2" && make -j 8 -f ../../cmpl_mac_arm64.mak CFLAGS_BASE_LIST=-c CFLAGS_WARN=-w > "$work/build.log" 2>&1) ||
    { tail -20 "$work/build.log" >&2; exit 1; }
in_testdata "$out/7zz-zstd"
cp "$work/source/CPP/7zip/Bundles/Alone2/b/m_arm64/7zz" "$out/7zz-zstd"
sevenzip="$out/7zz-zstd"

perl "$here/make-trees.pl" "$work"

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

# make NAME SOURCE [PASSWORD] -- 7zz OPTIONS...
make_archive() {
    local name="$1" source="$2" password="$3"
    shift 4
    in_testdata "$out/$name.7z"
    rm -f "$out/$name.7z"
    (cd "$work/$source" && "$sevenzip" a -bd -snl ${password:+"-p$password"} "$@" "$out/$name.7z" . > /dev/null)
    record "$name" "$password"
}

for coder in zstd brotli lz4; do
    make_archive "$coder" sample "" -- "-m0=$coder"
    make_archive "$coder-nonsolid" sample "" -- "-m0=$coder" -ms=off
    make_archive "$coder-aes" sample secret -- "-m0=$coder" -mhe=on
    make_archive "$coder-sizes" sizes "" -- "-m0=$coder" -ms=off
    # Behind AES: a filter too, and a folder for each file, of every size around a block of the cipher's.
    make_archive "$coder-aes-bcj" sample secret -- -mf=BCJ "-m0=$coder" -mhe=on
    make_archive "$coder-aes-sizes" sizes secret -- "-m0=$coder" -ms=off
    make_archive "$coder-bcj" sample "" -- -mf=BCJ "-m0=$coder"
    make_archive "$coder-small" small "" -- "-m0=$coder" -mhc=off
    # The benchmarks': 1,000 small files, solid.
    in_testdata "$out/bench-1000-$coder.7z"
    rm -f "$out/bench-1000-$coder.7z"
    (cd "$work/bench1000" && "$sevenzip" a -bd "-m0=$coder" "$out/bench-1000-$coder.7z" . > /dev/null)
done
make_archive zstd-max sample "" -- -m0=zstd -mx=22
make_archive brotli-max sample "" -- -m0=brotli -mx=11
# One thread: LZ4's frames have no packed sizes then.
make_archive lz4-single sample "" -- -m0=lz4 -mmt=1
# Brotli's large windows, which RFC 7932 doesn't have (7-Zip-zstd writes them and fails to read them: no manifest).
in_testdata "$out/brotli-long.7z"
rm -f "$out/brotli-long.7z"
(cd "$work/sample" && "$sevenzip" a -bd -snl -m0=brotli:long=30 "$out/brotli-long.7z" . > /dev/null)
# LZ5 and Lizard, which Native7z doesn't read.
for coder in lz5 lizard; do make_archive "$coder" small "" -- "-m0=$coder"; done

# 100 MB of text in one folder, many chunks: the decoders side by side (no manifest: its CRC is in the archive).
perl -e '
    use strict; srand(20261222);
    my @words = map { join "", map { chr(97 + int rand 26) } 1 .. 2 + int rand 8 } 1 .. 4000;
    my $n = 0; while ($n < 100_000_000) { my $line = join(" ", map { $words[int(rand() ** 2 * @words)] } 1 .. 12) . "\n"; print $line; $n += length $line }
' > "$work/text.txt"
touch -t 202612220000 "$work/text.txt"
for coder in zstd brotli lz4; do
    in_testdata "$out/large-$coder.7z"
    rm -f "$out/large-$coder.7z"
    (cd "$work" && "$sevenzip" a -bd "-m0=$coder" "$out/large-$coder.7z" text.txt > /dev/null)
    in_testdata "$out/large-$coder-aes.7z"
    rm -f "$out/large-$coder-aes.7z"
    (cd "$work" && "$sevenzip" a -bd "-m0=$coder" -psecret "$out/large-$coder-aes.7z" text.txt > /dev/null)
done

# py7zr's: Zstandard as 7-Zip-zstd writes it, Brotli as one bare stream, which 7-Zip-zstd doesn't read.
# (`python3`'s own: nothing else to install.)
python3 -m venv "$work/venv"
"$work/venv/bin/python" -m pip install -q --disable-pip-version-check py7zr==1.0.0
(cd "$work/small" && "$work/venv/bin/python" -I -c '
import os, py7zr, sys
out = sys.argv[1]
for name, chain in (("zstd", [{"id": py7zr.FILTER_ZSTD, "level": 3}]), ("brotli", [{"id": py7zr.FILTER_BROTLI, "level": 5}])):
    with py7zr.SevenZipFile(f"{out}/py7zr-{name}.7z", "w", filters=chain) as archive:
        for entry in sorted(os.listdir(".")):
            archive.writeall(entry, entry)
' "$out")
