import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Files stored compressed only where that saves a block (`StoragePolicy.savingBlocks`), checked against the disk's own count.
@Suite(.diskLifetimes) struct SavingBlocksTests {
    /// 512-byte units the volume says an item takes, its data, attributes, and resource fork together.
    static func blocks(_ url: URL) throws -> Int {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return Int(info.st_blocks)
    }

    /// Sizes around every limit, and some between: an attribute that takes no block, a block, the attribute's largest size, a chunk.
    static let sizes = [0, 1, 50, 110, 111, 112, 200, 1_000, 3_567, 3_568, 3_784, 3_785, 4_095, 4_096, 4_097, 5_000, 8_191, 8_192, 8_193, 12_000, 16_384, 65_535, 65_537]

    /// Every codec, for bytes that compress well, somewhat, by about a block in twelve, and not at all: nothing takes more than it does plain, or stored by `aa`'s
    /// rules; what's compressed takes less than plain; and it reads back.
    @Test(.needs(.fileCompression), arguments: [DiskCodec.lz4, .lzbitmap, .lzfse, .zlib])
    func neverTakesMore(_ codec: DiskCodec) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var writer = FileWriter(destination)
        let apple: StoragePolicy? = codec == .lzbitmap ? .appleArchive : codec == .lzfse ? .appleArchiveLZFSE : nil
        for size in Self.sizes {
            let noise = testBytes(size, seed: UInt64(size) + 1, compressible: false)
            let kinds: [(String, [UInt8])] = [
                ("same", [UInt8](repeating: 0x41, count: size)),
                ("text", testBytes(size, seed: UInt64(size) + 2, compressible: true)),
                ("half", noise.enumerated().map { $0.offset % 1_024 < 512 ? $0.element : 0x20 }),
                ("barely", noise.enumerated().map { $0.offset % 1_024 < 940 ? $0.element : 0x20 }),
                ("noise", noise),
            ]
            for (kind, bytes) in kinds {
                let name = "\(kind)-\(size)"
                let form = try withPath(name) { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.compressing(codec))) }
                try withPath("\(name)-plain") { _ = try writer.writeFile($0, contents: bytes.span.bytes, storage: .plain) }
                let stored = try Self.blocks(directory.path("out/\(name)")), plain = try Self.blocks(directory.path("out/\(name)-plain"))
                #expect(stored <= plain, "\(name): \(stored) blocks, \(plain) plain")
                if form != .plain { #expect(stored < plain, "\(name): compressed for nothing (\(form), \(stored) blocks)") }
                if let apple {
                    try withPath("\(name)-aa") { _ = try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(apple)) }
                    #expect(try stored <= Self.blocks(directory.path("out/\(name)-aa")), "\(name): more than by aa's rules")
                }
                #expect(try readItem(at: directory.path("out/\(name)")).contents == bytes, "\(name)")
            }
        }
    }

    /// Attributes at and around the longest the kernel reads (`MAX_DECMPFS_XATTR_SIZE`, 3,802 bytes) all read back: one byte too many would
    /// lose the file. None is longer, and files past it are stored some other way.
    @Test(.needs(.fileCompression)) func longestAttribute() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var writer = FileWriter(destination)
        let noise = testBytes(4_200, seed: 9, compressible: false)
        var longest = 0, others = 0
        // Noise, then zeros that compress to little: a byte more of noise is about a byte more stored.
        for count in 3_600...3_800 {
            let bytes = Array(noise[..<count]) + [UInt8](repeating: 0, count: 9_000 - count)
            let name = "f\(count)"
            let form = try withPath(name) { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.compressing(.zlib))) }
            #expect(try readItem(at: directory.path("out/\(name)")).contents == bytes)
            if form == .inline { longest = max(longest, decmpfsStoredBytes(directory.path("out/\(name)")).count) } else { others += 1 }
        }
        #expect(longest > 0 && longest <= 3_802 && others > 0, "\(longest), \(others) not in one")
    }
}
