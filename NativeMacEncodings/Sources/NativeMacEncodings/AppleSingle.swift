import Bytes
import Disk

/// AppleSingle (magic 0x00051600) and AppleDouble (0x00051607), versions 1 (A/UX, 1987) and 2 (1990): a header, then
/// entries anywhere in the file, each an ID, an offset, and a length.
///
///     magic | version (0x00010000, 0x00020000) | 16 bytes (version 1: the home file system's name) | entry count
///     | per entry: ID | offset | length (32 bits each, big-endian)
///
/// The entries read: 1 data fork, 2 resource fork, 3 real name (Mac Roman), 7 file info (version 1: created, modified,
/// backed up, since 1904), 8 file dates (version 2: created, modified, backed up, accessed, signed seconds since
/// 2000-01-01 UTC), 9 Finder info (32 bytes; AppleDouble's from `copyfile` go on with the extended attributes).
/// Comments, icons, ProDOS and MS-DOS info, and 10 (Macintosh file info: locked and protected bits) are ignored, as
/// Apple's `applesingle` ignores them.
enum AppleSingle {
    static let singleMagic: UInt32 = 0x0005_1600
    static let doubleMagic: UInt32 = 0x0005_1607

    struct Header: Sendable {
        var isDouble: Bool
        var version: Int
        var name: [UInt8]?
        /// The Finder info entry's place: AppleDouble's may hold extended attributes after the 32 bytes.
        var finderInfo: Range<Int>?
        var created: Timestamp?
        var modified: Timestamp?
        var data: Range<Int>?
        var resource: Range<Int>?
    }

    /// Whether `head` starts with AppleSingle's or AppleDouble's magic and a version, and which: `nil` if it doesn't.
    static func kind(of head: RawSpan) -> (isDouble: Bool, version: Int)? {
        guard head.byteCount >= 26 else { return nil }
        let magic = UInt32(bigEndian: head.load(fromByteOffset: 0, as: UInt32.self))
        let version = UInt32(bigEndian: head.load(fromByteOffset: 4, as: UInt32.self))
        guard magic == singleMagic || magic == doubleMagic, version == 0x0001_0000 || version == 0x0002_0000 else { return nil }
        return (magic == doubleMagic, version == 0x0001_0000 ? 1 : 2)
    }

    /// The header and its entries, each checked to lie within the file.
    ///
    /// - Throws: ``MacEncodingError/truncated(_:)`` for an entry table or entry past the file's end.
    static func header(_ input: RawSpan) throws(MacEncodingError) -> Header {
        guard let (isDouble, version) = kind(of: input) else { throw .notRecognized }
        func word(_ offset: Int) -> UInt32 { UInt32(bigEndian: input.load(fromByteOffset: offset, as: UInt32.self)) }
        let count = Int(UInt16(input.load(fromByteOffset: 24, as: UInt8.self)) << 8 | UInt16(input.load(fromByteOffset: 25, as: UInt8.self)))
        guard 26 + 12 * count <= input.byteCount else { throw .truncated("AppleSingle entry table") }
        var header = Header(isDouble: isDouble, version: version)
        for index in 0..<count {
            let record = 26 + 12 * index
            let id = word(record), offset = Int(word(record + 4)), length = Int(word(record + 8))
            guard offset + length <= input.byteCount else { throw .truncated("AppleSingle entry \(id)") }
            let range = offset..<(offset + length)
            let entry = input.extracting(range)
            switch id {
            case 1: header.data = range
            case 2: header.resource = range
            case 3: header.name = [UInt8](copying: entry)
            case 7 where version == 1 && length >= 8:
                header.created = MacDates.local(UInt32(bigEndian: entry.load(fromByteOffset: 0, as: UInt32.self)))
                header.modified = MacDates.local(UInt32(bigEndian: entry.load(fromByteOffset: 4, as: UInt32.self)))
            case 8 where length >= 8:
                header.created = MacDates.appleSingle(UInt32(bigEndian: entry.load(fromByteOffset: 0, as: UInt32.self)))
                header.modified = MacDates.appleSingle(UInt32(bigEndian: entry.load(fromByteOffset: 4, as: UInt32.self)))
            case 9: header.finderInfo = range
            default: continue
            }
        }
        return header
    }
}

extension AppleSingle.Header {
    init(isDouble: Bool, version: Int) {
        self.isDouble = isDouble
        self.version = version
    }
}
