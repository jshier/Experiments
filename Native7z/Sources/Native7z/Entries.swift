public import Bytes
internal import Disk

// The archive's entries as the header has them: a record of 32 bytes each, their names in one buffer, the times there are in an array of
// each kind. An entry is a place in them. (An array of entries that held it all took 230 bytes each and a string's allocation, 122 MB for
// 290,000 files; this takes 53 MB, and none.)

/// An archive's entries, in its order.
///
/// Each ``SevenZipEntry`` refers to what the archive keeps, and keeps that alive.
public struct SevenZipEntries: RandomAccessCollection, Sendable {
    let catalog: Catalog

    /// 0.
    public var startIndex: Int { 0 }
    /// The number of entries.
    public var endIndex: Int { catalog.records.count }

    /// The entry at `position`, its ``SevenZipEntry/index``.
    public subscript(position: Int) -> SevenZipEntry {
        precondition(position >= 0 && position < catalog.records.count, "an index of the archive's entries")
        return SevenZipEntry(catalog: catalog, index: position)
    }
}

extension SevenZipEntries: Equatable {
    public static func ==(a: Self, b: Self) -> Bool { a.count == b.count && a.elementsEqual(b) }
}

/// A file, directory, or symbolic link in a 7z archive.
public struct SevenZipEntry: Sendable {
    /// What an entry is.
    public enum Kind: Sendable, Hashable {
        case file
        case directory
        /// A symbolic link (7-Zip's Unix extension: `7zz a -snl`); its data is the target.
        case symbolicLink
    }

    private let catalog: Catalog
    /// The entry's position in the archive's list.
    public let index: Int

    fileprivate init(catalog: Catalog, index: Int) {
        self.catalog = catalog
        self.index = index
    }

    private var record: Catalog.Record { catalog.records[index] }

    /// The name as stored: components separated by `/` (a `\` is part of a name, as 7-Zip on macOS reads it), no
    /// trailing `/`. A string made anew each time: ``pathUTF8`` has its bytes as they are.
    public var path: String { String(decoding: pathUTF8, as: UTF8.self) }

    /// ``path``'s UTF-8.
    public var pathUTF8: ArraySlice<UInt8> {
        let record = record
        return catalog.names[record.nameStart..<(record.nameStart + Int(record.nameCount))]
    }

    public var kind: Kind {
        let flags = record.flags
        return flags.contains(.isDirectory) ? .directory : flags.contains(.isLink) ? .symbolicLink : .file
    }

    /// The data's size: a file's contents, a link's target. 0 for directories.
    public var size: UInt64 {
        let substream = substream
        return substream >= 0 ? UInt64(catalog.sizes[substream]) : 0
    }

    /// The CRC-32 of the data, if recorded.
    public var crc: UInt32? {
        let substream = substream
        return substream >= 0 ? catalog.crcs[substream] : nil
    }

    public var modificationTime: Timestamp? { catalog.modificationTimes[index] }
    public var creationTime: Timestamp? { catalog.creationTimes[index] }
    public var accessTime: Timestamp? { catalog.accessTimes[index] }

    /// The attribute word as stored: Windows' attributes in the low 16 bits, and with bit 15 (7-Zip's Unix extension)
    /// the `st_mode` in the high 16.
    public var attributes: UInt32? {
        let record = record
        return record.flags.contains(.hasAttributes) ? record.attributes : nil
    }

    /// Whether the entry's data is encrypted (its folder has a 7zAES coder).
    public var isEncrypted: Bool { record.flags.contains(.isEncrypted) }
    /// An "anti" item (a deletion marker in an update archive): never extracted.
    public var isAnti: Bool { record.flags.contains(.isAnti) }

    /// The entry's folder, or -1 (no data).
    var folder: Int { Int(record.folder) }
    /// Where its data starts in the folder's.
    var folderOffset: Int { record.folderOffset }
    /// Its substream (index in ``Database/substreamSizes``), or -1.
    var substream: Int { Int(record.substream) }

    /// The Unix permissions (`st_mode`'s low 12 bits) when the attributes carry 7-Zip's Unix extension.
    public var mode: UInt16? { unixMode.map { UnixMode.permissionBits($0) } }

    /// The file type and permissions (`st_mode`) when the attributes carry 7-Zip's Unix extension.
    public var unixMode: UInt32? {
        guard let attributes, attributes & 0x8000 != 0 else { return nil }
        return attributes >> 16
    }

    /// Whether the entry has data to decode (a file with contents, or a link).
    var hasData: Bool { record.folder >= 0 }
}

extension SevenZipEntry: Hashable {
    /// Whether the archives say the same of both, whichever archives they are.
    public static func ==(a: Self, b: Self) -> Bool {
        a.index == b.index && a.kind == b.kind && a.size == b.size && a.crc == b.crc && a.attributes == b.attributes && a.isEncrypted == b.isEncrypted && a.isAnti == b.isAnti
            && a.modificationTime == b.modificationTime && a.creationTime == b.creationTime && a.accessTime == b.accessTime && a.pathUTF8 == b.pathUTF8
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(index)
        hasher.combine(size)
        hasher.combine(crc)
    }
}

/// What the entries are places in: made by the header's parser, and never changed.
final class Catalog: Sendable {
    /// An entry's own fields.
    struct Record {
        struct Flags: OptionSet {
            var rawValue: UInt8

            static let isDirectory = Self(rawValue: 1)
            static let isLink = Self(rawValue: 2)
            static let hasAttributes = Self(rawValue: 4)
            static let isEncrypted = Self(rawValue: 8)
            static let isAnti = Self(rawValue: 16)
        }

        /// Where the name starts in ``Catalog/names``, above eight bits of flags (which would take eight bytes of their own).
        private var start: UInt64
        /// Where the data starts in the folder's.
        var folderOffset: Int
        /// The name's bytes.
        var nameCount: UInt32
        /// -1 for none.
        var folder: Int32
        /// -1 for none.
        var substream: Int32
        var attributes: UInt32

        var nameStart: Int { Int(start &>> 8) }
        var flags: Flags { Flags(rawValue: UInt8(truncatingIfNeeded: start)) }

        init(name: Range<Int>, flags: Flags, attributes: UInt32, folder: Int32, folderOffset: Int, substream: Int32) {
            start = UInt64(name.lowerBound) &<< 8 | UInt64(flags.rawValue)
            nameCount = UInt32(name.count)
            self.attributes = attributes
            self.folder = folder
            self.folderOffset = folderOffset
            self.substream = substream
        }
    }

    /// Windows FILETIMEs, one an entry; or none at all.
    struct Times {
        var values: [UInt64] = []
        /// Which there are; empty when it's all of `values`.
        var isDefined: [Bool] = []

        subscript(index: Int) -> Timestamp? {
            guard index < values.count, isDefined.isEmpty || isDefined[index] else { return nil }
            return Timestamp(windowsFileTime: values[index])
        }
    }

    let records: [Record]
    let names: [UInt8]
    /// The substreams' (``Database/substreamSizes``, ``Database/substreamCRCs``: the same arrays).
    let sizes: [Int]
    let crcs: [UInt32?]
    let modificationTimes: Times
    let creationTimes: Times
    let accessTimes: Times

    init(records: [Record] = [], names: [UInt8] = [], _ database: Database = Database(), modificationTimes: Times = Times(), creationTimes: Times = Times(), accessTimes: Times = Times()) {
        self.records = records
        self.names = names
        sizes = database.substreamSizes
        crcs = database.substreamCRCs
        self.modificationTimes = modificationTimes
        self.creationTimes = creationTimes
        self.accessTimes = accessTimes
    }
}
