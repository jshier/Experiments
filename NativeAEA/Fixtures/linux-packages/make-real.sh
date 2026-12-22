#!/bin/bash
# Builds the linux-packages-real set into OUTPUT_DIR (default: the repository's TestData/linux-packages-real, where
# `Tools/test-data fetch linux-packages-real` puts it): for each real package of linux-packages-real-downloads, the
# tree its reference tool extracts (reference/NAME: `dpkg-deb -R`, `rpm2cpio | bsdcpio -idm`), made at generation
# time, and the packages' names in packages.txt. NativeAEA's real-package tests compare their extractions with them.
#
# The trees are on this (case-insensitive) volume, where names differing by case are one file: the last wins for both.
#
# It writes and deletes only inside the repository's TestData/. Needs dpkg, rpm, and libarchive from Homebrew.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/../../../Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/linux-packages-real}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
downloads="$TESTDATA_ROOT/linux-packages-real-downloads"
brew_prefix=$(brew --prefix 2> /dev/null || echo /opt/homebrew)
bsdcpio="$brew_prefix/opt/libarchive/bin/bsdcpio"
for tool in dpkg-deb rpm2cpio "$bsdcpio"; do
    command -v "$tool" > /dev/null || { echo "error: missing $tool" >&2; exit 2; }
done
in_testdata "$out/reference"
if [[ -d "$out/reference" ]]; then
    chmod -R u+w "$out/reference"
    rm -rf "$out/reference"
fi
mkdir "$out/reference"
export TZ=UTC
umask 022
: > "$out/packages.txt"
for package in "$downloads"/*.deb "$downloads"/*.udeb "$downloads"/*.rpm; do
    name=${package##*/}
    case "$name" in
        *.rpm)
            mkdir "$out/reference/$name"
            rpm2cpio "$package" > "$out/payload.cpio"
            (cd "$out/reference/$name" && "$bsdcpio" -idm --quiet < "$out/payload.cpio")
            rm "$out/payload.cpio" ;;
        *) dpkg-deb -R "$package" "$out/reference/$name" ;;
    esac
    # setup's `shadow` files have no permissions at all: readable here, so the tests can compare their bytes.
    find "$out/reference/$name" -type f ! -perm -u+r -exec chmod u+r {} +
    echo "$name" >> "$out/packages.txt"
done
echo "linux-packages-real: made in $out"
