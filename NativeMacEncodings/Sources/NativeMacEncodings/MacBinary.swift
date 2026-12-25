import Bytes
import BytesMacros
import Disk

/// MacBinary I (1985), II (1987), and III (1996): a 128-byte header, then (II and III) an optional secondary header,
/// the data fork, the resource fork, each padded to a multiple of 128 bytes, then (II and III) a Get Info comment.
///
///     0 zero | 1 name length (1–63) | 2–64 name (Mac Roman) | 65 type | 69 creator | 73 Finder flags, high byte
///     | 74 zero | 75 vertical, 77 horizontal position | 79 window or folder ID | 81 protected | 82 zero
///     | 83 data fork length | 87 resource fork length | 91 created | 95 modified (seconds since 1904, local time)
///     | 99 comment length | 101 Finder flags, low byte (II) | 102 `mBIN` (III) | 106 script (III)
///     | 107 extended Finder flags (III) | 116 total length | 120 secondary header length | 122 version (129: II,
///     130: III) | 123 minimum version to read | 124 CRC-16 of bytes 0–123 | 126 reserved
enum MacBinary {
    struct Header: Sendable {
        var version: Int
        var name: [UInt8]
        var finderInfo: FinderInfo
        var created: Timestamp?
        var modified: Timestamp?
        var data: Range<Int>
        var resource: Range<Int>
    }

    /// The header's first 124 bytes, the ones its CRC-16 covers (II and III), with every version's checks:
    /// bytes 0, 74, and 82 zero; a name of 1–63 bytes; fork lengths under 2^31.
    @BinaryRecord(.bigEndian)
    struct Fields {
        @Field(Byte.self, expecting: 0) var zero: UInt8
        @Field(Byte.self) var nameLength: Int
        @Field(Byte.self, count: 63) var name: InlineArray<63, UInt8>
        @Field(Byte4.self) var type: FourCharacterCode
        @Field(Byte4.self) var creator: FourCharacterCode
        @Field(Byte.self) var flagsHigh: UInt8
        @Field(Byte.self, expecting: 0) var zero74: UInt8
        @Field(Byte2.self) var vertical: UInt16
        @Field(Byte2.self) var horizontal: UInt16
        @Field(Byte2.self) var folder: UInt16
        @Field(Byte.self) var protected: UInt8
        @Field(Byte.self, expecting: 0) var zero82: UInt8
        @Field(Byte4.self) var dataLength: Int
        @Field(Byte4.self) var resourceLength: Int
        @Field(Byte4.self) var created: UInt32
        @Field(Byte4.self) var modified: UInt32
        @Field(Byte2.self) var commentLength: Int
        @Field(Byte.self) var flagsLow: UInt8
        /// "mBIN" in MacBinary III.
        @Field(Byte4.self) var signature: UInt32
        @Field(Byte.self) var script: UInt8
        @Field(Byte.self) var extendedFlags: UInt8
        /// Unused (zero in version I).
        var unused: Padding<8>
        @Field(Byte4.self) var totalLength: UInt32
        @Field(Byte2.self) var secondaryHeaderLength: Int
        @Field(Byte.self) var version: UInt8
        @Field(Byte.self) var minimumVersion: UInt8

        func validate() throws(BytesError) {
            guard (1...63).contains(nameLength), dataLength < 0x8000_0000, resourceLength < 0x8000_0000 else { throw .invalidValue }
        }
    }

    /// The MacBinary version of a file whose first bytes are `head` (at least 128 for a header) and whose size is
    /// `fileSize`, or `nil` if it isn't one.
    ///
    /// The checks are Apple's `macbinary probe` (which Archive Utility runs) and unar's, measured header byte by header
    /// byte (NativeMacEncodings/RESULTS.md), with one more for version I:
    ///
    /// - Every version: bytes 0, 74, and 82 zero; a name of 1–63 bytes; fork lengths under 2^31 (``Fields``).
    /// - II and III: the header's CRC-16 matches (III: `mBIN` at 102); a minimum version to read of at most 130.
    /// - I (no CRC, so the weakest): bytes 99–125 zero (unar's; Apple's tool checks from 101), not both forks empty
    ///   (Apple's), and the forks fit in the file (the last fork's padding may be missing).
    ///
    /// No `.bin` file of 17,092 on this Mac passed (none passed Apple's tool either).
    static func version(of head: RawSpan, fileSize: Int) -> Int? {
        guard head.byteCount >= 128 else { return nil }
        var reader = AlignedBytesReader(head)
        let start = reader.position
        guard let fields = try? reader.read(Fields.self) else { return nil }
        // The CRC follows the bytes it covers: checked where it starts.
        if (try? reader.expectChecksum(CRC16.self, since: start, equals: reader.peek(Byte2.self, .bigEndian))) != nil {
            guard fields.minimumVersion <= 130 else { return nil }
            return fields.signature == 0x6D42_494E ? 3 : 2 // "mBIN"
        }
        for offset in 99...125 where head.byte(at: offset) != 0 {
            return nil
        }
        guard fields.dataLength > 0 || fields.resourceLength > 0 else { return nil }
        let needed = fields.resourceLength > 0 ? 128 + padded(fields.dataLength) + fields.resourceLength : 128 + fields.dataLength
        return needed <= fileSize ? 1 : nil
    }

    /// The data fork's size in a file whose header is MacBinary I's but for what some transfer programs of its time left out: bytes from 99
    /// on that aren't zero (memory they didn't clear), or a data fork not padded before the resource fork. As ``version(of:fileSize:)``'s
    /// checks are the only ones version I has, everything else must hold, and more: a name without control characters, a
    /// printable type and creator, and forks that end where the file does (or past it, for a file cut short). Not enough alone:
    /// the caller looks at what's in the fork.
    static func looseContents(of head: RawSpan, fileSize: Int) -> Int? {
        guard head.byteCount >= 136, let fields = try? head.read(Fields.self, at: 0), fields.dataLength > 0 else { return nil }
        for offset in 2..<(2 + fields.nameLength) where head.byte(at: offset) < 0x20 || head.byte(at: offset) == 0x7F {
            return nil
        }
        for offset in 65..<73 where head.byte(at: offset) < 0x20 || head.byte(at: offset) == 0x7F {
            return nil
        }
        let end = 128 + padded(fields.dataLength) + fields.resourceLength
        let isWhole = (end...(end + 127)).contains(fileSize) || isUnpadded(fields, fileSize: fileSize)
        return isWhole || fileSize < 128 + fields.dataLength + fields.resourceLength ? fields.dataLength : nil
    }

    /// Whether version I's resource fork comes right after its data fork: the file ends where it then does.
    static func isUnpadded(_ fields: Fields, fileSize: Int) -> Bool {
        fields.dataLength % 128 != 0 && fields.resourceLength > 0 && fileSize == 128 + fields.dataLength + fields.resourceLength
    }

    /// `count` rounded up to a multiple of 128.
    static func padded(_ count: Int) -> Int {
        (count + 127) & ~127
    }

    /// The header of a file that ``version(of:fileSize:)`` recognized, with the forks' places, checked against the
    /// file's size.
    ///
    /// - Throws: ``MacEncodingError/truncated(_:)`` if a fork reaches past the file's end; ``MacEncodingError/notRecognized``
    ///   for a header ``version(of:fileSize:)`` didn't recognize.
    static func header(_ input: RawSpan, version: Int) throws(MacEncodingError) -> Header {
        var reader = AlignedBytesReader(input)
        guard var fields = try? reader.read(Fields.self) else { throw .notRecognized }
        // Version I's header ends before the later versions' fields, where some programs left anything.
        if version == 1 {
            fields.flagsLow = 0
            fields.extendedFlags = 0
            fields.script = 0
        }
        let finderInfo = finderInfo(fields)
        let secondary = version >= 2 ? fields.secondaryHeaderLength : 0
        let dataStart = 128 + padded(secondary)
        let dataLength = fields.dataLength, resourceLength = fields.resourceLength
        let isUnpadded = version == 1 && isUnpadded(fields, fileSize: input.byteCount)
        let resourceStart = dataStart + (isUnpadded ? dataLength : padded(dataLength))
        guard dataStart + dataLength <= input.byteCount else { throw .truncated("MacBinary data fork") }
        guard resourceLength == 0 || resourceStart + resourceLength <= input.byteCount else { throw .truncated("MacBinary resource fork") }
        let name = fields.name
        var dates = LocalTimeConverter()
        return Header(
            version: version, name: [UInt8](copying: name.span.bytes.extracting(first: fields.nameLength)), finderInfo: finderInfo,
            created: dates.timestamp(macLocal: fields.created), modified: dates.timestamp(macLocal: fields.modified),
            data: dataStart..<(dataStart + dataLength), resource: resourceStart..<(resourceStart + resourceLength)
        )
    }
}

extension MacBinary {
    /// As Apple's `macbinary` writes them: type, creator, the flags it keeps, position, folder; in the extended info, the
    /// extended flags it keeps (at offset 8) and the script (9).
    static func finderInfo(_ fields: Fields) -> FinderInfo {
        var finderInfo = FinderInfo()
        finderInfo.type = fields.type
        finderInfo.creator = fields.creator
        finderInfo.flags = (UInt16(fields.flagsHigh) << 8 | UInt16(fields.flagsLow)) & FinderInfo.macBinaryKeptFlags
        finderInfo.vertical = fields.vertical
        finderInfo.horizontal = fields.horizontal
        finderInfo.folder = fields.folder
        finderInfo.extendedInfo[8] = fields.extendedFlags & FinderInfo.keptExtendedFlags
        finderInfo.extendedInfo[9] = fields.script
        return finderInfo
    }
}
