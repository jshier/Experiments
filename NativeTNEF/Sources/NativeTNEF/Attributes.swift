import Bytes

/// The attributes read, by their whole tags (MS-OXTNEF 2.1.3.3): the type in the high half.
enum AttributeID {
    static let version: UInt32 = 0x0008_9006
    static let subject: UInt32 = 0x0001_8004
    static let messageClass: UInt32 = 0x0007_8008
    static let originalMessageClass: UInt32 = 0x0007_0600
    static let attachData: UInt32 = 0x0006_800F
    static let attachTitle: UInt32 = 0x0001_8010
    static let attachCreateDate: UInt32 = 0x0003_8012
    static let attachModifyDate: UInt32 = 0x0003_8013
    static let messageProperties: UInt32 = 0x0006_9003
    static let attachRenderData: UInt32 = 0x0006_9002
    static let attachTransportFilename: UInt32 = 0x0006_9001
    static let attachment: UInt32 = 0x0006_9005
    static let oemCodepage: UInt32 = 0x0006_9007
}

/// MAPI properties read (MS-OXPROPS), by identifier.
enum PropertyID {
    static let subject: UInt16 = 0x0037
    static let displayName: UInt16 = 0x3001
    static let creationTime: UInt16 = 0x3007
    static let lastModificationTime: UInt16 = 0x3008
    static let attachData: UInt16 = 0x3701
    static let attachFilename: UInt16 = 0x3704
    static let attachMethod: UInt16 = 0x3705
    static let attachLongFilename: UInt16 = 0x3707
    static let internetCodepage: UInt16 = 0x3FDE
    static let messageCodepage: UInt16 = 0x3FFD
}

enum PropertyType {
    static let int32: UInt16 = 0x0003
    static let object: UInt16 = 0x000D
    static let string8: UInt16 = 0x001E
    static let unicode: UInt16 = 0x001F
    static let time: UInt16 = 0x0040
    static let binary: UInt16 = 0x0102
}

/// `PidTagAttachMethod`'s values that matter.
enum AttachMethod {
    static let embeddedMessage: UInt32 = 5
    static let byReference: ClosedRange<UInt32> = 2...4
}

/// The signature at a TNEF stream's start, and the bytes before its first attribute.
enum Stream {
    static let signature: UInt32 = 0x223E_9F78
    static let version: UInt32 = 0x0001_0000
    static let headerSize = 6
    /// An attribute's bytes besides its data: level, tag, length, and the checksum after.
    static let headerOverhead = 9
    static let checksumSize = 2
    /// How many messages inside messages are read.
    static let maximumDepth = 16
    /// The interface identifier of an embedded message, {00020307-0000-0000-C000-000000000046}, as it's stored.
    static let messageInterface: (UInt64, UInt64) = (0x0000_0000_0002_0307, 0x4600_0000_0000_00C0)
}

/// One attribute: its level (1 the message's, 2 an attachment's), tag, data, and stored checksum.
struct Attribute {
    var level: UInt8
    var id: UInt32
    /// Its data in the file, cut at the stream's end.
    var data: Range<Int>
    var checksum: UInt16
    /// Whether the data, or the checksum after it, runs past the stream's end.
    var isTruncated: Bool
}

/// Walks a stream's attributes. No allocation.
struct AttributeWalker {
    /// Where the next attribute starts.
    var position: Int
    let end: Int

    private func isPadding(_ byte: UInt8) -> Bool { byte == 0 || byte == 0x0D || byte == 0x0A }

    /// The next attribute; `nil` at the end.
    mutating func next(in bytes: RawSpan) throws(TNEFError) -> Attribute? {
        guard position < end else { return nil }
        // Line ends or zeros after the last attribute, as some mail systems leave (POI's bug52400 samples) and sector-sized
        // writers do, are its end.
        if isPadding(bytes.byte(at: position)) {
            var rest = position
            while rest < end, isPadding(bytes.byte(at: rest)) { rest += 1 }
            if rest == end {
                position = end
                return nil
            }
        }
        guard end - position >= Stream.headerOverhead else { throw .truncated("an attribute's header") }
        let level = bytes.byte(at: position)
        guard level == 1 || level == 2 else { throw .invalid("attribute level \(level) at offset \(position)") }
        let id = bytes.le32(at: position + 1)
        let length = Int(bytes.le32(at: position + 5))
        let start = position + Stream.headerOverhead
        let available = end - start
        guard length + Stream.checksumSize <= available else {
            position = end
            return Attribute(level: level, id: id, data: start..<(start + min(length, available)), checksum: 0, isTruncated: true)
        }
        position = start + length + Stream.checksumSize
        return Attribute(level: level, id: id, data: start..<(start + length), checksum: bytes.le16(at: start + length), isTruncated: false)
    }
}

/// One property's first value: its type and identifier, and the value's place in the file (strings with their NUL, objects
/// with their interface identifier).
struct Property {
    var type: UInt16
    var id: UInt16
    var value: Range<Int>
}

/// Walks the properties of `attMsgProps` and `attAttachment` (MS-OXTNEF 2.1.3.4). No allocation; a count that lies runs
/// into the data's end, which every step checks.
struct PropertyWalker {
    private var position: Int
    private let end: Int
    private var remaining: Int

    init(_ data: Range<Int>, in bytes: RawSpan) throws(TNEFError) {
        guard data.count >= 4 else { throw .truncated("a property list") }
        remaining = Int(bytes.le32(at: data.lowerBound))
        position = data.lowerBound + 4
        end = data.upperBound
    }

    private mutating func take(_ count: Int) throws(TNEFError) -> Int {
        guard count <= end - position else { throw .truncated("a property") }
        defer { position += count }
        return position
    }

    private mutating func word(_ bytes: RawSpan) throws(TNEFError) -> Int {
        try Int(bytes.le32(at: take(4)))
    }

    /// Takes `count` bytes and their padding to a multiple of 4 (the last value's may be left off).
    private mutating func takePadded(_ count: Int) throws(TNEFError) -> Int {
        let start = try take(count)
        position += min(-count & 3, end - position)
        return start
    }

    mutating func next(in bytes: RawSpan) throws(TNEFError) -> Property? {
        guard remaining > 0 else { return nil }
        remaining -= 1
        let header = try take(4)
        let type = bytes.le16(at: header), id = bytes.le16(at: header + 2)
        if id >= 0x8000 {
            // A named property: its namespace, then a number or a name.
            _ = try take(16)
            let kind = try word(bytes)
            let length = try word(bytes)
            if kind == 1 { _ = try takePadded(length) }
        }
        let isMultiple = type & 0x1000 != 0
        let size: Int
        switch type & 0x0FFF {
        case 0x0000, 0x0001: size = 0
        case 0x0002, 0x000B: size = 2
        case 0x0003, 0x0004, 0x000A: size = 4
        case 0x0005, 0x0006, 0x0007, 0x0014, 0x0040: size = 8
        case 0x0048: size = 16
        case 0x000D, 0x001E, 0x001F, 0x0102:
            // Counted, one value or many: each a length, the bytes, and padding.
            var count = try word(bytes)
            var first = position..<position
            var isFirst = true
            while count > 0 {
                let length = try word(bytes)
                let start = try takePadded(length)
                if isFirst { first = start..<(start + length) }
                isFirst = false
                count -= 1
            }
            return Property(type: type, id: id, value: first)
        default: throw .invalid("property type \(type)")
        }
        let count = isMultiple ? try word(bytes) : 1
        // Each value padded to 4 bytes. A count of up to 2³² of up to 16 bytes can't overflow.
        let padded = (size + 3) & ~3
        let start = try take(count * padded)
        return Property(type: type, id: id, value: start..<(start + (count > 0 ? size : 0)))
    }
}

extension RawSpan {
    /// Little-endian values within the span.
    func le16(at offset: Int) -> UInt16 { UInt16(truncatingIfNeeded: integer(at: offset, byteCount: 2, .littleEndian)) }

    func le32(at offset: Int) -> UInt32 { UInt32(truncatingIfNeeded: integer(at: offset, byteCount: 4, .littleEndian)) }

    func le64(at offset: Int) -> UInt64 { integer(at: offset, byteCount: 8, .littleEndian) }
}
