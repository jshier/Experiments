import Bytes
import Disk

/// AppleSingle (magic 0x00051600) and AppleDouble (0x00051607), versions 1 (A/UX, 1987) and 2 (1990): a header, then
/// entries anywhere in the file, each an ID, an offset, and a length (Disk's `AppleSingleHeader` and
/// `AppleSingleEntry`, which its AppleDouble merging reads too).
///
///     magic | version (0x00010000, 0x00020000) | 16 bytes (version 1: the home file system's name) | entry count
///     | per entry: ID | offset | length (32 bits each, big-endian)
///
/// The entries read: 1 data fork, 2 resource fork, 3 real name (Mac Roman), 7 file info (version 1: created, modified,
/// backed up, since 1904), 8 file dates (version 2: created, modified, backed up, accessed, signed seconds since
/// 2000-01-01 UTC), 9 Finder info (32 bytes; AppleDouble's from `copyfile` go on with the extended attributes).
/// Comments, icons, ProDOS and MS-DOS info, and 10 (Macintosh file info: locked and protected bits) are ignored, as
/// Apple's `applesingle` ignores them.
enum AppleSingle {
    struct Header: Sendable {
        var isDouble: Bool
        var version: Int
        var name: [UInt8]?
        /// The Finder info entry's place: AppleDouble's may hold extended attributes after the 32 bytes.
        var finderInfo: Range<Int>?
        var created: Timestamp?
        var modified: Timestamp?
        var data: Range<Int>?
        var resource: Range<Int>?
    }

    /// Whether `head` starts with AppleSingle's or AppleDouble's header (magic, version, entry count), and which:
    /// `nil` if it doesn't.
    static func kind(of head: RawSpan) -> (isDouble: Bool, version: Int)? {
        guard AppleSingleHeader.hasMagic(head) else { return nil }
        var reader = AlignedBytesReader(head)
        guard let header = try? reader.read(AppleSingleHeader.self) else { return nil }
        return (header.kind == .double, header.version == .one ? 1 : 2)
    }

    /// The header and its entries, each checked to lie within the file.
    ///
    /// - Throws: ``MacEncodingError/truncated(_:)`` for an entry table or entry past the file's end.
    static func header(_ input: RawSpan) throws(MacEncodingError) -> Header {
        var reader = AlignedBytesReader(input)
        guard let stored = try? reader.read(AppleSingleHeader.self) else { throw .notRecognized }
        let version = stored.version == .one ? 1 : 2
        guard let entries = try? reader.readArray(of: AppleSingleEntry.self, count: stored.entryCount) else {
            throw .truncated("AppleSingle entry table")
        }
        var header = Header(isDouble: stored.kind == .double, version: version)
        var dates = LocalTimeConverter()
        for entry in entries {
            guard let range = entry.range(within: input.byteCount) else { throw .truncated("AppleSingle entry \(entry.id)") }
            let bytes = input.extracting(range)
            switch entry.id {
            case AppleSingleEntry.dataFork: header.data = range
            case AppleSingleEntry.resourceFork: header.resource = range
            case AppleSingleEntry.realName: header.name = [UInt8](copying: bytes)
            case AppleSingleEntry.fileInfo where version == 1 && range.count >= 8:
                let (created, modified) = Self.dates(bytes)
                header.created = dates.timestamp(macLocal: created)
                header.modified = dates.timestamp(macLocal: modified)
            case AppleSingleEntry.fileDates where range.count >= 8:
                let (created, modified) = Self.dates(bytes)
                header.created = Timestamp(appleSingle: created)
                header.modified = Timestamp(appleSingle: modified)
            case AppleSingleEntry.finderInfo: header.finderInfo = range
            default: continue
            }
        }
        return header
    }

    /// The first two 32-bit big-endian words of an entry of at least 8 bytes: its creation and modification dates.
    private static func dates(_ entry: RawSpan) -> (UInt32, UInt32) {
        var reader = BigEndianBytesReader(entry)
        // Can't fail: at least 8 bytes (the callers check).
        let created = (try? reader.read(UInt32.self)) ?? 0, modified = (try? reader.read(UInt32.self)) ?? 0
        return (created, modified)
    }
}

extension AppleSingle.Header {
    init(isDouble: Bool, version: Int) {
        self.isDouble = isDouble
        self.version = version
    }
}
