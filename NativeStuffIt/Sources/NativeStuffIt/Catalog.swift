import Disk

/// One entry, parsed once from its header, whichever container it came from: everything the entries, the walks, and
/// extraction read (names stay bytes in the mapping until shown).
struct Record: Sendable {
    /// Its folder: an index into the records (always an earlier one), or -1 at the top.
    var parent: Int32
    var isDirectory: Bool
    /// A file: a fork is encrypted. A folder: its header says it holds encrypted entries.
    var isEncrypted: Bool
    /// Folders above it (``checkDepth(_:)``): in the padding before `nameStart`, so it costs no memory.
    var depth: UInt16 = 0
    /// The stored name: where in the archive, and how many bytes (Mac Roman).
    var nameStart: Int
    var nameCount: Int
    /// A symbolic link (StuffIt X's catalog says so): its data fork is the target.
    var isLink = false
    /// Finder information: type and creator (files only), flags.
    var type: UInt32
    var creator: UInt32
    var finderFlags: UInt16
    /// As stored (0: none): seconds since 1904 in local time (classic, StuffIt 5), or a Windows FILETIME (StuffIt X).
    var created: UInt64
    var modified: UInt64
    /// A file's forks: the data fork always (perhaps empty), the resource fork only with bytes. A folder has neither.
    var resourceFork: StuffItFork?
    var dataFork: StuffItFork?

    /// The deepest folder nesting read: a path of more components than `PATH_MAX / 2` can't be made, and a limit
    /// bounds what naming an entry costs (unbounded, alternating deep and shallow entries makes listing quadratic).
    static let maximumDepth = 512

    /// Sets each record's depth, and refuses records nested past ``maximumDepth`` (each parent is an earlier record, so
    /// one pass finds every depth).
    ///
    /// - Throws: ``StuffItError/invalidHeader(_:)``.
    static func checkDepth(_ records: inout [Record]) throws(StuffItError) {
        for index in records.indices {
            let parent = Int(records[index].parent)
            guard parent >= 0 else { continue }
            let depth = records[parent].depth + 1
            guard depth <= maximumDepth else { throw .invalidHeader("folders nested past \(maximumDepth) levels") }
            records[index].depth = depth
        }
    }
}

/// Big-endian reads from the mapped archive (every StuffIt container is big-endian). The callers check bounds first.
enum BigEndian {
    static func byte(_ bytes: RawSpan, _ offset: Int) -> UInt8 {
        bytes.load(fromByteOffset: offset, as: UInt8.self)
    }

    static func u16(_ bytes: RawSpan, _ offset: Int) -> UInt16 {
        UInt16(byte(bytes, offset)) << 8 | UInt16(byte(bytes, offset + 1))
    }

    static func u32(_ bytes: RawSpan, _ offset: Int) -> UInt32 {
        UInt32(u16(bytes, offset)) << 16 | UInt32(u16(bytes, offset + 2))
    }
}
