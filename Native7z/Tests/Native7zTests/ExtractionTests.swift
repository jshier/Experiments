import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import Synchronization
import Testing

/// Extraction compared with 7-Zip's (`7zz x`, recorded when the fixtures were made), item by item: type, mode, size,
/// modification time, contents or link target.
@Suite(.diskLifetimes, .fixtures)
struct ExtractionTests {
    @Test(arguments: Fixtures.compared)
    func extractsAs7Zip(name: String, password: String?) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive(name, password: password)
        let (summary, root) = try await Fixtures.extract(archive, into: directory)
        #expect(summary.failures.isEmpty, "\(name): \(summary.failures)")
        let differences = try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(name))
        #expect(differences.isEmpty, "\(name): \(differences.prefix(20).joined(separator: "\n"))")
    }

    @Test(arguments: [1, 2, 3])
    func extractsWithFewWritersAndDecoders(count: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var options = SevenZipExtractionOptions()
        options.disk.writers = count
        options.maxDecoders = count
        // A pool of two chunks: every segment waits for its writers.
        options.decodingMemory = 8 << 20
        for name in ["lzma2", "lzma2-blocks", "solid-blocks"] {
            let (summary, root) = try await Fixtures.extract(Fixtures.archive(name), into: directory, name: "\(name)-\(count)", options: options)
            #expect(summary.failures.isEmpty)
            let differences = try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(name))
            #expect(differences.isEmpty, "\(name): \(differences.prefix(10).joined(separator: "\n"))")
        }
    }

    /// Small chunks, a segment per LZMA2 block, several workers, and a pool smaller than what they want: the segments
    /// reserve in order, so the earliest always has its buffers and the writers always progress (out of order, they
    /// deadlock).
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: [(2, 2), (4, 3), (8, 8)])
    func segmentsReserveInOrder(chunks: Int, decoders: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var options = SevenZipExtractionOptions()
        options.chunkSize = 64 << 10
        options.minimumSegment = 0
        options.decodingMemory = chunks * options.chunkSize!
        options.maxDecoders = decoders
        options.disk.writers = 2
        for name in ["lzma2-blocks", "solid-blocks", "lzma2"] {
            let (summary, root) = try await Fixtures.extract(Fixtures.archive(name), into: directory, name: "\(name)-\(chunks)", options: options)
            #expect(summary.failures.isEmpty)
            let differences = try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(name))
            #expect(differences.isEmpty, "\(name): \(differences.prefix(10).joined(separator: "\n"))")
        }
    }

    /// The runs, stages, workers and memory chosen for other machines, from one core with 1 GB to a guess at an M5 Ultra: each with room for what it does, whatever this one is.
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: [
        SystemResources(coreLevels: [.init(.performance, count: 1)], memory: 1 << 30),
        SystemResources(coreLevels: [.init(.performance, count: 4, clusterCores: 4), .init(.efficiency, count: 4)], memory: 8 << 30),
        SystemResources(coreLevels: [.init(.performance, count: 12, clusterCores: 6), .init(.performance, count: 24, clusterCores: 6, speed: 0.7)], memory: 512 << 30),
    ])
    func otherMachines(resources: SystemResources) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        for name in ["aes-blocks-bcj", "aes-blocks-bcj2", "aes-blocks-delta4"] {
            let archive = try Fixtures.archive(name, password: Fixtures.password)
            let options = SevenZipExtractionOptions(resources: resources)
            #expect(try await archive.verify(options: options).isEmpty, "\(name)")
            let (summary, _) = try await Fixtures.extract(archive, into: directory, name: name, options: options)
            #expect(summary.failures.isEmpty, "\(name): \(summary.failures)")
        }
    }

    /// Every filter over blocks decoded side by side: written, and checked, as 7-Zip's extraction, with the least runs, pools and memory, and one decoder.
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: Fixtures.blockFilters, ["blocks", "aes-blocks"])
    func filteredBlocks(filter: String, kind: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let name = "\(kind)-\(filter)"
        let archive = try Fixtures.archive(name, password: kind == "blocks" ? nil : Fixtures.password)
        // Those that can't start in the middle keep their folder in one piece, and only what they read is cut.
        #expect((archive.independentRunCounts()[0] > 1) == !["delta4", "delta7", "bcj2"].contains(filter))
        #expect(archive.stagedRunCounts().contains { $0 > 1 } == ["delta4", "delta7", "bcj2"].contains(filter))
        // (Debug builds, where each takes seconds: one of the two for each kind.)
        for decoders in isOptimizedBuild ? [1, 5] : kind == "blocks" ? [5] : [1] {
            var options = SevenZipExtractionOptions()
            options.maxDecoders = decoders
            options.minimumSegment = 0
            options.chunkSize = decoders == 1 ? 64 << 10 : 3 << 20
            options.decodingMemory = decoders == 1 ? 1 : options.decodingMemory
            options.decoderMemory = decoders == 1 ? 1 : options.decoderMemory
            let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "\(decoders)", options: options)
            #expect(summary.failures.isEmpty)
            let differences = try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(name))
            #expect(differences.isEmpty, "\(differences.prefix(10).joined(separator: "\n"))")
            #expect(try await archive.verify(options: options).isEmpty)
        }
    }

    @Test
    func encryptedDataWithoutThePasswordFails() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive("aes")
        await #expect(throws: SevenZipError.self) { _ = try await Fixtures.extract(archive, into: directory) }
        var options = SevenZipExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let (summary, _) = try await Fixtures.extract(archive, into: directory, name: "collected", options: options)
        #expect(!summary.failures.isEmpty)
        #expect(summary.failures.allSatisfy { $0.error.isPasswordFailure })
        // The password in the options instead.
        options.password = Fixtures.password
        options.disk.stopsOnFirstFailure = true
        let (fixed, root) = try await Fixtures.extract(archive, into: directory, name: "with-password", options: options)
        #expect(fixed.failures.isEmpty)
        #expect(try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest("aes")).isEmpty)
    }

    @Test
    func wrongPasswordIsAPasswordFailure() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive("aes-nonsolid", password: Fixtures.password)
        var options = SevenZipExtractionOptions()
        options.password = "wrong"
        options.disk.stopsOnFirstFailure = false
        let (summary, _) = try await Fixtures.extract(archive, into: directory, options: options)
        let files = archive.entries.count { $0.kind != .directory && $0.size > 0 }
        #expect(summary.failures.count == files)
        #expect(summary.failures.allSatisfy { $0.error.isPasswordFailure })
    }

    /// Folders verified in parallel (a folder per file, the header plain) share one key, derived once: the workers
    /// starting together each derived it before, and an extraction given the password as an option too.
    @Test
    func oneDerivationForTheFolders() async throws {
        let archive = try Fixtures.archive("aes-data-nonsolid", password: Fixtures.password)
        #expect(archive.folderCount > 8)
        var options = SevenZipExtractionOptions()
        options.disk.writers = 8
        #expect(try await archive.verify(options: options).isEmpty)
        #expect(archive.keyDerivations == 1)
        options.password = "other"
        #expect(try await archive.verify(options: options).allSatisfy { $0.error.isPasswordFailure })
        #expect(archive.keyDerivations == 2)
    }

    @Test(arguments: Fixtures.compared)
    func verifiesEveryFixture(fixture: (name: String, password: String?)) async throws {
        #expect(try await Fixtures.archive(fixture.name, password: fixture.password).verify().isEmpty)
    }

    /// A run per LZMA2 block, with one worker and several: entries' CRCs combined across runs.
    @Test
    func verifiesRuns() async throws {
        var options = SevenZipExtractionOptions()
        options.minimumSegment = 0
        for name in ["lzma2-blocks", "solid-blocks", "lzma2"] {
            for decoders in [1, 4] {
                options.maxDecoders = decoders
                let failures = try await Fixtures.archive(name).verify(options: options)
                #expect(failures.isEmpty, "\(name), \(decoders): \(failures)")
            }
        }
    }

    /// A damaged byte in a stored file's data: its CRC fails, the file is removed, the rest is extracted.
    @Test
    func damagedFileFailsItsCRCAndIsRemoved() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var bytes = try [UInt8](Data(contentsOf: Fixtures.url("small-copy.7z")))
        // The Copy coder's data starts after the 32-byte signature header: its first file's first byte.
        bytes[32] ^= 0xFF
        let url = directory.path("damaged.7z")
        try Data(bytes).write(to: url)
        let archive = try SevenZipArchive(path: FilePath(url.path(percentEncoded: false)))
        let first = try #require(archive.entries.first { $0.size > 0 && $0.kind == .file })
        var options = SevenZipExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let (summary, root) = try await Fixtures.extract(archive, into: directory, options: options)
        #expect(summary.failures.count == 1)
        if case .crcMismatch? = summary.failures.first?.error {} else {
            Issue.record("expected a CRC mismatch: \(summary.failures)")
        }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: first.path).path(percentEncoded: false)))
        let others = archive.entries.filter { $0.kind == .file && $0.index != first.index }
        for entry in others {
            #expect(FileManager.default.fileExists(atPath: root.appending(path: entry.path).path(percentEncoded: false)), "\(entry.path)")
        }
        // Stopping at the first failure throws it.
        await #expect(throws: SevenZipError.self) { _ = try await Fixtures.extract(archive, into: directory, name: "stopped") }
        let failures = try await archive.verify()
        #expect(failures.count == 1)
    }

    /// Cancelling: the extraction stops with `cancelled`, the folder workers too, and nothing is left open (the
    /// suite's lifetime checks).
    @Test(arguments: ["many", "lzma2-blocks", "many-nonsolid"])
    func cancels(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive(name)
        // Cancelled once the writers have started `writes` files (0: at once), signalled by the writers themselves.
        for writes in [0, 1, 8] {
            let target = FilePath(directory.path("out-\(writes)").path(percentEncoded: false))
            let (started, continuation) = AsyncStream<Void>.makeStream()
            let count = Mutex(0)
            var options = SevenZipExtractionOptions()
            options.beforeWrite = { _ in
                if count.withLock({ $0 += 1; return $0 }) == writes { continuation.yield() }
            }
            let task = Task { [options] in
                // An archive with fewer files finishes first: the wait below ends then.
                defer { continuation.finish() }
                return try await archive.extract(to: target, options: options)
            }
            if writes > 0 {
                for await _ in started {
                    break
                }
            }
            task.cancel()
            do {
                _ = try await task.value
            } catch let error as SevenZipError {
                #expect(error.isCancellation, "\(name) after \(writes) writes: \(error)")
            }
        }
    }

    @Test
    func skipsAntiItems() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        // The update archive holds only the anti item (two.txt, deleted since its base).
        let archive = try Fixtures.archive("anti")
        #expect(archive.entries.map(\.isAnti) == [true])
        let (summary, root) = try await Fixtures.extract(archive, into: directory)
        #expect(summary.failures.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "two.txt").path(percentEncoded: false)))
    }

    // MARK: Decoder memory

    /// The decoders' memory (`decoderMemory`), end to end: with a budget smaller than any share, each folder or block
    /// decodes alone (the most held is one share) and everything is still extracted, with small pools and several
    /// decoders; with room for two shares, never more than the budget. Block segments take the folder workers' budget
    /// (`lzma2-blocks`, `solid-blocks`), folders of one file the writers' (`lzma2-nonsolid`, every model budgeted here).
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: ["lzma2-blocks", "solid-blocks", "lzma2-nonsolid"])
    func decoderMemoryIsBounded(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let held = Mutex(0)
        var options = SevenZipExtractionOptions()
        options.chunkSize = 64 << 10
        options.minimumSegment = 0
        options.decodingMemory = 4 * options.chunkSize!
        options.maxDecoders = 4
        options.disk.writers = 3
        options.keptMemory = 0
        options.decoderMemory = 1
        options.decoderMemoryHeld = { largest in held.withLock { $0 = largest } }
        let (alone, aloneRoot) = try await Fixtures.extract(Fixtures.archive(name), into: directory, name: "alone", options: options)
        #expect(alone.failures.isEmpty)
        #expect(try Fixtures.differences(Fixtures.items(of: aloneRoot), Fixtures.manifest(name)).isEmpty)
        let share = held.withLock { $0 }
        // Granted alone: one share, which is larger than the budget.
        #expect(share > 1, "\(name)")

        options.decoderMemory = 2 * share
        let (two, twoRoot) = try await Fixtures.extract(Fixtures.archive(name), into: directory, name: "two", options: options)
        #expect(two.failures.isEmpty)
        #expect(try Fixtures.differences(Fixtures.items(of: twoRoot), Fixtures.manifest(name)).isEmpty)
        #expect(held.withLock { $0 } <= options.decoderMemory, "\(name)")

        // Verification takes the same budget for each folder (every model budgeted here).
        options.decoderMemory = 1
        held.withLock { $0 = 0 }
        #expect(try await Fixtures.archive(name).verify(options: options).isEmpty)
        #expect(held.withLock { $0 } > 1, "\(name)")
    }

    // MARK: Verification

    /// Cancelling verification throws `cancelled` (until 2026-12-10 it returned the failures found so far, and the
    /// folders not checked looked intact): between folders, with one worker and several, and inside a folder (the one
    /// folder of `lzma2`, cancelled before its first megabyte).
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: [("many-nonsolid", 1), ("many-nonsolid", 4), ("lzma2", 1)])
    func verificationThrowsWhenCancelled(name: String, decoders: Int) async throws {
        let archive = try Fixtures.archive(name)
        let (started, continuation) = AsyncStream<Void>.makeStream()
        var options = SevenZipExtractionOptions()
        options.maxDecoders = decoders
        options.beforeVerify = { folder in
            guard folder == 0 else { return }
            continuation.yield()
            // Until the task is cancelled: a stream that never yields ends its iteration then.
            let (cancelled, keep) = AsyncStream<Void>.makeStream()
            for await _ in cancelled {}
            keep.finish()
        }
        let task = Task { [options] in try await archive.verify(options: options) }
        for await _ in started {
            break
        }
        task.cancel()
        await #expect(throws: SevenZipError.cancelled) { _ = try await task.value }
        // Not cancelled: every folder checked.
        options.beforeVerify = nil
        #expect(try await archive.verify(options: options).isEmpty)
    }

    /// The options' `disk` reaches Disk: timings, when asked for.
    @Test
    func diskSettingsReachTheExtraction() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var options = SevenZipExtractionOptions()
        options.disk.collectsTimings = true
        options.disk.writers = 1
        let (summary, _) = try await Fixtures.extract(Fixtures.archive("lzma2"), into: directory, options: options)
        #expect(summary.failures.isEmpty)
        #expect(!summary.report.phaseSeconds.isEmpty)
    }
}
