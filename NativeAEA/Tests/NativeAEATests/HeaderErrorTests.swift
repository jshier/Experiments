// Each error a damaged AEA root header, AEA prologue, or XAR header produces, exactly, and which one wins when a header
// has several faults: pinned before the records they come from changed (LESSONS.md, "The record macros' expansions
// (2026-11-28)").
import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

@Suite(.diskLifetimes) struct HeaderErrorTests {
    /// A 48-byte root header; LZFSE and SHA-256 unless given, plausible sizes.
    static func rootHeader(rawSize: UInt64 = 1 << 30, containerSize: UInt64 = 1 << 20, segmentSize: UInt32 = 1 << 20,
                           segmentsPerCluster: UInt32 = 256, compression: UInt8 = 0x65, checksum: UInt8 = 2) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.append(rawSize, as: Byte8.self, .littleEndian)
        bytes.append(containerSize, as: Byte8.self, .littleEndian)
        bytes.append(segmentSize, as: Byte4.self, .littleEndian)
        bytes.append(segmentsPerCluster, as: Byte4.self, .littleEndian)
        return bytes + [compression, checksum] + [UInt8](repeating: 0, count: 22)
    }

    @Test func rootHeaderErrors() throws {
        func parse(_ bytes: [UInt8]) throws(AEAError) { _ = try AEARootHeader(parsing: bytes.span.bytes) }
        try parse(Self.rootHeader())
        #expect(throws: AEAError.invalidHeader("root header")) { try parse(Array(Self.rootHeader().prefix(47))) }
        #expect(throws: AEAError.unsupportedCompression(0)) { try parse(Self.rootHeader(compression: 0)) }
        #expect(throws: AEAError.invalidHeader("checksum mode 9")) { try parse(Self.rootHeader(checksum: 9)) }
        for header in [
            Self.rootHeader(rawSize: 1 << 62), Self.rootHeader(containerSize: 1 << 62), Self.rootHeader(segmentSize: 0),
            Self.rootHeader(segmentSize: 1 << 31), Self.rootHeader(segmentsPerCluster: 0), Self.rootHeader(segmentsPerCluster: 1 << 20),
        ] {
            #expect(throws: AEAError.invalidHeader("root header sizes")) { try parse(header) }
        }
        #expect(throws: AEAError.invalidHeader("segment size \((256 << 20) + 1), over 256 MiB")) {
            try parse(Self.rootHeader(segmentSize: (256 << 20) + 1))
        }
        // Several faults: compression, then the checksum, then the sizes, then the segment cap.
        #expect(throws: AEAError.unsupportedCompression(0)) {
            try parse(Self.rootHeader(rawSize: 1 << 62, segmentSize: 0, compression: 0, checksum: 9))
        }
        #expect(throws: AEAError.invalidHeader("checksum mode 9")) { try parse(Self.rootHeader(segmentSize: 0, checksum: 9)) }
        #expect(throws: AEAError.invalidHeader("root header sizes")) {
            try parse(Self.rootHeader(rawSize: 1 << 62, segmentSize: (256 << 20) + 1))
        }
    }

    /// An Apple Archive entry's prefix: either magic, a size of at least 6. Fewer than 6 bytes are "truncated" whatever
    /// they hold (the prefix is read as one 6-byte record; before 2026-11-28 a wrong magic in 4 or 5 bytes said "no
    /// entry magic"; the walker always passes 6).
    @Test func entryPrefixErrors() throws {
        func count(_ bytes: [UInt8]) throws(AEAError) -> Int { try AppleArchive.headerByteCount(bytes.span.bytes) }
        #expect(try count(Array("AA01".utf8) + [6, 0]) == 6)
        #expect(try count(Array("YAA1".utf8) + [0x34, 0x12]) == 0x1234)
        #expect(throws: AEAError.invalidArchive("no entry magic")) { try count(Array("AB01".utf8) + [6, 0]) }
        #expect(throws: AEAError.invalidArchive("header size 5")) { try count(Array("AA01".utf8) + [5, 0]) }
        for short in [[UInt8](), Array("AA0".utf8), Array("AA01".utf8) + [6], Array("AB01".utf8) + [6]] {
            #expect(throws: AEAError.invalidArchive("truncated header")) { try count(short) }
        }
    }

    /// A prologue's first 12 bytes (magic, profile word, auth data size), then `tail` bytes of zeros.
    static func prologue(magic: String = "AEA1", profile: UInt32, scrypt: UInt32 = 0, authDataCount: UInt32 = 0, tail: Int) -> [UInt8] {
        var bytes = Array(magic.utf8)
        bytes.append(profile | scrypt << 24, as: Byte4.self, .littleEndian)
        bytes.append(authDataCount, as: Byte4.self, .littleEndian)
        return bytes + [UInt8](repeating: 0, count: tail)
    }

    @Test func prologueErrors() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        func path(_ bytes: [UInt8]) throws -> FilePath {
            let url = directory.path("archive-\(UUID().uuidString).aea")
            try Data(bytes).write(to: url)
            return FilePath(url.path)
        }
        // From the first 12 bytes alone.
        #expect(throws: AEAError.notAnAEAFile) { _ = try AEAArchive.profile(at: path(Array("AEA".utf8))) }
        #expect(throws: AEAError.notAnAEAFile) { _ = try AEAArchive.profile(at: path(Self.prologue(magic: "AEA2", profile: 0, tail: 0))) }
        #expect(throws: AEAError.unsupportedProfile(6)) { _ = try AEAArchive.profile(at: path(Self.prologue(profile: 6, tail: 0))) }
        #expect(throws: AEAError.unsupportedProfile(0x10_0000)) {
            _ = try AEAArchive.profile(at: path(Self.prologue(profile: 0x10_0000, tail: 0)))
        }
        #expect(try AEAArchive.profile(at: path(Self.prologue(profile: 5, scrypt: 3, tail: 0))) == .scrypt)
        // Opening reads the whole prologue: its size from the auth data's and the profile's fields.
        #expect(throws: AEAError.notAnAEAFile) { _ = try AEAArchive(path: path(Self.prologue(magic: "aea1", profile: 0, tail: 4_000))) }
        #expect(throws: AEAError.unsupportedProfile(7)) { _ = try AEAArchive(path: path(Self.prologue(profile: 7, tail: 4_000))) }
        #expect(throws: AEAError.truncated) { _ = try AEAArchive(path: path(Self.prologue(profile: 0, authDataCount: 1 << 20, tail: 100))) }
        #expect(throws: AEAError.invalidHeader("scrypt strength 4")) {
            _ = try AEAArchive(path: path(Self.prologue(profile: 5, scrypt: 4, tail: 4_000)))
        }
    }

    /// A XAR header: magic, header size, version, the TOC's sizes, the checksum algorithm; then `tail` zeros.
    static func xarHeader(magic: String = "xar!", headerSize: UInt16 = 28, version: UInt16 = 1, tocCompressedSize: UInt64 = 10,
                          tocSize: UInt64 = 10, tail: Int = 100) -> [UInt8] {
        var bytes = Array(magic.utf8)
        bytes.append(headerSize, as: Byte2.self, .bigEndian)
        bytes.append(version, as: Byte2.self, .bigEndian)
        bytes.append(tocCompressedSize, as: Byte8.self, .bigEndian)
        bytes.append(tocSize, as: Byte8.self, .bigEndian)
        bytes.append(UInt32(1), as: Byte4.self, .bigEndian)
        return bytes + [UInt8](repeating: 0, count: tail)
    }

    @Test func xarHeaderErrors() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        func open(_ bytes: [UInt8]) throws {
            let url = directory.path("archive-\(UUID().uuidString).xip")
            try Data(bytes).write(to: url)
            let archive = try XIPArchive(path: FilePath(url.path), signature: .none)
            archive.close()
        }
        #expect(throws: AEAError.invalidArchive("not a XAR archive (too short)")) { try open(Array(Self.xarHeader().prefix(27))) }
        #expect(throws: AEAError.invalidArchive("not a XAR archive (\(BytesError.mismatch))")) { try open(Self.xarHeader(magic: "xar?")) }
        #expect(throws: AEAError.invalidArchive("XAR version 2, header size 28")) { try open(Self.xarHeader(version: 2)) }
        #expect(throws: AEAError.invalidArchive("XAR version 1, header size 27")) { try open(Self.xarHeader(headerSize: 27)) }
        #expect(throws: AEAError.invalidArchive("XAR TOC sizes 0/10")) { try open(Self.xarHeader(tocCompressedSize: 0)) }
        #expect(throws: AEAError.invalidArchive("XAR TOC sizes 10/\((64 << 20) + 1)")) { try open(Self.xarHeader(tocSize: (64 << 20) + 1)) }
        #expect(throws: AEAError.invalidArchive("XAR TOC sizes 1000/10")) { try open(Self.xarHeader(tocCompressedSize: 1_000)) }
        // Several faults: the magic, then the version and header size, then the TOC's sizes.
        #expect(throws: AEAError.invalidArchive("not a XAR archive (\(BytesError.mismatch))")) {
            try open(Self.xarHeader(magic: "XAR!", version: 2, tocCompressedSize: 0))
        }
        #expect(throws: AEAError.invalidArchive("XAR version 2, header size 28")) { try open(Self.xarHeader(version: 2, tocCompressedSize: 0)) }
    }

    /// A decoder's limit (a dictionary or window larger than it allows) reads as memory, not damage: the data may be
    /// valid. Other decoding failures still say what failed.
    @Test func decoderLimitsReadAsMemory() {
        #expect(AEAError.decompressionFailed(segment: 3, .limitExceeded).description == "segment 3 needs more memory to decompress than allowed")
        #expect(AEAError.blockDecompressionFailed(block: 2, .limitExceeded).description == "block 2 needs more memory to decompress than allowed")
        #expect(AEAError.streamDecompressionFailed(block: 1, .limitExceeded).description == "the compressed stream needs more memory to decompress than allowed")
        #expect(AEAError.decompressionFailed(segment: 3, .invalidValue).description == "segment 3 failed to decompress: \(BytesError.invalidValue)")
        #expect(AEAError.streamDecompressionFailed(block: 1, .checksumMismatch).description
            == "the compressed stream failed to decompress: \(BytesError.checksumMismatch)")
    }
}
