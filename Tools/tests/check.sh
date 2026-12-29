#!/bin/bash
# Tools/check on throwaway packages (--root, no dependencies): bundles that pass, fail, and have no test, a warning, and bad arguments.
here="$(cd "$(dirname "$0")" && pwd)"
tool="$here/../check"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"   # (What a failed check keeps goes there too.)
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

# package NAME SOURCE TEST: a package with a library and two test targets, the second without a test.
package() {
    mkdir -p "$work/$1/Sources/Lib" "$work/$1/Tests/LibTests" "$work/$1/Tests/EmptyTests"
    cat > "$work/$1/Package.swift" <<'SWIFT'
// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "Lib", targets: [.target(name: "Lib"), .testTarget(name: "LibTests", dependencies: ["Lib"]), .testTarget(name: "EmptyTests")])
SWIFT
    echo "$2" > "$work/$1/Sources/Lib/Lib.swift"
    printf 'import Lib\nimport Testing\n\n@Test func two() { #expect(%s) }\n' "$3" > "$work/$1/Tests/LibTests/Tests.swift"
    echo 'let nothing = 0' > "$work/$1/Tests/EmptyTests/Tests.swift"
}
package good 'public let two = 2' 'two == 2'
package wrong 'public let two = 2' 'two == 3'
package warned 'public func two() { let unused = 2 }' 'true'

# lines PACKAGE...: the lines it prints without their seconds, sorted, and its exit code.
lines() {
    "$tool" --only tests --jobs 2 --root "$work" "$@" 2> "$work/errors" | cut -f1-3,5 | sed -E 's/ after .*//' | LC_ALL=C sort | tr '\t\n' ' ;'
    echo "${PIPESTATUS[0]}"
}
check "a good package" "$(lines good)" "ok good EmptyTests no tests;ok good LibTests Test run with 1 test in 0 suites passed;ok good build ;0"
check "a failing test" "$(lines wrong | sed 's/Test run[^;]*//')" "FAIL wrong LibTests ;ok wrong EmptyTests no tests;ok wrong build ;1"
check "its words are shown" "$(grep -c 'recorded an issue' "$work/errors")" 1
check "a warning" "$(lines warned | grep -o 'FAIL warned build warnings')" "FAIL warned build warnings"
package littering 'public let two = 2' 'two == 2'
cat >> "$work/littering/Tests/LibTests/Tests.swift" <<'SWIFT'
import Foundation
@Test func litters() throws {
    let directory = try #require(ProcessInfo.processInfo.environment["EXPERIMENTS_TEST_DIRECTORY"])
    try FileManager.default.createDirectory(atPath: directory + "/litter", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
}
SWIFT
check "a test that leaves files" "$(lines littering | grep -o 'FAIL littering LibTests 1 left behind')" "FAIL littering LibTests 1 left behind"
check "which are named" "$(grep -c '^\./litter$' "$work/errors")" 1
"$tool" --root "$work" missing 2> /dev/null; check "no such package" $? 2
"$tool" --only speed --root "$work" good 2> /dev/null; check "no such part" $? 2
"$tool" 2> /dev/null > /dev/null; check "nothing to check" $? 2
