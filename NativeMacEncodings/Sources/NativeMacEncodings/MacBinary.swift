import Bytes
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

    /// The MacBinary version of a file whose first bytes are `head` (at least 128 for a header) and whose size is
    /// `fileSize`, or `nil` if it isn't one.
    ///
    /// The checks are Apple's `macbinary probe` (which Archive Utility runs) and unar's, measured header byte by header
    /// byte (NativeMacEncodings/RESULTS.md), with one more for version I:
    ///
    /// - Every version: bytes 0, 74, and 82 zero; a name of 1–63 bytes; fork lengths under 2^31.
    /// - II and III: the header's CRC-16 matches (III: `mBIN` at 102); a minimum version to read of at most 130.
    /// - I (no CRC, so the weakest): bytes 99–125 zero (unar's; Apple's tool checks from 101), not both forks empty
    ///   (Apple's), and the forks fit in the file (the last fork's padding may be missing).
    ///
    /// No `.bin` file of 17,092 on this Mac passed (none passed Apple's tool either).
    static func version(of head: RawSpan, fileSize: Int) -> Int? {
        guard head.byteCount >= 128 else { return nil }
        let header = head.extracting(first: 128)
        func byte(_ offset: Int) -> UInt8 { header.load(fromByteOffset: offset, as: UInt8.self) }
        func word(_ offset: Int) -> UInt32 { UInt32(bigEndian: header.load(fromByteOffset: offset, as: UInt32.self)) }
        guard byte(0) == 0, byte(74) == 0, byte(82) == 0, byte(1) >= 1, byte(1) <= 63 else { return nil }
        let dataLength = word(83), resourceLength = word(87)
        guard dataLength < 0x8000_0000, resourceLength < 0x8000_0000 else { return nil }
        let stored = UInt16(byte(124)) << 8 | UInt16(byte(125))
        if CRC16.checksum(header.extracting(first: 124)) == stored {
            guard byte(123) <= 130 else { return nil }
            return word(102) == 0x6D42_494E ? 3 : 2 // "mBIN"
        }
        for offset in 99...125 where byte(offset) != 0 {
            return nil
        }
        guard dataLength > 0 || resourceLength > 0 else { return nil }
        let needed = resourceLength > 0 ? 128 + padded(Int(dataLength)) + Int(resourceLength) : 128 + Int(dataLength)
        return needed <= fileSize ? 1 : nil
    }

    /// `count` rounded up to a multiple of 128.
    static func padded(_ count: Int) -> Int {
        (count + 127) & ~127
    }

    /// The header of a file that ``version(of:fileSize:)`` recognized, with the forks' places, checked against the
    /// file's size.
    ///
    /// - Throws: ``MacEncodingError/truncated(_:)`` if a fork reaches past the file's end.
    static func header(_ input: RawSpan, version: Int) throws(MacEncodingError) -> Header {
        let header = input.extracting(first: 128)
        func byte(_ offset: Int) -> UInt8 { header.load(fromByteOffset: offset, as: UInt8.self) }
        func half(_ offset: Int) -> UInt16 { UInt16(byte(offset)) << 8 | UInt16(byte(offset + 1)) }
        func word(_ offset: Int) -> UInt32 { UInt32(bigEndian: header.load(fromByteOffset: offset, as: UInt32.self)) }
        let nameLength = Int(byte(1))
        // As Apple's `macbinary` writes them: type, creator, the flags it keeps, position, folder; in the extended
        // info, the extended flags it keeps (at offset 8) and the script (9).
        var finderInfo = FinderInfo(header.extracting(65..<73))
        finderInfo.flags = (UInt16(byte(73)) << 8 | UInt16(byte(101))) & FinderInfo.macBinaryKeptFlags
        for offset in 0..<6 {
            finderInfo.bytes[10 + offset] = byte(75 + offset)
        }
        finderInfo.bytes[24] = byte(107) & FinderInfo.keptExtendedFlags
        finderInfo.bytes[25] = byte(106)
        let secondary = version >= 2 ? Int(half(120)) : 0
        let dataStart = 128 + padded(secondary)
        let dataLength = Int(word(83)), resourceLength = Int(word(87))
        let resourceStart = dataStart + padded(dataLength)
        guard dataStart + dataLength <= input.byteCount else { throw .truncated("MacBinary data fork") }
        guard resourceLength == 0 || resourceStart + resourceLength <= input.byteCount else { throw .truncated("MacBinary resource fork") }
        return Header(
            version: version, name: [UInt8](copying: header.extracting(2..<(2 + nameLength))), finderInfo: finderInfo,
            created: MacDates.local(word(91)), modified: MacDates.local(word(95)),
            data: dataStart..<(dataStart + dataLength), resource: resourceStart..<(resourceStart + resourceLength)
        )
    }
}
