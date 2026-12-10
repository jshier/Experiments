#!/bin/bash
# Makes the rar-extractions set in OUTPUT_DIR (default: TestData/rar-extractions): what `unar` (Homebrew's, 1.10.7)
# and the reference `unrar` (rar-references') extract from every RAR5 sample of rar-samples, as manifests NativeRar's
# tests compare their own extraction with, item by item. Needs `Tools/test-data fetch rar-samples rar-references`.
# Run from anywhere; it writes and deletes only inside the repository's TestData/.
#
# For each RAR5 sample SET/FILE (RAR5's signature at the start or in its first 4 MiB, as unrar finds it), without a
# password:
#   unar/SET/FILE.manifest    the tree `unar -no-directory -force-overwrite -no-recursion -no-quarantine` made, by
#                             manifest.pl (path, type f/d/l, mode, size, mtime, SHA-256 or link target), sorted.
#   unrar/SET/FILE.manifest   the tree `unrar x -o+` made (the same fields; hard links listed as files).
#   extractions.tsv           sample, tool, exit status (a header row first).
# Run with umask 022, TZ=UTC, LC_ALL=en_US.UTF-8, no input, each run stopped after 120 s (exit "timeout").
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/rar-extractions}"
samples="$TESTDATA_ROOT/rar-samples"
unrar="$TESTDATA_ROOT/rar-references/unrar"
[[ -f "$samples/MANIFEST.tsv" ]] || { echo "make-extractions: run Tools/test-data fetch rar-samples first" >&2; exit 2; }
[[ -x "$unrar" ]] || { echo "make-extractions: run Tools/test-data fetch rar-references first" >&2; exit 2; }
unar=$(command -v unar) || { echo "make-extractions: unar isn't installed (brew install unar)" >&2; exit 2; }
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
for path in "$work" "$out/unar" "$out/unrar" "$out/extractions.tsv"; do
    in_testdata "$path"
done
cleanup() {
    if [[ -d "$work" ]]; then
        chmod -R u+w "$work"
        rm -rf "$work"
    fi
}
cleanup
trap cleanup EXIT
rm -rf "$out/unar" "$out/unrar"
mkdir -p "$work" "$out/unar" "$out/unrar"
umask 022
export TZ=UTC LC_ALL=en_US.UTF-8
"$unar" -v > "$out/VERSION" 2>&1
"$unrar" 2>&1 | sed -n 2p >> "$out/VERSION"

# The RAR5 samples, sorted (MANIFEST.tsv's sets but the sources others are derived from).
list=$(perl -e '
    use strict; use warnings;
    my ($root) = @ARGV;
    open(my $m, "<", "$root/MANIFEST.tsv") or die "$root/MANIFEST.tsv: $!\n";
    <$m>;
    my @names;
    while (<$m>) {
        chomp;
        my ($set, $file) = split /\t/;
        next if $set =~ /^(libarchive-test-uu|clamav-xor|junrar-corpus)$/ || $file =~ /\.exp$/;
        my $path = "$root/$set/$file";
        open(my $h, "<:raw", $path) or die "$path: $!\n";
        read($h, my $bytes, 4 << 20);
        close $h;
        my $rar5 = "Rar!\x1A\x07\x01\x00";
        my $older = "Rar!\x1A\x07\x00";
        my $at5 = index($bytes, $rar5);
        my $atOld = index($bytes, $older);
        push @names, "$set/$file" if $at5 >= 0 && ($atOld < 0 || $at5 < $atOld);
    }
    print "$_\n" for sort @names;
' "$samples")

printf 'sample\ttool\texit\n' > "$out/extractions.tsv"
# run TOOL SAMPLE COMMAND...: extracts into work/tree, records the exit, writes the manifest.
run() {
    local tool="$1" sample="$2" tree="$work/tree" rc=0
    shift 2
    in_testdata "$tree"
    if [[ -d "$tree" ]]; then chmod -R u+w "$tree" && rm -rf "$tree"; fi
    mkdir "$tree"
    (cd "$tree" && perl -e 'alarm 120; exec @ARGV' "$@" < /dev/null > /dev/null 2>&1) || rc=$?
    [[ $rc -eq 142 ]] && rc="timeout"
    printf '%s\t%s\t%s\n' "$sample" "$tool" "$rc" >> "$out/extractions.tsv"
    mkdir -p "$(dirname "$out/$tool/$sample")"
    perl "$here/manifest.pl" "$tree" > "$out/$tool/$sample.manifest"
}
count=0
while IFS= read -r sample; do
    [[ -n "$sample" ]] || continue
    run unar "$sample" "$unar" -q -D -f -nr -nq -o . "$samples/$sample"
    run unrar "$sample" "$unrar" x -cfg- -c- -idcdp -o+ -p- -y "$samples/$sample" ./
    count=$((count + 1))
done <<< "$list"
echo "make-extractions: $count samples, each extracted by unar and unrar" >&2
