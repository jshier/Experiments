import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import System
import Testing

/// The long sweeps: a file over 4 GiB, many files, every writer and decoder count, every cut of the small archives.
/// `BULK_TESTS=1 swift test -c release --filter BulkTests`.
@Suite(.bulk, .diskLifetimes, .fixtures)
struct Native7zBulkTests {
    /// 4.5 GiB from standard input (`7zz a -si`): past 32-bit sizes and offsets everywhere.
    @Test
    func extractsAFileOver4GiB() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive("big")
        let entry = try #require(archive.entries.first)
        #expect(entry.size == 4608 << 20)
        let (summary, root) = try await Fixtures.extract(archive, into: directory)
        #expect(summary.failures.isEmpty)
        let expected = try String(contentsOf: Fixtures.url("big.sha256"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = try FileHandle(forReadingFrom: root.appending(path: "big.bin"))
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            [UInt8](chunk).withUnsafeBytes { hash.update(RawSpan(_unsafeBytes: $0)) }
        }
        let digest = hash.finalize()
        let hex = (0..<32).map { String(format: "%02x", digest[$0]) }.joined()
        #expect(hex == expected)
        #expect(try await archive.verify().isEmpty)
    }

    /// LZMA and LZMA2 with a 512 MiB dictionary over 300 MiB of zeros: past BytesCompression's old 256 MiB default
    /// limit, which failed them once the output passed 260 MiB (2026-12-10).
    @Test(arguments: ["lzma-md512m", "lzma2-md512m"])
    func extractsDictionariesOverTheOldLimit(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive(name)
        #expect(try await archive.verify().isEmpty)
        let (summary, root) = try await Fixtures.extract(archive, into: directory)
        #expect(summary.failures.isEmpty)
        let differences = try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(name))
        #expect(differences.isEmpty, "\(differences.prefix(10))")
    }

    @Test(arguments: ["many", "many-nonsolid"])
    func extractsManyFiles(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let (summary, root) = try await Fixtures.extract(Fixtures.archive(name), into: directory)
        #expect(summary.failures.isEmpty)
        let differences = try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(name))
        #expect(differences.isEmpty, "\(differences.prefix(10))")
    }

    /// Every count of writers and decoders up to the machine's cores, with a pool of two to sixteen chunks.
    @Test
    func extractsWithEveryWriterAndDecoderCount() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let expected = try Fixtures.manifest("lzma2-blocks")
        let archive = try Fixtures.archive("lzma2-blocks")
        for writers in 1...ProcessInfo.processInfo.activeProcessorCount {
            for decoders in Set([1, 2, 3, writers]).sorted() {
                var options = SevenZipExtractionOptions()
                options.disk.writers = writers
                options.maxDecoders = decoders
                options.decodingMemory = (2 << 20) * (2 + writers % 15)
                let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "out-\(writers)-\(decoders)", options: options)
                #expect(summary.failures.isEmpty)
                #expect(try Fixtures.differences(Fixtures.items(of: root), expected).isEmpty, "\(writers) writers, \(decoders) decoders")
            }
        }
    }

    @Test(arguments: DamageTests.small)
    func everyCutFails(name: String) throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: Fixtures.url("\(name).7z")))
        for cut in 0..<bytes.count {
            let url = directory.path("cut.7z")
            try Data(bytes[0..<cut]).write(to: url)
            #expect(throws: SevenZipError.self, "cut at \(cut)") {
                _ = try SevenZipArchive(path: FilePath(url.path(percentEncoded: false)), password: Fixtures.password)
            }
        }
    }

    /// Archives' data damaged at 64 places through their pack streams: verifying catches it.
    @Test(arguments: ["lzma2", "ppmd", "bzip2", "deflate", "filter-bcj2", "lzma2-blocks"])
    func damagedDataFailsVerification(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: Fixtures.url("\(name).7z")))
        // The packed data is between the signature header and the header at the end (a few hundred bytes, compressed).
        let end = bytes.count - 1024
        var failed = 0
        for step in 1...64 {
            var damaged = bytes
            let position = 32 + (end - 32) * step / 65
            damaged[position] ^= 0x10
            let url = directory.path("damaged-\(step).7z")
            try Data(damaged).write(to: url)
            guard let opened = try? SevenZipArchive(path: FilePath(url.path(percentEncoded: false))) else { continue }
            if try await !(opened.verify()).isEmpty { failed += 1 }
        }
        // A flip inside a pack stream is caught (one in a stored LZMA2 chunk too: by the CRC).
        #expect(failed == 64, "\(name): \(failed) of 64 caught")
    }
}
