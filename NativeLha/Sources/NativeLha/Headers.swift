import Bytes
import BytesCompression
import BytesMacros

// LHA's headers, one before each entry's packed data, until a 0 byte or the file's end:
//
// - Level 0 (LHarc, LArc, PMarc): its length and a sum, the method, sizes, an MS-DOS date, the whole path, the CRC, and
//   whatever the writer adds (Unix's: time, mode, IDs).
// - Level 1 (LHA 2): as level 0, then a system letter and a chain of extended headers, whose bytes count in the packed size.
// - Level 2: a 16-bit total length, a Unix time, no name of its own: everything is in extended headers.
// - Level 3 (OS/2's): as level 2 with 32-bit lengths.
//
// Written from LHa for UNIX's `header.doc.md`, lhasa's `lha_file_header.c` and `ext_header.c` (ISC, Copyright (c)
// 2011-2025 Simon Howard; the notice is in BytesCompression's `LHADecoder.swift`), and libarchive's
// `archive_read_support_format_lha.c` (BSD) for the extended headers lhasa leaves out.

/// The systems whose writers this treats differently.
enum LhaSystem {
    static let unix = UInt8(ascii: "U")
    static let amiga = UInt8(ascii: "A")
    static let mac = UInt8(ascii: "m")
    /// OS-9/68k, whose level 2 headers are two bytes longer than they say.
    static let os9For68k = UInt8(ascii: "K")
    /// LHARK's: its level 1 `-lh7-` is a method of its own.
    static let lhark = UInt8(ascii: " ")
}

/// An entry's header as stored: numbers, and where its variable parts are in the archive.
struct RawHeader {
    /// What every level starts with.
    @BinaryRecord(.littleEndian)
    struct Start {
        /// Levels 0 and 1: the header's length after these two bytes, and the sum of the bytes it counts. Level 2: the
        /// header's whole length. Level 3: 4.
        @Field(Byte2.self) var length: Int
        @Field(Byte.self, count: 5) var method: InlineArray<5, UInt8>
        @Field(Byte4.self) var packedSize: Int
        @Field(Byte4.self) var size: Int
        /// Levels 0 and 1: an MS-DOS time and date. Levels 2 and 3: a Unix time.
        @Field(Byte4.self) var time: UInt32
        var attribute: Padding<1>
        @Field(Byte.self) var level: UInt8
    }

    var level: UInt8 = 0
    var system: UInt8 = 0
    var method = LhaMethod(stored: 0)
    /// The packed data's place; past the archive's end if that comes first.
    var payload = 0..<0
    var size = 0
    var crc: UInt16?
    /// An MS-DOS time and date in local time, or times in UTC (seconds since 1970, or Windows' 100 ns since 1601), 0 for
    /// none.
    var dosTime: UInt32 = 0
    var unixTime: UInt32 = 0
    var windowsCreation: UInt64 = 0
    var windowsModification: UInt64 = 0
    var mode: UInt16?
    var codePage: Int?
    /// The name (levels 0 and 1: possibly a path), the folder, and the comment, as stored; empty for none.
    var name = 0..<0
    var folder = 0..<0
    var comment = 0..<0
    /// The name and folder in UTF-16, which win over the others.
    var wideName = 0..<0
    var wideFolder = 0..<0

    /// How the file is compressed, or `nil` for a method without a decoder, a folder, and stored files. LHARK's `-lh7-` isn't
    /// everyone else's: only the level and the system letter tell (as lhasa has it).
    var coding: LHACoding? {
        method.isLH7 && level == 1 && system == LhaSystem.lhark ? .lhark : method.coding
    }
}

/// Reads an archive's headers in order.
struct HeaderWalker: ~Escapable {
    /// The longest level 3 header read, as lhasa's.
    static var maximumHeaderSize: Int { 1 << 20 }
    /// The fewest bytes a header can be: level 0's without a name or a CRC.
    static var minimumHeaderSize: Int { 22 }

    private let bytes: RawSpan
    /// Where the next header starts.
    private(set) var position: Int
    private(set) var count = 0

    /// Walks `bytes`, the archive ending at their end, from `start`.
    @_lifetime(copy bytes)
    init(_ bytes: RawSpan, from start: Int) {
        self.bytes = bytes
        position = start
    }

    /// Whether `bytes` at `start` look like a header: a method's name in its place and a level that exists.
    static func looksLikeHeader(_ bytes: RawSpan, at start: Int) -> Bool {
        hasMethod(bytes, at: start) && bytes.byte(at: start + 20) <= 3
    }

    /// Whether `bytes` have a header's room at `start`, and a method's name in its place.
    static func hasMethod(_ bytes: RawSpan, at start: Int) -> Bool {
        guard bytes.byteCount - start >= minimumHeaderSize, bytes.byte(at: start + 2) == UInt8(ascii: "-"),
              bytes.byte(at: start + 6) == UInt8(ascii: "-") else { return false }
        let family = bytes.byte(at: start + 3), kind = bytes.byte(at: start + 4), number = bytes.byte(at: start + 5)
        switch (family, kind) {
        case (UInt8(ascii: "l"), UInt8(ascii: "h")): return true
        case (UInt8(ascii: "l"), UInt8(ascii: "z")): return true
        // PMarc's self-extractors have a `-pms-` in them that isn't a header's.
        case (UInt8(ascii: "p"), UInt8(ascii: "m")): return number != UInt8(ascii: "s")
        default: return false
        }
    }

    /// The next entry's header, or `nil` at the archive's end: a 0 byte, the file's end, or CP/M's padding.
    ///
    /// - Throws: ``LhaError/invalidHeader(_:)``, saying where, for anything else that isn't a whole header that checks.
    mutating func next() throws(LhaError) -> RawHeader? {
        guard position < bytes.byteCount, bytes.byte(at: position) != 0 || isLongHeader, !isPadding else { return nil }
        do throws(BytesError) {
            guard Self.looksLikeHeader(bytes, at: position) else { throw .invalidValue }
            let (header, end) = try parse()
            count += 1
            position = end
            return header
        } catch {
            throw .invalidHeader("header \(count + 1) at byte \(position)")
        }
    }

    /// Nothing but 0x1A, which CP/M ends files with, up to a 0 or the file's end. (A level 2 header of 26 bytes starts as such.)
    private var isPadding: Bool {
        guard !Self.hasMethod(bytes, at: position) else { return false }
        for offset in position..<bytes.byteCount {
            let byte = bytes.byte(at: offset)
            if byte != 0x1A { return byte == 0 && offset > position }
        }
        return true
    }

    /// A level 2 header of a multiple of 256 bytes starts with a 0.
    private var isLongHeader: Bool {
        Self.looksLikeHeader(bytes, at: position) && bytes.byte(at: position + 20) == 2 && bytes.byte(at: position + 1) != 0
    }

    private func parse() throws(BytesError) -> (RawHeader, end: Int) {
        var reader = try AlignedBytesReader(bytes, atByteOffset: position)
        let start = try reader.read(RawHeader.Start.self)
        var header = RawHeader()
        header.level = start.level
        header.method = LhaMethod(stored: (0..<5).reduce(0) { $0 | UInt64(start.method[$1]) << UInt64(8 * $1) })
        header.size = start.size
        var packedSize = start.packedSize
        /// Where the header ends, and where its chain of extended headers starts (its first length).
        var end: Int
        var chain: Int?
        let lengthSize = start.level == 3 ? 4 : 2
        switch start.level {
        case 0, 1:
            end = position + 2 + (start.length & 0xFF)
            guard end <= bytes.byteCount else { throw .insufficientData }
            // The sum of what the length counts.
            var sum: UInt8 = 0
            for offset in (position + 2)..<end { sum &+= bytes.byte(at: offset) }
            guard sum == UInt8(truncatingIfNeeded: start.length >> 8) else { throw .checksumMismatch }
            let nameLength = try Int(reader.read(Byte.self).rawValue)
            let nameStart = position + 22, after = nameStart + nameLength
            guard after <= end else { throw .invalidValue }
            header.name = nameStart..<after
            header.dosTime = start.time
            // LArc's oldest have no CRC.
            if after + 2 <= end { header.crc = try bytes.read(Byte2.self, .littleEndian, at: after) }
            if start.level == 1 {
                guard after + 5 <= end else { throw .invalidValue }
                header.system = bytes.byte(at: after + 2)
                chain = end - 2
            } else if after + 2 < end {
                try readLevel0Area(after + 2..<end, into: &header)
            }
        case 2:
            end = position + start.length
            header.crc = try reader.read(Byte2.self, .littleEndian)
            header.system = try reader.read(Byte.self).rawValue
            if header.system == LhaSystem.os9For68k { end += 2 }
            header.unixTime = start.time
            chain = position + 24
            guard end >= position + 26 else { throw .invalidValue }
        default:
            guard start.length == 4 else { throw .invalidValue }
            header.crc = try reader.read(Byte2.self, .littleEndian)
            header.system = try reader.read(Byte.self).rawValue
            let length = try Int(reader.read(Byte4.self, .littleEndian))
            guard length >= 32, length <= Self.maximumHeaderSize else { throw .invalidValue }
            end = position + length
            header.unixTime = start.time
            chain = position + 28
        }
        guard end <= bytes.byteCount else { throw .insufficientData }

        // The extended headers: each one's length (its own bytes, the next length among them), then its type and data.
        if var field = chain {
            var headerCRC: (stored: UInt16, at: Int)?
            // The packed size in 64 bits is the data's alone, at level 1 too.
            var longPackedSize: Int?
            while true {
                guard field + lengthSize <= bytes.byteCount else { throw .insufficientData }
                let length = lengthSize == 4
                    ? try Int(bytes.read(Byte4.self, .littleEndian, at: field)) : try Int(bytes.read(Byte2.self, .littleEndian, at: field))
                guard length != 0 else { break }
                let body = field + lengthSize
                guard length > lengthSize, length <= Self.maximumHeaderSize else { throw .invalidValue }
                if start.level == 1 {
                    // They follow the header, in what the packed size counts.
                    guard length <= packedSize else { throw .invalidValue }
                    packedSize -= length
                    end += length
                }
                guard body + length <= end, end <= bytes.byteCount else { throw .invalidValue }
                let data = body + 1..<max(body + 1, body + length - lengthSize)
                if bytes.byte(at: body) == 0, data.count >= 2 {
                    headerCRC = try (bytes.read(Byte2.self, .littleEndian, at: data.lowerBound), data.lowerBound)
                } else {
                    try readExtended(bytes.byte(at: body), data, into: &header, longPackedSize: &longPackedSize)
                }
                field += length
            }
            if let longPackedSize { packedSize = longPackedSize }
            if let headerCRC {
                // Over the whole header, extended ones included, with its own two bytes as 0.
                var crc = CRC16ARC()
                crc.update(bytes.extracting(position..<headerCRC.at))
                crc.update([0, 0].span)
                crc.update(bytes.extracting((headerCRC.at + 2)..<end))
                guard crc.value == headerCRC.stored else { throw .checksumMismatch }
            }
        }
        guard packedSize <= Int.max - end else { throw .invalidValue }
        header.payload = end..<(end + packedSize)
        return (header, end: header.payload.upperBound)
    }

    /// Level 0's bytes after the CRC, if Unix's or OS-9/68k's LHA wrote them: a system letter, 0, a Unix time, and at the end
    /// the mode and IDs (OS-9's are its own, and left out).
    private func readLevel0Area(_ area: Range<Int>, into header: inout RawHeader) throws(BytesError) {
        let system = bytes.byte(at: area.lowerBound)
        guard system == LhaSystem.unix || system == LhaSystem.os9For68k, area.count >= 12, bytes.byte(at: area.lowerBound + 1) == 0,
              !header.method.isPMarc else { return }
        header.system = system
        header.unixTime = try bytes.read(Byte4.self, .littleEndian, at: area.lowerBound + 2)
        if system == LhaSystem.unix { header.mode = try bytes.read(Byte2.self, .littleEndian, at: area.upperBound - 6) }
    }

    /// One extended header's data. Types this doesn't use, and data too short for its type, are passed over.
    private func readExtended(_ type: UInt8, _ data: Range<Int>, into header: inout RawHeader, longPackedSize: inout Int?) throws(BytesError) {
        switch type {
        case 0x01: header.name = data
        case 0x02: header.folder = data
        case 0x3F: header.comment = data
        case 0x41 where data.count >= 24:
            header.windowsCreation = try bytes.read(Byte8.self, .littleEndian, at: data.lowerBound)
            header.windowsModification = try bytes.read(Byte8.self, .littleEndian, at: data.lowerBound + 8)
        case 0x42 where data.count >= 16:
            longPackedSize = try Int(exactly: bytes.read(Byte8.self, .littleEndian, at: data.lowerBound)) ?? Int.max
            header.size = try Int(exactly: bytes.read(Byte8.self, .littleEndian, at: data.lowerBound + 8)) ?? Int.max
        case 0x44: header.wideName = data
        case 0x45: header.wideFolder = data
        case 0x46 where data.count >= 4: header.codePage = try Int(bytes.read(Byte4.self, .littleEndian, at: data.lowerBound))
        case 0x50 where data.count >= 2:
            if header.system != LhaSystem.os9For68k { header.mode = try bytes.read(Byte2.self, .littleEndian, at: data.lowerBound) }
        case 0x54 where data.count >= 4: header.unixTime = try bytes.read(Byte4.self, .littleEndian, at: data.lowerBound)
        default: break
        }
    }
}
