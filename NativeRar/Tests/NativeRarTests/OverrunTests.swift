import Bytes
import BytesCrypto
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeRar
import System
import Testing

/// A file whose last write-out has a filtered block runs past its size: the decoder writes the block whole, as unrar
/// does, and unrar writes and checksums it (`rdwrfn.cpp`'s `UnpWrite` hashes all it writes). NativeRar checks the same
/// bytes and gives them: `contents(of:)` returns all 60, extraction writes them where Disk was given no size (no
/// checksum) and otherwise fails the file, held to its header's size, rather than write it short.
///
/// unrar 7.30 beta 2 (`TestData/rar-references/unrar t -mt1`) on these archives: a checksum over the size and the overrun
/// is "All OK", one over the size alone "checksum error" (CRC-32 and BLAKE2sp alike), none "All OK"; `unrar p` and `x`
/// write the file's 60 bytes whenever it's OK.
@Suite(.diskLifetimes) struct OverrunTests {
    typealias Build = RarBuilder

    /// A RAR5 stream of 100 `a`s, then an E8 filter over the 50 bytes after them (`b`s with `E8 01` at 12): stated as
    /// 10 bytes, it decodes to 60, the 10 `a`s written up to the size and the filtered block whole (BytesCompression's
    /// `RAR5CraftedTests.filterPastSize`, its `RAR5StreamBuilder` stream).
    static let packed: [UInt8] = {
        let hex = [
            "CB54C401555555555555555555554A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A",
            "5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A",
            "5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A",
            "5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A5294A",
            "5294A5294A4C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318842108421",
            "08421084210C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318C6318C26130984C26130984C26130984C261309",
            "84C26130984C26130984C26130984C26130984C26130984C26130984C26130984C26130984C26130984C26130984C2613098",
            "4C26130984C26130984C26130984C26130984C26130984C26130984C26130984C26130984C26130984C2613098600000644C",
            "46231188C46231188C46231189D00131188C46231188C46231188C46231188C46231188C46231188C46231188C46231188C4",
            "6231188C4620",
        ].joined()
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }()

    /// The stated size's bytes, and all the decoder produces.
    static let stated = [UInt8](repeating: 0x61, count: 10)
    static let produced: [UInt8] = stated + (0..<50).map { index in index == 12 ? 0xE8 : index == 13 ? 0x01 : 0x62 }

    /// The overrun file's checksum: a CRC-32, a BLAKE2sp hash, or none.
    enum Check: CaseIterable { case crc, blake2sp, none }

    /// The archive: the overrun file, then (solid) an empty file continuing its stream, which must start where unrar's
    /// does.
    static func archive(_ check: Check, coversOverrun: Bool) -> [UInt8] {
        let checked = coversOverrun ? Self.produced : Self.stated
        let crc: UInt32? = check == .crc ? CRC32.checksum(checked.span.bytes) : nil
        var extra: [UInt8] = []
        if check == .blake2sp {
            let digest = BLAKE2sp.hash(checked.span.bytes)
            extra = Build.extraRecord(2, Build.vint(0) + (0..<32).map { digest[$0] })
        }
        return Build.archive([
            Build.fileHeader("overrun", size: 10, method: 3, crc: crc, extra: extra, data: Self.packed),
            Build.fileHeader("after", size: 0, method: 3, solid: true, crc: 0, data: Build.emptyContinuing()),
        ], solid: true)
    }

    /// Verified, read whole, and extracted by a writer and through a stream worker. With a checksum over the overrun, or
    /// none, the file verifies and reads as all 60 bytes (as unrar's `t` and `p`); extraction writes the 60 for the file
    /// without a checksum (Disk was given no size), and fails the checksummed one (held to its header's 10 bytes)
    /// rather than write it short. A checksum over the size alone fails everywhere.
    @Test(arguments: Check.allCases, [true, false])
    func checksumCoversTheOverrun(check: Check, coversOverrun: Bool) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarOverrun")
        defer { directory.remove() }
        let url = directory.path("overrun.rar")
        try Data(Self.archive(check, coversOverrun: coversOverrun)).write(to: url)
        let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        let entry = try #require(archive.entries.first { $0.path == "overrun" })
        let verifies = check == .none || coversOverrun
        let failed = try await archive.verify().map(\.entry.path)
        #expect(failed == (verifies ? [] : ["overrun"]))
        if verifies {
            #expect(try archive.contents(of: entry) == Self.produced)
        } else {
            #expect(throws: RarError.self) { _ = try archive.contents(of: entry) }
        }
        for writerDecodedLimit in [0, 8 << 20] {
            let out = FilePath(directory.path("out-\(writerDecodedLimit)").path(percentEncoded: false))
            var options = RarExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            options.writerDecodedLimit = writerDecodedLimit
            let summary = try await archive.extract(to: out, options: options)
            if check == .none {
                #expect(summary.failures.isEmpty, "\(summary.failures)")
                #expect(try Array(Data(contentsOf: URL(filePath: out.appending("overrun").string))) == Self.produced)
            } else {
                #expect(summary.failures.map(\.entry.path) == ["overrun"], "\(summary.failures)")
                #expect(!FileManager.default.fileExists(atPath: out.appending("overrun").string))
                if coversOverrun, let error = summary.failures.first?.error {
                    // Disk's: more contents than the file's size.
                    let refusedBySize = if case .disk(.invalidMetadata) = error { true } else { false }
                    #expect(refusedBySize, "\(error)")
                }
            }
            #expect(try Data(contentsOf: URL(filePath: out.appending("after").string)).isEmpty)
        }
    }
}

/// The dictionary limit reaches every reader: reading an entry whole, as extraction's planning check does.
@Suite(.diskLifetimes) struct DictionaryLimitTests {
    @Test func contentsRefusesALargerDictionary() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarLimit")
        defer { directory.remove() }
        let url = directory.path("limit.rar")
        try Data(OverrunTests.archive(.crc, coversOverrun: true)).write(to: url)
        let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        let entry = try #require(archive.entries.first { $0.path == "overrun" })
        #expect(throws: RarError.dictionaryTooLarge("overrun", 0x20000)) {
            _ = try archive.contents(of: entry, maximumDictionarySize: 0x1FFFF)
        }
        #expect(try archive.contents(of: entry, maximumDictionarySize: 0x20000) == OverrunTests.produced)
    }
}
