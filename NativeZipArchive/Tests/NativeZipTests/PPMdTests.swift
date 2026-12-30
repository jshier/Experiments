import Bytes
import BytesAsync
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeZip
import Testing

/// PPMd entries (method 98) as 7-Zip writes them (TestData/nativezip-ppmd, Fixtures/ppmd/make-fixtures.sh), against what 7-Zip extracts: read, verified, extracted, encrypted,
/// from a pipe, and split.
@Suite(.diskLifetimes) struct PPMdTests {
    static let set = "nativezip-ppmd"
    static func path(_ name: String) throws -> FilePath { try FilePath(TestData.file(set: set, name: name).path(percentEncoded: false)) }

    /// By archive, then by entry: the size and SHA-256 of what 7-Zip extracts.
    static func vectors() throws -> [String: [String: (size: UInt64, sha256: String)]] {
        var vectors: [String: [String: (size: UInt64, sha256: String)]] = [:]
        for row in try TabSeparated.rows(contentsOf: TestData.file(set: set, name: "vectors.tsv"), droppingHeader: true) {
            vectors[row[0], default: [:]][row[1]] = (UInt64(row[2])!, row[3])
        }
        return vectors
    }

    static func sha256(_ data: Data) -> String {
        var hash = SHA256()
        data.withUnsafeBytes { hash.update(RawSpan(_unsafeBytes: $0)) }
        let digest = hash.finalize()
        return (0..<32).map { String(format: "%02x", digest[$0]) }.joined()
    }

    /// An archive's PPMd entries are what 7-Zip extracts, however they're read.
    static func check(_ name: String) async throws {
        let expected = try #require(vectors()[name])
        let archive = try ZipArchive(path: path(name))
        let entries = archive.entries.filter { $0.method == ZipArchive.Method.ppmd }
        #expect(entries.count == expected.count && !entries.isEmpty)
        for entry in entries {
            let contents = try archive.contents(of: entry, password: "secret")
            #expect(entry.uncompressedSize == expected[entry.path]?.size && sha256(contents) == expected[entry.path]?.sha256, "\(name): \(entry.path)")
        }
        #expect(try await archive.verify(password: "secret").isEmpty)

        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = ZipExtractionOptions()
        options.password = "secret"
        let summary = try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)), options: options)
        #expect(summary.failures.isEmpty)
        for entry in entries {
            #expect(try sha256(Data(contentsOf: directory.path("out/\(entry.path)"))) == expected[entry.path]?.sha256, "\(name): \(entry.path)")
        }
    }

    /// Beside a stored entry, with its sizes after it, with both encryptions, and in volumes.
    @Test(arguments: ["small.zip", "stream.zip", "zipcrypto.zip", "aes256.zip", "split.zip.001"])
    func sevenZipArchives(name: String) async throws {
        try await Self.check(name)
    }

    /// A header asking for a model that's frozen when it's full, which 7-Zip refuses too, is unsupported, not damaged; the entry after it is read.
    @Test func frozenModelIsUnsupported() async throws {
        let archive = try ZipArchive(path: Self.path("freeze.zip"))
        let failures = try await archive.verify()
        #expect(failures.map(\.error) == [.unsupportedData(archive.entries[0].path)])
    }

    /// Damage and cuts anywhere in an entry are its error, and wrong passwords theirs.
    @Test func damageIsReported() async throws {
        let bytes = try [UInt8](Data(contentsOf: TestData.file(set: Self.set, name: "o8-x5.zip")))
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let start = 30 + Int(bytes[26]) + Int(bytes[28])
        // The parameters: order 1, a method that isn't there; then the stream.
        for (offset, value) in [(start, bytes[start] & 0xF0), (start + 1, 0x70), (start + 2, bytes[start + 2] ^ 0x40), (start + 5000, bytes[start + 5000] ^ 1)] {
            var damaged = bytes
            damaged[offset] = value
            let path = FilePath(directory.path("damaged-\(offset).zip").path(percentEncoded: false))
            try Data(damaged).write(to: URL(filePath: path.string))
            let failures = try await ZipArchive(path: path).verify()
            #expect(failures.count == 1, "\(offset): \(failures)")
            switch failures.first?.error {
            case .decoding(.invalidValue, _)?, .decoding(.insufficientData, _)?, .crcMismatch?: break
            case let error: Issue.record("\(offset): \(String(describing: error))")
            }
        }
        let encrypted = try ZipArchive(path: Self.path("aes256.zip"))
        #expect(try await encrypted.verify(password: "wrong").count == encrypted.entries.count)
        #expect(try await encrypted.verify().allSatisfy { if case .passwordRequired = $0.error { true } else { false } })
    }

    /// Models that together are more than the budget take turns, and every entry is read: 256 MB each, two of them at once, or one that's more than all of it.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [600, 100]) func modelsTakeTurns(megabytes: Int) async throws {
        var bytes = try [UInt8](Data(contentsOf: TestData.file(set: Self.set, name: "tiny.zip")))
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // tiny.zip's headers made to ask for 256 MB: its files don't fill the 1 MB they were compressed with, so they decode the same.
        var position = 0
        while bytes[position..<(position + 4)].elementsEqual([0x50, 0x4B, 3, 4]) {
            let start = position + 30 + Int(bytes[position + 26]) + Int(bytes[position + 28])
            position = start + (0..<4).reduce(0) { $0 | Int(bytes[position + 18 + $1]) << (8 * $1) }
            bytes[start] |= 0xF0
            bytes[start + 1] |= 0x0F
        }
        let path = FilePath(directory.path("models.zip").path(percentEncoded: false))
        try Data(bytes).write(to: URL(filePath: path.string))
        let archive = try ZipArchive(path: path)
        #expect(archive.entries.count == 8)

        let most = megabytes < 256 ? 256 << 20 : 512 << 20
        let system = SystemResources(coreLevels: [.init(.performance, count: 8)], memory: 32 << 30)
        let verification = AsyncByteBudget(capacity: megabytes << 20)
        #expect(try await archive.verify(maxConcurrency: 8, resources: system, modelBudget: verification, onSplit: nil).isEmpty)
        #expect(verification.largestHeld >= 256 << 20 && verification.largestHeld <= most)

        var options = ZipExtractionOptions(resources: system)
        let extraction = AsyncByteBudget(capacity: megabytes << 20)
        options.modelBudget = extraction
        #expect(try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)), options: options).failures.isEmpty)
        #expect(extraction.largestHeld >= 256 << 20 && extraction.largestHeld <= most)
        // All given back, from a failure too.
        #expect(await extraction.acquire(bytes: megabytes << 20))
    }
}

@Suite(.bulk, .diskLifetimes) struct PPMdBulkTests {
    @Test func everyArchive() async throws {
        for name in try PPMdTests.vectors().keys.sorted() {
            try await PPMdTests.check(name)
        }
    }
}
