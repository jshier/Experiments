internal import Foundation
public import Testing

// Bulk tests: the long sweeps (large inputs, corpora, every capacity, thousands of mutations) kept out of the
// default run. Each lives in a suite named `…BulkTests` marked `.bulk`, and covers what its fast counterpart
// leaves out.
//
//     swift test                                                          # fast tests only
//     BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing         # fast and bulk
//     BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing --filter BulkTests   # bulk only

/// Whether this run includes the bulk tests: `BULK_TESTS` set to anything but `0`.
public let runsBulkTests: Bool = {
    guard let value = ProcessInfo.processInfo.environment["BULK_TESTS"] else { return false }
    return !value.isEmpty && value != "0"
}()

public extension Trait where Self == ConditionTrait {
    /// Runs only when `BULK_TESTS` is set.
    static var bulk: Self { .enabled(if: runsBulkTests, "bulk: run with BULK_TESTS=1") }
}

// Optimized-only tests: ones too slow in a debug build (elliptic-curve and scrypt vectors, multi-megabyte
// codec streams), where code runs 30–250x slower.

/// Whether this build is optimized (`swift test -c release`): `DEBUG` isn't defined. Decided when BytesTesting is
/// built, which SwiftPM does in the tests' configuration.
#if DEBUG
public let isOptimizedBuild = false
#else
public let isOptimizedBuild = true
#endif

public extension Trait where Self == ConditionTrait {
    /// Runs only in optimized builds (``isOptimizedBuild``).
    static var optimizedOnly: Self {
        .enabled(if: isOptimizedBuild, "optimized builds only: run with swift test -c release -Xswiftc -enable-testing")
    }
}

/// Whether this build has a sanitizer: `Tools/check --only asan,tsan` defines `SANITIZED` for all packages.
#if SANITIZED
public let isSanitizedBuild = true
#else
public let isSanitizedBuild = false
#endif

public extension Trait where Self == ConditionTrait {
    /// Runs only without a sanitizer: for tests of a process's memory, as AddressSanitizer keeps what's freed for a while, to see who still uses it.
    static var unsanitized: Self { .disabled(if: isSanitizedBuild, "a sanitizer's own memory would count") }
}
