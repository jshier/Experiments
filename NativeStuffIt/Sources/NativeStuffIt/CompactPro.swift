import Bytes
import BytesMacros

/// Compact Pro's container (Bill Goodman's Compactor and Compact Pro, 1990 on; `.cpt`, and `.sea` for its Mac self-extractors, whose
/// data fork is the archive alone): an 8-byte header, the forks' data, and at the end a directory of every file and folder.
///
///     header:     1(1) volume(1) set(2) directoryOffset(4)
///     directory:  CRC(4) count(2) commentLength(1) comment, then the entries (the CRC is of everything after it)
///     file:       nameLength(1) name volume(1) dataOffset(4) type(4) creator(4) created(4) modified(4) finderFlags(2) CRC(4)
///                 flags(2) rsrcSize(4) dataSize(4) rsrcPacked(4) dataPacked(4)
///     folder:     nameLength|0x80(1) name count(2), of everything in it, its folders' contents included
///
/// A file's resource fork's data comes first, its data fork's after it. Both CRCs are CRC-32s without the final inversion, a file's
/// one for both its forks, in that order.
///
/// Written from The Unarchiver's wiki ("CompactProSpecs") and checked against 185 archives of 1990 to 1996.
enum CompactPro {
    /// The first byte of every archive: all the signature there is.
    static let marker: UInt8 = 1

    @BinaryRecord(.bigEndian)
    struct ArchiveHeader {
        @Field(Byte.self) var marker: UInt8
        /// 1, or its place in a set.
        @Field(Byte.self) var volume: UInt8
        var set: Padding<2>
        @Field(Byte4.self) var directoryOffset: UInt32
    }

    @BinaryRecord(.bigEndian)
    struct DirectoryHeader {
        @Field(Byte4.self) var crc: UInt32
        @Field(Byte2.self) var count: UInt16
        @Field(Byte.self) var commentLength: UInt8
    }

    /// A file's entry, after its name.
    @BinaryRecord(.bigEndian)
    struct FileHeader {
        @Field(Byte.self) var volume: UInt8
        @Field(Byte4.self) var dataOffset: UInt32
        @Field(Byte4.self) var type: UInt32
        @Field(Byte4.self) var creator: UInt32
        @Field(Byte4.self) var created: UInt32
        @Field(Byte4.self) var modified: UInt32
        @Field(Byte2.self) var finderFlags: UInt16
        @Field(Byte4.self) var crc: UInt32
        @Field(Byte2.self) var flags: UInt16
        @Field(Byte4.self) var resourceSize: UInt32
        @Field(Byte4.self) var dataSize: UInt32
        @Field(Byte4.self) var resourcePacked: UInt32
        @Field(Byte4.self) var dataPacked: UInt32
    }

    /// A file's flags. (0x08 is set on some files, for no reason seen: they read as the others do.)
    enum Flags {
        static let encrypted: UInt16 = 1
        static let resourceForkLZH: UInt16 = 2
        static let dataForkLZH: UInt16 = 4
    }

    /// An archive's directory: where it starts, its entries' bytes and how many there are, its CRC checked.
    struct Directory {
        var start: Int
        var entries: Range<Int>
        var count: Int
        var volume: UInt8
    }

    /// Whether the archive at `base` could be one, from its first bytes alone: it starts as one does, and its directory would lie
    /// within its `size` bytes.
    static func isPlausible(_ bytes: RawSpan, base: Int = 0, size: Int) -> Bool {
        guard let header = try? bytes.read(ArchiveHeader.self, at: base), header.marker == marker else { return false }
        let offset = Int(header.directoryOffset)
        return offset >= ArchiveHeader.byteCount && offset < size
    }

    /// The directory of the archive at `base`: with so little a signature, what its CRC covers is what says it's an archive.
    ///
    /// - Throws: ``StuffItError/truncated(_:)`` for one going on past the end of `bytes` (a cut archive's: it's the last thing in
    ///   the file); ``StuffItError/invalidHeader(_:)`` if its CRC doesn't match.
    static func directory(_ bytes: RawSpan, base: Int) throws(StuffItError) -> Directory {
        try rethrowing(as: { $0 == .checksumMismatch ? StuffItError.invalidHeader("Compact Pro directory") : .truncated("the Compact Pro directory") }) { () throws(BytesError) in
            let header = try bytes.read(ArchiveHeader.self, at: base)
            var reader = try AlignedBytesReader(bytes, atByteOffset: base + Int(header.directoryOffset))
            let directory = try reader.read(DirectoryHeader.self)
            let covered = reader.byteOffset - 3
            try reader.skip(byteCount: Int(directory.commentLength))
            let start = reader.byteOffset
            for _ in 0..<directory.count {
                let length = try reader.read(UInt8.self)
                try reader.skip(byteCount: Int(length & 0x7F) + (length & 0x80 == 0 ? FileHeader.byteCount : 2))
            }
            guard ~CRC32.checksum(bytes.extracting(covered..<reader.byteOffset)) == directory.crc else { throw .checksumMismatch }
            return Directory(start: covered - 4, entries: start..<reader.byteOffset, count: Int(directory.count), volume: header.volume)
        }
    }

    /// `error`, met reading the directory of a file that says it's `volume`, adding what else it may be: a set's directory is in one of its
    /// volumes. (Damage can say so too, so it stays what it was.)
    static func mayBeSetMember(_ volume: UInt8, _ error: StuffItError) -> StuffItError {
        let what = "Compact Pro directory (or this is volume \(volume) of a set, which isn't supported)"
        return if case .truncated = error { .truncated("the \(what)") } else { .invalidHeader(what) }
    }

    /// Whether `bytes`, a whole file, are an archive.
    static func isArchive(_ bytes: RawSpan) -> Bool {
        isPlausible(bytes, size: bytes.byteCount) && (try? directory(bytes, base: 0)) != nil
    }

    /// Reads every entry of `directory`. Sets of volumes aren't joined (no description or sample of one is known): forks that aren't
    /// wholly in this volume are marked (``StuffItFork/isElsewhere``), and refused when read.
    ///
    /// - Throws: ``StuffItError/truncated(_:)`` if `directory` isn't `bytes`'s.
    static func catalog(_ bytes: RawSpan, _ directory: Directory, base: Int) throws(StuffItError) -> [Record] {
        var records: [Record] = []
        // No more than there's room for: the directory's walk found each of them.
        records.reserveCapacity(directory.count)
        var folders: [(record: Int32, end: Int)] = []
        var isSet = directory.volume != 1
        var offset = directory.entries.lowerBound
        for index in 0..<directory.count {
            while let folder = folders.last, folder.end <= index { folders.removeLast() }
            let parent = folders.last?.record ?? -1
            let length = bytes.byte(at: offset)
            let nameCount = Int(length & 0x7F)
            let nameStart = offset + 1
            offset = nameStart + nameCount
            var record = Record(
                parent: parent, isDirectory: length & 0x80 != 0, isEncrypted: false, nameStart: nameStart, nameCount: nameCount,
                type: 0, creator: 0, finderFlags: 0, created: 0, modified: 0
            )
            // Read where the directory's walk was: neither can fail.
            try rethrowing(as: { _ in StuffItError.truncated("the directory") }) { () throws(BytesError) in
                if record.isDirectory {
                    let count = try Int(bytes.read(Byte2.self, .bigEndian, at: offset))
                    offset += 2
                    // Within the folder it's in.
                    folders.append((Int32(index), min(index + 1 + count, folders.last?.end ?? .max)))
                } else {
                    let header = try bytes.read(FileHeader.self, at: offset)
                    offset += FileHeader.byteCount
                    isSet = isSet || header.volume != 1
                    set(&record, from: header, base: base)
                    if header.volume != directory.volume { mark(&record) { _ in true } }
                }
            }
            records.append(record)
        }
        // In a set, a fork that would go on into the directory goes on in the next volume.
        if isSet {
            for index in records.indices where !records[index].isDirectory {
                mark(&records[index]) { $0.offset + $0.packedSize > directory.start }
            }
        }
        return records
    }

    /// Marks a file's forks that have bytes and `isElsewhere` says aren't here.
    private static func mark(_ record: inout Record, where isElsewhere: (StuffItFork) -> Bool) {
        for fork in [\Record.resourceFork, \.dataFork] {
            if let stored = record[keyPath: fork], stored.size > 0, isElsewhere(stored) { record[keyPath: fork]?.isElsewhere = true }
        }
    }

    /// A file's fields. The data fork always, perhaps empty; the resource fork only with bytes.
    private static func set(_ record: inout Record, from header: FileHeader, base: Int) {
        record.isEncrypted = header.flags & Flags.encrypted != 0
        record.type = header.type
        record.creator = header.creator
        record.finderFlags = header.finderFlags
        record.created = UInt64(header.created)
        record.modified = UInt64(header.modified)
        func fork(size: UInt32, packed: UInt32, isLZH: Bool, offset: Int) -> StuffItFork {
            var fork = StuffItFork(
                size: Int(size), packedSize: Int(packed), method: isLZH ? .compactPro : .compactProRuns, crc: 0, isEncrypted: record.isEncrypted,
                offset: offset
            )
            fork.fileCRC = ~header.crc
            return fork
        }
        // 32-bit fields: no overflow in an `Int`.
        let start = base + Int(header.dataOffset)
        if header.resourceSize != 0 {
            record.resourceFork = fork(
                size: header.resourceSize, packed: header.resourcePacked, isLZH: header.flags & Flags.resourceForkLZH != 0, offset: start
            )
        }
        record.dataFork = fork(
            size: header.dataSize, packed: header.dataPacked, isLZH: header.flags & Flags.dataForkLZH != 0, offset: start + Int(header.resourcePacked)
        )
    }
}
