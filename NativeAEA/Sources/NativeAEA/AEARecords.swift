import BytesMacros

// The formats' fixed records, declared once and read (or written) in one call each with one bounds check, by the
// code `@BinaryRecord` generates (the same instructions as reading the fields by hand: Bytes' RESULTS.md). The
// variable parts (auth data, the Apple Archive's tagged fields, blobs) stay hand-parsed.

/// The prologue's fixed part: magic, profile word (profile | scrypt strength << 24), auth data size.
@BinaryRecord(.littleEndian)
struct PrologueHead {
    @Magic(ascii: "AEA1") var magic: Magic
    @Field(Byte4.self) var profileWord: UInt32
    @Field(Byte4.self) var authDataCount: Int
}

/// The 48-byte root header (decrypted on encrypted profiles). The reserved bytes are skipped, not checked.
@BinaryRecord(.littleEndian)
struct RootHeaderRecord {
    @Field(Byte8.self) var rawSize: UInt64
    @Field(Byte8.self) var containerSize: UInt64
    @Field(Byte4.self) var segmentSize: UInt32
    @Field(Byte4.self) var segmentsPerCluster: UInt32
    @Field(Byte.self) var compression: UInt8
    @Field(Byte.self) var checksum: UInt8
    var reserved: Padding<Byte16>
    var reserved2: Padding<Byte4>
    var reserved3: Padding<Byte2>
}

/// A segment's sizes in its cluster header (its checksum follows, of the root header's checksum size).
@BinaryRecord(.littleEndian)
struct SegmentSizes {
    @Field(Byte4.self) var raw: Int
    @Field(Byte4.self) var stored: Int
}

/// An Apple Archive entry's first 6 bytes: its magic (`AA01`, or the older `YAA1`), then the header's size, which
/// counts these bytes.
@BinaryRecord(.littleEndian)
struct EntryPrefix {
    @Magic(oneOf: "AA01", "YAA1") var magic: Magic
    @Field(Byte2.self) var size: Int
}

/// A cpio (odc, POSIX.1 portable) header's 76 bytes: the magic, then numbers in octal digits. The name (`nameSize`
/// bytes, its NUL counted) and the data (`fileSize`) follow; the walker reads those in stages.
@BinaryRecord(.littleEndian) // No binary numbers: the order is unused.
struct OdcHeader {
    @Magic(ascii: "070707") var magic: Magic
    @Field(octal: 6) var dev: Int
    @Field(octal: 6) var ino: Int
    @Field(octal: 6) var mode: Int
    @Field(octal: 6) var uid: Int
    @Field(octal: 6) var gid: Int
    @Field(octal: 6) var nlink: Int
    @Field(octal: 6) var rdev: Int
    @Field(octal: 11) var mtime: Int
    @Field(octal: 6) var nameSize: Int
    @Field(octal: 11) var fileSize: Int
}

/// An `.lzma` (LZMA_Alone) file's 13-byte header: the properties byte (lc, lp, pb), the dictionary's size, and the
/// decoded size (all ones: unknown, the stream ending with its marker).
@BinaryRecord(.littleEndian)
struct LZMAAloneHeader {
    @Field(Byte.self) var properties: UInt8
    @Field(Byte4.self) var dictionarySize: UInt32
    @Field(Byte8.self) var decodedSize: UInt64
}

// (`pbz` framing, the streams' and blocks' headers, is BytesCompression's `PBZ`.)
