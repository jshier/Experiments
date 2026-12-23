#!/bin/bash
# make-tnef.sh OUTPUT_DIR: winmail.dat files, with what tnef extracts from each, for NativeTNEF's tests and benchmarks.
#
#   poi/NAME           Apache POI's test-data/hmef files (Apache 2.0; the tnef-poi set)
#   NAME.dat           make-tnef.pl's: names in code pages 1252, 932, 1251, and UTF-8, a UTF-16 name, a long name
#                      beside a short one, no attachments, an empty one, an embedded message, wrong checksums, 2,000
#                      attachments, one of 50 MB
#   intended/NAME/     what make-tnef.pl put in NAME.dat, under the names the specification gives
#   expanded/NAME/     what tnef extracts (NAME as above, poi/NAME for POI's)
#   readers.tsv        sample, exit status of tnef, and `same` or `differs` against intended/ (`-` where there's none)
#   tree.tsv           Tools/tree-manifest of each sample that should expand: intended/ for make-tnef.pl's (the
#                      specification's names, where tnef's differ, readers.tsv says), tnef's extraction for POI's.
#                      Left out: wrong checksums and oom.tnef (meant to fail), and embedded.dat (tnef writes the
#                      embedded message as one raw file, not as what it holds).
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
poi="$TESTDATA_ROOT/tnef-poi"
[[ -f "$poi/oom.tnef" ]] || { echo "make-tnef: run Tools/test-data fetch tnef-poi first" >&2; exit 2; }
command -v tnef > /dev/null || { echo "make-tnef: needs tnef (brew install tnef)" >&2; exit 2; }
out="${1:?usage: make-tnef.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
export TZ=UTC LC_ALL=en_US.UTF-8
umask 022
tree_manifest="$here/../../tree-manifest"

perl "$here/make-tnef.pl" "$out"
mkdir -p "$out/poi" "$out/expanded/poi"
cp "$poi"/*.dat "$poi/oom.tnef" "$out/poi/"
: > "$out/readers.tsv"
: > "$out/tree.tsv"
cd "$out"
for sample in *.dat poi/*; do
    name="${sample%.dat}"
    [[ "$sample" == poi/* ]] && name="$sample"
    mkdir -p "expanded/$name"
    status=0
    tnef -f "$sample" -C "expanded/$name" > /dev/null 2>&1 || status=$?
    match=-
    if [[ -d "intended/$name" ]]; then
        if [[ "$("$tree_manifest" "intended/$name")" == "$("$tree_manifest" "expanded/$name")" ]]; then
            match=same
        else
            match=differs
        fi
    fi
    printf '%s\t%s\t%s\n' "$sample" "$status" "$match" >> readers.tsv
    case "$sample" in
        bad-checksum*.dat | poi/oom.tnef | embedded.dat) ;;
        *)
            if [[ -d "intended/$name" ]]; then
                "$tree_manifest" --label "$sample" "intended/$name" >> tree.tsv
            else
                "$tree_manifest" --label "$sample" "expanded/$name" >> tree.tsv
            fi ;;
    esac
done
echo "make-tnef: done" >&2
