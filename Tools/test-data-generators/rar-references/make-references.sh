#!/bin/bash
# Builds the reference RAR decoders into OUTPUT_DIR (default: TestData/rar-references), for verdicts, manifests, and
# timing only (never linked into a package):
#   unrar  unrar 7.30 beta 2, from rarlab's unrarsrc-7.3.2.tar.gz (freeware: decoding only), with its own makefile.
#   7zz    7-Zip 26.06 (ip7z/7zip at d3296e3, its tag 26.06; LGPL with the unRAR restriction), Bundles/Alone2 with its
#          own macOS makefile: unlike Homebrew's 7zz, it has the RAR codecs (Rar1–Rar5 and RAR's AES).
# Both are built from the rar-reference-sources set's pinned tarballs with Xcode's clang (its toolchain directory first on
# PATH, under the names the makefiles call, and Xcode's macOS SDK), in OUTPUT_DIR/.work, which is removed afterwards.
# About a minute. Needs `Tools/test-data fetch rar-reference-sources` first. It writes only inside the repository's
# TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
sources="$TESTDATA_ROOT/rar-reference-sources"
unrar_tarball="$sources/unrarsrc-7.3.2.tar.gz"
sevenzip_tarball="$sources/7zip-26.06.tar.gz"
for tarball in "$unrar_tarball" "$sevenzip_tarball"; do
    [[ -f "$tarball" ]] || { echo "make-references: run Tools/test-data fetch rar-reference-sources first" >&2; exit 2; }
done
out="${1:-$TESTDATA_ROOT/rar-references}"
work="$out/.work"
for path in "$out" "$out/unrar" "$out/7zz" "$work" "$work/unrar" "$work/7zip" "$work/build.log"; do in_testdata "$path"; done
mkdir -p "$work/unrar" "$work/7zip"

toolchain="$(dirname "$(xcrun --find clang)")"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
jobs="$(sysctl -n hw.ncpu)"
case "$(uname -m)" in
    arm64) makefile=cmpl_mac_arm64.mak; objects=b/m_arm64 ;;
    x86_64) makefile=cmpl_mac_x64.mak; objects=b/m_x64 ;;
    *) echo "make-references: no 7-Zip makefile for $(uname -m)" >&2; exit 2 ;;
esac
tar -xzf "$unrar_tarball" -C "$work/unrar" --strip-components 1
tar -xzf "$sevenzip_tarball" -C "$work/7zip" --strip-components 1

# make_in DIR ARGS...: make in DIR with Xcode's toolchain first on PATH; its output in build.log, shown when it fails.
make_in() {
    local dir="$1"
    shift
    if ! (cd "$dir" && PATH="$toolchain:$PATH" SDKROOT="$sdk" make -j"$jobs" "$@") >> "$work/build.log" 2>&1; then
        tail -40 "$work/build.log" >&2
        echo "make-references: make in $dir failed" >&2
        exit 1
    fi
}
echo "make-references: building unrar" >&2
make_in "$work/unrar" CXX=clang++ unrar
echo "make-references: building 7zz" >&2
make_in "$work/7zip/CPP/7zip/Bundles/Alone2" -f "../../$makefile"

cp "$work/unrar/unrar" "$out/unrar"
cp "$work/7zip/CPP/7zip/Bundles/Alone2/$objects/7zz" "$out/7zz"
chmod 755 "$out/unrar" "$out/7zz"
# Captured first: `grep -q` closing the pipe early would fail the command under pipefail.
unrar_version="$("$out/unrar" -iver)"
codecs="$("$out/7zz" i)"
[[ "$unrar_version" == "7.30 beta 2" ]] || { echo "make-references: unrar says '$unrar_version', not 7.30 beta 2" >&2; exit 1; }
grep -q ' Rar5$' <<< "$codecs" || { echo "make-references: 7zz has no Rar5 codec" >&2; exit 1; }
rm -rf "$work"
echo "make-references: unrar $unrar_version, $("$out/7zz" | perl -ne 'print "$1\n" if /^(7-Zip \(z\) \S+)/')" >&2
