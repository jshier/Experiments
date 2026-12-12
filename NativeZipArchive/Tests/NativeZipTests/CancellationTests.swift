import BytesTestSupport
import DiskTesting
import Foundation
import NativeZip
import System
import Testing

/// Cancellation reaches the worker pools: extraction throws ``ZipError/cancelled`` (never a damaged entry's error), and
/// so does verification when entries went unchecked. The calling task is cancelled before the call, so the outcome
/// doesn't depend on timing (except in the tests that cancel midway).
@Suite(.diskLifetimes) struct CancellationTests {
    /// Cancels the current task (the test's own child task), then runs `body`.
    private static func cancelled<R: Sendable>(_ body: @escaping @Sendable () async throws(ZipError) -> R) async -> Result<R, ZipError> {
        let task = Task { () async -> Result<R, ZipError> in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(ZipError) {
                return try await .success(body())
            } catch {
                return .failure(error)
            }
        }
        return await task.value
    }

    /// A large entry (decoded in a child task while it's written) and the extraction itself: cancellation.
    @Test(arguments: ["zstd-large.zip", "deflate64-large.zip", "large-zipcrypto-stored.zip"])
    func extractionThrowsCancelled(name: String) async throws {
        let archive = try ZipArchive(url: TestData.file(set: "nativezip-formats", name: name))
        let directory = try TemporaryDirectory(prefix: "NativeZipCancellation")
        defer { directory.remove() }
        let out = FilePath(directory.path("out").path)
        let result = await Self.cancelled { () async throws(ZipError) in
            var options = ZipExtractionOptions()
            options.password = "secret"
            try await archive.extract(to: out, options: options)
        }
        #expect(throws: ZipError.cancelled) { try result.get() }
    }

    /// Failures collected rather than thrown: cancellation still ends the extraction, and isn't any entry's failure.
    @Test func collectingExtractionThrowsCancelled() async throws {
        let archive = try ZipArchive(url: TestData.file(set: "nativezip-formats", name: "zstd-large.zip"))
        let directory = try TemporaryDirectory(prefix: "NativeZipCancellation")
        defer { directory.remove() }
        let out = FilePath(directory.path("out").path)
        let result = await Self.cancelled { () async throws(ZipError) in
            try await ZipExtractor.extract(into: out) { extractor async throws(ZipError) in
                try await extractor.add(archive)
            }
        }
        #expect(throws: ZipError.cancelled) { _ = try result.get() }
        #expect(ZipError.cancelled.isCancellation)
    }

    /// Cancelled midway, while the writers are busy (the app's cancel button): `.cancelled`, every time, and the
    /// extractor's decoders are torn down cleanly whatever state cancellation left them in.
    @Test(.timeLimit(.minutes(1))) func cancellingMidwayThrowsCancelled() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipCancellation")
        defer { directory.remove() }
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let contents = Data(repeating: 0x61, count: 2_000)
        for index in 0..<3_000 {
            try contents.write(to: source.appending(path: "file-\(index).txt"))
        }
        let url = directory.path("Many.zip")
        try ExternalTool.run("/usr/bin/zip", ["-q", "-r", "-1", url.path, "."], in: source)
        let archive = try ZipArchive(url: url)
        for round in 0..<8 {
            let out = FilePath(directory.path("out\(round)").path)
            let task = Task { () async -> ZipError? in
                do throws(ZipError) {
                    try await archive.extract(to: out)
                    return nil
                } catch {
                    return error
                }
            }
            try await Task.sleep(for: .milliseconds(5 + round * 3))
            task.cancel()
            let error = await task.value
            // A round may finish before the cancel lands; one that doesn't is cancelled, never anything else.
            if let error { #expect(error == .cancelled, "round \(round): \(error)") }
        }
    }

    /// Cancelled before anything is checked, on one worker (inline) and several: `.cancelled`, not a list of failures
    /// that leaves the unchecked entries looking intact.
    @Test(arguments: [1, 4])
    func verificationThrowsWhenEntriesGoUnchecked(workers: Int) async throws {
        let archive = try ZipArchive(url: TestData.file(set: "nativezip-formats", name: "zstd-large.zip"))
        let result = await Self.cancelled { () async throws(ZipError) in try await archive.verify(maxConcurrency: workers) }
        #expect(throws: ZipError.cancelled) { _ = try result.get() }
    }

    /// Cancelled with nothing left to check (only directories): every entry it had was checked, so the result stands.
    @Test func verificationWithNothingUncheckedReturns() async throws {
        let archive = try ZipArchive(url: TestData.file(set: "nativezip-formats", name: "zstd-large.zip"))
        let directories = archive.entries.filter { $0.kind == .directory }
        let result = await Self.cancelled { () async throws(ZipError) in try await archive.verify(directories) }
        #expect(try result.get().isEmpty)
    }

    /// Cancelled midway through many entries, on one worker and several: `.cancelled`, or (when every entry was checked
    /// before the cancel landed) the full result, which is empty for an intact archive: never a partial list.
    @Test(.timeLimit(.minutes(1)), arguments: [1, 8])
    func verificationCancelledMidway(workers: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipCancellation")
        defer { directory.remove() }
        // 400 files of 64 KB text: about 50 ms to verify on one worker, so most cancels land midway.
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for index in 0..<400 {
            try Data(SampleBytes.text(64 << 10, seed: UInt64(index))).write(to: source.appending(path: "file-\(index).txt"))
        }
        let url = directory.path("Many.zip")
        try ExternalTool.run("/usr/bin/zip", ["-q", "-r", "-1", url.path, "."], in: source)
        let archive = try ZipArchive(url: url)
        for round in 0..<8 {
            let task = Task { () async -> Result<[ZipExtractionFailure], ZipError> in
                do throws(ZipError) {
                    return try await .success(archive.verify(maxConcurrency: workers))
                } catch {
                    return .failure(error)
                }
            }
            try await Task.sleep(for: .milliseconds(1 + round * 2))
            task.cancel()
            switch await task.value {
            case let .success(failures): #expect(failures.isEmpty, "round \(round): \(failures)")
            case let .failure(error): #expect(error == .cancelled, "round \(round): \(error)")
            }
        }
    }

    /// Not cancelled: every entry is checked and intact.
    @Test func verificationChecksEverything() async throws {
        let archive = try ZipArchive(url: TestData.file(set: "nativezip-formats", name: "zstd-large.zip"))
        #expect(try await archive.verify().isEmpty)
    }
}
