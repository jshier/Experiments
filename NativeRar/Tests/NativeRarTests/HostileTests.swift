import BytesTesting
import BytesTestSupport
import Foundation
import NativeRar
import System
import Testing

/// Damaged archives: every cut, bytes flipped, hand-made headers. Each either fails cleanly, or verifies; what verifies
/// with a checksum is the original's data.
@Suite(.samples, .diskLifetimes)
struct HostileTests {
    /// Small samples covering stored, compressed, solid, BLAKE2sp, links, copies, a comment.
    static let small = [
        "rarfile/rar5-solid.rar", "libarchive-test/test_read_format_rar5_compressed.rar",
        "libarchive-test/test_read_format_rar5_multiple_files_solid.rar", "libarchive-test/test_read_format_rar5_symlink.rar",
        "rarfile/rar5-dups.rar", "libarchive-test/test_read_format_rar5_hardlink.rar", "libarchive-test/test_read_format_rar5_blake2.rar",
        "unrar-rs/comment.rar", "libarchive-test/test_read_format_rar5_stored.rar",
    ]

    /// The original's files' data, by path.
    static func contents(of archive: RarArchive) -> [String: [UInt8]] {
        var result: [String: [UInt8]] = [:]
        for entry in archive.entries where entry.kind == .file {
            if let data = try? archive.contents(of: entry) { result[entry.path] = data }
        }
        return result
    }

    /// `bytes` as an archive in `directory`: opened, verified, its files read; whatever verifies with a checksum is
    /// `original`'s data.
    ///
    /// - Returns: Whether it opened.
    @discardableResult
    static func check(_ bytes: [UInt8], in directory: TemporaryDirectory, original: [String: [UInt8]], extract: Bool) async throws -> Bool {
        let url = directory.path("damaged.rar")
        try Data(bytes).write(to: url)
        guard let archive = try? RarArchive(path: FilePath(url.path(percentEncoded: false))) else { return false }
        defer { archive.close() }
        let failed = try await Set(archive.verify().map(\.entry.index))
        for entry in archive.entries where entry.kind == .file && !failed.contains(entry.index) {
            guard entry.crc != nil || entry.blake2sp != nil, let expected = original[entry.path] else { continue }
            let data = try archive.contents(of: entry)
            #expect(data == expected, "\(entry.path)")
        }
        if extract {
            let root = directory.path("out-\(UUID().uuidString)")
            var options = RarExtractionOptions()
            options.stopsOnFirstFailure = false
            _ = try? await archive.extract(to: FilePath(root.path(percentEncoded: false)), options: options)
            try? FileManager.default.removeItem(at: root)
        }
        return true
    }

    static func cuts(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarHostile")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: Samples.root.appending(path: name)))
        let original = try contents(of: RarArchive(path: Samples.path(name)))
        let start = ContinuousClock.now
        for cut in 0..<bytes.count {
            try await check(Array(bytes[..<cut]), in: directory, original: original, extract: cut % 16 == 0)
        }
        #expect(ContinuousClock.now - start < .seconds(60))
    }

    static func flips(_ name: String, seed: UInt64) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarHostile")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: Samples.root.appending(path: name)))
        let original = try contents(of: RarArchive(path: Samples.path(name)))
        var random = SplitMix64(seed: seed)
        // A byte in a header is flipped with the header's CRC made right again: the header itself is what's read.
        let headers = RarBuilder.headers(of: bytes)
        #expect(headers.count >= 3, "\(name): its headers")
        var headerFlips = 0, opened = 0
        for index in 0..<bytes.count {
            var damaged = bytes
            damaged[index] ^= UInt8(truncatingIfNeeded: random.next() | 1)
            let header = headers.first { $0.start + 4 <= index && index < $0.end }
            if let header { RarBuilder.fixCRC(&damaged, header: header.start) }
            let didOpen = try await check(damaged, in: directory, original: original, extract: index % 8 == 0)
            if header != nil {
                headerFlips += 1
                if didOpen { opened += 1 }
            }
        }
        // Many such headers still parse (a name, a time, a size changed), and are read on.
        #expect(headerFlips > 0 && opened * 4 >= headerFlips, "\(name): \(opened) of \(headerFlips) opened")
    }

    @Test(arguments: ["rarfile/rar5-solid.rar", "libarchive-test/test_read_format_rar5_hardlink.rar"])
    func everyCut(_ name: String) async throws {
        try await Self.cuts(name)
    }

    @Test(arguments: ["rarfile/rar5-solid.rar", "unrar-rs/comment.rar"])
    func everyByteFlipped(_ name: String) async throws {
        try await Self.flips(name, seed: 1)
    }

    /// RAR 1.5–4.x archives are recognized and refused.
    @Test func olderVersions() throws {
        #expect(throws: RarError.self) { _ = try RarArchive(path: Samples.path("rarfile/rar3-solid.rar")) }
        do {
            _ = try RarArchive(path: Samples.path("rarfile/rar3-solid.rar"))
        } catch {
            guard case .unsupportedVersion = error else {
                Issue.record("\(error)")
                return
            }
        }
    }

    /// Self-extractors: the archive after the stub.
    @Test(arguments: ["rarfile/rar5-crc.sfx", "libarchive-test/test_read_format_rar5_sfx.exe"])
    func selfExtractors(_ name: String) async throws {
        let archive = try RarArchive(path: Samples.path(name))
        defer { archive.close() }
        #expect(!archive.entries.isEmpty)
        #expect(try await archive.verify().isEmpty)
    }

    /// Names end where Swift's decoder would replace something: against `String(validating:)`, every 2-byte sequence,
    /// and every lead with every second byte for 3 and 4 bytes (continuations or not after it), after an ASCII byte.
    @Test func namePrefixes() {
        var sequences: [[UInt8]] = []
        for lead in 0...255 {
            for second in 0...255 {
                let pair = [UInt8(lead), UInt8(second)]
                sequences.append(pair)
                if lead >= 0xE0 {
                    sequences.append(pair + [0x80])
                    sequences.append(pair + [0xBF, 0x80])
                    sequences.append(pair + [0x7F, 0x80])
                    sequences.append(pair + [0x80, 0xC0])
                }
            }
        }
        for sequence in sequences {
            let name = [UInt8(ascii: "a")] + sequence
            // The longest prefix Swift's validator accepts that our scan could end at.
            let expected = (0...name.count).last { String(validating: name[..<$0], as: UTF8.self) != nil } ?? 0
            #expect(RarNames.validUTF8Prefix(name) == expected, "\(name)")
        }
    }

    /// Hand-made input: not RAR, the signature alone, a RAR5 signature with a nonzero 8th byte, a future version.
    @Test func handMade() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarHostile")
        defer { directory.remove() }
        let signature: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        let cases: [([UInt8], RarError)] = [
            (Array("not an archive".utf8), .notARarArchive),
            ([], .notARarArchive),
            (signature, .truncated("the main header")),
            ([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x01], .notARarArchive),
        ]
        for (bytes, error) in cases {
            let url = directory.path("hand.rar")
            try Data(bytes).write(to: url)
            #expect(throws: error) { _ = try RarArchive(path: FilePath(url.path(percentEncoded: false))) }
        }
        let url = directory.path("future.rar")
        try Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x02, 0x00]).write(to: url)
        #expect(throws: RarError.self) { _ = try RarArchive(path: FilePath(url.path(percentEncoded: false))) }
        let magic = RarArchive.hasMagic(signature.span.bytes)
        #expect(magic)
        let zip: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0, 0, 0, 0]
        let notMagic = RarArchive.hasMagic(zip.span.bytes)
        #expect(!notMagic)
    }
}

/// Every cut and every flipped byte of every small sample (release builds: `BULK_TESTS=1 swift test -c release`).
@Suite(.bulk, .samples, .diskLifetimes)
struct HostileBulkTests {
    @Test(arguments: HostileTests.small) func everyCut(_ name: String) async throws {
        try await HostileTests.cuts(name)
    }

    @Test(arguments: HostileTests.small) func everyByteFlipped(_ name: String) async throws {
        for seed: UInt64 in 1...3 {
            try await HostileTests.flips(name, seed: seed)
        }
    }
}
