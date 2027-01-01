#!/bin/bash
# Makes swift-crypto build on BoringSSL on Darwin, in OUTPUT_DIR (default: TestData/swift-crypto-boring), from the
# swift-crypto set (5.4.0). On Darwin swift-crypto's `Crypto` re-exports CryptoKit and its PBKDF2 calls CommonCrypto,
# with no switch; CryptoComparison measures swift-crypto as it runs elsewhere, on BoringSSL. Each edit is a checked
# substitution (the generator fails if one finds nothing to change, as a new swift-crypto would make it):
#
# - every `canImport(CryptoKit)` and `canImport(CommonCrypto)` gate in Sources also requires `!CRYPTO_FORCE_BORINGSSL`,
#   which the manifest defines for its Swift targets;
# - `Crypto` links BoringSSL, its wrapper, and XKCP on every platform (they were for non-Darwin platforms only);
# - `CCryptoBoringSSL` is a product (BoringSSL's C API, for rows that call it directly), its umbrella header with HPKE's;
# - a `NoAsm` trait defines `OPENSSL_NO_ASM` for BoringSSL: its portable C, the competitor for Bytes' portable builds;
# - BoringSSL and XKCP are compiled with -O3 and without assertions, as their own release builds are, and for this
#   Mac's CPU (every library in the comparisons is);
# - a macOS 26 (and siblings) minimum, for the `InlineArray` and span APIs the BoringSSL paths use.
#
# Needs `Tools/test-data fetch swift-crypto` first. It writes only inside the repository's TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
source_dir="$TESTDATA_ROOT/swift-crypto"
[[ -f "$source_dir/Package.swift" ]] || { echo "make-swift-crypto-boring: run Tools/test-data fetch swift-crypto first" >&2; exit 2; }
out="${1:-$TESTDATA_ROOT/swift-crypto-boring}"
in_testdata "$out"
mkdir -p "$out"
# A copy of the set's files (clones on APFS), its marker left out.
for entry in "$source_dir"/* "$source_dir"/.swift-format "$source_dir"/.spi.yml; do
    [[ -e "$entry" ]] || continue
    in_testdata "$out/$(basename "$entry")"
    cp -cR "$entry" "$out/"
done

manifest="$out/Package.swift"
in_testdata "$manifest"
# One substitution per edit, each required to match (the count it must make, or at least one with `g`).
perl -0pi -e '
    sub need { my ($count, $what) = @_; die "make-swift-crypto-boring: no match for $what\n" unless $count; }
    need(s/(    \.define\("CRYPTO_IN_SWIFTPM"\),\n)/$1    .define("CRYPTO_FORCE_BORINGSSL"),\n/, "the CRYPTO_IN_SWIFTPM define");
    need(s/(    name: "swift-crypto",\n)/$1    platforms: [.macOS(.v26), .iOS(.v26), .tvOS(.v26), .watchOS(.v26), .visionOS(.v26)],\n/, "the package name");
    need(s/(        \.library\(name: "CryptoExtras", targets: \["CryptoExtras"\]\),\n)/$1        .library(name: "CCryptoBoringSSL", targets: ["CCryptoBoringSSL"]),\n/, "the CryptoExtras product");
    need(s/(    \],\n)(    dependencies: \[\n)/$1    traits: [\n        .trait(name: "NoAsm", description: "BoringSSL'"'"'s portable C (OPENSSL_NO_ASM)."),\n        .default(enabledTraits: []),\n    ],\n$2/, "the dependencies list");
    need(s/\.define\("OPENSSL_NO_ASM", \.when\(platforms: \[Platform\.wasi\]\)\)/.define("OPENSSL_NO_ASM", .when(traits: ["NoAsm"]))/, "the OPENSSL_NO_ASM define");
    # As their own release builds are compiled: SwiftPM has -Os, and assertions on.
    my $optimized = "                .unsafeFlags([\"-O3\", \"-DNDEBUG\", \"-mcpu=native\"], .when(configuration: .release)),\n";
    need(s/(            cSettings: \[\n)(                \/\/ These defines come from BoringSSL)/$1$optimized$2/, "the settings of BoringSSL");
    need(s/(            cSettings: \[\n)(                \.define\("XKCP_has_KeccakP1600"\))/$1$optimized$2/, "the settings of XKCP");
    my $links = s/, condition: \.when\(platforms: nonDarwinPlatforms\)\)/)/g;
    die "make-swift-crypto-boring: expected 4 Darwin-excluded links, found $links\n" unless $links == 4;
' "$manifest"

# BoringSSL's umbrella header leaves HPKE out: in, for the HPKE rows.
umbrella="$out/Sources/CCryptoBoringSSL/include/CCryptoBoringSSL.h"
in_testdata "$umbrella"
perl -0pi -e '
    s/(#include "CCryptoBoringSSL_hmac\.h"\n)/$1#include "CCryptoBoringSSL_hpke.h"\n/ or die "make-swift-crypto-boring: no hmac include in the umbrella header\n";
' "$umbrella"

# The gates, in every Swift source.
gates=0
while IFS= read -r -d '' file; do
    in_testdata "$file"
    count="$(perl -0pi -e '
        our $n; $n += s/canImport\((CryptoKit|CommonCrypto)\)/(canImport($1) \&\& !CRYPTO_FORCE_BORINGSSL)/g;
        END { print STDOUT ($n // 0), "\n" }
    ' "$file")"
    gates=$((gates + count))
done < <(find "$out/Sources" -name '*.swift' -print0)
# 5.4.0 has 180, as 5.2.0 did: 177 of CryptoKit's (in Crypto and CryptoExtras), 3 of CommonCrypto's (CryptoExtras' PBKDF2).
(( gates == 180 )) || { echo "make-swift-crypto-boring: $gates gates rewritten, 180 expected (a new swift-crypto?)" >&2; exit 1; }
# What it was made from and by: CryptoComparison/bench refuses to run on anything but the pinned swift-crypto and this script's.
in_testdata "$out/.made-from"
{ sed -n '1s/^sums //p' "$source_dir/.unpacked"; shasum -a 256 < "$here/$(basename "$0")" | cut -d' ' -f1; } > "$out/.made-from"
echo "swift-crypto-boring: $gates gates forced to BoringSSL"
