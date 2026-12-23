#!/bin/bash
# make-zips.sh OUTPUT_DIR: ZIP archives of ZIP's old methods, compressed by hwzip 2.4 (public domain; the hwzip-source
# set), for the decoders' and extractor's tests and benchmarks.
#
#   originals/NAME    text and binary files of 4 KB (`small`), 1 MB (`medium`), and 20 MB (`large`), `empty`, `one`
#   METHOD-NAME.zip   one entry, NAME, for METHOD: shrink, reduce1..reduce4, implode-{4k,8k}-{2,3} (the window, and
#                     the number of Huffman trees: 3 codes literals)
#   mixed.zip         text-small once with each method, as METHOD.txt
#   manifest.tsv      archive, entry, method number, general-purpose flags, size, SHA-256
#   tree.tsv          Tools/tree-manifest of what each archive expands to (expected/), for the bulk expansion tests
#   readers.tsv       archive, tool, verdict (`ok`, or `fails`): whether unzip, 7zz, unar (lsar -t), and bsdtar read it
#   tools/            hwzip's sources and the program built from them and zipwrite.c (not test data)
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
source_zip="$TESTDATA_ROOT/hwzip-source/hwzip-2.4.zip"
[[ -f "$source_zip" ]] || { echo "make-zips: run Tools/test-data fetch hwzip-source first" >&2; exit 2; }
for tool in 7zz lsar unzip bsdtar; do
    command -v "$tool" > /dev/null || { echo "make-zips: needs $tool (brew install sevenzip unar)" >&2; exit 2; }
done
out="${1:?usage: make-zips.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
export TZ=UTC LC_ALL=C
umask 022
src="$out/tools/src"
in_testdata "$src"
mkdir -p "$src" "$out/originals"
unzip -q "$source_zip" -d "$src"
zipwrite="$out/tools/zipwrite"
(
    cd "$src"
    xcrun clang -O2 -std=gnu99 -w -o generate_tables generate_tables.c
    ./generate_tables > tables.c
    xcrun clang -O2 -std=gnu99 -w -I. -o "$zipwrite" "$here/zipwrite.c" implode.c reduce.c shrink.c huffman.c lz77.c tables.c
)

names=(empty one)
: > "$out/originals/empty"
printf 'Z' > "$out/originals/one"
seed=20261222
for kind in text binary; do
    for size in small:4096 medium:1048576 large:20971520; do
        seed=$((seed + 1))
        perl "$here/make-data.pl" "$kind" "${size#*:}" "$seed" "$out/originals/$kind-${size%:*}"
        names+=("$kind-${size%:*}")
    done
done

methods="shrink reduce1 reduce2 reduce3 reduce4 implode-4k-2 implode-4k-3 implode-8k-2 implode-8k-3"
mixed=()
for method in $methods; do
    for name in "${names[@]}"; do
        perl "$here/make-zip.pl" "$zipwrite" "$out/$method-$name.zip" "$name" "$method" "$out/originals/$name"
    done
    mixed+=("$method.txt" "$method" "$out/originals/text-small")
done
perl "$here/make-zip.pl" "$zipwrite" "$out/mixed.zip" "${mixed[@]}"

(
    cd "$out"
    perl -MDigest::SHA -e '
        for my $zip (sort glob "*.zip") {
            open my $in, "<:raw", $zip or die; my $all = do { local $/; <$in> };
            my ($count, $size, $at) = unpack "x10 v V V", substr $all, -22;
            for (1 .. $count) {
                my ($flags, $method, $length, $name_length) = unpack "x8 v v x12 V v", substr $all, $at, 46;
                my $name = substr $all, $at + 46, $name_length;
                my $original = $zip eq "mixed.zip" ? "originals/text-small" : "originals/$name";
                print join("\t", $zip, $name, $method, $flags, $length,
                    Digest::SHA->new(256)->addfile($original, "b")->hexdigest), "\n";
                $at += 46 + $name_length;
            }
        }' > manifest.tsv
    : > readers.tsv
    for zip in *.zip; do
        for tool in unzip 7zz unar bsdtar; do
            verdict=ok
            case "$tool" in
                unzip) unzip -tqq "$zip" > /dev/null 2>&1 || verdict=fails ;;
                7zz) 7zz t -bd "$zip" > /dev/null 2>&1 || verdict=fails ;;
                unar) lsar -t "$zip" 2> /dev/null | perl -ne '$ok = 1 if /^\d+ passed, 0 failed/; END { exit !$ok }' || verdict=fails ;;
                bsdtar) bsdtar -xOf "$zip" > /dev/null 2>&1 || verdict=fails ;;
            esac
            printf '%s\t%s\t%s\n' "$zip" "$tool" "$verdict" >> readers.tsv
        done
    done
)
# tree.tsv: what each archive should expand to, the originals (every method has its reference there; no tool reads
# Reduce), for the bulk expansion tests. expected/NAME holds the one file NAME (a hard link), expected/mixed the nine
# entries of mixed.zip.
tree_manifest="$here/../../tree-manifest"
for name in "${names[@]}"; do
    in_testdata "$out/expected/$name"
    mkdir -p "$out/expected/$name"
    ln "$out/originals/$name" "$out/expected/$name/$name"
done
mkdir -p "$out/expected/mixed"
for method in $methods; do
    ln "$out/originals/text-small" "$out/expected/mixed/$method.txt"
done
for method in $methods; do
    for name in "${names[@]}"; do
        "$tree_manifest" --label "$method-$name.zip" "$out/expected/$name" >> "$out/tree.tsv"
    done
done
"$tree_manifest" --label mixed.zip "$out/expected/mixed" >> "$out/tree.tsv"
echo "make-zips: $(find "$out" -name '*.zip' -maxdepth 1 | wc -l | tr -d ' ') archives" >&2
