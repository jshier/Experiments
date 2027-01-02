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
# A package outside the root is somebody else's, with its warnings.
mkdir -p "$work/inside" && package inside/user '@_exported import Theirs
public let two = 2' 'two == 2' && mkdir -p "$work/theirs/Sources/Theirs"
printf '// swift-tools-version: 6.2\nimport PackageDescription\nlet package = Package(name: "theirs", products: [.library(name: "Theirs", targets: ["Theirs"])], targets: [.target(name: "Theirs")])\n' > "$work/theirs/Package.swift"
echo 'public func three() { let unused = 3 }' > "$work/theirs/Sources/Theirs/Theirs.swift"
sed -i "" -e 's|name: "Lib", targets|name: "Lib", dependencies: [.package(path: "../../theirs")], targets|' -e 's|.target(name: "Lib")|.target(name: "Lib", dependencies: [.product(name: "Theirs", package: "theirs")])|' "$work/inside/user/Package.swift"
check "a warning of a package outside" "$("$tool" --only tests --jobs 2 --root "$work/inside" user 2> "$work/errors" | cut -f1-4 | grep build | cut -f1-3 | tr '\t' ' ')" "ok user build"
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

# Failed by a time limit alone: again on its own, and still a failure.
package slow 'public let two = 2' 'two == 2'
echo '@Test func waits() { Issue.record("Time limit was exceeded: 60.000 seconds") }' >> "$work/slow/Tests/LibTests/Tests.swift"
check "a time limit" "$(lines slow | grep -oE 'FAIL slow LibTests[^ ]*' | paste -s -d ' ' -)" "FAIL slow LibTests FAIL slow LibTests-alone"

# With a sanitizer: what the list has, and nothing else. A race and a read past an end fail a bundle whose tests pass.
mkdir -p "$work/Tools"
printf "# a comment\ngood\ttsan\tLibTests\nracing\ttsan\tLibTests\npast\tasan\t*\n" > "$work/Tools/sanitizers.tsv"
package racing 'import Foundation
nonisolated(unsafe) var count = 0
@inline(never) func add() { count += 1 }
public func race() -> Int {
    let ended = DispatchSemaphore(value: 0)
    for _ in 0..<2 { Thread.detachNewThread { for _ in 0..<1000 { add() }; ended.signal() } }
    for _ in 0..<2 { ended.wait() }
    return count
}' 'race() > 0'
package past 'public func past(_ count: Int) -> Int {
    let memory = UnsafeMutablePointer<Int>.allocate(capacity: count)
    defer { memory.deallocate() }
    memory.initialize(repeating: 1, count: count)
    return memory[count]
}' 'past(4) != 1'
sanitized() { "$tool" --jobs 2 --root "$work" "$@" 2> "$work/errors" | cut -f1-3,5 | sed -E "s/ after .*//; s/[0-9]+ reports/reports/" | LC_ALL=C sort | tr "\t\n" " ;"; echo "${PIPESTATUS[0]}"; }
check "what the thread sanitizer finds" "$(sanitized --only tsan | sed -E 's/Test run[^;]*//g')" "FAIL racing LibTests-tsan reports of the sanitizer; ;ok good LibTests-tsan ;ok good build-tsan ;ok racing build-tsan ;1"
check "the race is shown" "$(grep -c "ThreadSanitizer: data race" "$work/errors" | sed "s/[1-9][0-9]*/some/")" some
check "what the address sanitizer finds" "$(sanitized --only asan past | grep -o "FAIL past LibTests-asan reports of the sanitizer")" "FAIL past LibTests-asan reports of the sanitizer"
check "a package without any" "$(sanitized --only asan good; cat "$work/errors")" "0
good: nothing for asan in sanitizers.tsv"

# What changed, and who uses it.
export EXPERIMENTS_TOOLS_CACHE="$work/cache"
repository="$work/repository"
# uses FOLDER [PATH...]: a manifest with dependencies on paths.
uses() {
    local folder="$repository/$1" path; shift
    mkdir -p "$folder"
    { echo '// swift-tools-version: 6.2'; echo 'import PackageDescription'; echo 'let package = Package(name: "P", dependencies: ['
      for path in "$@"; do echo "    .package(path: \"$path\"),"; done; echo '])'; } > "$folder/Package.swift"
}
uses Base; uses Middle ../Base; uses Top ../Middle; uses Other; uses Compared; uses Compared/Benchmarks .. ../../Middle; uses Top/Benchmarks .. ../../Base
mkdir -p "$repository/App/App.xcodeproj" "$repository/Notes" "$repository/Other/Sources"
printf '{ "packages": [{ "path": "../Top" }] }' > "$repository/App/App.xcodeproj/project.xcproj"
echo .build > "$repository/.gitignore"
git -C "$repository" init -q && git -C "$repository" add -A && git -C "$repository" -c user.name=check -c user.email=check@localhost -c commit.gpgsign=false commit -qm one
changed() { "$tool" --root "$repository" --list "$@" 2>&1 | tr '\t\n' ' ;'; }
check "nothing changed" "$(changed --changed)" "Nothing changed since HEAD.;"
echo '// changed' >> "$repository/Base/Package.swift"; echo new > "$repository/Notes/new.md"; echo new > "$repository/Other/README.md"
check "the changed, their clients, and who measures with them" "$(changed --changed)" \
    "App tests uses Top;Base tests 1 file;Middle tests uses Base;Top tests uses Middle;Compared thresholds measured with Middle;"
check "without clients" "$(changed --changed --no-clients)" "Base tests 1 file;"
echo 'let new = 1' > "$repository/Other/Sources/New.swift"
check "a new file" "$(changed --changed --no-clients)" "Base tests 1 file;Other tests 1 file;"
git -C "$repository" add -A && git -C "$repository" -c user.name=check -c user.email=check@localhost -c commit.gpgsign=false commit -qm two
check "since a commit" "$(changed --since HEAD~1 --no-clients)" "Base tests 1 file;Other tests 1 file;"
mkdir -p "$repository/Other/Sources/Other.docc"; echo new > "$repository/Other/Sources/Other.docc/Other.md"
check "a page of documentation" "$(changed --changed --no-clients)" "Other tests 1 file;"
"$tool" --root "$repository" --changed Base 2> /dev/null; check "found or named, not both" $? 2
"$tool" --root "$repository" --since nowhere 2> /dev/null; check "no such commit" $? 2

# A package's own test command that never ends, as one whose connection a firewall holds back.
mkdir -p "$work/stuck"
printf '[tasks.test]\nrun = "sleep 97531"\n' > "$work/stuck/mise.toml"
check "a command that never ends" "$(CHECK_TIME_LIMIT=2 MISE_TRUSTED_CONFIG_PATHS="$work" lines stuck)" "FAIL stuck tests stopped;1"
check "nothing of it is left" "$(pgrep -fx "sleep 97531" | wc -l | tr -d " ")" 0
