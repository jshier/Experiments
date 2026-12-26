public import Bytes
public import Disk

/// One entry of a StuffIt archive: a file (with a data fork, and a resource fork if it has one) or a folder.
public struct StuffItEntry: Sendable, Hashable {
    /// A file, a folder, or a symbolic link (StuffIt X's: its data fork is the target).
    public enum Kind: Sendable, Hashable {
        case file
        case directory
        case symbolicLink
    }

    /// Its position in ``StuffItArchive/entries``.
    public let index: Int
    /// Its path in the archive: its folders' names and its own, `/`-separated, each Mac Roman name made one component
    /// in UTF-8 (`/` in a name as `:`; Disk's `MacNames`), or `Untitled` where a name isn't usable.
    public let path: String
    public let kind: Kind
    /// The data fork (a file's; empty files have one of size 0). `nil` for a folder.
    public let dataFork: StuffItFork?
    /// The resource fork, if the file has one (a stored size or packed size above 0).
    public let resourceFork: StuffItFork?
    /// The type, creator, and Finder flags (the rest of the record zero); a folder's flags only.
    public let finderInfo: FinderInfo
    /// The creation and modification dates (stored as Mac local time; `nil` for 0).
    public let creationTime: Timestamp?
    public let modificationTime: Timestamp?
    /// Whether a fork is encrypted, or for a folder whether its method bytes say it contains encrypted entries.
    public let isEncrypted: Bool
}

/// One fork of a StuffIt file, as its entry header describes it.
public struct StuffItFork: Sendable, Hashable {
    /// The data fork or the resource fork.
    public enum Kind: Sendable, Hashable {
        case data
        case resource
    }

    /// The decoded size.
    public let size: Int
    /// The compressed size in the archive (for a StuffIt X fork, its share of its stream's, as unar estimates it).
    public let packedSize: Int
    public let method: StuffItMethod
    /// The CRC-16/ARC of the decoded bytes, as stored: 0 for StuffIt X's (its streams carry a CRC-32 each) and Compact Pro's (a
    /// CRC-32 for a file's two forks together), and not checked for Arsenic's (its stream carries a CRC-32 of its own).
    public let crc: UInt16
    /// Encrypted (classic: method bit 0x80; StuffIt 5: a key; StuffIt X: an encryption algorithm on its stream).
    public let isEncrypted: Bool
    /// Where the compressed bytes start in the mapping; for a StuffIt X fork, where its bytes start in its stream's
    /// decoded bytes.
    var offset: Int
    /// A StuffIt X fork's stream (an index into the archive's streams), or -1.
    var stream: Int32 = -1
    /// A Compact Pro fork's file's CRC-32: of its resource fork then its data fork.
    package var fileCRC: UInt32 = 0
    /// A Compact Pro fork with bytes in another volume of its set.
    var isElsewhere = false
    /// An encrypted fork's key in the mapping (classic: the packed fork's last 16 bytes; StuffIt 5: 5 bytes in its
    /// header), or -1; its length.
    var keyOffset = -1
    var keyCount = 0
    /// A classic encrypted fork's padding: the bytes past its compressed ones in its last 8-byte block.
    var padding = 0
}

/// A StuffIt archive's entries, made from its catalog's records.
///
/// Go through them with an iterator (`for entry in archive.entries`) rather than by index: it reads all their dates with one time zone converter, and the
/// subscript makes one for each entry.
public struct StuffItEntries: RandomAccessCollection, Sendable {
    let archive: StuffItArchive

    public var startIndex: Int { 0 }
    public var endIndex: Int { archive.records.count }

    public subscript(position: Int) -> StuffItEntry {
        var dates = LocalTimeConverter()
        return entry(position, &dates)
    }

    public func makeIterator() -> Iterator { Iterator(entries: self) }

    /// Goes through the entries in order, their dates read with one converter: it keeps the time zone from entry to entry.
    public struct Iterator: IteratorProtocol {
        let entries: StuffItEntries
        private var position = 0
        private var dates = LocalTimeConverter()

        init(entries: StuffItEntries) {
            self.entries = entries
        }

        public mutating func next() -> StuffItEntry? {
            guard position < entries.endIndex else { return nil }
            defer { position += 1 }
            return entries.entry(position, &dates)
        }
    }

    /// The entry, its dates read with `dates`.
    private func entry(_ position: Int, _ dates: inout LocalTimeConverter) -> StuffItEntry {
        let record = archive.records[position]
        let (creation, modification) = times(of: position, &dates)
        return StuffItEntry(
            index: position, path: path(of: position), kind: record.isDirectory ? .directory : record.isLink ? .symbolicLink : .file, dataFork: record.dataFork,
            resourceFork: record.resourceFork, finderInfo: finderInfo(of: position), creationTime: creation, modificationTime: modification,
            isEncrypted: record.isEncrypted
        )
    }

    /// The entry's Finder information: a file's type, creator, and flags; a folder's flags.
    func finderInfo(of position: Int) -> FinderInfo {
        let record = archive.records[position]
        var finderInfo = FinderInfo()
        finderInfo.type = FourCharacterCode(rawValue: record.type)
        finderInfo.creator = FourCharacterCode(rawValue: record.creator)
        finderInfo.flags = record.finderFlags
        return finderInfo
    }

    /// The entry's creation and modification dates (local times, read with `dates`).
    func times(of position: Int, _ dates: inout LocalTimeConverter) -> (creation: Timestamp?, modification: Timestamp?) {
        let record = archive.records[position]
        guard archive.format == .stuffItX else {
            return (dates.timestamp(macLocal: UInt32(truncatingIfNeeded: record.created)), dates.timestamp(macLocal: UInt32(truncatingIfNeeded: record.modified)))
        }
        return (
            record.created == 0 ? nil : Timestamp(windowsFileTime: record.created),
            record.modified == 0 ? nil : Timestamp(windowsFileTime: record.modified)
        )
    }

    /// A file's forks (none for a folder; a resource fork only with bytes).
    func forks(of position: Int) -> (resource: StuffItFork?, data: StuffItFork?) {
        let record = archive.records[position]
        return (record.resourceFork, record.dataFork)
    }

    /// Appends the entry's name, as one component, to `path` ('Untitled' for one that can't name an item).
    func appendName(of position: Int, to path: inout [UInt8]) {
        let record = archive.records[position]
        let range = record.nameStart..<(record.nameStart + record.nameCount)
        // StuffIt X's names are in its decoded catalog; the others' in the mapping.
        let name = archive.format == .stuffItX ? archive.names.span.bytes.extracting(range) : archive.file.bytes.extracting(range)
        let appended = archive.namesAreUTF8 ? MacNames.appendUTF8(name, to: &path) : MacNames.appendMacRoman(name, to: &path)
        if !appended {
            path.append(contentsOf: "Untitled".utf8)
        }
    }

    /// The entry's path: its folders' names, then its own. (The walks over every entry keep paths as bytes:
    /// ``PathWalker``.)
    func path(of position: Int) -> String {
        var path: [UInt8] = []
        appendPath(of: position, to: &path)
        return String(decoding: path, as: UTF8.self)
    }

    /// Appends the entry's path to `path`: its folders' names (outermost first), then its own.
    func appendPath(of position: Int, to path: inout [UInt8]) {
        var chain: [Int] = [position]
        var parent = archive.records[position].parent
        while parent >= 0 {
            chain.append(Int(parent))
            parent = archive.records[Int(parent)].parent
        }
        for (index, folder) in chain.reversed().enumerated() {
            if index > 0 { path.append(0x2F) }
            appendName(of: folder, to: &path)
        }
    }
}

/// Every entry's path in archive order, as UTF-8 bytes in one buffer reused from entry to entry: the folders open
/// where it is kept with where their paths end, so each entry appends only its own name. An entry whose folder isn't
/// open (StuffIt 5 finds parents by offset, so an archive may list a folder's entries apart from it) gets its path
/// rebuilt, its folders opened.
struct PathWalker {
    /// The current entry's path.
    private(set) var path: [UInt8] = []
    /// The open folders, outermost first: each one's record and the length of its path.
    private var folders: [(record: Int32, end: Int)] = []

    /// Moves to the entry at `position`, the next in archive order (its parent, if any, an earlier record).
    mutating func move(to position: Int, in entries: StuffItEntries) {
        let record = entries.archive.records[position]
        while let last = folders.last, last.record != record.parent {
            folders.removeLast()
        }
        if record.parent >= 0, folders.isEmpty {
            // Not nested in archive order: the folders from the top, each opened.
            path.removeAll(keepingCapacity: true)
            var chain: [Int32] = []
            var parent = record.parent
            while parent >= 0 {
                chain.append(parent)
                parent = entries.archive.records[Int(parent)].parent
            }
            for folder in chain.reversed() {
                if !folders.isEmpty { path.append(0x2F) }
                entries.appendName(of: Int(folder), to: &path)
                folders.append((folder, path.count))
            }
        }
        path.removeSubrange((folders.last?.end ?? 0)...)
        if !folders.isEmpty { path.append(0x2F) }
        entries.appendName(of: position, to: &path)
        if record.isDirectory { folders.append((Int32(position), path.count)) }
    }
}
