import BytesTestSupport
import Foundation
import Unwrap

/// A temporary directory for one test, removed after the body and after every staging removal Disk started in the
/// background (a failed or cancelled expansion's): removing the directory under one leaves its descriptors open
/// (`.diskLifetimes`), as quitting would leave the staging behind (the app waits the same way).
func withTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = try TemporaryDirectory(prefix: "UnwrapArchiveTests", resolvingSymbolicLinks: true)
    defer { directory.remove() }
    try await body(directory.url)
    await LiveArchiveExpander.waitForRemovals()
}
