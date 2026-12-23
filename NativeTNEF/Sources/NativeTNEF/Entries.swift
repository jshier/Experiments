public import Bytes

/// An attachment of a TNEF message (or an embedded message, as a folder), made from its record when it's asked for.
public struct TNEFEntry: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case file
        /// An embedded message: its attachments are the entries under it.
        case directory
    }

    /// Its place in the archive.
    public let index: Int
    /// Its path, an embedded message's attachments under its folder.
    public let path: String
    public let kind: Kind
    public let size: Int
    public let modificationTime: Timestamp?
    public let creationTime: Timestamp?
}

/// A TNEF file's entries: its attachments in order, an embedded message's after its folder.
public struct TNEFEntries: RandomAccessCollection, Sendable {
    let archive: TNEFArchive

    public var startIndex: Int { 0 }
    public var endIndex: Int { archive.records.count }

    public subscript(position: Int) -> TNEFEntry {
        let record = archive.records[position]
        return TNEFEntry(
            index: position, path: archive.path(of: position), kind: record.kind, size: record.payload.count,
            modificationTime: record.modified, creationTime: record.created
        )
    }
}

/// Why an attachment has no data.
enum Lack: Sendable {
    /// Neither `attAttachData` nor a property: a damaged or cut stream.
    case noData
    /// Attached by reference: the data is where its path says.
    case storedElsewhere

    var error: TNEFError {
        self == .noData ? .noData("") : .storedElsewhere("")
    }
}

/// What the archive keeps of an entry: numbers, and a range into its names.
struct Record: Sendable {
    var kind = TNEFEntry.Kind.file
    /// The data in the file.
    var payload = 0..<0
    /// The sum the payload's bytes must have: the attribute's, less its other bytes'.
    var sum: UInt16 = 0
    var hasSum = false
    var isTruncated = false
    /// Why there's nothing to write, if there's nothing.
    var lack: Lack?
    var modified: Timestamp?
    var created: Timestamp?
    /// A range of ``TNEFArchive/names``.
    var path = 0..<0
}
