import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// Recognizing an archive's format: by its first bytes, then its extension. (Moved from NativeAEA's `ArchiveKindTests`
/// with the type.)
@Suite(.diskLifetimes) struct ArchiveFormatTests {
    private static func format(_ bytes: String, _ pathExtension: String? = nil) -> ArchiveFormat? {
        ArchiveFormat(magic: Array(bytes.utf8).span.bytes, pathExtension: pathExtension)
    }

    @Test func formatsByTheirFirstBytes() {
        #expect(Self.format("PK\u{3}\u{4}rest") == .zip)
        // An empty ZIP is only its end record; a spanned one starts with a data descriptor's signature.
        #expect(Self.format("PK\u{5}\u{6}") == .zip)
        #expect(Self.format("PK\u{7}\u{8}PK\u{3}\u{4}") == .zip)
        #expect(Self.format("AEA1....") == .appleEncryptedArchive)
        #expect(Self.format("AA01....") == .appleArchive)
        #expect(Self.format("YAA1....") == .appleArchive)
        #expect(Self.format("pbze....") == .appleArchive)
        // A 3-byte file can still be a `pbz` stream's start; nothing else is that short.
        #expect(Self.format("pbz") == .appleArchive)
        // RAR5, and the older RAR versions (recognized, refused when opened).
        #expect(Self.format("Rar!\u{1A}\u{7}\u{1}\u{0}") == .rar)
        #expect(Self.format("Rar!\u{1A}\u{7}\u{0}....") == .rar)
        #expect(Self.format("......", "RAR") == .rar)
        // StuffIt: the classic signatures with `rLau` at 10; StuffIt 5's and X's (recognized, refused when opened).
        #expect(Self.format("SIT!\0\0\0\0\0\0rLau....") == .stuffIt)
        #expect(Self.format("ST46\0\0\0\0\0\0rLau....") == .stuffIt)
        #expect(Self.format("SIT!\0\0\0\0\0\0rLaX....") == nil)
        #expect(Self.format("StuffIt (c)1997-2002 Aladdin Systems, Inc.") == .stuffIt)
        #expect(Self.format("StuffIt!........") == .stuffIt)
        #expect(Self.format("......", "sea") == .stuffIt)
        #expect(Self.format("......", "SIT") == .stuffIt)
        // LHA: a method's name at 2 and a level that exists; the name alone isn't enough.
        #expect(Self.format("..-lh5-aaaabbbbcccc \u{2}........") == .lha)
        #expect(Self.format("..-lh5-aaaabbbbcccc \u{4}........") == nil)
        #expect(Self.format("..-lh5-") == nil)
        #expect(Self.format("......", "LZH") == .lha)
        // TNEF: its signature, whatever the name.
        let tnef: [UInt8] = [0x78, 0x9F, 0x3E, 0x22, 1, 0]
        #expect(ArchiveFormat(magic: tnef.span.bytes, pathExtension: "bin") == .tnef)
        #expect(Self.format("x", "dat") == nil)
        #expect(Self.format("%PDF-1.7") == nil)
        // Too short to say, or nothing at all.
        #expect(Self.format("PK") == nil)
        #expect(Self.format("") == nil)
    }

    /// Single compressed files: gzip, bzip2, xz, and Zstandard by their magic, whatever their names; `.lzma` (no magic)
    /// and the rest by extension; Apple's whole-buffer formats not (yet).
    @Test func compressedFilesByMagicThenExtension() {
        // Bytes, not strings: a scalar past 0x7F is two bytes in UTF-8.
        func format(_ bytes: [UInt8], _ pathExtension: String? = nil) -> ArchiveFormat? {
            ArchiveFormat(magic: bytes.span.bytes, pathExtension: pathExtension)
        }
        #expect(format([0x1F, 0x8B, 8, 0, 0, 0]) == .compressedFile)
        #expect(Self.format("BZh9....") == .compressedFile)
        #expect(format([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0]) == .compressedFile)
        #expect(format([0x28, 0xB5, 0x2F, 0xFD, 0, 0]) == .compressedFile)
        #expect(Self.format("BZh0....") == nil)
        // Apple's LZFSE frames, and `.Z`, stream too (2026-11-27).
        #expect(Self.format("bvx2....") == .compressedFile)
        #expect(format([0x1F, 0x9D, 0x90, 0, 0, 0]) == .compressedFile)
        #expect(format([0x5D, 0, 0, 0x80, 0, 0xFF], "lzma") == .compressedFile)
        // Brotli has no magic: by its extension only.
        #expect(Self.format("......", "br") == .compressedFile)
        #expect(Self.format("......", "TGZ") == .compressedFile)
        // An archive's magic wins over a compressed file's extension.
        #expect(Self.format("PK\u{3}\u{4}..", "gz") == .zip)
    }

    @Test func compressedFilesDecodeToTheirNameLessTheExtension() {
        #expect(Archive.decompressedName(for: "/a/notes.txt.gz") == "notes.txt")
        #expect(Archive.decompressedName(for: "/a/Data.BZ2") == "Data")
        #expect(Archive.decompressedName(for: "/a/site.tgz") == "site.tar")
        #expect(Archive.decompressedName(for: "/a/site.tbz2") == "site.tar")
        #expect(Archive.decompressedName(for: "/a/site.TLZ") == "site.tar")
        #expect(Archive.decompressedName(for: "/a/site.tar.lz") == "site.tar")
        #expect(Archive.decompressedName(for: "/a/dump.zst") == "dump")
        #expect(Archive.decompressedName(for: "/a/data") == "data.out")
        #expect(Archive.decompressedName(for: "/a/data.bin") == "data.bin.out")
        #expect(Archive.decompressedName(for: "/a/.gz") == ".gz.out")
        // A stem that can't name an item: the whole name.
        #expect(Archive.decompressedName(for: "/a/..gz") == "..gz")
        #expect(Archive.decompressedName(for: "/a/...tgz") == "...tgz")
    }

    /// A XAR archive is a `.xip` only when it's named one, and an installer package only when it's named one.
    @Test func xarIsAXipOnlyByName() {
        #expect(Self.format("xar!....", "xip") == .xip)
        #expect(Self.format("xar!....", "XIP") == .xip)
        #expect(Self.format("xar!....", "pkg") == .installerPackage)
        #expect(Self.format("xar!....", "MPKG") == .installerPackage)
        #expect(Self.format("xar!....", "xar") == .xar)
        #expect(Self.format("xar!....") == .xar)
    }

    @Test func aFilesFormatIsItsFirstBytesElseItsExtension() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        func format(_ name: String, _ contents: String) throws -> ArchiveFormat? {
            let file = directory.path(name)
            try Data(contents.utf8).write(to: file)
            return try ArchiveFormat(detecting: FilePath(file.path))
        }
        let cases: [(name: String, contents: String, format: ArchiveFormat?)] = [
            // The contents win over a wrong extension, and need none.
            ("Renamed.xip", "PK\u{3}\u{4}....", .zip),
            ("NoExtension", "AEA1....", .appleEncryptedArchive),
            // Unrecognized contents (here, none; a file shorter than any magic): the extension, in any case.
            ("Empty.zip", "", .zip),
            ("Short.AEA", "AE", .appleEncryptedArchive),
            ("Old.yaa", "....", .appleArchive),
            ("Other.aar", "....", .appleArchive),
            ("Xcode.XIP", "....", .xip),
            // Neither says.
            ("Notes.pdf", "%PDF-1.7", nil),
        ]
        for (name, contents, expected) in cases {
            let detected = try format(name, contents)
            #expect(detected == expected, "\(name)")
        }
        // A file that can't be read: the call and the archive's name.
        let missing = #expect(throws: ArchiveError.self) { _ = try ArchiveFormat(detecting: FilePath(directory.path("Missing.zip").path)) }
        #expect(missing?.description == "open “Missing.zip”: No such file or directory")
    }
}
