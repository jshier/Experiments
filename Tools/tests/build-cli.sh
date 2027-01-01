#!/bin/bash
# Tools/build-cli on a made-up package: the program is where `swift build` puts it, runs, has its debug information, and has
# lost what nothing uses (which a toolchain's change would bring back without a word).
set -u
tools="$(cd "$(dirname "$0")/.." && pwd)" work="$(mktemp -d "${TMPDIR:-/tmp}/check-build-cli.XXXXXX")"
trap 'rm -r "${work:?}"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; cat "$work/log" 2> /dev/null; exit 1; fi; }

mkdir -p "$work/hello/Sources/hello" "$work/hello/Sources/Library"
cat > "$work/hello/Package.swift" <<'SWIFT'
// swift-tools-version: 6.4
import PackageDescription
let package = Package(name: "hello", platforms: [.macOS(.v27)], targets: [
    .target(name: "Library"),
    .executableTarget(name: "hello", dependencies: ["Library"]),
])
SWIFT
# Types that nothing uses: a plain build keeps them, and looks up what their conformances name.
cat > "$work/hello/Sources/Library/Library.swift" <<'SWIFT'
public struct Unused: Codable { public var name: String }
public struct UnusedValues: RandomAccessCollection { public var startIndex: Int { 0 }; public var endIndex: Int { 3 }; public subscript(_ index: Int) -> Int { index } }
public func greeting() -> String { "hello" }
SWIFT
cat > "$work/hello/Sources/hello/Main.swift" <<'SWIFT'
import Library
@main enum Main { static func main() { print(greeting()) } }
SWIFT

"$tools/build-cli" "$work/hello" hello --jobs 4 > "$work/log" 2>&1
check "it builds" "$?" 0
check "the program is where swift build has it" "$("$work/hello/.build/release/hello")" hello
imports="$(xcrun dyld_info -imports "$work/hello/.build/release/hello")"
check "no type that nothing uses" "$(echo "$imports" | grep -c -E 'RandomAccessCollection|SkMp|SeMp')" 0
dsymutil "$work/hello/.build/release/hello" -o "$work/hello.dSYM" > "$work/log" 2>&1
check "its debug information" "$(xcrun dwarfdump --name main "$work/hello.dSYM" 2> /dev/null | grep -c DW_TAG_subprogram | sed 's/^[1-9][0-9]*$/some/')" some
"$tools/build-cli" "$work/hello" nothing > "$work/log" 2>&1
check "a product that isn't there fails" "$?" 1
"$tools/build-cli" "$work" hello > "$work/log" 2>&1
check "no package is bad usage" "$?" 2
"$tools/build-cli" "$work/hello" > "$work/log" 2>&1
check "no product is bad usage" "$?" 2
check "help" "$("$tools/build-cli" --help | head -1 | cut -c1-9)" build-cli
