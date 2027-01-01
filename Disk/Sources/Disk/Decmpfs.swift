// `DecmpfsHeader` (package) stores Bytes' `Magic`.
package import Bytes
import BytesCompression
import BytesMacros
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// APFS transparent compression (`decmpfs`), as `ditto --hfsCompression`, `aa extract`, and `xip --expand` write it. A
// compressed file has an empty data fork, the `UF_COMPRESSED` flag, and a `com.apple.decmpfs` attribute:
//
//     "fpmc" (the magic 'cmpf', little-endian) | type u32 | uncompressed size u64 | [inline data]
//
// Types come in pairs: the data inline in the attribute (odd), or in the resource fork (even). The fork holds the
// chunks, each 64 KiB of the file compressed on its own, behind a table (`ForkLayout`). A chunk (or inline data) that
// doesn't compress is stored as a marker byte and the raw bytes.
//
//     3, 4 zlib    7, 8 LZVN    11, 12 LZFSE    13, 14 LZBITMAP    15, 16 LZ4
//
// The Apple codecs' fork starts with a table of `chunks + 1` 32-bit offsets (from the fork's start), then the chunks.
// zlib's (type 4) is the old Resource Manager layout, afsctool's: a 256-byte resource header, the resource's length,
// a chunk count and (offset, size) pairs, the chunks, then a 50-byte resource map (`ForkLayout.resourceManager`). An
// earlier probe's type-4 fork failed `open` (`EINVAL`, RESULTS.md) with another layout; afsctool's reads back (the
// tests read every path's forks back through the kernel).

/// The codecs APFS compression uses.
public enum DiskCodec: Sendable, Hashable, CaseIterable {
    /// Types 7 and 8: what `xip --expand` writes (always the fork, 8).
    case lzvn
    /// Types 11 and 12.
    case lzfse
    /// Types 13 and 14: what `aa extract` writes for Xcode's archives (`AFT` 14).
    case lzbitmap
    /// Types 15 and 16, new in macOS 27: no system before it reads such a file. Each chunk is Compression's framed LZ4 (`bv41`).
    case lz4
    /// Types 3 and 4 (the fork in the Resource Manager's layout).
    case zlib

    /// The byte before a chunk stored raw: `0x06` for LZVN (its end-of-stream opcode, which no compressed chunk starts
    /// with), `0xFF` for the others (zlib: a low nibble of 0xF, which no zlib header has).
    var rawMarker: UInt8 { self == .lzvn ? 0x06 : 0xFF }

    /// The inline and resource-fork types (0 where there's none).
    var types: (inline: UInt32, fork: UInt32) {
        switch self {
        case .lzvn: (7, 8)
        case .lzfse: (11, 12)
        case .lzbitmap: (13, 14)
        case .lz4: (15, 16)
        case .zlib: (3, 4)
        }
    }

    /// Where the parts of a resource fork of this codec go.
    var forkLayout: ForkLayout { self == .zlib ? .resourceManager : .offsets }

    /// The codec's bit in ``ExtractionProgress``' mask of codecs used.
    var progressBit: Int {
        switch self {
        case .lzvn: 1
        case .lzfse: 2
        case .lzbitmap: 4
        case .zlib: 8
        case .lz4: 16
        }
    }

    /// The codecs whose ``progressBit``s are set in `bits`.
    static func codecs(bits: Int) -> Set<DiskCodec> {
        guard bits != 0 else { return [] }
        return Set(allCases.filter { bits & $0.progressBit != 0 })
    }

    /// The codec of a `decmpfs` type (an archive's `AFT` field), or `nil`.
    public init?(decmpfsType type: UInt32) {
        switch type {
        case 3, 4: self = .zlib
        case 7, 8: self = .lzvn
        case 11, 12: self = .lzfse
        case 13, 14: self = .lzbitmap
        case 15, 16: self = .lz4
        default: return nil
        }
    }

    /// BytesCompression's encoding of a chunk: Compression's bytes for LZVN, LZFSE, and LZBITMAP, its own (smaller) for LZ4, zlib at `level` (1–9).
    func compressionFormat(level: Int) -> CompressionFormat {
        switch self {
        case .lzvn: .lzvn
        case .lzfse: .lzfse
        case .lzbitmap: .lzbitmap
        case .lz4: .lz4(framed: true)
        case .zlib: .deflate(.zlib, level: level)
        }
    }

    /// BytesCompression's decoding of a chunk.
    var decompressionFormat: DecompressionFormat {
        switch self {
        case .lzvn: .lzvn
        case .lzfse: .lzfse
        case .lzbitmap: .lzbitmap
        case .lz4: .lz4(framed: true)
        case .zlib: .deflate(.zlib)
        }
    }
}

/// How a file is stored when it's to be APFS-compressed: the codec and an extractor's rules for when compressing pays.
///
/// The presets match Apple's tools file for file and byte for byte (measured on Xcode: Disk/RESULTS.md,
/// NativeAEA/RESULTS.md): ``appleArchive`` is `aa extract`'s, ``xipExpand`` is `xip --expand`'s.
public struct StoragePolicy: Sendable, Hashable {
    /// When a compressed file is worth its fork.
    package enum Rule: Sendable, Hashable {
        /// The fork under `percent` of the file's bytes (`aa extract`: 93).
        case bytes(percent: Int)
        /// The fork's 4 KiB blocks at most `numerator / denominator` of the file's (`xip --expand`: 4/5).
        case blocks(numerator: Int, denominator: Int)
        /// The fork under `percent` of the file's bytes, and at least one of the volume's blocks less than the file takes plain
        /// (``StoragePolicy/savingBlocks``).
        case savesBlocks(percent: Int)
    }

    /// How much output room each chunk's encoder gets: the encoders' output depends on it.
    public enum Room: Sendable, Hashable {
        /// A whole chunk (64 KiB) whatever the chunk's size: `aa extract`.
        case wholeChunk
        /// The chunk's own size: `xip --expand` (LZVN needs 1–10 bytes beyond its stream, so a short last chunk that
        /// saves less is stored raw).
        case chunkSize
    }

    public var codec: DiskCodec
    /// Whether a one-chunk file may go inline, in the attribute (at most 3,584 bytes with its header).
    var allowsInline: Bool
    /// Whether a file may go in a resource fork (``zlibInline``: no).
    var allowsFork: Bool
    /// Files smaller than this stay plain.
    var minimumSize: Int
    /// PNG files stay plain, however well they compress (`xip --expand`).
    var skipsPNG: Bool
    package var rule: Rule
    public var room: Room
    /// zlib's level, 1–9 (6 unless chosen: ``compressing(_:level:)``); 6, and unused, for the Apple codecs, which
    /// have none.
    public private(set) var level: Int

    init(
        codec: DiskCodec, allowsInline: Bool, allowsFork: Bool = true, minimumSize: Int = 0, skipsPNG: Bool = false, rule: Rule, room: Room,
        level: Int = 6
    ) {
        self.codec = codec
        self.allowsInline = allowsInline && codec != .lzvn
        self.allowsFork = allowsFork
        self.minimumSize = minimumSize
        self.skipsPNG = skipsPNG
        self.rule = rule
        self.room = room
        self.level = codec == .zlib ? level : 6
    }

    /// Files stored with `codec` where that saves blocks (``savingBlocks``): inline in the attribute when one chunk compresses to fit
    /// it (except LZVN, which has no inline form here), else in a resource fork, every chunk given 64 KiB of room. For callers that
    /// choose the codec themselves, whatever an archive asks for.
    ///
    /// `.compressing(.lzbitmap)` is ``appleArchive``'s ``savingBlocks``, `.compressing(.lzfse)` ``appleArchiveLZFSE``'s. zlib's fork is
    /// type 4, so zlib compresses files of any size (``zlibInline``, for an archive's type 3, keeps them inline only: `aa`'s type 4
    /// isn't checked).
    ///
    /// - Parameters:
    ///   - codec: The codec of every compressed file.
    ///   - level: zlib's level, 1 (fastest) to 9 (smallest); `nil` for 6. A level outside 1–9 is a programming error
    ///     (it traps, rather than storing files at a level the caller didn't ask for), whatever the codec. Unused by
    ///     the Apple codecs, which have none.
    public static func compressing(_ codec: DiskCodec, level: Int? = nil) -> StoragePolicy {
        if let level { precondition((1...9).contains(level), "zlib's levels are 1 to 9") }
        return StoragePolicy(codec: codec, allowsInline: true, rule: .savesBlocks(percent: 93), room: .wholeChunk, level: level ?? 6)
    }

    /// This policy's codec, with a file stored compressed only where that takes fewer blocks than the file: what an archive asks for
    /// and what a caller chooses get this (``forArchivedType(_:)``, ``compressing(_:level:)``).
    ///
    /// `aa extract` stores every file compressed whose bytes get fewer. On APFS an extended attribute of up to 128 bytes is part of
    /// the file's record; a longer one takes blocks of its own. So a file of up to 4 KiB with a longer attribute takes as much as it
    /// would plain, for two system calls more, and is slower to read: 64,000 of Xcode's 126,000 files, and a sixth of the time it took
    /// to extract them (`Disk/RESULTS.md`, 2027-01-01). The space is the same, or less: of the forks `aa` makes, those that save bytes
    /// but no block aren't, and an attribute may be as long as the kernel takes. Where attributes take no blocks (HFS+ keeps them in a
    /// tree), a short file goes in one whatever it saves.
    public var savingBlocks: StoragePolicy {
        var policy = self
        policy.rule = .savesBlocks(percent: 93)
        return policy
    }

    /// The longest `decmpfs` attribute, its header included, that a file of `size` bytes is stored in, or 0 for none.
    @inline(__always)
    func largestInlineAttribute(for size: Int, on volume: VolumeBlocks) -> Int {
        guard allowsInline else { return 0 }
        guard case .savesBlocks = rule else { return Decmpfs.appleArchiveInlineAttribute }
        return volume.attributesTakeBlocks && size <= volume.blockSize ? Decmpfs.embeddedAttribute : Decmpfs.maximumInlineAttribute
    }

    /// BytesCompression's encoding of this policy's chunks.
    var compressionFormat: CompressionFormat { codec.compressionFormat(level: level) }

    /// `aa extract`: LZBITMAP (Xcode's `AFT` 14), inline when the attribute fits (3,584 bytes), a fork under 93% of the bytes, every
    /// chunk given 64 KiB of room. All 167,542 items of Xcode 27.3 beta 2 match byte for byte.
    public static let appleArchive = StoragePolicy(codec: .lzbitmap, allowsInline: true, rule: .bytes(percent: 93), room: .wholeChunk)

    /// `aa extract`'s rules with LZFSE (`AFT` 12). Contents and forms match `aa`; the bytes are the open lzfse
    /// reference's, which differ from Compression's in a few block boundaries.
    public static let appleArchiveLZFSE = StoragePolicy(codec: .lzfse, allowsInline: true, rule: .bytes(percent: 93), room: .wholeChunk)

    /// The same rules with LZ4 (`AFT` 16).
    static let appleArchiveLZ4 = StoragePolicy(codec: .lz4, allowsInline: true, rule: .bytes(percent: 93), room: .wholeChunk)

    /// `xip --expand`: LZVN forks (never inline) for files over 16 KiB that aren't PNGs, when the fork saves a fifth of
    /// the 4 KiB blocks; each chunk given its own size as room. Every file of Xcode 27.2 matches byte for byte.
    public static let xipExpand = StoragePolicy(
        codec: .lzvn, allowsInline: false, minimumSize: 16_385, skipsPNG: true, rule: .blocks(numerator: 4, denominator: 5), room: .chunkSize
    )

    /// `xip --expand`'s rules for any size (an archive that asked for LZVN itself).
    public static let lzvnForks = StoragePolicy(
        codec: .lzvn, allowsInline: false, skipsPNG: true, rule: .blocks(numerator: 4, denominator: 5), room: .chunkSize
    )

    /// zlib (type 3), inline only: small files that compress below 93%.
    public static let zlibInline = StoragePolicy(codec: .zlib, allowsInline: true, allowsFork: false, rule: .bytes(percent: 93), room: .wholeChunk)

    /// The policy for an archive's `decmpfs` type (`AFT`): its codec, where that saves blocks (``savingBlocks``). Type 4 (zlib's fork)
    /// has none: what `aa extract` does with it isn't checked.
    ///
    /// - Parameter asAppleArchive: By `aa extract`'s own rules instead, the same bytes on the disk as its: for comparing with it.
    public static func forArchivedType(_ type: UInt32, asAppleArchive: Bool = false) -> StoragePolicy? {
        guard type != 4 else { return nil }
        return switch DiskCodec(decmpfsType: type) {
        case .lzbitmap: asAppleArchive ? appleArchive : appleArchive.savingBlocks
        case .lzfse: asAppleArchive ? appleArchiveLZFSE : appleArchiveLZFSE.savingBlocks
        // `aa`'s rules for the other codecs: what it does with these isn't checked.
        case .lz4: asAppleArchive ? appleArchiveLZ4 : appleArchiveLZ4.savingBlocks
        case .lzvn: lzvnForks
        case .zlib: asAppleArchive ? zlibInline : zlibInline.savingBlocks
        case nil: nil
        }
    }

    /// Whether a fork of `forkCount` bytes (all of it: table, chunks, and zlib's resource map) is worth it for
    /// `rawCount` bytes.
    @inline(__always)
    package func pays(_ forkCount: Int, _ rawCount: Int, on volume: VolumeBlocks = VolumeBlocks()) -> Bool {
        switch rule {
        case let .bytes(percent): forkCount * 100 < rawCount * percent
        case let .blocks(numerator, denominator): (forkCount + 4095) / 4096 * denominator <= (rawCount + 4095) / 4096 * numerator
        case let .savesBlocks(percent): forkCount * 100 < rawCount * percent && volume.blocks(forkCount) < volume.blocks(rawCount)
        }
    }

    /// Whether the file whose first bytes are `first` (`size` in all) is stored plain whatever it would save.
    func skips(size: Int, first: RawSpan) -> Bool {
        if size < minimumSize { return true }
        return skipsPNG && first.hasPrefix(Byte8(Decmpfs.pngMagic, .littleEndian))
    }
}

/// How a file is to be stored.
public enum Storage: Sendable, Hashable {
    /// An ordinary file.
    case plain
    /// APFS-compressed by `policy`'s rules (plain when they say it doesn't pay).
    case compressed(StoragePolicy)
}

/// How a volume gives space to files, for ``StoragePolicy/savingBlocks``.
package struct VolumeBlocks: Sendable, Equatable {
    /// The unit a file's contents take.
    package var blockSize = 4_096
    /// Whether an extended attribute too long for the file's record takes blocks of its own (APFS), not room in a tree (HFS+).
    package var attributesTakeBlocks = true

    package init(blockSize: Int = 4_096, attributesTakeBlocks: Bool = true) {
        self.blockSize = max(512, blockSize)
        self.attributesTakeBlocks = attributesTakeBlocks
    }

    /// The blocks `count` bytes take.
    @inline(__always)
    func blocks(_ count: Int) -> Int { (count + blockSize - 1) / blockSize }
}

package enum Decmpfs {
    static let chunkSize = 65_536

    /// Whether a file of `size` bytes can go in a resource fork of `layout` whatever its chunks compress to: the fork's
    /// offsets (its table's entries, and `fsetxattr`'s position) are 32-bit, and at worst the fork is its table, every
    /// chunk raw (a marker and the chunk), and what follows (zlib's map). With the Apple codecs' table of `chunks + 1`
    /// entries it ends at `(chunks + 1) * 4 + size + chunks`: the largest such file is 65,531 chunks and 15 bytes,
    /// about 4 GiB less 320 KiB. A larger one is written plain, on every path (whole, streamed, in pieces).
    package static func forkFits(size: Int, layout: ForkLayout = .offsets) -> Bool {
        guard size >= 0, size <= Int(UInt32.max) else { return false }
        let chunks = (size + chunkSize - 1) / chunkSize
        return layout.forkCount(end: layout.dataStart(chunks: chunks) + size + chunks) <= Int(UInt32.max)
    }

    static let headerSize = 16
    /// The longest attribute the kernel takes (`MAX_DECMPFS_XATTR_SIZE` in xnu's `decmpfs.h`).
    static let maximumInlineAttribute = 3_802
    /// The longest `aa extract` writes.
    static let appleArchiveInlineAttribute = 3_584
    /// The longest `decmpfs` attribute APFS keeps in the file's own record, without a block: measured with long and short names, with
    /// other attributes beside it, and on volumes with blocks of 4 and 16 KiB.
    static let embeddedAttribute = 128
    static let attribute = "com.apple.decmpfs"
    static let resourceFork = "com.apple.ResourceFork"
    /// Chunks compressed per fork write.
    static let batchChunks = 16
    /// The 8 bytes a PNG file starts with: 89 50 4E 47 0D 0A 1A 0A, little-endian.
    static let pngMagic: UInt64 = 0x0A1A_0A0D_474E_5089

    static func header(type: UInt32, size: Int) -> InlineArray<16, UInt8> {
        var header = InlineArray<16, UInt8>(repeating: 0)
        var output = header.mutableSpan
        var writer = AlignedBytesWriter(&output)
        // Can't throw: the record's 16 bytes, into 16.
        try? writer.write(DecmpfsHeader(type: type, size: UInt64(size)))
        return header
    }
}

/// The header of a `com.apple.decmpfs` attribute: the magic, the compression type (``DiskCodec/types``), and the
/// file's size; inline data follows it for the odd types.
@BinaryRecord(.littleEndian)
package struct DecmpfsHeader {
    /// 'cmpf', little-endian.
    @Magic(ascii: "fpmc") package var magic: Magic
    @Field(Byte4.self) package var type: UInt32
    @Field(Byte8.self) package var size: UInt64
}

/// Where a resource fork's parts go. Writers record each chunk's start in a table (``storeEntry(_:index:offset:)``)
/// in the layout's own form, as they compress; the chunks follow the table (``dataStart(chunks:)``), back to back in
/// order; once
/// the last chunk's end is known the table is completed (``completeTable(_:chunks:end:)``) and written at the fork's
/// start, and any trailer (``storeTrailer(_:)``) after the chunks.
package enum ForkLayout: Sendable, Hashable {
    /// The Apple codecs' (types 8, 12, 14): `chunks + 1` little-endian 32-bit offsets from the fork's start, the last
    /// where the chunks end; then the chunks.
    case offsets
    /// zlib's (type 4), the Resource Manager's, as afsctool writes it. With `end` where the chunks end:
    ///
    ///     0x000  big-endian u32s: 0x100 (the data's offset), end (the map's), end − 0x100 (the data's length), 50
    ///     0x010  zeros to 0x100
    ///     0x100  big-endian u32: end − 0x104 (the resource's length)
    ///     0x104  little-endian u32: the chunk count; then per chunk, little-endian u32s: its offset from 0x104, its size
    ///            the chunks, back to back
    ///     end    the 50-byte resource map (`storeTrailer`)
    case resourceManager

    /// The Resource Manager's offsets: the resource (its length), and the chunk table (the count, then the pairs).
    static let resourceStart = 0x100, blockTable = 0x104
    /// The resource map's size.
    static let mapCount = 50

    /// Where the chunks start in a fork of `chunks` chunks: the table's size.
    @inline(__always)
    func dataStart(chunks: Int) -> Int {
        switch self {
        case .offsets: (chunks + 1) * 4
        case .resourceManager: Self.blockTable + 4 + chunks * 8
        }
    }

    /// The bytes after the chunks.
    @inline(__always)
    var trailerCount: Int { self == .resourceManager ? Self.mapCount : 0 }

    /// The fork's size when its chunks end at `end`.
    @inline(__always)
    func forkCount(end: Int) -> Int { end + trailerCount }

    /// Room a table of `chunks` chunks needs (``dataStart(chunks:)``); also the room for a piece's part of it, at most
    /// `chunks` entries.
    @inline(__always)
    func tableCapacity(chunks: Int) -> Int { dataStart(chunks: chunks) }

    /// Records that chunk `index` starts at `offset` (from the fork's start) in the table at `table`.
    @inline(__always)
    func storeEntry(_ table: UnsafeMutableRawPointer, index: Int, offset: Int) {
        // The caller's contract: `table` has ``tableCapacity(chunks:)`` bytes for the file's chunks, `index` among them.
        switch self {
        case .offsets:
            // Unsafe: an aligned store of entry `index`. Safe: `(index + 1) * 4` bytes are within the table (above).
            unsafe table.storeBytes(of: UInt32(offset).littleEndian, toByteOffset: index * 4, as: UInt32.self)
        case .resourceManager:
            // Unsafe: stores the pair's offset (its size is `completeTable`'s). Safe: pair `index` ends at
            // `blockTable + 4 + (index + 1) * 8`, within `dataStart(chunks:)` for a file with chunk `index`.
            unsafe table.storeBytes(of: UInt32(offset - Self.blockTable).littleEndian, toByteOffset: Self.blockTable + 4 + index * 8, as: UInt32.self)
        }
    }

    /// Completes a table whose `chunks` entries are stored, the chunks ending at `end`: the Apple codecs' end entry;
    /// the Resource Manager's sizes (each chunk's to the next one's start, the last's to `end`), header, resource
    /// length, and count.
    ///
    /// - Returns: The table's size: the bytes to write at the fork's start.
    func completeTable(_ table: UnsafeMutableRawPointer, chunks: Int, end: Int) -> Int {
        // The caller's contract: `table` has ``tableCapacity(chunks:)`` bytes, every chunk's entry stored there.
        switch self {
        case .offsets:
            // Unsafe: stores the end entry. Safe: entry `chunks`, the last of the `chunks + 1` the table has room for.
            unsafe storeEntry(table, index: chunks, offset: end)
        case .resourceManager:
            let pairs = Self.blockTable + 4
            for index in 0..<chunks {
                // Unsafe: loads pair `index`'s offset and the next pair's. Safe: both within the `chunks` pairs stored
                // (the next only while there is one), 4-byte aligned in the table (`RawStorage`'s 16-byte alignment,
                // or the output's).
                let start = Int(UInt32(littleEndian: unsafe table.load(fromByteOffset: pairs + index * 8, as: UInt32.self))) + Self.blockTable
                let next = index + 1 < chunks
                    ? Int(UInt32(littleEndian: unsafe table.load(fromByteOffset: pairs + (index + 1) * 8, as: UInt32.self))) + Self.blockTable
                    : end
                // Unsafe: stores pair `index`'s size. Safe: its second word, within the table as above.
                unsafe table.storeBytes(of: UInt32(next - start).littleEndian, toByteOffset: pairs + index * 8 + 4, as: UInt32.self)
            }
            // Unsafe: stores the header part. Safe: its 264 bytes, the table's first, before the pairs.
            unsafe storeHeader(table, chunks: chunks, end: end)
        }
        return dataStart(chunks: chunks)
    }

    /// Stores the Resource Manager's header, resource length, and chunk count (`blockTable + 4` bytes) at `table`, for
    /// `chunks` chunks ending at `end`.
    func storeHeader(_ table: UnsafeMutableRawPointer, chunks: Int, end: Int) {
        let header = ResourceForkHeader(
            dataOffset: Self.resourceStart, mapOffset: end, dataLength: end - Self.resourceStart, mapLength: Self.mapCount,
            resourceLength: end - Self.blockTable, chunkCount: chunks
        )
        // Unsafe: views the bytes at `table`. Safe: the caller's contract, `blockTable + 4` (264) writable bytes there.
        var writer = AlignedBytesWriter(unsafe MutableRawSpan(_unsafeStart: table, byteCount: ResourceForkHeader.byteCount))
        try? writer.write(header) // Can't throw: the record's 264 bytes, into 264.
    }

    /// Stores the bytes after the chunks (``trailerCount``: the Resource Manager's map) at `destination`.
    func storeTrailer(_ destination: UnsafeMutableRawPointer) {
        guard self == .resourceManager else { return }
        // Unsafe: views the bytes at `destination`. Safe: the caller's contract, `trailerCount` (50) writable bytes
        // there.
        var writer = AlignedBytesWriter(unsafe MutableRawSpan(_unsafeStart: destination, byteCount: ResourceMap.byteCount))
        try? writer.write(ResourceMap.compressedData) // Can't throw: the record's 50 bytes, into 50.
    }
}

/// The Resource Manager fork's header (``ForkLayout/resourceManager``): where its data and map are, then the one
/// resource's length and the chunk table's count; `blockTable + 4` bytes.
@BinaryRecord(.bigEndian)
struct ResourceForkHeader {
    /// Where the resource data starts: `resourceStart`.
    @Field(Byte4.self) var dataOffset: Int
    /// Where the map starts: the chunks' end.
    @Field(Byte4.self) var mapOffset: Int
    @Field(Byte4.self) var dataLength: Int
    @Field(Byte4.self) var mapLength: Int
    /// Zeros to `resourceStart`.
    var unused: Padding<240>
    /// The resource's length: the chunk table and the chunks.
    @Field(Byte4.self) var resourceLength: Int
    /// The chunk table's count, little-endian as decmpfs reads the table.
    @Field(Byte4.self, .littleEndian) var chunkCount: Int
}

/// The Resource Manager's map after the chunks: one type, `cmpf`, with one resource, ID 1, unnamed, its data at 0;
/// `mapCount` bytes.
@BinaryRecord(.bigEndian)
struct ResourceMap {
    /// A copy of the header, a handle, a file reference, and attributes: zeros.
    var unused: Padding<24>
    /// From the map's start.
    @Field(Byte2.self) var typeListOffset: Int
    /// From the map's start: its end (there are no names).
    @Field(Byte2.self) var nameListOffset: Int
    @Field(Byte2.self) var typeCountLess1: Int
    @Magic(ascii: "cmpf") var type: Magic
    @Field(Byte2.self) var resourceCountLess1: Int
    /// From the type list's start.
    @Field(Byte2.self) var referenceListOffset: Int
    @Field(Byte2.self) var id: Int
    /// 0xFFFF: no name.
    @Field(Byte2.self) var nameOffset: UInt16
    /// The resource's attributes, its data's offset (0), and a handle: zeros.
    var reference: Padding<8>

    /// The map every compressed fork carries: computed, so it folds to constants (a `static let` checks `swift_once`).
    static var compressedData: ResourceMap {
        ResourceMap(
            typeListOffset: 0x1C, nameListOffset: 0x32, typeCountLess1: 0, resourceCountLess1: 0, referenceListOffset: 0x0A,
            id: 1, nameOffset: 0xFFFF
        )
    }
}

/// A writer's chunk encoders: BytesCompression's `Compressor`, each codec's encoder made on first use and kept (they
/// allocate their tables at creation, and encoding allocates nothing). Used by one writer at a time.
///
/// LZBITMAP, LZFSE, and LZVN (with Compression's parse) write Compression's streams byte for byte,
/// and fail where it fails, so files are stored as `aa extract` and `xip --expand` store them.
final class ChunkEncoders {
    private var compressor = Compressor()

    init() {}

    /// Compresses one chunk (at most 64 KiB) into `output` (room for a whole chunk and one byte more, whatever
    /// `count`): compressed, if that works and is smaller; or the codec's raw marker and the raw bytes.
    ///
    /// - Returns: The bytes written: at most `count + 1`.
    func compress(_ input: UnsafeRawPointer, count: Int, into output: UnsafeMutableRawPointer, policy: StoragePolicy) -> Int {
        // The caller's contract: `count` readable bytes at `input` (at most a chunk), and room for a chunk and one byte
        // at `output`, both valid for the call.
        let room = policy.room == .chunkSize ? count : Decmpfs.chunkSize
        // Unsafe: both pointers to `encode`. Safe: `count` bytes of input and `room` of output, `room` at most a chunk
        // (`count` or 64 KiB), which `output` has; `encode` keeps neither pointer.
        let written = unsafe encode(input, count: count, into: output, room: room, format: policy.compressionFormat)
        if written > 0, written < count { return written }
        // Unsafe (the next two): stores the raw marker at `output` and copies the chunk after it. Safe: 1 + `count`
        // bytes, within `output`'s chunk and one byte; `input` has `count` bytes. Every caller's output is a writer's
        // scratch (`WriterCore.output`), apart from its input, so the marker's store doesn't change the input.
        unsafe output.storeBytes(of: policy.codec.rawMarker, as: UInt8.self)
        unsafe (output + 1).copyMemory(from: input, byteCount: count)
        return count + 1
    }

    /// Encodes `count` bytes into `output` with `capacity` bytes of room, in `format` (a policy's).
    ///
    /// - Returns: The encoded size, or 0 if it doesn't fit.
    func encode(_ input: UnsafeRawPointer, count: Int, into output: UnsafeMutableRawPointer, room capacity: Int, format: CompressionFormat) -> Int {
        // The caller's contract: `count` readable bytes at `input` and `capacity` writable bytes at `output`, valid
        // during the call.
        // Unsafe: a span over the input, with no lifetime the compiler can check. Safe: the caller's `count` bytes;
        // used only by the encoders below, within this call.
        let source = unsafe RawSpan(_unsafeStart: input, byteCount: count)
        // Unsafe: a buffer over the output. Safe: the caller's `capacity` writable bytes; local to this call.
        let buffer = unsafe UnsafeMutableRawBufferPointer(start: output, count: capacity)
        // Every `compressAll` starts a new stream (zlib's encoder resets itself once used); the encoder is chosen again
        // only when the format (the codec, or zlib's level) changes.
        // Disk's formats have valid parameters (zlib's level is 1–9: `StoragePolicy`): `reset(for:)` can't throw.
        if compressor.format != format { try? compressor.reset(for: format) }
        // Unsafe: an output span over that buffer. Safe: the caller's for the call; the encoders write only through the
        // span, so within `capacity`.
        let written = try? unsafe buffer.withOutputRawSpan { target throws(BytesError) in try compressor.compressAll(source, into: &target) }
        return written?.count ?? 0
    }
}

/// Rewrites a file whose resource fork didn't pay as a plain file, a batch of chunks at a time: their table entries and
/// stored bytes read back from the fork (`read`: two calls, on a file system lane), decompressed (`decompress`: CPU
/// work, on the writer, outside the lanes), and written to the data fork (`write`: one call, on a lane); then the fork
/// removed. Its buffers and decoders are made once; a writer makes one on first need (rare: Xcode has one such file).
final class ForkUnpacker {
    /// Chunks per batch.
    static var batchChunks: Int { Decmpfs.batchChunks }
    /// A batch's table entries and the next (where its last chunk ends), offsets from the fork's start; read as the
    /// layout stores them (the Resource Manager's: a pair per chunk, 8 bytes), then made entries in place.
    private let entries = RawStorage(byteCount: Decmpfs.batchChunks * 8, alignment: RawStorage.small)
    /// A batch's stored chunks, each a chunk and one byte at most.
    private let stored = RawStorage(byteCount: Decmpfs.batchChunks * (Decmpfs.chunkSize + 1) + 64)
    /// A batch's decompressed chunks.
    private let raw = RawStorage(byteCount: Decmpfs.batchChunks * Decmpfs.chunkSize)
    /// BytesCompression's decoder, reset for the fork's codec.
    private var decompressor = Decompressor()

    /// Table entry `index` of the batch read (0...count).
    private func entry(_ index: Int) -> Int {
        // Unsafe: an aligned load from the entries. Safe: `read` filled `count + 1` of them (4 bytes each, from the
        // storage's 16-byte-aligned start), and callers pass `index <= count`.
        Int(UInt32(littleEndian: unsafe entries.base.load(fromByteOffset: index * 4, as: UInt32.self)))
    }

    /// Reads chunks `first..<first + count`'s table entries (in `layout`) and stored bytes (contiguous in the fork) back.
    func read(_ descriptor: Int32, first: Int, count: Int, layout: ForkLayout, path: PathRef) throws(DiskError) {
        precondition(count > 0 && count <= Self.batchChunks, "a batch of 1 to 16 chunks")
        switch layout {
        case .offsets:
            // Unsafe: the entries' base to `fgetxattr`, which writes `(count + 1) * 4` bytes there. Safe: the storage
            // holds a batch's 17 entries (and more); the name is a string literal's C string.
            let got = unsafe Sys.fgetxattr(descriptor, Decmpfs.resourceFork, entries.base, (count + 1) * 4, first * 4)
            guard got == (count + 1) * 4 else { throw .system("getxattr fork", path: path, code: errno) }
        case .resourceManager:
            // Unsafe: the entries' base to `fgetxattr`, which writes the batch's `count` pairs there. Safe: the storage
            // holds 16 pairs of 8 bytes; the name is a string literal's C string.
            let pairs = ForkLayout.blockTable + 4
            let got = unsafe Sys.fgetxattr(descriptor, Decmpfs.resourceFork, entries.base, count * 8, pairs + first * 8)
            guard got == count * 8 else { throw .system("getxattr fork", path: path, code: errno) }
            // Pairs (offset from 0x104, size) to offsets from the fork's start, in place: entry `index` (4 bytes at
            // `index * 4`) overwrites only pairs before `index`, already read; the end, after the last pair is read.
            var end = 0
            for index in 0..<count {
                // Unsafe (the next three): loads pair `index` and stores entry `index`. Safe: pair `index` is within
                // the `count * 8` bytes read; entry `index` at `index * 4`, within the storage, over pairs read
                // already (`index * 4 + 4 <= index * 8` from `index` 1; at 0, after pair 0's loads); all aligned.
                let offset = Int(UInt32(littleEndian: unsafe entries.base.load(fromByteOffset: index * 8, as: UInt32.self))) + ForkLayout.blockTable
                let size = Int(UInt32(littleEndian: unsafe entries.base.load(fromByteOffset: index * 8 + 4, as: UInt32.self)))
                // Contiguous, and within 32 bits (checked before the stores, so a corrupt table throws, not traps).
                guard index == 0 || offset == end, offset + size <= Int(UInt32.max) else {
                    throw .invalidMetadata("a resource fork's chunk table, \(path.string)")
                }
                unsafe entries.base.storeBytes(of: UInt32(offset).littleEndian, toByteOffset: index * 4, as: UInt32.self)
                end = offset + size
            }
            // Unsafe: stores the end entry. Safe: entry `count` at `count * 4`, within the storage, over pairs read.
            unsafe entries.base.storeBytes(of: UInt32(end).littleEndian, toByteOffset: count * 4, as: UInt32.self)
        }
        for index in 0..<count {
            let start = entry(index), end = entry(index + 1)
            guard end > start, end - start <= Decmpfs.chunkSize + 1 else { throw .invalidMetadata("a resource fork's chunk table, \(path.string)") }
        }
        let start = entry(0), total = entry(count) - start
        // Unsafe: `stored`'s base to `fgetxattr`, which writes `total` bytes there. Safe: `total` is at most `count`
        // chunks of a chunk and one byte (each checked above), within `stored`'s 16 such chunks and 64 bytes.
        let read = unsafe Sys.fgetxattr(descriptor, Decmpfs.resourceFork, stored.base, total, start)
        guard read == total else { throw .system("getxattr fork", path: path, code: errno) }
    }

    /// Decompresses the batch `read` read (chunks `first..<first + count` of a file of `size` bytes) into `raw`.
    func decompress(first: Int, count: Int, size: Int, codec: DiskCodec, path: PathRef) throws(DiskError) {
        let base = entry(0)
        for index in 0..<count {
            let start = entry(index), end = entry(index + 1)
            let rawStart = (first + index) * Decmpfs.chunkSize
            let rawCount = min(Decmpfs.chunkSize, size - rawStart)
            guard rawCount > 0, decompressChunk(at: start - base, count: end - start, into: index * Decmpfs.chunkSize, rawCount: rawCount, codec: codec) else {
                throw .invalidMetadata("a resource fork's chunk doesn't decompress, \(path.string)")
            }
        }
    }

    /// Writes the batch `decompress` made (chunks `first..<first + count` of a file of `size` bytes): one `pwrite`.
    func write(_ descriptor: Int32, first: Int, count: Int, size: Int, path: PathRef) throws(DiskError) {
        let rawStart = first * Decmpfs.chunkSize
        let rawCount = min(count * Decmpfs.chunkSize, size - rawStart)
        // Unsafe: `raw`'s base to `writeFully`. Safe: the `rawCount` bytes `decompress` filled (every chunk of the batch,
        // the last one short at the file's end), in storage `self` owns; read only during the call.
        try unsafe FileIO.writeFully(descriptor, raw.base, count: rawCount, at: rawStart, path: path)
    }

    /// Removes the fork, once every chunk is written plain.
    func removeFork(_ descriptor: Int32, path: PathRef) throws(DiskError) {
        // Unsafe: a C string to `fremovexattr`. Safe: a string literal's, valid for the call.
        if unsafe Sys.fremovexattr(descriptor, Decmpfs.resourceFork) != 0 { throw .system("removexattr", path: path, code: errno) }
    }

    /// Decompresses one chunk (compressed, or the raw marker and the raw bytes), `count` bytes at `offset` in `stored`,
    /// into exactly `rawCount` bytes at `rawOffset` in `raw`.
    private func decompressChunk(at offset: Int, count: Int, into rawOffset: Int, rawCount: Int, codec: DiskCodec) -> Bool {
        // This unpacker's buffers: `stored` holds a batch of chunks of a chunk and one byte, `raw` a batch of chunks.
        // `decompress`, the only caller, passes a chunk `read` filled and checked (`count <= chunkSize + 1`) and
        // `rawCount` at most a chunk, at its own place in `raw`.
        guard count > 0 else { return rawCount == 0 }
        // Unsafe: a load of the chunk's first byte. Safe: `count > 0` bytes at `offset` were filled by `read`.
        if unsafe stored.base.load(fromByteOffset: offset, as: UInt8.self) == codec.rawMarker, count - 1 == rawCount {
            // Unsafe: copies the raw bytes after the marker from `stored` into `raw`. Safe: `rawCount == count - 1`
            // bytes from `offset + 1`, within the `count` filled; `rawOffset + rawCount` is within `raw` (the chunk's
            // place), and the two are separate allocations.
            unsafe (raw.base + rawOffset).copyMemory(from: stored.base + offset + 1, byteCount: rawCount)
            return true
        }
        // A local reference: the span borrows it (one borrowed from the property would end with the property's access).
        let stored = stored
        let input = stored.bytes(offset..<offset + count)
        // Unsafe: writes `rawCount` bytes of `raw` at `rawOffset`. Safe: this unpacker's own buffer, a separate
        // allocation from `stored`, used by nothing else during the call; the range is the chunk's place in it.
        return unsafe raw.withOutputRawSpan(overwriting: rawOffset..<rawOffset + rawCount) { output in
            do throws(BytesError) {
                let format = codec.decompressionFormat
                if decompressor.format != format { try decompressor.reset(for: format) }
                _ = try decompressor.decompressAll(input, into: &output, decodedSize: rawCount)
            } catch {
                return false
            }
            return output.byteCount == rawCount
        }
    }
}

enum FileIO {
    /// Writes `count` bytes at `offset`, retrying short writes and interruptions.
    static func writeFully(_ descriptor: Int32, _ bytes: UnsafeRawPointer, count: Int, at offset: Int, path: PathRef) throws(DiskError) {
        var done = 0
        while done < count {
            // Unsafe: `bytes + done` to `pwrite`. Safe: the caller's `count` readable bytes, valid for this call;
            // `done < count`, so the `count - done` bytes from there are the rest of them.
            let written = unsafe Sys.pwrite(descriptor, bytes + done, count - done, offset + done)
            if written < 0 {
                if errno == EINTR { continue }
                throw .system("write", path: path, code: VolumeSpace.code(errno, descriptor: descriptor, needed: count - done))
            }
            done += written
        }
    }
}
