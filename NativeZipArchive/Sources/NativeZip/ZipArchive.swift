public import Bytes
internal import BytesCompression
internal import BytesFoundation
import Disk
import Foundation
import Synchronization

// MARK: - Model

/// One entry of a zip archive's central directory.
public struct ZipEntry: Sendable {
    /// What an entry is, from its name and attributes.
    public enum Kind: Sendable {
        /// A regular file.
        case file
        /// A directory: a name ending in `/`, a Unix directory mode, or the MS-DOS directory attribute.
        case directory
        /// A symbolic link, whose contents are the link's destination.
        case symlink
    }

    /// The entry's name as stored, relative to the archive root. UTF-8 if it validates, otherwise code page 932 (Japanese) in an
    /// archive whose names are likely in it (`CodePage932.Evidence`), else code page 437.
    ///
    /// Made on each use (read it once where it's used repeatedly): extraction and verification read the name's bytes
    /// instead. An entry keeps its archive's mapping alive, as the archive does, until the last copy of either goes.
    public var path: String { name.string }
    /// The name: its bytes in the mapped central directory, or a converted copy.
    var name: Name
    /// What the entry is.
    public internal(set) var kind: Kind
    /// The compression method: see ``ZipArchive/Method``.
    public let method: UInt16
    /// The general purpose bit flags.
    public let flags: UInt16
    /// The CRC-32 of the uncompressed contents.
    public let crc32: UInt32
    /// The size of the compressed data in bytes (ZIP64-aware).
    public let compressedSize: UInt64
    /// The size of the uncompressed contents in bytes (ZIP64-aware).
    public let uncompressedSize: UInt64
    /// The offset of the entry's local file header from the start of the archive (ZIP64-aware).
    public internal(set) var localHeaderOffset: UInt64
    /// How the entry is encrypted, or `nil` if it isn't. For WinZip AES, ``method`` is the compression
    /// method recorded in the AES extra field, not 99.
    public let encryption: ZipEncryption?
    /// The Unix user ID from Info-ZIP's Unix extra fields, if recorded.
    public let ownerID: UInt32?
    /// The Unix group ID from Info-ZIP's Unix extra fields, if recorded.
    public let groupID: UInt32?
    /// The system that made the entry: the high byte of "version made by" (0 MS-DOS/FAT, 3 Unix, 10 NTFS
    /// as Windows writes it, 19 macOS).
    public let hostSystem: UInt8
    /// The raw MS-DOS time, which the traditional cipher checks when the entry has a data descriptor.
    let dosTime: UInt16
    /// The Unix permission bits; 0 for none.
    let permissionBits: UInt16
    /// The modification time: the extended timestamp field's UTC time if present, then the NTFS or old Info-ZIP Unix
    /// field's, otherwise the MS-DOS date and time read as local time (every entry has one: out-of-range DOS fields
    /// carry into the next unit, as `Calendar` carries them).
    ///
    /// A frozen value, not Foundation's resilient `Date`: a struct holding a `Date` is copied, moved, and destroyed
    /// through value witnesses, and every entry is copied into the array as it's parsed (2,000 entries: 6.0 → … M
    /// instructions; see `Benchmarks/RESULTS.md`, 2026-11-18).
    public let modificationTime: Timestamp

    /// The Unix permission bits (including setuid, setgid, and sticky) when the archive was made on Unix and
    /// they're nonzero; `nil` otherwise.
    public var posixPermissions: Int? { permissionBits == 0 ? nil : Int(permissionBits) }

    // Bit 0.
    /// Whether the entry is encrypted (flag bit 0). See ``encryption`` for how.
    @inlinable public var isEncrypted: Bool { flags & 0x1 != 0 }
}

extension ZipEntry {
    /// An entry's name without a `String` per entry: the UTF-8 bytes where the central directory stores them (the
    /// entry keeps the mapping alive), or an owned copy where they had to be converted (code page 437, the Unicode path
    /// extra field, MS-DOS backslashes). A `String` is made only for errors and display (``ZipEntry/path``).
    struct Name: Sendable {
        enum Storage {
            /// `count` bytes at `offset` in `file`, valid UTF-8 (checked while parsing).
            case mapped(MappedFile, offset: Int, count: Int)
            /// A converted name.
            case owned(String)
        }

        let storage: Storage

        init(_ storage: Storage) {
            self.storage = storage
        }

        /// An owned name: a converted one, or a label for errors (`"payload"`).
        init(_ string: String) {
            storage = .owned(string)
        }

        /// The name as a `String`, made now.
        var string: String {
            switch storage {
            case let .mapped(file, offset, count):
                // Validated as the directory was parsed: never the empty fallback.
                if let utf8 = try? UTF8Span(validating: Span(viewing: file.bytes.extracting(offset..<offset + count))) {
                    String(copying: utf8)
                } else {
                    ""
                }
            case let .owned(string):
                string
            }
        }

        /// Calls `body` with the name's UTF-8 bytes.
        func withBytes<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            switch storage {
            case let .mapped(file, offset, count):
                try body(file.bytes.extracting(offset..<offset + count))
            case let .owned(string):
                try body(string.utf8.span.bytes)
            }
        }

        /// The name's last byte, if it has one.
        var lastByte: UInt8? {
            withBytes { bytes in
                let span = Span<UInt8>(viewing: bytes)
                return span.isEmpty ? nil : span[span.count - 1]
            }
        }
    }
}

// MARK: - Packed fields

/// A central directory entry's packed fields, by name.
enum ZipAttributes {
    /// The high byte of "version made by": the host OS (3 is Unix).
    static var host: BitField<Int> { BitField(bits: 8...15) }
    /// Unix hosts' `st_mode`: the external attributes' high 16 bits.
    static var unixMode: BitField<Int> { BitField(bits: 16...31) }
    /// The MS-DOS directory attribute, in the external attributes' low byte.
    static var dosDirectory: BitFlag { BitFlag(bit: 4) }
}

/// The general purpose bit flags (``ZipEntry/flags``) the reader acts on.
enum ZipFlags {
    /// Bit 0: the entry is encrypted.
    static var encrypted: BitFlag { BitFlag(bit: 0) }
    /// Bit 1, for LZMA entries: the stream ends with an end marker. (Implode's bits 1 and 2 are
    /// `PKZIPCoding`'s to read.)
    static var lzmaEndMarker: BitFlag { BitFlag(bit: 1) }
    /// Bit 3: a data descriptor follows the payload (and the traditional cipher's check byte is the time's high byte).
    static var dataDescriptor: BitFlag { BitFlag(bit: 3) }
    /// Bit 6: PKWARE's strong encryption.
    static var strongEncryption: BitFlag { BitFlag(bit: 6) }
}

/// The extra fields the directory parser reads (APPNOTE 4.5, 4.6).
enum ExtraField: UInt16 {
    /// ZIP64 extended information: only the saturated fields are present, in this order.
    case zip64 = 0x0001
    /// NTFS: 4 reserved bytes, then tagged attributes; tag 1 holds three 64-bit FILETIMEs.
    case ntfs = 0x000A
    /// Extended timestamp: a flags byte, then a UTC mtime if bit 0 is set.
    case extendedTimestamp = 0x5455
    /// Info-ZIP Unix (old): atime, mtime, then optionally 16-bit UID and GID.
    case infoZipUnixOld = 0x5855
    /// Info-ZIP Unix (new): version 1, then sized little-endian UID and GID.
    case infoZipUnix = 0x7875
    /// Info-ZIP Unicode path: version 1, the CRC-32 of the header's name, then UTF-8.
    case unicodePath = 0x7075
    /// WinZip AES: vendor version (1 or 2), "AE", key strength, the real method.
    case winZipAES = 0x9901
}

// MARK: - Archive

/// A zip archive, memory-mapped and indexed by its central directory.
///
/// Reads stored, shrunk, reduced, imploded, deflated, Deflate64, bzip2, LZMA, PPMd, and xz entries, ZIP64, traditional and WinZip AES
/// encryption, and archives with data before them (self-extracting archives). It's `Sendable`: the mapping is
/// immutable, so entries can be read from several tasks at once.
///
/// A split archive opens from any of its files: `NAME.z01`, …, `NAME.zip` (`zip -s`, WinZip) or `NAME.zip.001`, …
/// (`7zz -v`). Each is mapped and read in place; only an entry that goes on from one file to the next has its compressed
/// bytes copied on their way to the decoder.
public struct ZipArchive: Sendable {
    /// The compression methods that can be read, as ``ZipEntry/method`` values.
    public enum Method {
        /// Method 0: no compression.
        public static let stored: UInt16 = 0
        /// Method 1: PKZIP 1's Shrink (LZW).
        public static let shrunk: UInt16 = 1
        /// Methods 2 through 5: its Reduce, at levels 1 through 4.
        public static let reduced: ClosedRange<UInt16> = 2...5
        /// Method 6: its Implode.
        public static let imploded: UInt16 = 6
        /// Method 8: raw DEFLATE (RFC 1951).
        public static let deflated: UInt16 = 8
        /// Method 9: Deflate64 ("enhanced deflating"): a 64 KB window and matches up to 65,538 bytes.
        public static let deflate64: UInt16 = 9
        /// Method 12: bzip2.
        public static let bzip2: UInt16 = 12
        /// Method 14: LZMA (LZMA1), with a 4-byte zip header and its properties before the stream.
        public static let lzma: UInt16 = 14
        /// Method 93: Zstandard (RFC 8878), one or more frames.
        public static let zstd: UInt16 = 93
        /// Method 95: an xz stream.
        public static let xz: UInt16 = 95
        /// Method 98: PPMd (variant I, revision 1), with its parameters in 2 bytes before the stream.
        public static let ppmd: UInt16 = 98
        /// Method 99: WinZip AES. The real method is in the entry's AES extra field (``ZipEntry/method``
        /// reports that one).
        public static let aes: UInt16 = 99

        /// Whether entries with `method` can be decompressed: stored, LZMA and PPMd (their formats are read from the payload), and
        /// every method BytesCompression maps to a format (`DecompressionFormat(zipMethod:uncompressedSize:flags:)`).
        public static func isSupported(_ method: UInt16) -> Bool {
            method == stored || method == lzma || method == ppmd || DecompressionFormat(zipMethod: method, uncompressedSize: nil) != nil
        }

        /// A short name for `method`, as listings show it.
        public static func name(_ method: UInt16) -> String {
            switch method {
            case stored: "Stored"
            case shrunk: "Shrunk"
            case reduced: "Reduced"
            case imploded: "Imploded"
            case deflated: "Deflated"
            case deflate64: "Deflate64"
            case bzip2: "BZip2"
            case lzma: "LZMA"
            case zstd: "Zstd"
            case xz: "XZ"
            case ppmd: "PPMd"
            default: "Unk:\(method)"
            }
        }
    }

    /// The archive's path.
    public let path: FilePath
    /// The archive's file URL.
    public var url: URL { URL(filePath: path.string) }
    /// Every entry in the central directory, in archive order.
    public let entries: [ZipEntry]
    /// The archive comment, decoded like entry names.
    public let comment: String
    /// Bytes before the archive proper, which offsets don't count: a self-extractor's program, or data
    /// prepended later. Offsets in ``entries`` are already adjusted for them.
    public let leadingByteCount: UInt64
    /// The archive's file; in a split archive, the opened one's.
    @usableFromInline let file: MappedFile
    /// A split archive's files; `nil` for one file, whose reading is unchanged by any of this.
    @usableFromInline let volumes: ZipVolumes?

    /// The files it's read from: ``path``, or every volume of the split archive, in order.
    public var volumePaths: [FilePath] { volumes?.paths ?? [path] }

    /// Opens and indexes an archive.
    ///
    /// Memory-maps the file and parses the central directory; entry contents aren't read until requested.
    ///
    /// - Parameter path: The archive's path.
    /// - Throws: ``ZipError/disk(_:)`` with Disk's error (`.system("open", path: PATH, .noSuchFileOrDirectory)`, say)
    ///   if the file can't be opened or mapped; ``ZipError/notAZipArchive`` if there's no end of central directory
    ///   record; ``ZipError/missingVolume(_:)`` or ``ZipError/shortVolume(_:)`` for a split archive without all its files;
    ///   ``ZipError/truncated(_:)``, ``ZipError/badSignature(_:)``, or ``ZipError/invalidRecord(_:_:)`` if the central directory is damaged.
    ///
    /// The mapping lives as long as the archive and its copies (they share it): it's unmapped when the last goes, not
    /// by a `close()`, which a copy (an extraction's job) would outlive.
    public init(path: FilePath) throws(ZipError) {
        self.path = path
        // Memory-map the archive (Disk's `MappedFile`) so large files aren't read into RAM up front. Everything
        // below parses `file.bytes` (a RawSpan) in place.
        let file = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in try MappedFile(path: path) }
        self.file = file
        var set: ZipVolumes?
        var directory: Directory
        do throws(ZipError) {
            let found = try Self.readDirectory(MappedParts(file), volumes: nil)
            // Whole, unless it says it's the last of several disks, or the end record may be of an archive stored in a
            // set's part, which its name says it is.
            directory = found
            if found.lastDisk != 0 {
                set = try ZipVolumes.find(path, file: file, lastDisk: found.lastDisk)
            } else if found.leading > 0 || !found.endsTheFile {
                set = try ZipVolumes.find(path, file: file, lastDisk: nil)
                // A part whose neighbours aren't its set's isn't the archive stored in it either, nor is a set's last cut
                // short.
                if set == nil, let name = path.lastComponent?.string {
                    if found.leading > 0, ZipVolumes.lastName(ofDisk: name) != nil { throw ZipError.notAZipArchive }
                    if ZipVolumes.isLast(path) { throw ZipError.shortVolume(path.string) }
                }
            }
        } catch {
            switch error {
            case .missingVolume, .shortVolume: throw error
            default: break
            }
            // Not all of an archive by itself: part of a set, if it's named as one.
            guard let found = try ZipVolumes.find(path, file: file, lastDisk: nil) else {
                if error == .notAZipArchive, ZipVolumes.isLast(path) { throw .shortVolume(path.string) }
                throw error
            }
            set = found
            directory = Directory()
        }
        if let found = set { (directory, set) = try Self.readDirectory(of: found) }
        volumes = set
        (entries, comment, leadingByteCount) = (directory.entries, directory.comment, directory.leading)
    }

    /// Opens the numbered volumes the caller found (`NumberedParts.parts(beside:)`) of a split archive, as ``init(path:)``
    /// does what it finds: nothing more is looked for.
    ///
    /// - Parameters:
    ///   - path: The volume the user chose.
    ///   - volumes: Every volume, in order.
    /// - Throws: As ``init(path:)``.
    public init(path: FilePath, volumes parts: SplitParts) throws(ZipError) {
        self.path = path
        let mapped = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in try MappedParts(paths: parts.paths) }
        let first = mapped.part(0).file
        file = first
        // The first volume whole by itself: an archive with other files numbered after it.
        if parts.paths.count > 1, Self.endsWhole(first) {
            volumes = nil
            let directory = try Self.readDirectory(MappedParts(first), volumes: nil)
            (entries, comment, leadingByteCount) = (directory.entries, directory.comment, directory.leading)
            return
        }
        let directory: Directory
        (directory, volumes) = try Self.readDirectory(of: ZipVolumes(paths: parts.paths, parts: mapped, countsByDisk: false))
        (entries, comment, leadingByteCount) = (directory.entries, directory.comment, directory.leading)
    }

    /// Opens the archive `parts` make: the same bytes cut anywhere, without a file for each part.
    public init(parts: MappedParts, path: FilePath) throws(ZipError) {
        self.path = path
        file = parts.part(0).file
        let set = ZipVolumes(paths: [path], parts: parts, countsByDisk: false)
        volumes = set
        let directory = try Self.readDirectory(parts, volumes: set)
        (entries, comment, leadingByteCount) = (directory.entries, directory.comment, directory.leading)
    }

    /// Opens and indexes the archive at a file URL: ``init(path:)`` for Foundation's callers.
    public init(url: URL) throws(ZipError) {
        try self.init(path: FilePath(url.path(percentEncoded: false)))
    }
}

// MARK: - Central directory

extension ZipArchive {
    private struct CentralDirectoryLocation {
        var entryCount: UInt64
        var size: UInt64
        var offset: UInt64
        /// Where the record after the directory starts (the ZIP64 or classic end record): the directory
        /// should end there, which reveals data prepended to the archive.
        var followingRecord: UInt64
        /// The disk the end record says it's on, from 0: above it for the last of a split archive.
        var lastDisk: UInt32 = 0
        /// The disk the directory starts on.
        var directoryDisk: UInt32 = 0
        /// Where the end record's comment ends.
        var end = 0

        var isSaturated: Bool { entryCount == UInt16.max || size == UInt32.max || offset == UInt32.max || lastDisk == UInt16.max }
    }

    /// What reading an archive's directory gives.
    private struct Directory {
        var entries: [ZipEntry] = []
        var comment = ""
        /// Bytes before the archive proper.
        var leading: UInt64 = 0
        /// The disk the end record says it's on: when it isn't 0, this is the last of several, and nothing more was read.
        var lastDisk: UInt32 = 0
        /// Whether the end record and its comment are the file's last bytes.
        var endsTheFile = true
        /// Where the directory starts, and where the archive ends: its comment does.
        var start = 0
        var end = 0
        /// Whether the bytes start as an archive, which the directory isn't of: it would have bytes before it, and an
        /// archive that starts there has none. It's one's stored in the archive whose own directory isn't here.
        var isOfAStoredArchive = false
    }

    /// The disk `file`'s end record says it's on; `nil` when its end isn't an archive's.
    static func lastDisk(_ file: MappedFile) -> UInt32? {
        let parts = MappedParts(file)
        guard let end = try? readCentralDirectoryLocation(parts, volumes: nil) else { return nil }
        if end.location.lastDisk > 0 { return end.location.lastDisk }
        return end.endsTheFile && leadingBytes(end.location, in: parts) == 0 ? 0 : nil
    }

    /// Whether `file` ends with the end record of an archive on one disk that starts where the file does.
    static func endsWhole(_ file: MappedFile) -> Bool {
        let parts = MappedParts(file)
        guard let end = try? readCentralDirectoryLocation(parts, volumes: nil) else { return false }
        return end.location.lastDisk == 0 && end.endsTheFile && !(leadingBytes(end.location, in: parts) > 0 && parts.beginsAZipArchive)
    }

    /// The bytes before the archive. Data before it (a self-extractor's program) shifts everything: offsets count from the
    /// archive's own start. The directory really starts `size` bytes before the record after it.
    private static func leadingBytes(_ location: CentralDirectoryLocation, in parts: MappedParts) -> UInt64 {
        guard location.followingRecord >= location.size else { return 0 }
        let actual = location.followingRecord - location.size
        var scratch: RawStorage?
        guard actual > location.offset, location.entryCount == 0 || parts.withBytes(at: actual, count: 4, scratch: &scratch, { CentralDirectoryHeader.hasMagic($0) })
        else { return 0 }
        return actual - location.offset
    }

    /// A split archive's directory, and its files: those numbered after the archive's end are another set's, left behind.
    ///
    /// - Throws: ``ZipError/shortVolume(_:)`` or ``ZipError/missingVolume(_:)`` for a set that isn't whole. Only an archive
    ///   that starts where the first file does, or a self-extractor's, is the set's: never one stored in it.
    private static func readDirectory(of set: ZipVolumes) throws(ZipError) -> (Directory, ZipVolumes) {
        let files = set.files
        do throws(ZipError) {
            let directory = try readDirectory(set.parts, volumes: set)
            if set.countsByDisk {
                // Offsets on each disk hide what's missing from one before.
                if let disk = diskCutShort(set.parts, entries: directory.entries, directoryStart: directory.start) {
                    throw .shortVolume((files.shortPart ?? set.paths[disk]).string)
                }
                return (directory, set)
            }
            return (directory, set.prefix(endingAt: directory.end))
        } catch {
            if case .shortVolume = error { throw error }
            guard set.countsByDisk || set.paths.count > 1 || NumberedParts(fileName: set.paths[0].lastComponent?.string ?? "") != nil else { throw error }
            if !set.countsByDisk {
                // Whole without the last ones?
                for count in (1..<set.paths.count).reversed() {
                    let fewer = set.prefix(count)
                    if let directory = try? readDirectory(fewer.parts, volumes: fewer), directory.endsTheFile { return (directory, fewer) }
                }
            }
            switch error {
            case .notAZipArchive:
                // Not one at all, or one whose end isn't here.
                guard set.parts.beginsAZipArchive else { throw error }
                if let cut = files.cutPart { throw .shortVolume(cut.string) }
                throw set.countsByDisk ? error : .missingVolume(NumberedParts.path(after: files).string)
            // Where the damage may be: a part cut short moves everything after it.
            case let .truncated(what): throw .truncated(files.explaining(what))
            case let .badSignature(what): throw .badSignature(files.explaining(what))
            case let .invalidRecord(error, what): throw .invalidRecord(error, files.explaining(what))
            default: throw error
            }
        }
    }

    /// Reads the directory of `parts`: one file, or the files of a split archive (`volumes`).
    private static func readDirectory(_ parts: MappedParts, volumes: ZipVolumes?) throws(ZipError) -> Directory {
        var (location, commentBytes, endsTheFile) = try readCentralDirectoryLocation(parts, volumes: volumes)
        if volumes == nil, location.lastDisk != 0 { return Directory(lastDisk: location.lastDisk, endsTheFile: endsTheFile) }
        if let volumes {
            guard let offset = volumes.position(disk: location.directoryDisk, offset: location.offset) else {
                throw .invalidRecord(.invalidValue, "end of central directory (its disk)")
            }
            location.offset = offset
        }

        let leading = leadingBytes(location, in: parts)
        let isOfAStoredArchive = leading > 0 && parts.beginsAZipArchive
        // (One file, which may be a set's part, is its opener's to judge.)
        if volumes != nil, isOfAStoredArchive { throw .notAZipArchive }

        // The directory where it lies, or a copy when parts cut it: names are kept as offsets into this mapping.
        let start = location.offset + leading
        guard start <= UInt64(parts.count), location.size <= UInt64(parts.count) - start else { throw .truncated("central directory") }
        let (file, base) = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in
            try parts.mapped(Int(start)..<Int(start + location.size))
        }
        var entries: [ZipEntry] = []
        entries.reserveCapacity(Int(min(location.entryCount, 1 << 20)))
        var times = DOSTimeConverter()
        var convertsNames = false
        let archive = file.bytes
        var directory = try rethrowing(as: { $0.zipError("central directory") }, from: archive) { archive throws(BytesError) in
            var reader = try LittleEndianBytesReader(archive, atByteOffset: base)
            return try reader.readSection(byteCount: location.size)
        }
        // An entry that fails is named by its number and its offset in the file (`located(_:in:)`, after rewinding to
        // the entry's start: the extra fields' errors are thrown from inside it).
        var entryStart = directory.position
        do throws(BytesError) {
            for _ in 0..<location.entryCount {
                entryStart = directory.position
                try entries.append(readCentralDirectoryEntry(
                    &directory, file: file, base: base, leading: leading, times: &times, convertsNames: &convertsNames
                ))
            }
            // More entries than recorded: a count that wrapped past 65,535 in an archive without ZIP64 records.
            while directory.remainingByteCount >= 46, CentralDirectoryHeader.hasMagic(directory.remainingBytes) {
                entryStart = directory.position
                try entries.append(readCentralDirectoryEntry(
                    &directory, file: file, base: base, leading: leading, times: &times, convertsNames: &convertsNames
                ))
            }
        } catch {
            directory.rewind(to: entryStart)
            let offset = directory.located(error, in: archive).byteOffset - base + Int(start)
            throw error.zipError("central directory entry \(entries.count) at byte \(offset)")
        }
        if let volumes, volumes.countsByDisk {
            try placeOnDisks(&entries, directory: archive.extracting(base..<(base + Int(location.size))), leading: leading, volumes: volumes)
        }
        let isJapanese = convertsNames && readJapaneseNames(of: &entries, directory: archive.extracting(base..<(base + Int(location.size))))
        let comment = decodeName(commentBytes.span, isJapanese: isJapanese)
        return Directory(
            entries: entries, comment: comment, leading: leading, endsTheFile: endsTheFile, start: Int(start), end: location.end,
            isOfAStoredArchive: isOfAStoredArchive
        )
    }

    /// The first disk that ends before what's on it does: an entry that goes on past it runs into the next one, or into the
    /// directory (at `directoryStart`). Offsets count from each disk's start, so nothing else shows it.
    private static func diskCutShort(_ parts: MappedParts, entries: [ZipEntry], directoryStart: Int) -> Int? {
        for (index, entry) in entries.enumerated() {
            let position = Int(entry.localHeaderOffset), next = index + 1 < entries.count ? Int(entries[index + 1].localHeaderOffset) : directoryStart
            let disk = parts.partIndex(containing: position)
            // One header is read for each disk's end; entries out of order say nothing.
            guard next > position, next > parts.start(ofPart: disk) + parts.part(disk).range.count || next == directoryStart else { continue }
            guard let start = try? payloadStart(of: entry, in: parts) else { return disk }
            var end = Int(start + entry.compressedSize)
            if entry.flags & 8 != 0, end + 16 <= next {
                // Its sizes again after it: 12 bytes, or 16 with a signature.
                var scratch: RawStorage?
                let signature = parts.withBytes(at: UInt64(end), count: 4, scratch: &scratch) { UInt32(littleEndian: $0.load(fromByteOffset: 0, as: UInt32.self)) }
                end += signature == 0x0807_4B50 ? 16 : 12
            } else if entry.flags & 8 != 0 {
                end += 12
            }
            if end > next { return disk }
        }
        return nil
    }

    /// Moves the entries' offsets, each on the disk its header names, to where they are in the whole: the directory gone
    /// over again, for a set with disks only, so that parsing one file's knows nothing of them (as a parameter, disks cost
    /// every entry of every archive 19 instructions).
    private static func placeOnDisks(_ entries: inout [ZipEntry], directory bytes: RawSpan, leading: UInt64, volumes: ZipVolumes) throws(ZipError) {
        var directory = LittleEndianBytesReader(bytes)
        for index in entries.indices {
            do throws(BytesError) {
                let header = try directory.read(CentralDirectoryHeader.self)
                try directory.skip(byteCount: header.nameLength)
                var extra = try directory.readSection(byteCount: header.extraLength)
                try directory.skip(byteCount: header.commentLength)
                var disk = UInt32(header.diskNumberStart)
                if disk == UInt16.max {
                    // Its ZIP64 field's last value, after those of the sizes and the offset that are there too.
                    let earlier = [header.uncompressedSize, header.compressedSize, header.localHeaderOffset].count { $0 == UInt32.max }
                    try extra.forEachRecord(tag: Byte2.self, length: Byte2.self, stoppingAtIncompleteRecord: true) { tag, field throws(BytesError) in
                        guard ExtraField(rawValue: tag) == .zip64 else { return }
                        try field.skip(byteCount: 8 * earlier)
                        disk = try field.read(UInt32.self)
                    }
                }
                guard let position = volumes.position(disk: disk, offset: entries[index].localHeaderOffset - leading) else { throw .invalidValue }
                entries[index].localHeaderOffset = position + leading
            } catch {
                throw error.zipError("central directory entry \(index)")
            }
        }
    }

    /// Reads the names that aren't UTF-8, and that no field gives in Unicode, in code page 932 if together they look it: the
    /// directory gone over again, only for an archive with such names, so that parsing others' costs nothing for it.
    ///
    /// Backslashes are found after decoding: in code page 932 that byte is also half of characters (`表`). So a name's last
    /// one can have made it a folder's.
    ///
    /// - Returns: Whether they were in code page 932.
    private static func readJapaneseNames(of entries: inout [ZipEntry], directory bytes: RawSpan) -> Bool {
        var evidence = CodePage932.Evidence()
        forEachConvertedName(of: entries, directory: bytes) { _, _, name in evidence.add(name) }
        guard evidence.isLikely else { return false }
        var names: [(index: Int, name: String, kind: ZipEntry.Kind)] = []
        forEachConvertedName(of: entries, directory: bytes) { index, header, bytes in
            let origin = Origin(versionMadeBy: header.versionMadeBy, externalAttributes: header.externalAttributes)
            let name = converted(decodeName(bytes, isJapanese: true), fromDOS: origin.isDOS)
            names.append((index, name, origin.kind(lastByte: name.utf8.last)))
        }
        for (index, name, kind) in names {
            entries[index].name = ZipEntry.Name(name)
            entries[index].kind = kind
        }
        return true
    }

    /// Calls `body` with each entry's index, header, and stored name, for those whose name was read as code page 437.
    private static func forEachConvertedName(
        of entries: [ZipEntry], directory bytes: RawSpan, _ body: (Int, CentralDirectoryHeader, Span<UInt8>) -> Void
    ) {
        var directory = LittleEndianBytesReader(bytes)
        for index in entries.indices {
            // The whole directory was parsed already: nothing throws.
            guard let header = try? directory.read(CentralDirectoryHeader.self), let stored = try? directory.read(byteCount: header.nameLength),
                  (try? directory.skip(byteCount: header.extraLength + header.commentLength)) != nil
            else { return }
            let name = Span<UInt8>(viewing: stored)
            guard (try? UTF8Span(validating: name)) == nil else { continue }
            // (A name its Unicode path field gave is that one, not this conversion.)
            let origin = Origin(versionMadeBy: header.versionMadeBy, externalAttributes: header.externalAttributes)
            guard entries[index].path == converted(CodePage437.string(name), fromDOS: origin.isDOS) else { continue }
            body(index, header, name)
        }
    }

    /// Finds the end records of `parts` and reads what they say of the directory: its offset is on its disk
    /// (``CentralDirectoryLocation/directoryDisk``), everything else in the whole.
    private static func readCentralDirectoryLocation(
        _ parts: MappedParts, volumes: ZipVolumes?
    ) throws(ZipError) -> (location: CentralDirectoryLocation, comment: [UInt8], endsTheFile: Bool) {
        // The end record, its comment, and the ZIP64 records before it, together.
        let tailStart = max(0, parts.count - (22 + 0xFFFF + 76))
        let (file, tailOffset) = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in try parts.mapped(tailStart..<parts.count) }
        let archive = file.bytes.extracting(tailOffset..<(tailOffset + parts.count - tailStart))
        let eocdOffset = try findEndOfCentralDirectory(archive)
        let eocdPosition = UInt64(tailStart + eocdOffset)
        var scratch: RawStorage?
        var location: CentralDirectoryLocation
        var comment: [UInt8] = []
        var endsTheFile = true
        do throws(BytesError) {
            var eocd = try LittleEndianBytesReader(archive, atByteOffset: eocdOffset)
            let record = try eocd.read(EndOfCentralDirectory.self)
            endsTheFile = eocd.remainingByteCount == record.commentLength
            location = CentralDirectoryLocation(
                entryCount: UInt64(record.entryCount),
                size: UInt64(record.size),
                offset: UInt64(record.offset),
                followingRecord: eocdPosition,
                lastDisk: UInt32(max(record.diskNumber, volumes == nil ? record.directoryDisk : 0)),
                directoryDisk: UInt32(record.directoryDisk)
            )
            // The comment, or as much of it as there is.
            try comment.append(copying: eocd.read(byteCount: min(record.commentLength, eocd.remainingByteCount)))
            location.end = tailStart + eocd.byteOffset

            // ZIP64: saturated fields mean the real values live in the ZIP64 EOCD record, which a
            // fixed-size locator immediately before the classic EOCD points to.
            if location.isSaturated, eocdOffset >= 20,
               let locator = try? archive.read(Zip64Locator.self, at: eocdOffset - 20) { // Another signature: no ZIP64 records.
                // One file that says it's the last of several disks: the record may be on another.
                if volumes == nil, locator.recordDisk != 0 || locator.diskCount > 1 {
                    location.lastDisk = max(locator.recordDisk, max(locator.diskCount, 1) - 1)
                    return (location, comment, endsTheFile)
                }
                // The recorded offset doesn't count prepended data; the record usually sits right before
                // the locator (56 bytes, without extensible data). It's an offset on its own disk.
                var recordOffset = volumes.map { $0.position(disk: locator.recordDisk, offset: locator.recordOffset) ?? .max } ?? locator.recordOffset
                let usual = eocdPosition &- 76
                if !parts.withBytes(at: recordOffset, count: 4, scratch: &scratch, { Zip64EndOfCentralDirectory.hasMagic($0) }),
                   eocdPosition >= 76, parts.withBytes(at: usual, count: 4, scratch: &scratch, { Zip64EndOfCentralDirectory.hasMagic($0) }) {
                    recordOffset = usual
                }
                let zip64Record = try parts.withBytes(at: recordOffset, count: 56, scratch: &scratch) { bytes throws(BytesError) in
                    try bytes.read(Zip64EndOfCentralDirectory.self, at: 0)
                }
                location.entryCount = zip64Record.entryCount
                location.size = zip64Record.size
                location.offset = zip64Record.offset
                location.followingRecord = recordOffset
                location.lastDisk = 0
                location.directoryDisk = zip64Record.directoryDisk
                // Bounded as the entries' sizes and offsets are (`maximumSize`).
                guard location.entryCount < maximumSize, location.size < maximumSize, location.offset < maximumSize else {
                    throw BytesError.invalidValue
                }
                return (location, comment, endsTheFile)
            }
        } catch {
            throw error.zipError("end of central directory")
        }
        return (location, comment, endsTheFile)
    }

    private static func findEndOfCentralDirectory(_ archive: RawSpan) throws(ZipError) -> Int {
        // The EOCD is 22 bytes plus a comment of up to 65,535 bytes, so it starts in that window before the
        // end. Search it backwards (16 offsets per SIMD step) for the last signature.
        let minimum = 22
        guard archive.byteCount >= minimum else { throw .notAZipArchive }
        let last = archive.byteCount - minimum
        let first = max(0, last - 0xFFFF)
        let window = LittleEndianBytesReader(archive.extracting(first..<last + 4))
        guard let offset = window.lastByteOffset(of: 0x50_4B_05_06 as Byte4) else { throw .notAZipArchive } // "PK\5\6"
        return first + offset
    }

    /// The bound on every size and offset the directory gives (exclusive): 2^62.
    static var maximumSize: UInt64 { 1 << 62 }

    @_lifetime(directory: copy directory)
    private static func readCentralDirectoryEntry(
        _ directory: inout LittleEndianBytesReader, file: MappedFile, base: Int, leading: UInt64, times: inout DOSTimeConverter,
        convertsNames: inout Bool
    ) throws(BytesError) -> ZipEntry {
        // The fixed part in one read (`CentralDirectoryHeader`): one bounds check, each field read once.
        let header = try directory.read(CentralDirectoryHeader.self)
        var compressedSize = UInt64(header.compressedSize)
        var uncompressedSize = UInt64(header.uncompressedSize)
        var localHeaderOffset = UInt64(header.localHeaderOffset)

        let nameOffset = base + directory.byteOffset
        let nameBytes = try directory.read(byteCount: header.nameLength)
        var unicodeName: String? // The Unicode path extra field's, which replaces the header's.
        var extra = try directory.readSection(byteCount: header.extraLength)
        try directory.skip(byteCount: header.commentLength)

        var modificationTime: Timestamp? // The extended timestamp's.
        var fallbackTime: Timestamp? // From fields that the extended timestamp overrides.
        var method = header.method
        var encryption: ZipEncryption? = !header.flags[ZipFlags.encrypted] ? nil
            : header.flags[ZipFlags.strongEncryption] ? .unsupported : .traditional
        var ownerID: UInt32?
        var groupID: UInt32?
        // Tolerate malformed trailing padding: a field that isn't all there ends the list (as Info-ZIP's does).
        try extra.forEachRecord(tag: Byte2.self, length: Byte2.self, stoppingAtIncompleteRecord: true) {
            tag, field throws(BytesError) in
            switch ExtraField(rawValue: tag) {
            case .zip64:
                if uncompressedSize == UInt32.max { uncompressedSize = try field.read(UInt64.self) }
                if compressedSize == UInt32.max { compressedSize = try field.read(UInt64.self) }
                if localHeaderOffset == UInt32.max { localHeaderOffset = try field.read(UInt64.self) }
            case .extendedTimestamp:
                if field.remainingByteCount >= 5, try field.read(ExtendedTimestampFlags.self).modification {
                    modificationTime = try Timestamp(seconds: Int64(field.read(Int32.self, asSigned: Byte4.self)))
                }
            case .ntfs:
                try field.skip(byteCount: 4)
                try field.forEachRecord(tag: Byte2.self, length: Byte2.self, stoppingAtIncompleteRecord: true) {
                    tag, attribute throws(BytesError) in
                    if tag == 1, attribute.remainingByteCount >= 8 {
                        // A FILETIME: 100-nanosecond intervals since 1601, converted exactly.
                        fallbackTime = try Timestamp(windowsFileTime: attribute.read(UInt64.self))
                    }
                }
            case .infoZipUnixOld:
                if field.remainingByteCount >= 8 {
                    try field.skip(byteCount: 4)
                    fallbackTime = try Timestamp(seconds: Int64(field.read(UInt32.self)))
                    if field.remainingByteCount >= 4 {
                        ownerID = try UInt32(field.read(UInt16.self))
                        groupID = try UInt32(field.read(UInt16.self))
                    }
                }
            case .infoZipUnix:
                if try field.read(UInt8.self) == 1 {
                    ownerID = try readSizedID(&field)
                    groupID = try readSizedID(&field)
                }
            case .unicodePath:
                if try field.read(UInt8.self) == 1,
                   try field.read(UInt32.self) == CRC32.checksum(nameBytes),
                   let utf8 = try? UTF8Span(validating: Span(viewing: field.read(byteCount: field.remainingByteCount))) {
                    unicodeName = String(copying: utf8)
                }
            case .winZipAES:
                if header.method == Method.aes, field.remainingByteCount >= 7 {
                    let version = try field.read(UInt16.self)
                    try field.skip(byteCount: 2)
                    let strength = try field.read(UInt8.self)
                    method = try field.read(UInt16.self)
                    encryption = (1...3).contains(strength) ? .aes(bits: 64 + 64 * Int(strength), authenticatesCRC: version == 1) : .unsupported
                }
            case nil:
                break
            }
        }
        // Sizes and offsets no file can have are refused here, as NativeAEA's root header refuses them, so nothing
        // after the parser sees one: below 2^62, each converts to `Int`, and two add (an offset and the leading bytes,
        // a size and a position) without overflow. (Totals over many entries still saturate where they're summed.)
        guard compressedSize < maximumSize, uncompressedSize < maximumSize, localHeaderOffset < maximumSize else {
            throw .invalidValue
        }

        return makeEntry(
            name: nameBytes,
            nameOffset: nameOffset,
            in: file,
            unicodeName: unicodeName,
            versionMadeBy: header.versionMadeBy,
            flags: header.flags,
            method: method,
            crc: header.crc32,
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            externalAttributes: header.externalAttributes,
            localHeaderOffset: localHeaderOffset + leading,
            modificationTime: modificationTime ?? fallbackTime
                ?? Timestamp(seconds: times.time(dosDate: header.date.rawValue, dosTime: header.time.rawValue)),
            encryption: encryption,
            ownerID: ownerID,
            groupID: groupID,
            dosTime: header.time.rawValue,
            convertsNames: &convertsNames
        )
    }

    /// A UID or GID in Info-ZIP's new Unix field: a size byte, then that many little-endian bytes (4 from Info-ZIP);
    /// 0 for none, `nil` for one too large. Bytes past the eighth are skipped.
    private static func readSizedID(_ field: inout LittleEndianBytesReader) throws(BytesError) -> UInt32? {
        let size = try Int(field.read(UInt8.self))
        guard size != 0 else { return 0 }
        let value = try field.read(UInt64.self, byteCount: min(size, 8))
        if size > 8 { try field.skip(byteCount: size - 8) }
        return UInt32(exactly: value)
    }

    /// Builds an entry from central directory fields, deriving its kind and permissions.
    ///
    /// The kind is a directory if the name ends in `/`, the Unix mode says so, or the MS-DOS directory bit is
    /// set; otherwise a symlink if the Unix mode says so; otherwise a file. The Unix mode is the high 16 bits
    /// of `externalAttributes`, used only when `versionMadeBy`'s host byte is 3 (Unix) or 19 (macOS). Names
    /// from MS-DOS, NTFS, and VFAT hosts have their backslashes turned into slashes, as Info-ZIP does.
    ///
    /// - Parameters:
    ///   - nameBytes: The name as the header stores it.
    ///   - nameOffset: Where `nameBytes` are in `file`.
    ///   - file: The mapped archive, which a name kept as its bytes refers to.
    ///   - unicodeName: The Info-ZIP Unicode path extra field's name, which replaces the header's.
    ///   - versionMadeBy: The "version made by" field; its high byte is the host system.
    ///   - flags: The general purpose bit flags.
    ///   - method: The compression method (for AES entries, the real one).
    ///   - crc: The CRC-32 of the uncompressed contents.
    ///   - compressedSize: The compressed size, after ZIP64 resolution.
    ///   - uncompressedSize: The uncompressed size, after ZIP64 resolution.
    ///   - externalAttributes: The external file attributes.
    ///   - localHeaderOffset: The local header's offset in the file, after ZIP64 resolution.
    ///   - modificationTime: The entry's modification time.
    ///   - encryption: How the entry is encrypted, if it is.
    ///   - ownerID: The Unix UID, if recorded.
    ///   - groupID: The Unix GID, if recorded.
    ///   - dosTime: The raw MS-DOS time.
    ///   - convertsNames: Set if the name is in neither UTF-8 nor a Unicode field: read as code page 437, for now.
    /// - Returns: The entry.
    @inline(__always)
    static func makeEntry(
        name nameBytes: RawSpan,
        nameOffset: Int,
        in file: MappedFile,
        unicodeName: String?,
        versionMadeBy: UInt16,
        flags: UInt16,
        method: UInt16,
        crc: UInt32,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        externalAttributes: UInt32,
        localHeaderOffset: UInt64,
        modificationTime: Timestamp,
        encryption: ZipEncryption?,
        ownerID: UInt32?,
        groupID: UInt32?,
        dosTime: UInt16,
        convertsNames: inout Bool
    ) -> ZipEntry {
        let origin = Origin(versionMadeBy: versionMadeBy, externalAttributes: externalAttributes)
        let fromDOS = origin.isDOS
        let name: ZipEntry.Name = if let unicodeName {
            ZipEntry.Name(converted(unicodeName, fromDOS: fromDOS))
        } else if let utf8 = try? UTF8Span(validating: Span(viewing: nameBytes)) {
            // The usual name: its bytes where they are, unless backslashes become slashes.
            fromDOS && containsBackslash(Span(viewing: nameBytes)) ? ZipEntry.Name(converted(String(copying: utf8), fromDOS: true))
                : ZipEntry.Name(.mapped(file, offset: nameOffset, count: nameBytes.byteCount))
        } else {
            convertedName(Span(viewing: nameBytes), fromDOS: fromDOS, convertsNames: &convertsNames)
        }
        return ZipEntry(
            name: name,
            kind: origin.kind(lastByte: name.lastByte),
            method: method,
            flags: flags,
            crc32: crc,
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            localHeaderOffset: localHeaderOffset,
            encryption: encryption,
            ownerID: ownerID,
            groupID: groupID,
            hostSystem: UInt8(origin.host),
            dosTime: dosTime,
            permissionBits: UnixMode.permissionBits(origin.mode),
            modificationTime: modificationTime
        )
    }

    /// What a header says of where its entry was made, and so of what it is.
    struct Origin {
        /// The high byte of "version made by": the host OS.
        let host: Int
        /// Unix's `st_mode`, the external attributes' high 16 bits, from hosts that have one.
        let mode: UInt32
        /// The MS-DOS directory attribute.
        let isDOSDirectory: Bool

        @inline(__always)
        init(versionMadeBy: UInt16, externalAttributes: UInt32) {
            host = versionMadeBy[ZipAttributes.host]
            mode = host == 3 || host == 19 ? UInt32(truncatingIfNeeded: externalAttributes[ZipAttributes.unixMode]) : 0
            isDOSDirectory = externalAttributes[ZipAttributes.dosDirectory]
        }

        /// Whether names have `\` between folders.
        @inline(__always)
        var isDOS: Bool {
            switch host {
            case 0, 11, 14: true // MS-DOS (FAT), NTFS, VFAT
            default: false
            }
        }

        /// The entry's kind, by its name's last byte and its attributes. (Disk's `UnixMode`, not Darwin's `S_IF…`: those are
        /// imported as getters, each an out-of-line call.)
        @inline(__always)
        func kind(lastByte: UInt8?) -> ZipEntry.Kind {
            let fileType = UnixMode.type(mode)
            if lastByte == UInt8(ascii: "/") || fileType == UnixMode.directory || isDOSDirectory { return .directory }
            return fileType == UnixMode.symbolicLink ? .symlink : .file
        }
    }

    /// A name that isn't UTF-8, for now as code page 437: ``readJapaneseNames(of:directory:)`` decides once it's seen them all.
    /// (Out of line, rare.)
    @inline(never)
    private static func convertedName(_ bytes: Span<UInt8>, fromDOS: Bool, convertsNames: inout Bool) -> ZipEntry.Name {
        convertsNames = true
        return ZipEntry.Name(converted(CodePage437.string(bytes), fromDOS: fromDOS))
    }

    /// `name` with its backslashes turned into slashes when it comes from an MS-DOS, NTFS, or VFAT host.
    static func converted(_ name: String, fromDOS: Bool) -> String {
        fromDOS && name.utf8.contains(UInt8(ascii: "\\")) ? name.replacing("\\", with: "/") : name
    }

    /// Whether `bytes` has a backslash.
    static func containsBackslash(_ bytes: Span<UInt8>) -> Bool {
        for index in bytes.indices where bytes[index] == UInt8(ascii: "\\") {
            return true
        }
        return false
    }

    /// Decodes an entry name as UTF-8 if it validates, otherwise as code page 932 in a Japanese archive, or else as code page
    /// 437.
    ///
    /// Flag bit 11 means UTF-8; otherwise the spec says IBM code page 437. In practice many tools (Info-ZIP,
    /// ditto) write UTF-8 without setting the flag, so this ignores the flag and prefers UTF-8 whenever it
    /// validates.
    ///
    /// - Parameters:
    ///   - bytes: The raw name bytes.
    ///   - isJapanese: Whether the archive's names are in code page 932 (``readJapaneseNames(of:directory:)``).
    /// - Returns: The decoded name.
    static func decodeName(_ bytes: Span<UInt8>, isJapanese: Bool) -> String {
        if let utf8 = try? UTF8Span(validating: bytes) {
            return String(copying: utf8)
        }
        var utf8: [UInt8] = []
        if isJapanese, CodePage932.appendUTF8(of: bytes, to: &utf8) { return String(decoding: utf8, as: UTF8.self) }
        return CodePage437.string(bytes)
    }
}

// MARK: - Entry contents

extension ZipEntry {
    /// Whether the recorded CRC-32 is checked: AE-2 AES entries record 0 and rely on their HMAC.
    @inlinable var checksCRC: Bool {
        if case .aes(_, authenticatesCRC: false) = encryption { false } else { true }
    }
}

public extension ZipArchive {
    /// Calls `body` with successive chunks of the entry's decompressed contents, verifying size and CRC-32.
    ///
    /// The spans borrow `decoder`'s buffer (or, for unencrypted stored entries, the mapped archive), so
    /// nothing is copied or allocated, and they're valid only during each call to `body`. Reuse one decoder
    /// for many entries; a decoder serves one call at a time. `body` may already have run for some chunks when
    /// an integrity error is thrown: the size and CRC-32 checks come after the last chunk. (An AES entry's
    /// authentication code is checked before any.)
    ///
    /// - Parameters:
    ///   - entry: The entry to read.
    ///   - decoder: The decoder to use.
    ///   - password: The password, for encrypted entries.
    ///   - body: Called with each chunk, in order. Chunks are at most about 1 MB for compressed entries; a stored
    ///     entry arrives as one chunk. It may throw ``ZipError`` (or nothing); a `body` with errors of its own gets
    ///     the overload that throws ``ZipContentsError``.
    /// - Throws: ``ZipError/unsupportedMethod(_:_:)`` for a method ``ZipArchive/Method`` can't read;
    ///   ``ZipError/passwordRequired(_:)``, ``ZipError/incorrectPassword(_:)``,
    ///   ``ZipError/authenticationFailed(_:)``, or ``ZipError/unsupportedEncryption(_:)`` for encrypted
    ///   entries; ``ZipError/truncated(_:)``, ``ZipError/badSignature(_:)``, or ``ZipError/invalidRecord(_:_:)`` if
    ///   the local header is damaged or the payload runs past the archive's end; ``ZipError/decoding(_:_:)`` with the
    ///   decoder's error if compressed data is invalid or cut short; ``ZipError/sizeMismatch(_:expected:actual:)`` if
    ///   the output isn't `uncompressedSize` bytes; ``ZipError/crcMismatch(_:expected:actual:)`` if the CRC-32
    ///   doesn't match; ``ZipError/cancelled``; and whatever `body` throws.
    @inlinable
    func contents(
        of entry: ZipEntry, using decoder: inout ZipDecoder, password: String? = nil, _ body: (RawSpan) throws(ZipError) -> Void
    ) throws(ZipError) {
        if volumes != nil {
            // A split archive's: the general form, out of line.
            try splitContents(of: entry, using: &decoder, password: password, body)
            return
        }
        let range = try payloadRange(of: entry)

        // Closure literals (not a local func passed as a value), so `crc` and `written` stay on the
        // stack instead of being boxed on the heap: measured 2 mallocs per entry before this. (The decoder's own
        // loop, not ``readContents(of:using:password:_:)``'s: measured 415 fewer instructions per small entry.)
        var crc: UInt = 0
        var written: UInt64 = 0
        if entry.method == Method.stored, !entry.isEncrypted {
            // The payload is the compressed size, which nothing ties to the recorded size: a stored entry claiming a
            // gigabyte compressed and 10 bytes uncompressed would hand the caller the gigabyte.
            written = UInt64(range.count)
            guard written == entry.uncompressedSize else {
                throw .sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written)
            }
            crc = ZipDecoder.checksum(of: range, in: file, readsWhole: decoder.readsWhole)
            try body(file.bytes.extracting(range))
        } else {
            try decoder.decode(of: file, range, entry: entry, password: password) { chunk throws(ZipError) in
                // Checked before `body` sees the chunk (as in `readContents`): an entry decoding past its recorded
                // size stops at its first chunk beyond it. Chunks are at most 1 MiB and `written` at most the size
                // (< 2^62): no overflow.
                written &+= UInt64(chunk.byteCount)
                guard written <= entry.uncompressedSize else {
                    throw .sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written)
                }
                crc = ZipDecoder.crc32(crc, chunk)
                try body(chunk)
            }
        }
        try Self.check(entry, written: written, crc: crc)
    }

    /// ``contents(of:using:password:_:)-77zt7`` with a `body` that throws its own errors: they're thrown as
    /// ``ZipContentsError/body(_:)``, the archive's as ``ZipContentsError/zip(_:)``. (Disfavored: a `body` that
    /// throws nothing, or ``ZipError``, gets the form that throws ``ZipError``.)
    @inlinable @_disfavoredOverload
    func contents<Failure: Error>(
        of entry: ZipEntry, using decoder: inout ZipDecoder, password: String? = nil, _ body: (RawSpan) throws(Failure) -> Void
    ) throws(ZipContentsError<Failure>) {
        try readContents(of: entry, using: &decoder, password: password, body)
    }

    /// Like ``contents(of:using:password:_:)-77zt7``, with a temporary decoder.
    ///
    /// Creating a decoder allocates its buffers, so prefer ``contents(of:using:password:_:)-77zt7`` in loops.
    ///
    /// - Parameters:
    ///   - entry: The entry to read.
    ///   - password: The password, for encrypted entries.
    ///   - body: Called with each chunk of decompressed contents, in order.
    /// - Throws: The errors of ``contents(of:using:password:_:)-77zt7``.
    @inlinable
    func contents(of entry: ZipEntry, password: String? = nil, _ body: (RawSpan) throws(ZipError) -> Void) throws(ZipError) {
        var decoder = ZipDecoder()
        try contents(of: entry, using: &decoder, password: password, body)
    }

    /// Like ``contents(of:using:password:_:)-77zt7``, with a temporary decoder and a `body` that throws its own errors.
    @inlinable @_disfavoredOverload
    func contents<Failure: Error>(
        of entry: ZipEntry, password: String? = nil, _ body: (RawSpan) throws(Failure) -> Void
    ) throws(ZipContentsError<Failure>) {
        var decoder = ZipDecoder()
        try readContents(of: entry, using: &decoder, password: password, body)
    }

    /// Both forms of ``contents(of:using:password:_:)-77zt7``: the archive's errors and `body`'s, each as thrown.
    @inlinable
    internal func readContents<Failure: Error>(
        of entry: ZipEntry, using decoder: inout ZipDecoder, password: String?, _ body: (RawSpan) throws(Failure) -> Void
    ) throws(ZipContentsError<Failure>) {
        let payloadPlace: Payload
        do throws(ZipError) {
            payloadPlace = try locatePayload(of: entry)
        } catch {
            throw .zip(error)
        }
        let file = payloadPlace.file, range = payloadPlace.range

        // `crc` and `written` stay on the stack: nothing captures them.
        var crc: UInt = 0
        var written: UInt64 = 0
        if entry.method == Method.stored, !entry.isEncrypted, payloadPlace.isCut {
            // A split archive's, from one part to the next: a chunk from each.
            written = UInt64(range.count)
            guard written == entry.uncompressedSize else {
                throw .zip(.sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written))
            }
            var position = range.lowerBound
            while position < range.upperBound {
                let run = volumes!.parts.run(at: position..<range.upperBound)
                crc = ZipDecoder.checksum(of: run.range, in: run.file, readsWhole: decoder.readsWhole, continuing: crc)
                do throws(Failure) { try body(run.bytes) } catch { throw .body(error) }
                position += run.range.count
            }
        } else if entry.method == Method.stored, !entry.isEncrypted {
            let payload = file.bytes.extracting(range)
            // As in the other form: the compressed size isn't tied to the recorded one, so check before `body`.
            written = UInt64(payload.byteCount)
            guard written == entry.uncompressedSize else {
                throw .zip(.sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written))
            }
            crc = ZipDecoder.checksum(of: range, in: file, readsWhole: decoder.readsWhole)
            do throws(Failure) { try body(payload) } catch { throw .body(error) }
        } else {
            do throws(ZipError) {
                if payloadPlace.isCut {
                    try decoder.beginEntry(CutPayload(volumes!.parts, range), entry: entry, password: password)
                } else {
                    // The mapping is `self`'s (the caller's archive), valid through this call; the decoder reads it only until
                    // `endEntry`, below.
                    try decoder.beginEntry(of: file, range, entry: entry, password: password)
                }
            } catch {
                throw .zip(error)
            }
            defer { decoder.endEntry() }
            while true {
                let next: (chunk: ZipDecoder.Chunk, finished: Bool)
                do throws(ZipError) {
                    // Unsafe: a chunk is a pointer into the decoder's buffer. Safe: read below, before the next call.
                    try unsafe next = decoder.nextChunk(into: 0)
                } catch {
                    throw .zip(error)
                }
                // Unsafe: a span over the decoder's buffer. Safe: nothing writes it until the next `nextChunk`, and
                // the span ends with this iteration.
                let chunk = unsafe RawSpan(_unsafeBytes: next.chunk.bytes)
                if !chunk.isEmpty {
                    // Checked before `body` sees the chunk: an entry decoding past its recorded size (a stream of
                    // zeros declaring 2 MiB streamed a gigabyte) stops at its first chunk beyond it. A chunk is at
                    // most 1 MiB and `written` at most the size (< 2^62), so the sum can't overflow.
                    written &+= UInt64(chunk.byteCount)
                    guard written <= entry.uncompressedSize else {
                        throw .zip(.sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written))
                    }
                    crc = ZipDecoder.crc32(crc, chunk)
                    do throws(Failure) { try body(chunk) } catch { throw .body(error) }
                }
                if unsafe next.finished { break }
            }
        }
        do throws(ZipError) {
            try Self.check(entry, written: written, crc: crc)
        } catch {
            throw .zip(error)
        }
    }

    /// Checks an entry's output size and CRC-32 after its last chunk.
    ///
    /// - Throws: ``ZipError/sizeMismatch(_:expected:actual:)`` for an entry of the wrong size;
    ///   ``ZipError/crcMismatch(_:expected:actual:)``.
    @inlinable
    internal static func check(_ entry: ZipEntry, written: UInt64, crc: UInt) throws(ZipError) {
        guard written == entry.uncompressedSize else {
            throw .sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written)
        }
        guard crc == UInt(entry.crc32) || !entry.checksCRC else {
            throw .crcMismatch(entry.path, expected: entry.crc32, actual: UInt32(truncatingIfNeeded: crc))
        }
    }

    /// The entry's full decompressed contents, verified.
    ///
    /// Holds the whole entry in memory; use ``contents(of:using:password:_:)-77zt7`` to stream large entries.
    ///
    /// - Parameters:
    ///   - entry: The entry to read.
    ///   - password: The password, for encrypted entries.
    /// - Returns: The decompressed bytes.
    /// - Throws: The errors of ``contents(of:using:password:_:)-77zt7``.
    func contents(of entry: ZipEntry, password: String? = nil) throws(ZipError) -> Data {
        var result = Data(capacity: Int(min(entry.uncompressedSize, 1 << 30)))
        try contents(of: entry, password: password) { chunk in
            result.append(copying: chunk)
        }
        return result
    }

    /// The byte count of the entry's payload, found through its local header (the benchmarks' "Locate" row).
    ///
    /// - Throws: The errors of ``payload(of:in:)``.
    func payloadCount(of entry: ZipEntry) throws(ZipError) -> Int {
        guard volumes == nil else { return try locatePayload(of: entry).range.count }
        return try Self.payload(of: entry, in: file.bytes).byteCount
    }

    /// Where an entry's payload is.
    @usableFromInline
    internal struct Payload {
        @usableFromInline let file: MappedFile
        /// Its range in `file`; in the whole split archive, when it's cut.
        @usableFromInline let range: Range<Int>
        /// Whether it goes on from one part of a split archive to the next.
        @usableFromInline let isCut: Bool

        @usableFromInline init(file: MappedFile, range: Range<Int>, isCut: Bool) {
            self.file = file
            self.range = range
            self.isCut = isCut
        }
    }

    /// The entry's payload, in one file or in several.
    ///
    /// - Throws: The errors of ``payload(of:in:)``.
    @usableFromInline
    internal func locatePayload(of entry: ZipEntry) throws(ZipError) -> Payload {
        guard let volumes else { return try Payload(file: file, range: payloadRange(of: entry), isCut: false) }
        let parts = volumes.parts
        let start = try Self.payloadStart(of: entry, in: parts)
        guard start <= UInt64(parts.count), entry.compressedSize <= UInt64(parts.count) - start else {
            throw .truncated("local file header for '\(entry.path)'")
        }
        let range = Int(start)..<Int(start + entry.compressedSize)
        let run = parts.run(at: range)
        return run.range.count == range.count ? Payload(file: run.file, range: run.range, isCut: false) : Payload(file: file, range: range, isCut: true)
    }

    /// Where the entry's payload starts in a split archive. The header may be cut itself, by a tool that doesn't look; only
    /// its payload's place matters after it.
    private static func payloadStart(of entry: ZipEntry, in parts: MappedParts) throws(ZipError) -> UInt64 {
        var scratch: RawStorage?
        do throws(BytesError) {
            return try parts.withBytes(at: entry.localHeaderOffset, count: LocalFileHeader.byteCount, scratch: &scratch) { bytes throws(BytesError) in
                let header = try bytes.read(LocalFileHeader.self, at: 0)
                return entry.localHeaderOffset + UInt64(LocalFileHeader.byteCount + header.nameLength + header.extraLength)
            }
        } catch {
            throw error.zipError("local file header for '\(entry.path)'")
        }
    }

    /// ``contents(of:using:password:_:)-77zt7`` in a split archive.
    @usableFromInline
    internal func splitContents(
        of entry: ZipEntry, using decoder: inout ZipDecoder, password: String?, _ body: (RawSpan) throws(ZipError) -> Void
    ) throws(ZipError) {
        do throws(ZipContentsError<ZipError>) {
            try readContents(of: entry, using: &decoder, password: password, body)
        } catch {
            switch error {
            case let .zip(error), let .body(error): throw error
            }
        }
    }

    /// The range of the entry's payload (compressed, possibly encrypted) in the archive file.
    ///
    /// - Throws: The errors of ``payload(of:in:)``.
    @usableFromInline
    internal func payloadRange(of entry: ZipEntry) throws(ZipError) -> Range<Int> {
        let archive = file.bytes
        guard let range = try archive.byteOffsets(of: Self.payload(of: entry, in: archive)) else {
            throw .truncated("payload for '\(entry.path)'")
        }
        return range
    }

    /// Walks the entry's local file header to its payload and returns the payload's span.
    ///
    /// - Parameters:
    ///   - entry: The entry whose payload to find.
    ///   - archive: The whole archive.
    /// - Returns: The `entry.compressedSize` bytes after the local header, borrowing `archive`.
    /// - Throws: ``ZipError/truncated(_:)`` if the header or payload runs past the archive's end;
    ///   ``ZipError/badSignature(_:)`` if there's no local file header at the entry's offset.
    @usableFromInline
    @_lifetime(copy archive)
    internal static func payload(of entry: ZipEntry, in archive: RawSpan) throws(ZipError) -> RawSpan {
        do throws(BytesError) {
            var reader = try LittleEndianBytesReader(archive, atByteOffset: entry.localHeaderOffset)
            let header = try reader.read(LocalFileHeader.self)
            // The local name/extra lengths can differ from the central directory's, so use these.
            try reader.skip(byteCount: header.nameLength + header.extraLength)
            return try reader.read(byteCount: entry.compressedSize)
        } catch {
            throw error.zipError("local file header for '\(entry.path)'")
        }
    }
}

/// A payload that goes on from one part of a split archive to the next: read in order, a piece at a time.
@usableFromInline
struct CutPayload {
    let parts: MappedParts
    /// The payload in the whole.
    let range: Range<Int>

    @usableFromInline init(_ parts: MappedParts, _ range: Range<Int>) {
        self.parts = parts
        self.range = range
    }

    /// Calls `body` with the payload's bytes in `piece` (offsets in it), together: joined in `scratch` when they're cut.
    func withBytes<R, E: Error>(_ piece: Range<Int>, scratch: inout RawStorage?, _ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        try parts.withBytes((range.lowerBound + piece.lowerBound)..<(range.lowerBound + piece.upperBound), scratch: &scratch, body)
    }
}

extension MappedParts {
    /// Calls `body` with up to `count` bytes from `offset`: as many as there are.
    func withBytes<R, E: Error>(at offset: UInt64, count: Int, scratch: inout RawStorage?, _ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        let start = Int(min(offset, UInt64(self.count)))
        return try withBytes(start..<(start + min(count, self.count - start)), scratch: &scratch, body)
    }

    /// Whether they start as a ZIP archive does: a local header, or a split archive's marker.
    var beginsAZipArchive: Bool {
        var scratch: RawStorage?
        return withBytes(at: 0, count: 4, scratch: &scratch) { bytes in
            guard bytes.byteCount == 4 else { return false }
            switch UInt32(littleEndian: bytes.load(fromByteOffset: 0, as: UInt32.self)) {
            case 0x0403_4B50, 0x0807_4B50, 0x3030_4B50: return true
            default: return false
            }
        }
    }
}

extension BytesError {
    /// The archive error for failing to read `what`: truncation, a signature mismatch, or otherwise corrupt data.
    ///
    /// - Parameter what: The structure being read, for the error's message.
    /// - Returns: ``ZipError/truncated(_:)`` for `insufficientData`, ``ZipError/badSignature(_:)`` for
    ///   `mismatch`, and ``ZipError/invalidRecord(_:_:)`` with the error for the rest.
    func zipError(_ what: String) -> ZipError {
        switch self {
        case .insufficientData: .truncated(what)
        case .mismatch: .badSignature(what)
        // The parser doesn't use typed views, writing, raw-value fields, limits, or checksums, which throw these.
        case .misaligned, .insufficientCapacity, .limitExceeded, .invalidValue, .trailingData, .checksumMismatch,
             .unsupported: .invalidRecord(self, what)
        }
    }
}

public extension ZipArchive {
    /// Whether the program in `file` is a self-extracting ZIP archive: an end of central directory record near its end
    /// whose directory is where it says, with entries.
    static func isSelfExtractor(_ file: MappedFile) -> Bool {
        guard let location = try? readCentralDirectoryLocation(MappedParts(file), volumes: nil).location,
              location.entryCount > 0, location.followingRecord >= location.size else { return false }
        return CentralDirectoryHeader.hasMagic(file.bytes.bytes(from: location.followingRecord - location.size))
    }

    /// The most bytes of an end record and its comment.
    static var maximumEndRecordByteCount: Int { endRecordByteCount + 0xFFFF }
    private static var endRecordByteCount: Int { 22 }

    /// Whether `tail`, a file's last bytes (``maximumEndRecordByteCount``, or all there are), ends with an end record and its comment, all of it. Asked before ``isAppended(to:)``,
    /// which needs the whole file mapped.
    static func isEndRecord(endOf tail: RawSpan) -> Bool {
        guard let offset = try? findEndOfCentralDirectory(tail), let record = try? tail.read(EndOfCentralDirectory.self, at: offset) else { return false }
        return offset + endRecordByteCount + Int(record.commentLength) == tail.byteCount
    }

    /// Whether `file`, of which nothing else says that it's an archive, ends with a whole one: a script's (Python's `.pyz`,
    /// a `.jar` made to run), a Unix program's, any bytes'. Stricter than ``isSelfExtractor(_:)``, as any file may be
    /// asked: the end record, with its comment, is the file's last bytes, the directory lies right before it, and the first
    /// entry is where that says.
    static func isAppended(to file: MappedFile) -> Bool {
        guard let end = try? readCentralDirectoryLocation(MappedParts(file), volumes: nil), end.endsTheFile, end.location.lastDisk == 0,
              end.location.entryCount > 0, end.location.followingRecord >= end.location.size else { return false }
        let start = end.location.followingRecord - end.location.size
        guard start >= end.location.offset, let first = try? file.bytes.bytes(from: start).read(CentralDirectoryHeader.self, at: 0) else { return false }
        // (A ZIP64 archive's first entry begins the archive, unless it was changed since.)
        let entry = first.localHeaderOffset == .max ? 0 : UInt64(first.localHeaderOffset)
        return LocalFileHeader.hasMagic(file.bytes.bytes(from: start - end.location.offset + entry))
    }
}
