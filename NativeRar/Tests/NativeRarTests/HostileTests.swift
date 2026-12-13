import Bytes
import BytesTesting
import BytesTestSupport
import DiskTesting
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
        // RAR 1.5–4.x and 1.4: stored, compressed, solid, Unicode names, an old comment, a Unix owner.
        "rarfile/rar3-solid.rar", "rarfile/unicode2.rar", "rarfile/rar15-comment.rar", "rarfile/rar2-unix-owner.rar",
        "sevenzipjbinding/simple/rar/simple1.dat.0.rar", "junrar/test/resources/com/github/junrar/rar14-solid.rar",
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
    static func check(
        _ bytes: [UInt8], in directory: TemporaryDirectory, original: [String: [UInt8]], extract: Bool, label: String = ""
    ) async throws -> Bool {
        let url = directory.path("damaged.rar")
        try Data(bytes).write(to: url)
        guard let archive = try? RarArchive(path: FilePath(url.path(percentEncoded: false))) else { return false }
        defer { archive.close() }
        let failed = try await Set(archive.verify().map(\.entry.index))
        for entry in archive.entries where entry.kind == .file && !failed.contains(entry.index) {
            guard entry.crc != nil || entry.blake2sp != nil, let expected = original[entry.path] else { continue }
            let data = try archive.contents(of: entry)
            #expect(data == expected, "\(entry.path) (\(label))")
        }
        if extract {
            let root = directory.path("out-\(UUID().uuidString)")
            var options = RarExtractionOptions()
            options.disk.stopsOnFirstFailure = false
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
            try await check(Array(bytes[..<cut]), in: directory, original: original, extract: cut % 16 == 0, label: "cut at \(cut)")
        }
        #expect(ContinuousClock.now - start < .seconds(60))
    }

    /// `bytes` with byte `index` flipped by `random`'s next value; a byte in a header gets the header's CRC made right
    /// again, so the header itself is what's read.
    static func flipped(
        _ bytes: [UInt8], at index: Int, headers: [(start: Int, end: Int)], rar4: Bool, random: inout SplitMix64
    ) -> (bytes: [UInt8], inHeader: Bool) {
        var damaged = bytes
        damaged[index] ^= UInt8(truncatingIfNeeded: random.next() | 1)
        let header = headers.first { $0.start + (rar4 ? 2 : 4) <= index && index < $0.end }
        if let header {
            if rar4 { RAR4Builder.fixCRC(&damaged, header: header.start) } else { RarBuilder.fixCRC(&damaged, header: header.start) }
        }
        return (damaged, header != nil)
    }

    static func flips(_ name: String, seed: UInt64) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarHostile")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: Samples.root.appending(path: name)))
        let original = try contents(of: RarArchive(path: Samples.path(name)))
        var random = SplitMix64(seed: seed)
        // RAR 1.5–4.x's blocks have their own CRC16s; RAR 1.4's headers have no checksum (every flip is read).
        let rar4 = bytes.starts(with: RAR4Builder.signature), rar14 = bytes.starts(with: [0x52, 0x45, 0x7E, 0x5E])
        let headers = rar4 ? RAR4Builder.headers(of: bytes) : RarBuilder.headers(of: bytes)
        if !rar14 { #expect(headers.count >= 3, "\(name): its headers") }
        var headerFlips = 0, opened = 0
        for index in 0..<bytes.count {
            let (damaged, inHeader) = flipped(bytes, at: index, headers: headers, rar4: rar4, random: &random)
            let didOpen = try await check(damaged, in: directory, original: original, extract: index % 8 == 0, label: "byte \(index), seed \(seed)")
            if inHeader {
                headerFlips += 1
                if didOpen { opened += 1 }
            }
        }
        // Many such headers still parse (a name, a time, a size changed), and are read on.
        if !rar14 { #expect(headerFlips > 0 && opened * 4 >= headerFlips, "\(name): \(opened) of \(headerFlips) opened") }
    }

    @Test(arguments: ["rarfile/rar5-solid.rar", "libarchive-test/test_read_format_rar5_hardlink.rar"])
    func everyCut(_ name: String) async throws {
        try await Self.cuts(name)
    }

    @Test(arguments: ["rarfile/rar5-solid.rar", "unrar-rs/comment.rar"])
    func everyByteFlipped(_ name: String) async throws {
        try await Self.flips(name, seed: 1)
    }

    /// The bulk flips' seed 2, byte 36 of `multiple_files_solid`: `test1.bin`'s size, 4096, becomes 3712 (its header's
    /// CRC fixed). Its last 384 bytes come out of a filtered block, which the decoder writes whole past the size, so the
    /// checksum, which covers them as unrar's does, still matches. unrar 7.30 beta 2 (`t`, `t -mt1`) says "All OK", and
    /// `p` and `x` write all 4096 bytes: verify passes, and `contents(of:)` gives the 4096. Extraction holds a checksummed
    /// file to its header's size (Disk), so that file fails instead of being written short; the others are written.
    @Test func shrunkSizeInASolidStream() async throws {
        let name = "libarchive-test/test_read_format_rar5_multiple_files_solid.rar"
        let bytes = try [UInt8](Data(contentsOf: Samples.root.appending(path: name)))
        let original = try Self.contents(of: RarArchive(path: Samples.path(name)))
        var random = SplitMix64(seed: 2)
        for _ in 0..<36 {
            _ = random.next()
        }
        let damaged = Self.flipped(bytes, at: 36, headers: RarBuilder.headers(of: bytes), rar4: false, random: &random).bytes
        let directory = try TemporaryDirectory(prefix: "NativeRarHostile")
        defer { directory.remove() }
        let url = directory.path("shrunk.rar")
        try Data(damaged).write(to: url)
        let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        let shrunk = try #require(archive.entries.first { $0.path == "test1.bin" })
        #expect(shrunk.size == 3712)
        #expect(try await archive.verify().isEmpty)
        for entry in archive.entries where entry.kind == .file {
            #expect(try archive.contents(of: entry) == original[entry.path], "\(entry.path)")
        }
        let out = FilePath(directory.path("out").path(percentEncoded: false))
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let summary = try await archive.extract(to: out, options: options)
        #expect(summary.failures.map(\.entry.path) == ["test1.bin"], "\(summary.failures)")
        #expect(!FileManager.default.fileExists(atPath: out.appending("test1.bin").string))
        for path in ["test2.bin", "test3.bin", "test4.bin"] {
            #expect(try [UInt8](Data(contentsOf: URL(filePath: out.appending(path).string))) == original[path], "\(path)")
        }
    }

    /// RAR 1.5–4.x archives open (their versions' descriptions stay for errors).
    @Test func olderVersions() throws {
        let archive = try RarArchive(path: Samples.path("rarfile/rar3-solid.rar"))
        archive.close()
        #expect(RarError.unsupportedVersion(.rar15).description == "Unsupported archive format: RAR 1.5–4.x.")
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
            #expect(name.span.bytes.utf8ValidPrefixByteCount == expected, "\(name)")
        }
    }

    /// Hand-made input: not RAR, the signature alone, a RAR5 signature with a nonzero 8th byte, RAR 1.5–4.x's and 1.4's without headers, a future version.
    @Test func handMade() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarHostile")
        defer { directory.remove() }
        let signature: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        let cases: [([UInt8], RarError)] = [
            (Array("not an archive".utf8), .notARarArchive),
            ([], .notARarArchive),
            (signature, .truncated("the main header")),
            ([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x01], .notARarArchive),
            // RAR 1.5–4.x's signature alone; RAR 1.4's with a main header of size 0.
            ([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00, 0x00], .truncated("the main header")),
            ([0x52, 0x45, 0x7E, 0x5E, 0, 0, 0, 0], .invalidHeader("main header (its size)")),
        ]
        for (bytes, error) in cases {
            let url = directory.path("hand.rar")
            try Data(bytes).write(to: url)
            #expect(throws: error) { _ = try RarArchive(path: FilePath(url.path(percentEncoded: false))) }
        }
        // Newer formats, by their signatures: refused by version.
        let versions: [([UInt8], RarFormatVersion)] = [
            ([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x02, 0x00], .future(2)),
        ]
        for (bytes, version) in versions {
            let url = directory.path("version.rar")
            try Data(bytes).write(to: url)
            #expect(throws: RarError.unsupportedVersion(version)) { _ = try RarArchive(path: FilePath(url.path(percentEncoded: false))) }
        }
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
