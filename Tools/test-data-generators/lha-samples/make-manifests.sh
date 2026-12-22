#!/bin/bash
# make-manifests.sh OUTPUT_DIR: what lhasa's `lha` (Homebrew's, 0.6.0) extracts from every archive of the lha-samples set,
# one PATH.tsv each, for NativeLha's corpus tests without lha installed. Needs `Tools/test-data fetch lha-samples` first.
#
# Each file starts with `status<tab>N` (lha's exit status; the entries are what it wrote anyway), then a line per item it
# wrote, in name order: kind (f, d, l), permissions in octal, modification time in seconds (0 for a link), size, CRC-32 in
# hexadecimal (or `-`), path, and a link's target, with bytes outside printable ASCII, `%`, and `\` as %XX. Under TZ=UTC
# and umask 022, so MS-DOS times read as UTC. lhasa makes names that are all capitals lowercase and drops MacBinary
# headers (of entries marked MacOS): the tests say where NativeLha means to differ. Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../../Tools/lib/testdata.sh"
samples="$TESTDATA_ROOT/lha-samples/test/archives"
[[ -d "$samples" ]] || { echo "make-manifests: run Tools/test-data fetch lha-samples first" >&2; exit 2; }
command -v lha > /dev/null || { echo "make-manifests: needs lha (brew install lhasa)" >&2; exit 2; }
out="${1:?usage: make-manifests.sh OUTPUT_DIR}"
in_testdata "$out"
work="$out/.work"
in_testdata "$work"
umask 022
export TZ=UTC
count=0
cd "$samples"
while IFS= read -r -d '' file; do
    file="${file#./}"
    case "$(basename "$file")" in README*) continue ;; esac
    in_testdata "$out/$file.tsv"
    in_testdata "$work"
    mkdir -p "$work" "$(dirname "$out/$file.tsv")"
    result=0
    (cd "$work" && lha xfq "$samples/$file" > /dev/null 2>&1 < /dev/null) || result=$?
    {
        printf 'status\t%d\n' "$result"
        perl -MFile::Find -MCompress::Zlib=crc32 -e '
            my $root = shift;
            my $escape = sub { my $s = shift; $s =~ s/([^\x21-\x7E]|[%\\])/sprintf "%%%02X", ord $1/ge; $s };
            find({ no_chdir => 1, preprocess => sub { sort @_ }, wanted => sub {
                return if $_ eq $root;
                my $path = substr $_, 1 + length $root;
                my @s = lstat $_ or die "$_: $!";
                my $mode = sprintf "%o", $s[2] & 07777;
                if (-l _) { print join("\t", "l", $mode, 0, $s[7], "-", $escape->($path), $escape->(readlink $_)), "\n" }
                elsif (-d _) { print join("\t", "d", $mode, $s[9], 0, "-", $escape->($path)), "\n" }
                else {
                    open my $h, "<:raw", $_ or die "$_: $!";
                    my $crc = crc32("");
                    while (read $h, my $piece, 1 << 20) { $crc = crc32($piece, $crc) }
                    print join("\t", "f", $mode, $s[9], $s[7], (sprintf "%08x", $crc), $escape->($path)), "\n";
                }
            } }, $root);' "$work"
    } > "$out/$file.tsv"
    chmod -R u+rwx "$work"
    rm -rf "$work"
    count=$((count + 1))
done < <(find . -type f -print0 | sort -z)
echo "make-manifests: $count manifests" >&2
