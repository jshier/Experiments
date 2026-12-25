public import Bytes
public import Disk

/// A MacBinary header by itself: the 128 bytes some archivers for the Mac put before a file's data and resource forks inside
/// their own entries (MacLHA). What to do with them, and where the forks are, is the archive's to say.
public struct MacBinaryHeader: Sendable {
    /// The header's size.
    public static let byteCount = 128

    /// The file's name, in the Mac's encoding.
    public let name: [UInt8]
    /// The forks' sizes.
    public let dataLength: Int
    public let resourceLength: Int
    /// Type, creator, flags, and place in the window.
    public let finderInfo: FinderInfo
    /// The dates, `nil` for 0.
    public let creationTime: Timestamp?
    public let modificationTime: Timestamp?
    /// The modification date as stored: seconds from 1904 in the local time of the Mac that wrote it.
    public let storedModificationTime: UInt32

    /// The header at the start of `bytes`, or `nil` if it isn't one: a field that must be 0 isn't, a name of no or over 63
    /// bytes, or fields past MacBinary I's without MacBinary II's checksum.
    public init?(_ bytes: RawSpan) {
        guard bytes.byteCount >= Self.byteCount else { return nil }
        let head = bytes.extracting(..<Self.byteCount)
        var reader = AlignedBytesReader(head)
        let start = reader.position
        guard let fields = try? reader.read(MacBinary.Fields.self) else { return nil }
        let isChecked = (try? reader.expectChecksum(CRC16.self, since: start, equals: reader.peek(Byte2.self, .bigEndian))) != nil
        // MacBinary I leaves them 0.
        if !isChecked {
            for offset in 99..<Self.byteCount where head.byte(at: offset) != 0 { return nil }
        }
        name = [UInt8](copying: fields.name.span.bytes.extracting(first: fields.nameLength))
        dataLength = fields.dataLength
        resourceLength = fields.resourceLength
        finderInfo = MacBinary.finderInfo(fields)
        var dates = LocalTimeConverter()
        creationTime = dates.timestamp(macLocal: fields.created)
        modificationTime = dates.timestamp(macLocal: fields.modified)
        storedModificationTime = fields.modified
    }
}
