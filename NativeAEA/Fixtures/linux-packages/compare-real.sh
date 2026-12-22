#!/bin/bash
# Usage: compare-real.sh UNWRAP [ROUNDS]
#
# Times UNWRAP (a release build of `unwrap`) against the reference tools extracting the linux-packages-real set's
# larger packages (Tools/compare-runs, interleaved). Each run extracts into a new folder under $TMPDIR, removed at the
# end. golang-1.22-src is the large one (Zstandard, many files).
# `--existing replace`: linux-headers holds names differing only by case, which one file on this volume takes (as
# `dpkg-deb` lets the last one win); `unwrap` otherwise refuses them.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root="$here/../../.."
unwrap=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
rounds=${2:-3}
data="$root/TestData/linux-packages-real-downloads"
cpio="$(brew --prefix)/opt/libarchive/bin/bsdcpio"
work=$(mktemp -d "${TMPDIR:-/tmp}/compare-real.XXXXXX")
cleanup() {
    chmod -R u+w "$work"
    rm -rf "$work"
}
trap cleanup EXIT
new="d=\$(mktemp -d $work/out.XXXXXX)"
one="--decoders 1 --writers 1 --file-system-width 1"
for name in golang-1.22-src_1.22.2-2_all.deb linux-headers-6.8.0-31_6.8.0-31.31_all.deb perl-modules-5.36_5.36.0-10_all.deb; do
    echo "== $name"
    "$root/Tools/compare-runs" --rounds "$rounds" "unwrap=$new && $unwrap extract --existing replace -d \$d/o $data/$name" \
        "unwrap-1=$new && $unwrap extract --existing replace -d \$d/o $one $data/$name" "dpkg-deb=$new && dpkg-deb -R $data/$name \$d/o"
done
name=git-core-2.44.0-1.fc40.x86_64.rpm
echo "== $name"
"$root/Tools/compare-runs" --rounds "$rounds" "unwrap=$new && $unwrap extract --existing replace -d \$d/o $data/$name" \
    "unwrap-1=$new && $unwrap extract --existing replace -d \$d/o $one $data/$name" "rpm2cpio=$new && cd \$d && rpm2cpio $data/$name | $cpio -idm --quiet" \
    "bsdtar=$new && $(brew --prefix)/opt/libarchive/bin/bsdtar -xf $data/$name -C \$d"
