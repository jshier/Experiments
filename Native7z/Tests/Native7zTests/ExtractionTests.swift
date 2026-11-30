import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import Foundation
import Native7z
import System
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
        options.maxConcurrency = count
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
    @Test(.timeLimit(.minutes(1)), arguments: [(2, 2), (4, 3), (8, 8)])
    func segmentsReserveInOrder(chunks: Int, decoders: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var options = SevenZipExtractionOptions()
        options.chunkSize = 64 << 10
        options.minimumSegment = 0
        options.decodingMemory = chunks * options.chunkSize
        options.maxDecoders = decoders
        options.maxConcurrency = 2
        for name in ["lzma2-blocks", "solid-blocks", "lzma2"] {
            let (summary, root) = try await Fixtures.extract(Fixtures.archive(name), into: directory, name: "\(name)-\(chunks)", options: options)
            #expect(summary.failures.isEmpty)
            let differences = try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(name))
            #expect(differences.isEmpty, "\(name): \(differences.prefix(10).joined(separator: "\n"))")
        }
    }

    @Test
    func encryptedDataWithoutThePasswordFails() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive("aes")
        await #expect(throws: SevenZipError.self) { _ = try await Fixtures.extract(archive, into: directory) }
        var options = SevenZipExtractionOptions()
        options.stopsOnFirstFailure = false
        let (summary, _) = try await Fixtures.extract(archive, into: directory, name: "collected", options: options)
        #expect(!summary.failures.isEmpty)
        #expect(summary.failures.allSatisfy { $0.error.isPasswordFailure })
        // The password in the options instead.
        options.password = Fixtures.password
        options.stopsOnFirstFailure = true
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
        options.stopsOnFirstFailure = false
        let (summary, _) = try await Fixtures.extract(archive, into: directory, options: options)
        let files = archive.entries.count { $0.kind != .directory && $0.size > 0 }
        #expect(summary.failures.count == files)
        #expect(summary.failures.allSatisfy { $0.error.isPasswordFailure })
    }

    @Test
    func verifiesEveryFixture() async throws {
        for (name, password) in Fixtures.compared {
            let archive = try Fixtures.archive(name, password: password)
            let failures = await archive.verify()
            #expect(failures.isEmpty, "\(name): \(failures)")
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
        options.stopsOnFirstFailure = false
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
        let failures = await archive.verify()
        #expect(failures.count == 1)
    }

    /// Cancelling: the extraction stops with `cancelled`, the folder workers too, and nothing is left open (the
    /// suite's lifetime checks).
    @Test(arguments: ["many", "lzma2-blocks", "many-nonsolid"])
    func cancels(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive(name)
        for delay in [0, 2, 10] {
            let target = FilePath(directory.path("out-\(delay)").path(percentEncoded: false))
            let task = Task {
                try await archive.extract(to: target)
            }
            try await Task.sleep(for: .milliseconds(delay))
            task.cancel()
            do {
                _ = try await task.value
            } catch let error as SevenZipError {
                #expect(error.isCancellation, "\(name) after \(delay) ms: \(error)")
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
}
