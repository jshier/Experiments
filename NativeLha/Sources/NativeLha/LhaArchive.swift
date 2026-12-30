import Bytes
import BytesAsync
import BytesCompression
public import Disk

/// An LHA archive (`.lzh`, `.lha`, LArc's `.lzs`): its entries, read from their headers when it's opened, extracted,
/// verified, or read.
///
/// ```swift
/// let archive = try LhaArchive(path: "FONTS.LZH")
/// let summary = try await archive.extract(to: "FONTS")
/// ```
///
/// Reads header levels 0–3 of the DOS, Windows, Unix, Amiga, Mac, OS/2, X68000, and Atari writers, and archives behind a
/// self-extractor's program. Methods: `-lh0-`, `-lh1-`, `-lh4-` to `-lh7-`, `-lhx-`, LHARK's `-lh7-`, `-lzs-`, `-lz4-`,
/// `-lz5-`, `-pm0-`; a file of another (`-lh2-`, `-lh3-`, `-pm1-`, `-pm2-`) fails alone, as
/// ``LhaError/unsupportedMethod(_:_:)``.
///
/// **Names** say nothing about their encoding: see `LhaNameEncoding`. **Dates** of levels 0 and 1 are local times, as
/// MS-DOS's.
///
/// **Damage.** A header that doesn't check ends the archive (nothing says where the next one is): the entries before it are
/// there, and ``damage`` says where it is. So does anything after an entry that is neither a header nor an end: a 0 byte, the
/// file's end, or CP/M's padding.
public struct LhaArchive: Sendable {
    public let path: FilePath
    let file: MappedFile
    let records: [Record]
    /// Every entry's path, link target, and comment, in UTF-8.
    let names: [UInt8]
    let macFiles: [MacFile]
    /// Why reading the headers stopped before the archive's end, if it did.
    public let damage: LhaError?
    /// Where the entries end in the file, and whether a byte there says so, as every tool writes it: without one, an archive
    /// whose last bytes are missing reads as whole when they're whole entries.
    public let end: Int
    public let isEndMarked: Bool

    /// Opens the archive at `path`: the file mapped, its headers read.
    ///
    /// An archive after a self-extractor's program is looked for only in what is one: a program by its first bytes (MS-DOS's,
    /// Windows', the Amiga's) or by its name.
    ///
    /// - Throws: ``LhaError/notAnArchive``; ``LhaError/invalidHeader(_:)`` if the first header is damaged;
    ///   ``LhaError/disk(_:)`` if the file can't be read.
    public init(path: FilePath) throws(LhaError) {
        try self.init(path: path, nameEncoding: .automatic)
    }

    /// ``init(path:)`` for a file the caller mapped (a split one's parts, joined), named `path`.
    public init(file: MappedFile, path: FilePath) throws(LhaError) {
        try self.init(file: file, path: path, nameEncoding: .automatic)
    }

    /// ``init(path:)``, reading names as `nameEncoding` says.
    package init(path: FilePath, nameEncoding: LhaNameEncoding) throws(LhaError) {
        try self.init(file: rethrowing(as: LhaError.disk) { () throws(DiskError) in try MappedFile(path: path) }, path: path, nameEncoding: nameEncoding)
    }

    private init(file: MappedFile, path: FilePath, nameEncoding: LhaNameEncoding) throws(LhaError) {
        var start = 0
        if !HeaderWalker.looksLikeHeader(file.bytes, at: 0) {
            guard SelfExtractor.isProgram(file.bytes, named: path), let found = SelfExtractor.archiveStart(file.bytes) else { throw .notAnArchive }
            start = found
        }
        try self.init(file: file, range: start..<file.count, path: path, nameEncoding: nameEncoding)
    }

    /// Opens the archive in `range` of a mapped file (inside another container).
    ///
    /// - Precondition: `range` is within the file.
    package init(file: MappedFile, range: Range<Int>, path: FilePath, nameEncoding: LhaNameEncoding = .automatic) throws(LhaError) {
        precondition(range.lowerBound >= 0 && range.upperBound <= file.count, "a range outside the mapping")
        self.path = path
        self.file = file
        // Bounds end where the archive does; offsets are the mapping's.
        let bytes = file.bytes.extracting(..<range.upperBound)
        guard HeaderWalker.looksLikeHeader(bytes, at: range.lowerBound) else { throw .notAnArchive }

        // Once to count and to see how the names are encoded, then again to keep them: two allocations, of the size needed.
        var damage: LhaError?
        var evidence = CodePage932.Evidence()
        var capacity = 0, count = 0
        var walker = HeaderWalker(bytes, from: range.lowerBound)
        while true {
            do throws(LhaError) {
                guard let header = try walker.next() else { break }
                capacity += NameDecoder.capacity(header, in: bytes)
                NameDecoder.addEvidence(header, in: bytes, to: &evidence)
                count += 1
            } catch {
                if count == 0 { throw error }
                damage = error
                break
            }
        }
        end = walker.position
        isEndMarked = damage == nil && walker.position < bytes.byteCount
        var decoder = NameDecoder(encoding: nameEncoding)
        decoder.isJapanese = evidence.isLikely
        var records: [Record] = []
        records.reserveCapacity(count)
        var names: [UInt8] = []
        names.reserveCapacity(capacity)
        var macFiles: [MacFile] = []
        var heads = HeadReader()
        var dosTimes = DOSTimeConverter()
        var unnamed = 0
        walker = HeaderWalker(bytes, from: range.lowerBound)
        while records.count < count, let header = try walker.next() {
            var record = Self.record(header, in: bytes, decoder: decoder, dosTimes: &dosTimes, unnamed: &unnamed, names: &names)
            if record.kind != .file, record.isTruncated, damage == nil {
                // Its data (which it shouldn't have) runs past the end, and with it whatever followed.
                damage = .truncated("the data after '\(String(decoding: names[record.path], as: UTF8.self))', entry \(records.count + 1)")
            }
            if MacFile.isPossible(header, kind: record.kind), let mac = heads.macFile(record, name: header.name, in: bytes) {
                record.mac = Int32(macFiles.count)
                if header.unixTime != 0, let stated = record.modified, let local = mac.modified {
                    // The entry's date is in UTC, MacBinary's in the time of a Mac somewhere: the one says where the other was.
                    record.created = mac.created.map { Timestamp(seconds: $0.seconds + stated.seconds - local.seconds, nanoseconds: 0) }
                } else {
                    record.modified = mac.modified ?? record.modified
                    record.created = mac.created ?? record.created
                }
                macFiles.append(mac)
            }
            records.append(record)
        }
        self.records = records
        self.names = names
        self.macFiles = macFiles
        self.damage = damage
    }

    /// Makes an entry's record, its path, target, and comment added to `names`.
    private static func record(
        _ header: RawHeader, in bytes: RawSpan, decoder: NameDecoder, dosTimes: inout DOSTimeConverter, unnamed: inout Int,
        names: inout [UInt8]
    ) -> Record {
        var record = Record(
            method: header.method, coding: header.coding,
            payload: min(header.payload.lowerBound, bytes.byteCount)..<min(header.payload.upperBound, bytes.byteCount),
            packedSize: header.payload.count, size: header.size, crc: header.crc, mode: header.mode
        )
        let start = names.count
        decoder.appendPath(header, in: bytes, to: &names)
        var end = names.count
        if header.method == .directory {
            record.kind = .directory
            // A link: `name|target`, wherever the writer cut it into folder and name.
            if let mode = header.mode, UnixMode.type(UInt32(mode)) == UnixMode.symbolicLink,
               let bar = names[start...].firstIndex(of: UInt8(ascii: "|")) {
                record.kind = .symbolicLink
                record.target = (bar + 1)..<names.count
                end = bar
            }
        }
        let clean = EntryPath.dropEmptyComponents(of: &names, in: start..<end)
        // A link's target stays after its path, whatever it is.
        if record.kind != .symbolicLink { names.removeSubrange(clean...) }
        record.path = start..<clean
        if record.kind == .file, header.size == 0, header.name.isEmpty, header.wideName.isEmpty, !record.path.isEmpty {
            // An Amiga LhA wrote folders as empty stored files without a name.
            record.kind = .directory
        } else if record.kind == .file, header.name.isEmpty && header.wideName.isEmpty || record.path.isEmpty {
            // Files without a name exist (Picasso96's archive on Aminet): they get one each, in their folder.
            unnamed += 1
            if !record.path.isEmpty { names.append(UInt8(ascii: "/")) }
            names.append(contentsOf: (unnamed == 1 ? "Untitled" : "Untitled \(unnamed)").utf8)
            record.path = start..<names.count
        }
        let comment = names.count
        decoder.appendComment(header, in: bytes, to: &names)
        record.comment = comment..<names.count

        if header.windowsModification != 0 {
            record.modified = Timestamp(windowsFileTime: header.windowsModification)
            if header.windowsCreation != 0 { record.created = Timestamp(windowsFileTime: header.windowsCreation) }
        } else if header.unixTime != 0 {
            record.modified = Timestamp(seconds: Int64(header.unixTime), nanoseconds: 0)
        } else {
            let date = UInt16(truncatingIfNeeded: header.dosTime >> 16), time = UInt16(truncatingIfNeeded: header.dosTime)
            // No month or no day: no date.
            if date >> 5 & 15 != 0, date & 31 != 0 {
                record.modified = Timestamp(seconds: dosTimes.time(dosDate: date, dosTime: time), nanoseconds: 0)
            }
        }
        return record
    }

    /// Every entry, in the archive's order.
    public var entries: LhaEntries { LhaEntries(archive: self) }

    /// Nothing to close: the mapping ends with the last copy of the archive.
    public func close() {}

    func path(of position: Int) -> String { text(records[position].path) }

    func text(_ range: Range<Int>) -> String { String(decoding: names[range], as: UTF8.self) }

    // MARK: Recognizing

    /// Whether `bytes`, a file's first, start an LHA archive: a header with a method's name and a level that exists, whose sum
    /// checks (levels 0 and 1, when `bytes` hold all of it).
    public static func hasMagic(_ bytes: RawSpan) -> Bool { hasHeader(bytes, at: 0) }

    static func hasHeader(_ bytes: RawSpan, at start: Int) -> Bool {
        guard HeaderWalker.looksLikeHeader(bytes, at: start) else { return false }
        let level = bytes.byte(at: start + 20), first = Int(bytes.byte(at: start)), second = bytes.byte(at: start + 1)
        switch level {
        case 0, 1:
            guard first >= 20, 22 + Int(bytes.byte(at: start + 21)) <= first + 2 else { return false }
            guard start + 2 + first <= bytes.byteCount else { return true }
            var sum: UInt8 = 0
            for offset in (start + 2)..<(start + 2 + first) { sum &+= bytes.byte(at: offset) }
            return sum == second
        case 2: return first | Int(second) << 8 >= 26
        default: return first == 4 && second == 0
        }
    }

    /// Whether `bytes` (a whole file) are a self-extractor: a program, by its first bytes, with an LHA archive after it.
    public static func isSelfExtractor(_ bytes: RawSpan) -> Bool {
        SelfExtractor.isProgram(bytes, named: nil) && SelfExtractor.archiveStart(bytes) != nil
    }
}

/// Self-extracting archives: MS-DOS's, Windows', the Amiga's, the Atari's, and the X68000's programs, each with the archive
/// after it. Nothing says where: the first header that is whole and checks does.
enum SelfExtractor {
    /// How far a program is searched, as lhasa's.
    static let maximumProgramSize = 256 << 10
    /// The names programs have where their first bytes don't say: MS-DOS's `.com`, the Amiga's, the X68000's, and the Atari's.
    static let extensions: Set<String> = ["exe", "com", "sfx", "run", "x", "tos", "ttp", "prg"]

    /// Whether a file is a program: MS-DOS's and Windows' (`MZ`), the Amiga's (a hunk header), or named as one.
    static func isProgram(_ bytes: RawSpan, named path: FilePath?) -> Bool {
        if bytes.hasPrefix(Byte2(ascii: "MZ")) { return true }
        if bytes.byteCount >= 4, (try? bytes.read(Byte4.self, .bigEndian, at: 0)) == 0x3F3 { return true }
        return path?.extension.map { extensions.contains($0.lowercased()) } ?? false
    }

    static func archiveStart(_ bytes: RawSpan) -> Int? {
        let end = min(bytes.byteCount - HeaderWalker.minimumHeaderSize, maximumProgramSize)
        var offset = 0
        // DECLHA's and the Amiga's LhASFX's programs hold a header of their own, which isn't the archive's.
        var skipsNext = false
        while offset < end {
            defer { offset += 1 }
            switch bytes.byte(at: offset) {
            case UInt8(ascii: "L"):
                let rest = bytes.extracting(offset...)
                if rest.hasPrefix("LHA-SFX") || rest.hasPrefix("LhASFX V1.2,") { skipsNext = true }
            default: break
            }
            guard bytes.byte(at: offset + 2) == UInt8(ascii: "-"), HeaderWalker.hasMethod(bytes, at: offset) else { continue }
            if skipsNext {
                skipsNext = false
                continue
            }
            // Levels 2 and 3 have no sum: a method's name in a program can look like one until it's read.
            var walker = HeaderWalker(bytes, from: offset)
            if LhaArchive.hasHeader(bytes, at: offset), (try? walker.next()) != nil { return offset }
        }
        return nil
    }
}
