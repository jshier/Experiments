#!/bin/bash
# make-large.sh OUTPUT_DIR: larger LHA archives for NativeLha's and BytesCompression's benchmarks and bulk tests, and
# Japanese names, written by LHa for UNIX 1.14i-ac (jca02266/lha), built here from the lha-unix-source set's pinned
# source. (It's a black box: nothing of it is checked in or followed. Homebrew has no program that writes LHA.) Needs
# `Tools/test-data fetch lha-unix-source`, `Tools/corpus fetch` (Silesia), autoconf, and automake.
#
#   silesia-lh1.lzh   dickens and xml (lh1 holds 15.5 MB of them; its writer is slow)
#   silesia-lh5.lzh, silesia-lh6.lzh, silesia-lh7.lzh   dickens, xml, samba, mozilla (88 MB)
#   small-lh5.lzh     2,000 files of 100 to 9,000 bytes of webster in 20 folders
#   names-l0-sjis.lzh, names-l1-sjis.lzh, names-l2-sjis.lzh   Japanese names in code page 932, at each header level
#   names-l2-utf8.lzh the same in UTF-8
#   lha               the program, for the tests that write archives with it
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
source "$root/Tools/lib/testdata.sh"
source_dir="$TESTDATA_ROOT/lha-unix-source"
silesia="$("$root/Tools/corpus" path)/silesia"
[[ -f "$source_dir/configure.ac" ]] || { echo "make-large: run Tools/test-data fetch lha-unix-source first" >&2; exit 2; }
[[ -f "$silesia/dickens" ]] || { echo "make-large: run Tools/corpus fetch first" >&2; exit 2; }
command -v autoreconf > /dev/null || { echo "make-large: needs autoconf and automake" >&2; exit 2; }
out="${1:?usage: make-large.sh OUTPUT_DIR}"
work="$out/.work"
for path in "$out" "$out/lha" "$work"; do in_testdata "$path"; done
mkdir -p "$work/source" "$work/build" "$work/files"
cp -R "$source_dir/." "$work/source/"
if ! { (cd "$work/source" && autoreconf -is) && (cd "$work/build" && ../source/configure -q && make -j8); } > "$work/build.log" 2>&1; then
    tail -20 "$work/build.log" >&2
    echo "make-large: building lha failed" >&2
    exit 1
fi
cp "$work/build/src/lha" "$out/lha"
lha="$out/lha"
export TZ=UTC
cd "$work/files"
for name in dickens xml samba mozilla; do cp "$silesia/$name" "$name"; done
touch -t 202001020304.06 dickens xml samba mozilla
"$lha" ao2q "$out/silesia-lh1.lzh" dickens xml
for method in 5 6 7; do "$lha" "a2o${method}q" "$out/silesia-lh$method.lzh" dickens xml samba mozilla; done
perl -e '
    open my $h, "<:raw", shift or die $!;
    for my $i (0 .. 1999) {
        my $folder = sprintf "small/%02d", $i % 20;
        mkdir "small"; mkdir $folder;
        seek $h, $i * 13_007, 0;
        read $h, my $piece, 100 + $i * 2_713 % 8_900;
        open my $o, ">:raw", sprintf("%s/file %04d.txt", $folder, $i) or die $!;
        print $o $piece;
    }' "$silesia/webster"
find small -exec touch -t 202001020304.06 {} +
"$lha" a2o5q "$out/small-lh5.lzh" small
perl -e '
    mkdir $_ for "日本語", "日本語/フォルダ";
    for my $name ("日本語/ソース表.txt", "日本語/フォルダ/能力.txt", "日本語/フォルダ/ﾃｽﾄ.txt", "表.txt") {
        open my $o, ">:raw", $name or die $!;
        print $o "$name\n";
    }'
find 日本語 表.txt -exec touch -t 202001020304.06 {} +
for level in 0 1 2; do "$lha" "a${level}q" --system-kanji-code=utf8 --archive-kanji-code=sjis "$out/names-l$level-sjis.lzh" 日本語 表.txt; done
"$lha" a2q --system-kanji-code=utf8 --archive-kanji-code=utf8 "$out/names-l2-utf8.lzh" 日本語 表.txt
cd "$out"
chmod -R u+rwx "$work"
rm -rf "$work"
echo "make-large: $(find "$out" -name '*.lzh' | wc -l | tr -d ' ') archives" >&2
