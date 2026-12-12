internal import Bytes
internal import BytesCompression
internal import BytesCrypto
public import Disk

/// A file, directory, or link in a RAR archive.
public struct RarEntry: Sendable, Hashable {
    /// What an entry is.
    public enum Kind: UInt8, Sendable, Hashable {
        /// A file with data (or an unknown redirection's: its data isn't extracted).
        case file
        /// A directory.
        case directory
        /// A symbolic link: a Unix one, or a Windows symbolic link or junction (its target converted as unrar converts
        /// it on Unix: `\??\` dropped, `\` made `/`).
        case symbolicLink
        /// Another name for an earlier file (``RarEntry/linkTarget`` is its path in the archive).
        case hardLink
        /// A copy of an earlier file (``RarEntry/linkTarget`` is its path): RAR's "file references" (`rar a -oi`).
        case fileCopy
    }

    /// The system the archive was made on: it says how ``attributes`` read.
    public enum HostSystem: Sendable, Hashable {
        /// Windows (0): ``RarEntry/attributes`` are Windows' attribute bits.
        case windows
        /// Unix (1): ``RarEntry/attributes`` are an `st_mode`.
        case unix
        /// A host RAR5 doesn't define, as stored.
        case other(UInt64)
    }

    /// The entry's position in the archive's list.
    public let index: Int
    /// The name as stored: components separated by `/`, ended at a NUL or at the first byte that isn't UTF-8 (as unrar
    /// on macOS reads it). A Windows archive's `\` is `_` (unrar's rule on Unix: it can't be a separator there).
    public let path: String
    /// What the entry is.
    public let kind: Kind
    /// The data's size (`nil`: the archive says it's unknown). 0 for directories and links.
    public let size: UInt64?
    /// The packed data's size, every volume's part together.
    public let packedSize: UInt64
    /// The CRC-32 of the data, if recorded (and not replaced by a BLAKE2sp hash, which unrar checks instead).
    public let crc: UInt32?
    /// The BLAKE2sp hash, kept as a `Hashable` value (``blake2sp`` is its bytes).
    let hash: Digest32?
    /// The last modification time, if stored.
    public let modificationTime: Timestamp?
    /// The creation time, if stored (the high-precision times record).
    public let creationTime: Timestamp?
    /// The last access time, if stored (the high-precision times record).
    public let accessTime: Timestamp?
    /// The attributes as stored: Windows' attribute bits, or a Unix `st_mode` (``host``).
    public let attributes: UInt64
    /// The system the archive was made on.
    public let host: HostSystem
    /// Whether the data is encrypted.
    public let isEncrypted: Bool
    /// Whether the data continues the previous file's compression stream (a solid archive's files but the first).
    public let isSolid: Bool
    /// The compression method: 0 stored, 1 (fastest) to 5 (best).
    public let method: Int
    /// The dictionary size the data needs (0 for directories and stored files' when the archive says so).
    public let dictionarySize: UInt64
    /// A link's target, or a hard link's or file copy's source in the archive, as stored (UTF-8).
    public let linkTarget: String?
    /// The file's version, when the archive keeps several (`rar a -ver`): extraction skips these, as unrar does.
    public let version: UInt64?
    /// The Unix owner record, when stored.
    public let owner: RarOwner?

    /// The BLAKE2sp hash of the data, if recorded (32 bytes).
    public var blake2sp: InlineArray<32, UInt8>? { hash?.bytes }

    /// The Unix permissions (`st_mode`'s low 12 bits) of an entry archived on Unix.
    public var mode: UInt16? {
        guard host == .unix else { return nil }
        return UInt16(truncatingIfNeeded: attributes) & 0o7777
    }
}

/// 32 bytes (a BLAKE2sp hash) as a value: equal and hashed by their bytes (`InlineArray` is neither `Equatable` nor
/// `Hashable`).
struct Digest32: Sendable, Hashable {
    var bytes: InlineArray<32, UInt8>

    init(_ bytes: InlineArray<32, UInt8>) {
        self.bytes = bytes
    }

    /// The first 32 bytes of `span`.
    ///
    /// - Precondition: `span` holds at least 32 bytes.
    init(copying span: RawSpan) {
        var bytes = InlineArray<32, UInt8>(repeating: 0)
        for index in 0..<32 {
            bytes[index] = span.load(fromByteOffset: index, as: UInt8.self)
        }
        self.bytes = bytes
    }

    static func ==(a: Self, b: Self) -> Bool {
        a.bytes.span.bytes.bytesEqual(b.bytes.span.bytes)
    }

    func hash(into hasher: inout Hasher) {
        for index in 0..<32 {
            hasher.combine(bytes[index])
        }
    }

    /// Whether `bytes` hash to this digest.
    func isBLAKE2sp(of data: RawSpan) -> Bool {
        BLAKE2sp.hash(data).span.bytes.bytesEqual(bytes.span.bytes)
    }
}

/// An archive's entries, in order: each ``RarEntry`` is made when it's read (the archive keeps them compact).
public struct RarEntries: RandomAccessCollection, Sendable {
    let catalog: Catalog

    /// 0.
    public var startIndex: Int { 0 }
    /// The number of entries.
    public var endIndex: Int { catalog.count }

    /// The entry at `position`, made from the catalog's record.
    public subscript(position: Int) -> RarEntry {
        catalog.entry(position)
    }
}

/// A part of an entry's packed data: a range of a volume, and for a part another follows, the checksum that volume
/// records for its packed bytes (an index in ``Catalog/checks``).
struct Piece: Sendable {
    /// The checksum a volume records for its part of a split file's packed data.
    enum Check: Sendable {
        case crc(UInt32)
        case blake2sp(Digest32)

        /// Whether `bytes` (the part's packed data) match it.
        func matches(_ bytes: RawSpan) -> Bool {
            switch self {
            case let .crc(expected): CRC32.checksum(bytes) == expected
            case let .blake2sp(expected): expected.isBLAKE2sp(of: bytes)
            }
        }
    }

    var volume: Int32
    var check: Int32
    var range: Range<Int>
}

/// An entry as the catalog keeps it: fixed-size fields (88 bytes), its name (and link target) in ``Catalog/names``, its
/// hash in ``Catalog/hashes``, and what few entries have in ``Catalog/rare``, whatever its header held.
struct EntryRecord: Sendable {
    /// The path's bytes in ``Catalog/names`` (already as listed: cut, `\` made `_` for Windows, `;N` for a version),
    /// then the link target's (converted).
    var name: Int
    var size: UInt64
    var packedSize: Int
    var attributes: UInt64
    var modificationSeconds: Int64
    var pieceStart: Int
    var nameCount: UInt32
    var targetCount: UInt32
    /// The compression information as stored (its low 32 bits: algorithm, solid flag, method, dictionary).
    var compression: UInt32
    var modificationNanoseconds: UInt32
    var crc: UInt32
    var pieceCount: Int32
    /// Its BLAKE2sp hash's index in ``Catalog/hashes`` (32 bytes each), or -1.
    var hash: Int32
    /// Its index in ``Catalog/rare``, or -1.
    var rare: Int32
    var flags: Flags
    var kind: RarEntry.Kind
    /// The redirection's type as stored (1–5 known; 255 for anything larger), or 0.
    var redirection: UInt8
    /// The host system as stored (255 for anything larger).
    var hostOS: UInt8

    struct Flags: OptionSet, Sendable {
        let rawValue: UInt8
        static let hasSize = Flags(rawValue: 0x01)
        static let hasCRC = Flags(rawValue: 0x02)
        static let hasModification = Flags(rawValue: 0x04)
        static let directory = Flags(rawValue: 0x08)
        static let encrypted = Flags(rawValue: 0x10)
    }
}

/// What few entries have: kept apart so the rest stay small.
struct RareFields: Sendable {
    var creation: Timestamp?
    var access: Timestamp?
    var version: UInt64?
    var owner: RarOwner?
    var encryption: EncryptionParameters?
}

/// How an entry's data decodes: what readers need of its record.
struct EntryData {
    /// Its parts in ``Catalog/pieces``.
    var pieces: Range<Int>
    var packedSize: Int
    /// Stored (method 0): its packed bytes are its data.
    var isStored: Bool
    /// The decoder's parameters.
    var dictionarySize: Int
    var extendedDistances: Bool
    var solid: Bool
    /// The compression, when the data can't be decoded (an unknown algorithm, a dictionary past 64 GiB), or `nil`.
    var unsupported: RarCompression?
    var isEncrypted: Bool
    /// A link or a copy: no data of its own.
    var isRedirection: Bool
    /// Whether it has packed data to read (a file that isn't empty, a link, or a copy has none).
    var hasData: Bool { packedSize > 0 }
}

/// The archive's entries and their data, from every volume's headers.
struct Catalog: Sendable {
    private(set) var records: [EntryRecord] = []
    /// Every entry's path (and link target) bytes, end to end.
    private(set) var names: [UInt8] = []
    private(set) var pieces: [Piece] = []
    /// The split parts' packed checksums.
    private(set) var checks: [Piece.Check] = []
    /// BLAKE2sp hashes, 32 bytes each.
    private(set) var hashes: [UInt8] = []
    private(set) var rare: [RareFields] = []
    /// The archive comment's header (a `CMT` service header), if there's one: its name, pieces, and hash are in the
    /// arrays above, but it isn't an entry.
    private(set) var comment: EntryRecord?
    /// How many service headers this reader skips (`QO`, `RR`, `ACL`, `STM`, …).
    private(set) var skippedServices = 0

    var count: Int { records.count }

    init() {}

    /// Joins the volumes' headers into entries (each volume's headers read again, given to the catalog as they're
    /// read): a file split across volumes is one entry, its parts in order.
    init(_ volumes: [OpenedVolume]) throws(RarError) {
        var builder = CatalogBuilder(volumes: volumes)
        var headers = 0, nameBytes = 0
        for volume in volumes {
            headers += volume.headers.fileCount
            nameBytes += volume.headers.nameBytes
        }
        builder.catalog.reserve(entries: headers, nameBytes: nameBytes, volumes: volumes.count)
        for (index, volume) in volumes.enumerated() {
            _ = try HeaderParser.volume(volume.file.bytes, index: index, into: &builder)
        }
        try builder.finish()
        self = builder.catalog
    }

    private mutating func reserve(entries: Int, nameBytes: Int, volumes: Int) {
        records.reserveCapacity(entries)
        pieces.reserveCapacity(entries)
        names.reserveCapacity(nameBytes)
        // A packed checksum per part before a volume's end: at most one split header crosses each boundary.
        checks.reserveCapacity(max(volumes - 1, 0))
        hashesReservation = entries * 32
    }

    /// The hashes' room, taken on the first hash (an archive has a hash for every file or for none, mostly).
    private var hashesReservation = 0

    /// A catalog of one record of `other`'s (the comment's data, read as a file): the arrays shared.
    init(single record: EntryRecord, of other: Catalog) {
        self = other
        records = [record]
        comment = nil
    }

    // MARK: Reading records

    func entry(_ index: Int) -> RarEntry {
        entry(records[index], index: index)
    }

    func entry(_ record: EntryRecord, index: Int) -> RarEntry {
        let rare = record.rare >= 0 ? rare[Int(record.rare)] : nil
        let host: RarEntry.HostSystem = switch record.hostOS {
        case 0: .windows
        case 1: .unix
        default: .other(UInt64(record.hostOS))
        }
        let hash = digest(record)
        return RarEntry(
            index: index, path: path(record), kind: record.kind, size: size(record), packedSize: UInt64(record.packedSize),
            crc: hash == nil && record.flags.contains(.hasCRC) ? record.crc : nil, hash: hash,
            modificationTime: modificationTime(record), creationTime: rare?.creation, accessTime: rare?.access,
            attributes: record.attributes, host: host, isEncrypted: record.flags.contains(.encrypted),
            isSolid: record.compression & 0x40 != 0, method: Int((record.compression >> 7) & 7),
            dictionarySize: Self.dictionary(record).size, linkTarget: linkTarget(record), version: rare?.version,
            owner: rare?.owner
        )
    }

    func kind(_ index: Int) -> RarEntry.Kind { records[index].kind }

    func size(_ index: Int) -> UInt64? { size(records[index]) }

    func size(_ record: EntryRecord) -> UInt64? {
        record.flags.contains(.hasSize) ? record.size : nil
    }

    func version(_ index: Int) -> UInt64? {
        let rare = records[index].rare
        return rare >= 0 ? self.rare[Int(rare)].version : nil
    }

    func modificationTime(_ record: EntryRecord) -> Timestamp? {
        guard record.flags.contains(.hasModification) else { return nil }
        return Timestamp(seconds: record.modificationSeconds, nanoseconds: record.modificationNanoseconds)
    }

    func times(_ index: Int) -> EntryTimes {
        let record = records[index]
        let rare = record.rare >= 0 ? rare[Int(record.rare)] : nil
        return EntryTimes(modification: modificationTime(record), creation: rare?.creation, access: rare?.access)
    }

    func path(_ index: Int) -> String { path(records[index]) }

    func path(_ record: EntryRecord) -> String {
        String(decoding: names[record.name..<(record.name + Int(record.nameCount))], as: UTF8.self)
    }

    /// Calls `body` with an entry's path bytes.
    func withPath<R, E: Error>(_ index: Int, _ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        let record = records[index]
        return try body(names.span.bytes.extracting(record.name..<(record.name + Int(record.nameCount))))
    }

    /// Whether an entry's path is `bytes`.
    func pathEquals(_ index: Int, _ bytes: RawSpan) -> Bool {
        withPath(index) { path in path.bytesEqual(bytes) }
    }

    func linkTarget(_ index: Int) -> String? { linkTarget(records[index]) }

    func linkTarget(_ record: EntryRecord) -> String? {
        guard record.redirection != 0 else { return nil }
        let start = record.name + Int(record.nameCount)
        return String(decoding: names[start..<(start + Int(record.targetCount))], as: UTF8.self)
    }

    /// An entry's BLAKE2sp hash, if it has one.
    func digest(_ record: EntryRecord) -> Digest32? {
        guard record.hash >= 0 else { return nil }
        return Digest32(copying: hashes.span.bytes.extracting((Int(record.hash) * 32)..<(Int(record.hash) * 32 + 32)))
    }

    /// An entry's expected checksums: its BLAKE2sp hash if it has one, else its CRC-32.
    func checksum(_ record: EntryRecord) -> (crc: UInt32?, hash: Digest32?) {
        if let digest = digest(record) { return (nil, digest) }
        return (record.flags.contains(.hasCRC) ? record.crc : nil, nil)
    }

    func encryption(_ record: EntryRecord) -> EncryptionParameters? {
        record.rare >= 0 ? rare[Int(record.rare)].encryption : nil
    }

    func data(_ index: Int) -> EntryData { data(records[index]) }

    func data(_ record: EntryRecord) -> EntryData {
        let dictionary = Self.dictionary(record)
        return EntryData(
            pieces: record.pieceStart..<(record.pieceStart + Int(record.pieceCount)), packedSize: record.packedSize,
            isStored: (record.compression >> 7) & 7 == 0, dictionarySize: Int(clamping: dictionary.size),
            extendedDistances: dictionary.extendedDistances, solid: record.compression & 0x40 != 0,
            unsupported: dictionary.unsupported, isEncrypted: record.flags.contains(.encrypted), isRedirection: record.redirection != 0
        )
    }

    /// The dictionary a record's compression information gives (0 for a directory), and the compression when it can't
    /// be decoded (BytesCompression's `RAR5Parameters` reads it).
    static func dictionary(_ record: EntryRecord) -> (size: UInt64, extendedDistances: Bool, unsupported: RarCompression?) {
        let compression = UInt64(record.compression)
        if compression & 0x3F > 1 { return (0, false, RarCompression(information: compression)) }
        guard !record.flags.contains(.directory) else { return (0, false, nil) }
        do throws(BytesError) {
            // RAR7's header over RAR5's algorithm (appended to a RAR5 solid stream) has 64 distance codes.
            let parameters = try RAR5Parameters(compressionInfo: compression)
            return (UInt64(parameters.dictionarySize), parameters.algorithm == .rar7, nil)
        } catch {
            // Past unrar's `UNPACK_MAX_DICT`, 64 GiB.
            return (RAR5Parameters.dictionarySize(compressionInfo: compression), false, RarCompression(information: compression))
        }
    }

    /// The memory the catalog holds: its arrays' capacities (what opening an archive keeps per entry).
    var footprint: Int {
        records.capacity * MemoryLayout<EntryRecord>.stride + names.capacity + pieces.capacity * MemoryLayout<Piece>.stride
            + checks.capacity * MemoryLayout<Piece.Check>.stride + hashes.capacity + rare.capacity * MemoryLayout<RareFields>.stride
    }

    // MARK: Adding entries

    /// Adds one entry made of `parts` (one header, or a split file's headers in volume order), its bytes in `volumes`.
    fileprivate mutating func add(_ parts: [FileHeader], volumes: [OpenedVolume]) throws(RarError) {
        let first = parts[0], last = parts[parts.count - 1]
        // What a skipped service header added is taken back.
        let marks = (names: names.count, pieces: pieces.count, checks: checks.count, hashes: hashes.count, rare: rare.count)
        let pieceStart = pieces.count
        var packedSize = 0
        for (index, part) in parts.enumerated() where parts.count > 1 || !part.data.isEmpty {
            // Every part but the last records its own packed data's checksum in its header.
            var check: Int32 = -1
            if index < parts.count - 1 {
                if let blake = part.blake2sp {
                    check = Int32(checks.count)
                    let file = volumes[part.volume].file
                    checks.append(.blake2sp(Digest32(copying: file.bytes.extracting(blake))))
                } else if let crc = part.crc {
                    check = Int32(checks.count)
                    checks.append(.crc(crc))
                }
            }
            pieces.append(Piece(volume: Int32(part.volume), check: check, range: part.data))
            packedSize += part.data.count
        }
        // The name and the compression from the first part; the checksum and metadata from the last (unrar reads the
        // last header it merged).
        let name = names.count
        let firstFile = volumes[first.volume].file, lastFile = volumes[last.volume].file
        Self.appendPath(firstFile.bytes.extracting(first.name), windows: first.hostOS == 0, into: &names)
        if let version = last.version { names.append(contentsOf: ";\(version)".utf8) }
        let nameCount = names.count - name
        var redirectionType: UInt8 = 0
        if let redirection = first.redirection {
            // Never 0 (the header reader drops a record of type 0).
            redirectionType = UInt8(clamping: redirection.type)
            Self.appendTarget(firstFile.bytes.extracting(redirection.target), kind: redirection.kind, into: &names)
        }
        let kind: RarEntry.Kind = switch first.redirection?.kind {
        case .unixSymbolicLink?, .windowsSymbolicLink?, .junction?: .symbolicLink
        case .hardLink?: .hardLink
        case .fileCopy?: .fileCopy
        case nil: first.isDirectory ? .directory : .file
        }
        var hash: Int32 = -1
        if let range = last.blake2sp {
            guard hashes.count / 32 < Int(Int32.max) else { throw .invalidHeader("archive (too many entries)") }
            hash = Int32(hashes.count / 32)
            if hashes.capacity == 0 { hashes.reserveCapacity(hashesReservation) }
            hashes.append(copying: lastFile.bytes.extracting(range))
        }
        var rareIndex: Int32 = -1
        let fields = RareFields(
            creation: last.times.creation, access: last.times.access, version: last.version, owner: last.owner, encryption: first.encryption
        )
        if fields.creation != nil || fields.access != nil || fields.version != nil || fields.owner != nil || fields.encryption != nil {
            guard rare.count < Int(Int32.max) else { throw .invalidHeader("archive (too many entries)") }
            rareIndex = Int32(rare.count)
            rare.append(fields)
        }
        var flags: EntryRecord.Flags = []
        let size: UInt64
        if first.isDirectory {
            flags.insert(.hasSize)
            size = 0
        } else if let unpacked = first.unpackedSize {
            flags.insert(.hasSize)
            size = unpacked
        } else {
            size = 0
        }
        if last.crc != nil { flags.insert(.hasCRC) }
        if last.times.modification != nil { flags.insert(.hasModification) }
        if first.isDirectory { flags.insert(.directory) }
        if first.encryption != nil { flags.insert(.encrypted) }
        let record = EntryRecord(
            name: name, size: size, packedSize: packedSize, attributes: last.attributes,
            modificationSeconds: last.times.modification?.seconds ?? 0, pieceStart: pieceStart, nameCount: UInt32(nameCount),
            targetCount: UInt32(names.count - name - nameCount), compression: UInt32(truncatingIfNeeded: first.compression),
            modificationNanoseconds: last.times.modification?.nanoseconds ?? 0, crc: last.crc ?? 0,
            pieceCount: Int32(pieces.count - pieceStart), hash: hash, rare: rareIndex, flags: flags, kind: kind,
            redirection: redirectionType, hostOS: UInt8(clamping: first.hostOS)
        )
        if first.isService {
            // The archive comment: the first `CMT` service header. Other services (quick open, recovery, NTFS streams
            // and ACLs) are skipped, and what they added taken back.
            let isComment = nameCount == 3 && names[name] == 0x43 && names[name + 1] == 0x4D && names[name + 2] == 0x54
            if comment == nil, isComment {
                comment = record
            } else {
                skippedServices += 1
                names.removeSubrange(marks.names...)
                pieces.removeSubrange(marks.pieces...)
                checks.removeSubrange(marks.checks...)
                hashes.removeSubrange(marks.hashes...)
                rare.removeSubrange(marks.rare...)
            }
            return
        }
        records.append(record)
    }

    /// A stored name as a path, appended: ended at a NUL or the first sequence that isn't UTF-8 (unrar's `UtfToWide` on
    /// macOS); a Windows name's `\` made `_`.
    static func appendPath(_ name: RawSpan, windows: Bool, into names: inout [UInt8]) {
        let start = names.count
        append(name, into: &names)
        if windows {
            for index in start..<names.count where names[index] == UInt8(ascii: "\\") {
                names[index] = UInt8(ascii: "_")
            }
        }
    }

    /// A redirection's target as a path, appended: a Windows link's or junction's converted as unrar does on Unix (a
    /// leading `\??\` or `/??/` dropped, `\` made `/`).
    static func appendTarget(_ target: RawSpan, kind: Redirection.Kind?, into names: inout [UInt8]) {
        let start = names.count
        append(target, into: &names)
        guard kind == .windowsSymbolicLink || kind == .junction else { return }
        let count = names.count - start
        if count >= 4, names[start + 1] == UInt8(ascii: "?"), names[start + 2] == UInt8(ascii: "?"),
           names[start] == names[start + 3], names[start] == UInt8(ascii: "\\") || names[start] == UInt8(ascii: "/") {
            names.removeSubrange(start..<(start + 4))
        }
        for index in start..<names.count where names[index] == UInt8(ascii: "\\") {
            names[index] = UInt8(ascii: "/")
        }
    }

    /// `bytes` up to a NUL and then their valid UTF-8 prefix (what Swift's decoder accepts: an overlong form, a
    /// surrogate, or a code point past U+10FFFF ends them, as unrar's `UtfToWide` stops), appended.
    private static func append(_ bytes: RawSpan, into names: inout [UInt8]) {
        let end = bytes.firstByteOffset { $0.matching(0) } ?? bytes.byteCount
        let name = bytes.extracting(0..<end)
        names.append(copying: name.extracting(0..<name.utf8ValidPrefixByteCount))
    }
}

/// Builds a catalog from the volumes' headers as they're read again.
private struct CatalogBuilder: HeaderVisitor {
    var catalog = Catalog()
    let volumes: [OpenedVolume]
    /// A split file's parts so far.
    private var open: [FileHeader] = []
    /// One header, as `add` takes it.
    private var single: [FileHeader] = []

    init(volumes: [OpenedVolume]) {
        self.volumes = volumes
    }

    mutating func visit(_ header: FileHeader) throws(RarError) {
        // A volume's own service headers (quick open, recovery) may come between a split file's parts.
        if header.isUnsplitService {
            try add(header)
            return
        }
        if header.splitBefore {
            // Continues the file the previous volume left open (`VolumeSet.check` made sure of it for volumes after
            // the first; a split-before header anywhere else is damage).
            let previous = open.last.map { volumes[$0.volume].file }, current = volumes[header.volume].file
            guard let last = open.last, last.splitAfter, last.isService == header.isService, last.volume != header.volume,
                  let previous, previous.bytes.extracting(last.name).bytesEqual(current.bytes.extracting(header.name))
            else {
                throw .invalidHeader("file header of '\(name(header))' (continues nothing)")
            }
            open.append(header)
        } else {
            guard open.isEmpty else { throw .invalidHeader("file header of '\(name(open[0]))' (its next part is missing)") }
            if !header.splitAfter {
                try add(header)
                return
            }
            open.append(header)
        }
        if !header.splitAfter {
            try catalog.add(open, volumes: volumes)
            open.removeAll(keepingCapacity: true)
        }
    }

    private mutating func add(_ header: FileHeader) throws(RarError) {
        single.removeAll(keepingCapacity: true)
        single.append(header)
        try catalog.add(single, volumes: volumes)
    }

    /// A file split after the last volume: its next part isn't there.
    func finish() throws(RarError) {
        if let first = open.first { throw .truncated("'\(name(first))' (its next volume)") }
    }

    private func name(_ header: FileHeader) -> String {
        String(decoding: volumes[header.volume].name(of: header), as: UTF8.self)
    }
}

/// Paths as unrar makes them on Unix: an entry's name, and a hard link's or file copy's target.
enum RarPaths {
    /// Where unrar's `ConvertPath` starts the path on Unix (its only separator `/`, no drive letters): past the last
    /// `/../` (or a final `/..`), then past a `//server/share/` prefix and leading runs of `.` and `/`, repeatedly.
    /// What's left is what unrar extracts to (`d/../a` is `a`, not `d/a`).
    static func convertedStart(_ bytes: RawSpan) -> Int {
        let count = bytes.byteCount
        func at(_ index: Int) -> UInt8 { index < count ? bytes.load(fromByteOffset: index, as: UInt8.self) : 0 }
        let slash = UInt8(ascii: "/"), dot = UInt8(ascii: ".")
        var start = 0
        var index = 0
        while index < count {
            if at(index) == slash, at(index + 1) == dot, at(index + 2) == dot, at(index + 3) == slash || index + 3 == count {
                start = index + 3 == count ? count : index + 4
            }
            index += 1
        }
        while start < count {
            var next = start
            if at(next) == slash, at(next + 1) == slash {
                var slashes = 0
                var scan = next + 2
                while scan < count {
                    if at(scan) == slash {
                        slashes += 1
                        if slashes == 2 {
                            next = scan + 1
                            break
                        }
                    }
                    scan += 1
                }
            }
            var scan = next
            while scan < count {
                if at(scan) == slash {
                    next = scan + 1
                } else if at(scan) != dot {
                    break
                }
                scan += 1
            }
            if next == start { break }
            start = next
        }
        return start
    }

    /// Whether the bytes `ConvertPath` removed are only `./` steps (nothing worth reporting).
    static func removedOnlyCurrentDirectories(_ bytes: RawSpan, upTo start: Int) -> Bool {
        var index = 0
        while index < start {
            guard index + 1 < start, bytes.load(fromByteOffset: index, as: UInt8.self) == UInt8(ascii: "."),
                  bytes.load(fromByteOffset: index + 1, as: UInt8.self) == UInt8(ascii: "/")
            else { return false }
            index += 2
        }
        return true
    }

    /// A hard link's or file copy's target as unrar resolves it (`SlashToNative`: every `\` a `/`, whatever the host;
    /// then `ConvertPath`), then cleaned as an entry's name is: the destination path it names, or `nil` if nothing's
    /// left.
    static func target(_ text: String) -> [UInt8]? {
        var bytes = Array(text.utf8)
        for index in bytes.indices where bytes[index] == UInt8(ascii: "\\") {
            bytes[index] = UInt8(ascii: "/")
        }
        return destination(bytes.span.bytes)
    }

    /// An entry's name as unrar converts it (`ConvertPath`), then cleaned by Disk (empty and `.` components): its path in
    /// the destination, or `nil` if nothing's left.
    static func destination(_ bytes: RawSpan) -> [UInt8]? {
        let start = convertedStart(bytes)
        let rest = bytes.extracting(start..<bytes.byteCount)
        var output = [UInt8](repeating: 0, count: rest.byteCount)
        let sanitized: EntryPath.Sanitized
        do throws(DiskError) {
            sanitized = try output.withOutputRawSpan(overwritingFrom: 0) { span throws(DiskError) in
                try EntryPath.sanitize(rest, into: &span)
            }
        } catch {
            return nil
        }
        guard sanitized.count > 0 else { return nil }
        output.removeLast(output.count - sanitized.count)
        return output
    }
}
