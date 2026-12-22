public import Bytes
import BytesCompression
import Disk

/// An entry of an LHA archive, made from its header when it's asked for.
public struct LhaEntry: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case file
        case directory
        case symbolicLink
    }

    /// Its place in the archive.
    public let index: Int
    /// Its path, folders separated by `/`, in the encoding found for the archive's names.
    public let path: String
    public let kind: Kind
    /// The size of its contents: a Mac file's data fork, where MacLHA packed both forks.
    public let size: Int
    /// The size of its resource fork, if MacLHA packed one.
    public let resourceForkSize: Int
    /// The size of its packed data.
    public let packedSize: Int
    public let method: LhaMethod
    /// The CRC-16 its header states for everything packed, if it states one.
    public let crc: UInt16?
    /// Its permissions, type included, if a Unix wrote it.
    public let mode: UInt16?
    public let modificationTime: Timestamp?
    public let creationTime: Timestamp?
    /// A link's target.
    public let linkTarget: String?
    public let comment: String?
}

/// Which part of a file: its contents, or the resource fork MacLHA packed with them.
public enum LhaFork: Sendable, Hashable {
    case data
    case resource
}

/// An LHA archive's entries, in its order.
public struct LhaEntries: RandomAccessCollection, Sendable {
    let archive: LhaArchive

    public var startIndex: Int { 0 }
    public var endIndex: Int { archive.records.count }

    public subscript(position: Int) -> LhaEntry {
        let record = archive.records[position]
        let mac = record.mac >= 0 ? archive.macFiles[Int(record.mac)] : nil
        return LhaEntry(
            index: position, path: archive.path(of: position), kind: record.kind, size: mac?.data.count ?? record.size,
            resourceForkSize: mac?.resource.count ?? 0, packedSize: record.packedSize, method: record.method, crc: record.crc, mode: record.mode,
            modificationTime: record.modified, creationTime: record.created,
            linkTarget: record.kind == .symbolicLink ? archive.text(record.target) : nil,
            comment: record.comment.isEmpty ? nil : archive.text(record.comment)
        )
    }
}

/// What the archive keeps of an entry: numbers, and ranges into its names. No references: a catalog is two arrays.
struct Record: Sendable {
    var kind = LhaEntry.Kind.file
    var method: LhaMethod
    /// The decoder's coding; `nil` for a stored file, or a method without one.
    var coding: LHACoding?
    /// The packed data in the file, cut at the archive's end.
    var payload: Range<Int>
    /// Its size as stated.
    var packedSize: Int
    var size: Int
    var crc: UInt16?
    var mode: UInt16?
    var modified: Timestamp?
    var created: Timestamp?
    /// Ranges of ``LhaArchive/names``.
    var path = 0..<0
    var target = 0..<0
    var comment = 0..<0
    /// Its index in ``LhaArchive/macFiles``, or -1.
    var mac: Int32 = -1

    /// How its payload is read, or `nil` for a method without a decoder.
    var payloadToRead: Payload? {
        if method.isStored { return Payload(range: payload, format: nil, size: size) }
        guard let coding else { return nil }
        return Payload(range: payload, format: .lha(coding, decodedSize: size), size: size)
    }

    var isTruncated: Bool { payload.count < packedSize }
}
