internal import Bytes
internal import BytesCompression
internal import BytesFoundation
import Disk
import Foundation
import Synchronization
import System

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

    /// The entry's name as stored, relative to the archive root. UTF-8 if it validates, otherwise code page 437.
    ///
    /// Made on each use (read it once where it's used repeatedly): extraction and verification read the name's bytes
    /// instead. An entry keeps its archive's mapping alive, as the archive does, until the last copy of either goes.
    public var path: String { name.string }
    /// The name: its bytes in the mapped central directory, or a converted copy.
    let name: Name
    /// What the entry is.
    public let kind: Kind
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
    public let localHeaderOffset: UInt64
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
    /// The modification time in seconds since 1970; NaN for none.
    ///
    /// Stored as a `Double`, not a `Date?`: `Date` is a resilient Foundation type, so a struct holding one is
    /// copied, moved, and destroyed through value witnesses, and every entry is copied into the array as it's
    /// parsed (2,000 entries: 6.0 → … M instructions; see `Benchmarks/RESULTS.md`, 2026-11-18).
    let modificationTime: Double

    /// The Unix permission bits (including setuid, setgid, and sticky) when the archive was made on Unix and
    /// they're nonzero; `nil` otherwise.
    public var posixPermissions: Int? { permissionBits == 0 ? nil : Int(permissionBits) }

    /// The modification time: the extended timestamp field's UTC time if present, then the NTFS or old
    /// Info-ZIP Unix field's, otherwise the MS-DOS date and time read as local time. `nil` if no date can be
    /// built from the DOS fields.
    public var modificationDate: Date? { modificationTime.isNaN ? nil : Date(timeIntervalSince1970: modificationTime) }

    // Bit 0. (A mask, not `Bytes`' `flags[bit: 0]`: `Bytes` is imported `internal`, so inlinable public code
    // can't use it.)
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
    /// Bit 1, for LZMA entries: the stream ends with an end marker.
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
/// Reads stored, deflated, Deflate64, bzip2, LZMA, and xz entries, ZIP64, traditional and WinZip AES
/// encryption, and archives with data before them (self-extracting archives). Multi-disk archives are
/// rejected. It's `Sendable`: the mapping is immutable, so entries can be read from several tasks at once.
public struct ZipArchive: Sendable {
    /// The compression methods that can be read, as ``ZipEntry/method`` values.
    public enum Method {
        /// Method 0: no compression.
        public static let stored: UInt16 = 0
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
        /// Method 99: WinZip AES. The real method is in the entry's AES extra field (``ZipEntry/method``
        /// reports that one).
        public static let aes: UInt16 = 99

        /// Whether entries with `method` can be decompressed: stored, LZMA (its format is read from the payload), and
        /// every method BytesCompression maps to a format (`DecompressionFormat(zipMethod:uncompressedSize:)`).
        public static func isSupported(_ method: UInt16) -> Bool {
            method == stored || method == lzma || DecompressionFormat(zipMethod: method, uncompressedSize: nil) != nil
        }

        /// A short name for `method`, as listings show it.
        public static func name(_ method: UInt16) -> String {
            switch method {
            case stored: "Stored"
            case 1: "Shrunk"
            case 2...5: "Reduced"
            case 6: "Imploded"
            case deflated: "Deflated"
            case deflate64: "Deflate64"
            case bzip2: "BZip2"
            case lzma: "LZMA"
            case zstd: "Zstd"
            case xz: "XZ"
            case 98: "PPMd"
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
    @usableFromInline let file: MappedFile

    /// Opens and indexes an archive.
    ///
    /// Memory-maps the file and parses the central directory; entry contents aren't read until requested.
    ///
    /// - Parameter path: The archive's path.
    /// - Throws: ``ZipError/disk(_:)`` with Disk's error (`.system("open", path: PATH, .noSuchFileOrDirectory)`, say)
    ///   if the file can't be opened or mapped; ``ZipError/notAZipArchive`` if there's no end of central directory
    ///   record; ``ZipError/multiDiskUnsupported`` for a spanned archive; ``ZipError/truncated(_:)``,
    ///   ``ZipError/badSignature(_:)``, or ``ZipError/invalidRecord(_:_:)`` if the central directory is damaged.
    ///
    /// The mapping lives as long as the archive and its copies (they share it): it's unmapped when the last goes, not
    /// by a `close()`, which a copy (an extraction's job) would outlive.
    public init(path: FilePath) throws(ZipError) {
        self.path = path
        // Memory-map the archive (Disk's `MappedFile`) so large files aren't read into RAM up front. Everything
        // below parses `file.bytes` (a RawSpan) in place.
        let file: MappedFile
        do throws(DiskError) {
            file = try MappedFile(path: path)
        } catch {
            throw ZipError(error)
        }
        self.file = file
        (entries, comment, leadingByteCount) = try Self.readDirectory(file)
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

        var isSaturated: Bool { entryCount == UInt16.max || size == UInt32.max || offset == UInt32.max }
    }

    private static func readDirectory(_ file: MappedFile) throws(ZipError) -> (entries: [ZipEntry], comment: String, leading: UInt64) {
        let archive = file.bytes
        let eocdOffset = try findEndOfCentralDirectory(archive)
        let (location, comment) = try readCentralDirectoryLocation(archive, eocdOffset: eocdOffset)

        // Data before the archive (a self-extractor's program) shifts everything: offsets count from the
        // archive's own start. The directory really starts `size` bytes before the record after it.
        var leading: UInt64 = 0
        if location.followingRecord >= location.size {
            let actual = location.followingRecord - location.size
            if actual > location.offset, location.entryCount == 0 || CentralDirectoryHeader.hasMagic(archive.bytes(from: actual)) {
                leading = actual - location.offset
            }
        }

        var entries: [ZipEntry] = []
        entries.reserveCapacity(Int(min(location.entryCount, 1 << 20)))
        var times = DOSTimeConverter()
        var directory: LittleEndianBytesReader
        do throws(BytesError) {
            var reader = try LittleEndianBytesReader(archive, atByteOffset: location.offset + leading)
            directory = try reader.readSection(byteCount: location.size)
        } catch {
            throw error.zipError("central directory")
        }
        // Where the directory starts in the file: names are kept as offsets into it.
        let base = Int(truncatingIfNeeded: location.offset + leading)
        // An entry that fails is named by its number and its offset in the file (`located(_:in:)`, after rewinding to
        // the entry's start: the extra fields' errors are thrown from inside it).
        var start = directory.position
        do throws(BytesError) {
            for _ in 0..<location.entryCount {
                start = directory.position
                try entries.append(readCentralDirectoryEntry(&directory, file: file, base: base, leading: leading, times: &times))
            }
            // More entries than recorded: a count that wrapped past 65,535 in an archive without ZIP64 records.
            while directory.remainingByteCount >= 46, CentralDirectoryHeader.hasMagic(directory.remainingBytes) {
                start = directory.position
                try entries.append(readCentralDirectoryEntry(&directory, file: file, base: base, leading: leading, times: &times))
            }
        } catch {
            directory.rewind(to: start)
            throw error.zipError("central directory entry \(entries.count) at byte \(directory.located(error, in: archive).byteOffset)")
        }
        return (entries, comment, leading)
    }

    private static func readCentralDirectoryLocation(
        _ archive: RawSpan, eocdOffset: Int
    ) throws(ZipError) -> (CentralDirectoryLocation, comment: String) {
        var location: CentralDirectoryLocation
        var spansDisks = false
        var comment = ""
        do throws(BytesError) {
            var eocd = try LittleEndianBytesReader(archive, atByteOffset: eocdOffset)
            let record = try eocd.read(EndOfCentralDirectory.self)
            location = CentralDirectoryLocation(
                entryCount: UInt64(record.entryCount),
                size: UInt64(record.size),
                offset: UInt64(record.offset),
                followingRecord: UInt64(eocdOffset)
            )
            // The comment, or as much of it as there is.
            comment = try decodeName(Span(viewing: eocd.read(byteCount: min(record.commentLength, eocd.remainingByteCount))))

            // ZIP64: saturated fields mean the real values live in the ZIP64 EOCD record, which a
            // fixed-size locator immediately before the classic EOCD points to.
            if location.isSaturated, eocdOffset >= 20,
               let locator = try? archive.read(Zip64Locator.self, at: eocdOffset - 20) { // Another signature: no ZIP64 records.
                // The recorded offset doesn't count prepended data; the record usually sits right before
                // the locator (56 bytes, without extensible data).
                var recordOffset = locator.recordOffset
                let usual = UInt64(eocdOffset - 20) &- 56
                if !Zip64EndOfCentralDirectory.hasMagic(archive.bytes(from: recordOffset)),
                   eocdOffset >= 76, Zip64EndOfCentralDirectory.hasMagic(archive.bytes(from: usual)) {
                    recordOffset = usual
                }
                let zip64Record = try archive.read(Zip64EndOfCentralDirectory.self, at: recordOffset)
                location.entryCount = zip64Record.entryCount
                location.size = zip64Record.size
                location.offset = zip64Record.offset
                location.followingRecord = recordOffset
                // Bounded as the entries' sizes and offsets are (`maximumSize`).
                guard location.entryCount < maximumSize, location.size < maximumSize, location.offset < maximumSize else {
                    throw BytesError.invalidValue
                }
                return (location, comment)
            }
            spansDisks = record.diskNumber != 0 || record.directoryDisk != 0
        } catch {
            throw error.zipError("end of central directory")
        }
        guard !spansDisks else { throw .multiDiskUnsupported }
        return (location, comment)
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
        _ directory: inout LittleEndianBytesReader, file: MappedFile, base: Int, leading: UInt64, times: inout DOSTimeConverter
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

        // Seconds since 1970, NaN for none (not `Date?`: see `ZipEntry.modificationTime`).
        var modificationTime = Double.nan
        var fallbackTime = Double.nan // From fields that the extended timestamp overrides.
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
                    modificationTime = try Double(field.read(Int32.self, asSigned: Byte4.self))
                }
            case .ntfs:
                try field.skip(byteCount: 4)
                try field.forEachRecord(tag: Byte2.self, length: Byte2.self, stoppingAtIncompleteRecord: true) {
                    tag, attribute throws(BytesError) in
                    if tag == 1, attribute.remainingByteCount >= 8 {
                        // A FILETIME: 100-nanosecond intervals since 1601, converted exactly, then to seconds.
                        let time = try Timestamp(windowsFileTime: attribute.read(UInt64.self))
                        fallbackTime = Double(time.seconds) + Double(time.nanoseconds) / 1e9
                    }
                }
            case .infoZipUnixOld:
                if field.remainingByteCount >= 8 {
                    try field.skip(byteCount: 4)
                    fallbackTime = try Double(field.read(UInt32.self))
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
            modificationTime: !modificationTime.isNaN ? modificationTime
                : !fallbackTime.isNaN ? fallbackTime : times.time(header.date, header.time),
            encryption: encryption,
            ownerID: ownerID,
            groupID: groupID,
            dosTime: header.time.rawValue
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
    ///   - modificationTime: The entry's modification time in seconds since 1970, or NaN if unknown.
    ///   - encryption: How the entry is encrypted, if it is.
    ///   - ownerID: The Unix UID, if recorded.
    ///   - groupID: The Unix GID, if recorded.
    ///   - dosTime: The raw MS-DOS time.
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
        modificationTime: Double,
        encryption: ZipEncryption?,
        ownerID: UInt32?,
        groupID: UInt32?,
        dosTime: UInt16
    ) -> ZipEntry {
        // The high byte of "version made by" is the host OS; Unix's st_mode is the high 16 bits. The `S_IF…`
        // constants are written out: Darwin's are imported as getters, each an out-of-line call.
        let host = versionMadeBy[ZipAttributes.host]
        let mode = host == 3 || host == 19 ? externalAttributes[ZipAttributes.unixMode] : 0
        let fileType = mode & 0o170000 // S_IFMT
        let fromDOS = switch host {
        case 0, 11, 14: true // MS-DOS (FAT), NTFS, VFAT
        default: false
        }
        let name: ZipEntry.Name = if let unicodeName {
            ZipEntry.Name(converted(unicodeName, fromDOS: fromDOS))
        } else if let utf8 = try? UTF8Span(validating: Span(viewing: nameBytes)) {
            // The usual name: its bytes where they are, unless backslashes become slashes.
            fromDOS && containsBackslash(Span(viewing: nameBytes)) ? ZipEntry.Name(converted(String(copying: utf8), fromDOS: true))
                : ZipEntry.Name(.mapped(file, offset: nameOffset, count: nameBytes.byteCount))
        } else {
            ZipEntry.Name(converted(decodeName(Span(viewing: nameBytes)), fromDOS: fromDOS))
        }
        let isDirectory = name.lastByte == UInt8(ascii: "/") || fileType == 0o040000 /* S_IFDIR */
            || externalAttributes[ZipAttributes.dosDirectory]
        let kind: ZipEntry.Kind = if isDirectory {
            .directory
        } else if fileType == 0o120000 /* S_IFLNK */ {
            .symlink
        } else {
            .file
        }
        return ZipEntry(
            name: name,
            kind: kind,
            method: method,
            flags: flags,
            crc32: crc,
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            localHeaderOffset: localHeaderOffset,
            encryption: encryption,
            ownerID: ownerID,
            groupID: groupID,
            hostSystem: UInt8(host),
            dosTime: dosTime,
            permissionBits: UInt16(mode & 0o7777),
            modificationTime: modificationTime
        )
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

    /// Decodes an entry name as UTF-8 if it validates, otherwise as code page 437.
    ///
    /// Flag bit 11 means UTF-8; otherwise the spec says IBM code page 437. In practice many tools (Info-ZIP,
    /// ditto) write UTF-8 without setting the flag, so this ignores the flag and prefers UTF-8 whenever it
    /// validates.
    ///
    /// - Parameter bytes: The raw name bytes.
    /// - Returns: The decoded name.
    static func decodeName(_ bytes: Span<UInt8>) -> String {
        if let utf8 = try? UTF8Span(validating: bytes) {
            return String(copying: utf8)
        }
        var scalars = String.UnicodeScalarView()
        for index in bytes.indices {
            let byte = bytes[index]
            scalars.append(byte < 0x80 ? Unicode.Scalar(byte) : codePage437High[Int(byte - 0x80)])
        }
        return String(scalars)
    }

    /// The high half of CP437 (the low half is ASCII), mapped by CoreFoundation.
    private static let codePage437High: [Unicode.Scalar] = {
        let encoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue))
        )
        return (0x80...0xFF).map { byte in
            String(data: Data([UInt8(byte)]), encoding: encoding)?.unicodeScalars.first ?? "\u{FFFD}"
        }
    }()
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
        let archive = file.bytes
        let payload = try Self.payload(of: entry, in: archive)

        // Closure literals (not a local func passed as a value), so `crc` and `written` stay on the
        // stack instead of being boxed on the heap: measured 2 mallocs per entry before this. (The decoder's own
        // loop, not ``readContents(of:using:password:_:)``'s: measured 415 fewer instructions per small entry.)
        var crc: UInt = 0
        var written: UInt64 = 0
        if entry.method == Method.stored, !entry.isEncrypted {
            // The payload is the compressed size, which nothing ties to the recorded size: a stored entry claiming a
            // gigabyte compressed and 10 bytes uncompressed would hand the caller the gigabyte.
            written = UInt64(payload.byteCount)
            guard written == entry.uncompressedSize else {
                throw .sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written)
            }
            crc = ZipDecoder.crc32(0, payload)
            try body(payload)
        } else {
            try decoder.decode(payload, entry: entry, password: password) { chunk throws(ZipError) in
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
        let range: Range<Int>
        do throws(ZipError) {
            range = try payloadRange(of: entry)
        } catch {
            throw .zip(error)
        }

        // `crc` and `written` stay on the stack: nothing captures them.
        var crc: UInt = 0
        var written: UInt64 = 0
        if entry.method == Method.stored, !entry.isEncrypted {
            let payload = file.bytes.extracting(range)
            // As in the other form: the compressed size isn't tied to the recorded one, so check before `body`.
            written = UInt64(payload.byteCount)
            guard written == entry.uncompressedSize else {
                throw .zip(.sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written))
            }
            crc = ZipDecoder.crc32(0, payload)
            do throws(Failure) { try body(payload) } catch { throw .body(error) }
        } else {
            // Unsafe: the payload in the mapping, which `self` (the caller's archive) keeps valid through this call;
            // the decoder reads it only until `endEntry`, below.
            let payload = unsafe file.buffer(range)
            do throws(ZipError) {
                try unsafe decoder.beginEntry(payload, entry: entry, password: password)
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
    package func payloadCount(of entry: ZipEntry) throws(ZipError) -> Int {
        try Self.payload(of: entry, in: file.bytes).byteCount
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
