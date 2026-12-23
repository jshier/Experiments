#!/bin/bash
# make-large.sh OUTPUT_DIR: an installer package whose payload holds a file over 8 GiB of zeros (--large-payload, so
# Payload and LargeSegmentedPayload), with what `pkgutil --expand-full` makes of it. The set installer-packages-large:
# fetched only by name, for the bulk tests.
#
#   huge.pkg, expanded/huge/, manifests/huge.json, tree.tsv, forms.tsv as installer-packages has them.
#
# The zeros are holes in roots/ and, once pkgutil's expansion has been hashed, punched out of expanded/ too, so the set
# takes little room (the expansion itself needs 9 GiB free while it runs). Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
out="${1:?usage: make-large.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
for tool in pkgbuild pkgutil xar python3; do
    command -v "$tool" > /dev/null || { echo "make-large: needs $tool" >&2; exit 2; }
done
source "$here/lib.sh"
"$TESTDATA_ROOT/../Tools/disk-space" --check 25 > /dev/null || { echo "make-large: needs 25 GB free" >&2; exit 2; }
# shellcheck disable=SC2034 # lib.sh's record reads it.
started="$(date +%s)"
mkdir -p "$out/roots/huge/usr/local/huge" "$out/expanded" "$out/manifests" "$out/raw/huge"
root="$out/roots/huge"
# 8 GiB and a little: past the per-file limit of an ordinary payload.
perl -e 'open my $f, ">", $ARGV[0] or die "$!\n"; truncate $f, 8 * 2**30 + 1234567 or die "$!\n"' "$root/usr/local/huge/zeros"
data "$root/usr/local/huge/small" 13 5000
times "$root"
pkgbuild --quiet --root "$root" --install-location / --identifier com.example.huge --version 1.0 --large-payload --min-os-version 12.0 \
    "$out/huge.pkg" > /dev/null
: > "$out/tree.tsv"
record huge
(cd "$out/raw/huge" && xar -xf "$out/huge.pkg")
(cd "$out/raw/huge" && find . -type f \( -name '*Payload*' -o -name Scripts \) | sort | while read -r part; do
    printf 'huge\t%s\t%s\n' "${part#./}" "$(head -c 4 "$part" | xxd -p)"
done) > "$out/forms.tsv"
# Punch the zeros out of the expansion: whole blocks of the file of zeros (F_PUNCHHOLE is 99).
find "$out/expanded" -type f -name zeros -size +1G -print0 | while IFS= read -r -d '' file; do
    perl -e 'use Fcntl; sysopen my $f, $ARGV[0], O_WRONLY or die "$!\n"; my $size = -s $f;
        my $hole = pack "L L q q", 0, 0, 0, int($size / 4096) * 4096; fcntl $f, 99, $hole or die "punch: $!\n"' "$file"
done
echo "make-large: done" >&2
