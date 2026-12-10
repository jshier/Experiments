internal import Bytes
internal import BytesCrypto
internal import Disk

// RAR5's container (RARLAB's technote; unrar 7.3.2's `arcread.cpp`, `headers5.hpp`, `archive.cpp`): the signature
// `Rar!\x1A\x07\x01\x00`, then headers, each a CRC-32, a size (a vint of at most 3 bytes: headers are at most 2 MiB),
// and the header: its type, flags, the extra area's and the data area's sizes, the type's fields, the extra records;
// the data area follows the header. Every number is a vint (7 bits a byte, low first, at most 10 bytes) unless it's a
// fixed 4- or 8-byte little-endian field.
//
// This package's container, volume, name, and link rules are derived from unrar's source (`arcread.cpp`,
// `archive.cpp`, `pathfn.cpp`, `volume.cpp`, `extract.cpp`, `ulinks.cpp`). The unRAR licence: "UnRAR source code may be
// used in any software to handle RAR archives without limitations free of charge, but cannot be used to develop RAR
// (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is proprietary. Distribution of
// modified UnRAR source code in separate form or as a part of other software is permitted, provided that full text of
// this paragraph, starting from "UnRAR source code" words, is included in license, or in documentation if license is
// not available, and in source code comments of resulting package."

/// Where an archive starts, and which format it is: the signature at the file's start or, past a self-extracting
/// stub, the first one within ``maximumSFXSize`` bytes (unrar's `Archive::IsArchive`).
enum Signature {
    enum Format: Equatable {
        /// RAR 1.4: `RE~^`.
        case rar14
        /// RAR 1.5–4.x: `Rar!\x1A\x07\x00`.
        case rar15
        /// RAR 5.0 and later: `Rar!\x1A\x07\x01\x00`.
        case rar50
        /// `Rar!\x1A\x07` and 2–4: a format newer than RAR5 (unrar refuses it by name).
        case future(UInt8)
    }

    /// unrar's `MAXSFXSIZE`: a signature must lie within the file's first 4 MiB.
    static let maximumSFXSize = 0x40_0000
    /// The size of RAR5's signature.
    static let rar5Size = 8

    /// The format of the signature at `offset` (`count` bytes available from it), or `nil`.
    static func format(at offset: Int, in bytes: RawSpan, count: Int) -> Format? {
        guard count >= 4, bytes.load(fromByteOffset: offset, as: UInt8.self) == 0x52 else { return nil }
        let second = bytes.load(fromByteOffset: offset + 1, as: UInt8.self)
        if second == 0x45 {
            let rest = (bytes.load(fromByteOffset: offset + 2, as: UInt8.self), bytes.load(fromByteOffset: offset + 3, as: UInt8.self))
            return rest == (0x7E, 0x5E) ? .rar14 : nil
        }
        guard count >= 7, second == 0x61, bytes.load(fromByteOffset: offset + 2, as: UInt8.self) == 0x72,
              bytes.load(fromByteOffset: offset + 3, as: UInt8.self) == 0x21, bytes.load(fromByteOffset: offset + 4, as: UInt8.self) == 0x1A,
              bytes.load(fromByteOffset: offset + 5, as: UInt8.self) == 0x07 else { return nil }
        switch bytes.load(fromByteOffset: offset + 6, as: UInt8.self) {
        case 0: return .rar15
        case 1: return .rar50
        case let version where version < 5: return .future(version)
        default: return nil
        }
    }

    /// The first signature: at offset 0, else the first within ``maximumSFXSize`` bytes (a RAR 1.4 one in the first
    /// 256 KiB counts only if the stub says `RSFX` at offset 28, as RAR 1.4's self-extractors did).
    static func find(_ bytes: RawSpan) -> (format: Format, offset: Int)? {
        let count = bytes.byteCount
        if let format = format(at: 0, in: bytes, count: count) { return (format, 0) }
        let limit = min(count, maximumSFXSize)
        var offset = 1
        while offset < limit {
            if bytes.load(fromByteOffset: offset, as: UInt8.self) == 0x52, let format = format(at: offset, in: bytes, count: limit - offset) {
                if format == .rar14, offset + 4 <= 0x40000, min(count, 0x40000) > 31, !hasRSFX(bytes) {
                    offset += 1
                    continue
                }
                return (format, offset)
            }
            offset += 1
        }
        return nil
    }

    private static func hasRSFX(_ bytes: RawSpan) -> Bool {
        bytes.load(fromByteOffset: 28, as: UInt8.self) == 0x52 && bytes.load(fromByteOffset: 29, as: UInt8.self) == 0x53
            && bytes.load(fromByteOffset: 30, as: UInt8.self) == 0x46 && bytes.load(fromByteOffset: 31, as: UInt8.self) == 0x58
    }
}

/// Reads a header's fields within its bounds: every read past `end` throws.
struct FieldReader: ~Escapable {
    let bytes: RawSpan
    var position: Int
    var end: Int

    @_lifetime(copy bytes)
    init(_ bytes: RawSpan, from start: Int, to end: Int) {
        self.bytes = bytes
        position = start
        self.end = end
    }

    var remaining: Int { end - position }

    /// A vint: 7 bits a byte, low group first, at most 10 bytes.
    mutating func vint() throws(RarError) -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while position < end, shift < 70 {
            let byte = bytes.load(fromByteOffset: position, as: UInt8.self)
            position += 1
            value |= UInt64(byte & 0x7F) &<< shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        throw .invalidHeader("header (a number runs past its end)")
    }

    /// A vint that must fit an `Int` (a size, a count).
    mutating func size() throws(RarError) -> Int {
        let value = try vint()
        guard value <= UInt64(Int.max) else { throw .invalidHeader("header (a size past 2^63)") }
        return Int(value)
    }

    mutating func byte() throws(RarError) -> UInt8 {
        guard position < end else { throw .invalidHeader("header (a field runs past its end)") }
        defer { position += 1 }
        return bytes.load(fromByteOffset: position, as: UInt8.self)
    }

    mutating func uint32() throws(RarError) -> UInt32 {
        guard end - position >= 4 else { throw .invalidHeader("header (a field runs past its end)") }
        defer { position += 4 }
        // Unsafe: an unaligned load of a trivial integer. Safe: the 4 bytes are within the span (checked above).
        return UInt32(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromByteOffset: position, as: UInt32.self))
    }

    mutating func uint64() throws(RarError) -> UInt64 {
        guard end - position >= 8 else { throw .invalidHeader("header (a field runs past its end)") }
        defer { position += 8 }
        // Unsafe: an unaligned load of a trivial integer. Safe: the 8 bytes are within the span (checked above).
        return UInt64(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromByteOffset: position, as: UInt64.self))
    }

    /// The next `count` bytes' range in `bytes`.
    mutating func range(_ count: Int) throws(RarError) -> Range<Int> {
        guard count >= 0, end - position >= count else { throw .invalidHeader("header (a field runs past its end)") }
        defer { position += count }
        return position..<(position + count)
    }

    mutating func array(_ count: Int) throws(RarError) -> [UInt8] {
        let range = try range(count)
        return [UInt8](copying: bytes.extracting(range))
    }
}

// MARK: The headers

/// The main archive header's fields.
struct MainHeader {
    var isVolume = false
    /// The volume's number: 0 for the first (and for an archive that isn't a volume).
    var volumeNumber = 0
    var isSolid = false
    var isLocked = false
    var hasRecoveryRecord = false
}

/// The archive encryption header: every header after it is encrypted (AES-256-CBC, an IV before each).
struct HeaderEncryption: Sendable {
    var parameters: EncryptionParameters
}

/// A file or service header, and its data area: its variable-length fields as ranges of its volume's bytes (nothing
/// allocated per header but an encryption record's or an owner record's fields).
struct FileHeader {
    var isService: Bool
    /// The block flags: extra, data, split before, split after, child, inherited.
    var blockFlags: UInt64
    var fileFlags: UInt64
    /// `nil`: unknown (the file was archived from a stream).
    var unpackedSize: UInt64?
    var attributes: UInt64
    var crc: UInt32?
    var compression: UInt64
    var hostOS: UInt64
    /// The name as stored (UTF-8), at most 64 KiB (unrar's `MAXPATHSIZE`): its range in the volume.
    var name: Range<Int>
    /// The data area in its volume.
    var data: Range<Int>
    var volume: Int

    // The extra records.
    var encryption: EncryptionParameters?
    /// The BLAKE2sp hash's 32 bytes in the volume.
    var blake2sp: Range<Int>?
    var times = RarTimes()
    /// The file version (`FHEXTRA_VERSION`), when not 0.
    var version: UInt64?
    var redirection: Redirection?
    var owner: RarOwner?

    var splitBefore: Bool { blockFlags & 0x08 != 0 }
    var splitAfter: Bool { blockFlags & 0x10 != 0 }
    var isDirectory: Bool { fileFlags & 0x01 != 0 }
}

/// A file's times, as stored: Unix seconds (with nanoseconds) or Windows' FILETIME, converted.
struct RarTimes: Sendable, Hashable {
    var modification: Timestamp?
    var creation: Timestamp?
    var access: Timestamp?
}

/// A redirection record: a link or a reference to another file.
struct Redirection: Sendable, Hashable {
    enum Kind: UInt64, Sendable {
        case unixSymbolicLink = 1
        case windowsSymbolicLink = 2
        case junction = 3
        case hardLink = 4
        case fileCopy = 5
    }

    /// The type as stored (1–5 known).
    var type: UInt64
    /// The target as stored (UTF-8): its range in the volume.
    var target: Range<Int>
    /// The target is a directory (`FHEXTRA_REDIR_DIR`).
    var isDirectory: Bool

    var kind: Kind? { Kind(rawValue: type) }
}

/// The Unix owner record: names and numeric IDs, each optional.
public struct RarOwner: Sendable, Hashable {
    public var userName: String?
    public var groupName: String?
    public var userID: UInt32?
    public var groupID: UInt32?
}

/// What a volume's headers say about the volume (its file headers go to a ``HeaderVisitor`` as they're read).
struct VolumeHeaders {
    /// Where the signature starts: past a self-extracting stub, or 0.
    var start = 0
    var main = MainHeader()
    /// Set when the headers after the main header are encrypted: none of them are read.
    var headerEncryption: HeaderEncryption?
    /// Whether an end-of-archive header was read, and whether it says another volume follows.
    var hasEnd = false
    var nextVolume = false
    /// How many file and service headers there are, and their names' bytes: what a catalog reserves.
    var fileCount = 0
    var nameBytes = 0
    /// The header whose data continues in the next volume: the last one split after, unless a header that isn't an
    /// unsplit service header follows it (a volume's quick-open and recovery headers come after its split file).
    var continuing: FileHeader?
    /// The header that continues the previous volume's: the first one that isn't an unsplit service header, if it's
    /// split before.
    var continuation: FileHeader?
    /// Whether ``continuation`` is decided (a header that isn't an unsplit service header was read).
    var sawFile = false

    /// Notes `header` (in order) for the summary.
    mutating func note(_ header: FileHeader) {
        fileCount += 1
        nameBytes += header.name.count
        if header.splitAfter {
            continuing = header
        } else if !header.isUnsplitService {
            continuing = nil
        }
        if !sawFile, !header.isUnsplitService {
            sawFile = true
            continuation = header.splitBefore ? header : nil
        }
    }
}

/// Takes a volume's file and service headers as they're read.
protocol HeaderVisitor {
    mutating func visit(_ header: FileHeader) throws(RarError)
}

/// Reads headers only for their summary (finding volumes).
struct SummaryOnly: HeaderVisitor {
    func visit(_ header: FileHeader) {}
}

enum HeaderType {
    static let main: UInt64 = 1
    static let file: UInt64 = 2
    static let service: UInt64 = 3
    static let encryption: UInt64 = 4
    static let end: UInt64 = 5
}

/// Reads RAR5 headers.
enum HeaderParser {
    /// unrar's `MAX_HEADER_SIZE_RAR5`.
    static let maximumHeaderSize = 0x20_0000
    /// unrar's `MAXPATHSIZE`: names and link targets are read up to this many bytes.
    static let maximumNameSize = 0x1_0000

    /// The format of the archive in `bytes` and where it starts.
    static func signature(_ bytes: RawSpan) throws(RarError) -> Int {
        guard let (format, offset) = Signature.find(bytes) else { throw .notARarArchive }
        switch format {
        case .rar50:
            // The eighth byte must be 0: unrar refuses the file otherwise.
            guard offset + Signature.rar5Size <= bytes.byteCount else { throw .truncated("the signature") }
            guard bytes.load(fromByteOffset: offset + 7, as: UInt8.self) == 0 else { throw .notARarArchive }
            return offset
        case .rar15: throw .unsupportedVersion("RAR 1.5–4.x")
        case .rar14: throw .unsupportedVersion("RAR 1.4")
        case let .future(version): throw .unsupportedVersion("a RAR format newer than 5 (signature version \(version))")
        }
    }

    /// Every header of one volume, up to its end-of-archive header (or the file's end), checked: CRCs, sizes within
    /// the header and the file.
    static func volume(_ bytes: RawSpan, index: Int) throws(RarError) -> VolumeHeaders {
        var none = SummaryOnly()
        return try volume(bytes, index: index, into: &none)
    }

    /// Every header of one volume, as ``volume(_:index:)`` reads them, each file and service header given to `visitor`
    /// in order.
    static func volume<Visitor: HeaderVisitor>(_ bytes: RawSpan, index: Int, into visitor: inout Visitor) throws(RarError) -> VolumeHeaders {
        var headers = VolumeHeaders()
        let start = try signature(bytes)
        headers.start = start
        let count = bytes.byteCount
        var position = start + Signature.rar5Size
        var sawMain = false
        while position < count {
            // The CRC and at least 3 bytes: the smallest header is 7 bytes. Fewer left is the file's end without an
            // end-of-archive header (some writers stop there).
            guard count - position >= 7 else {
                if sawMain { break }
                throw .truncated("the main header")
            }
            // Unsafe: an unaligned load of a trivial integer. Safe: at least 7 bytes are left (checked above).
            let headerCRC = UInt32(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromByteOffset: position, as: UInt32.self))
            // The header's size: a vint of 1–3 bytes.
            var sizeBytes = 0
            var size = 0
            while sizeBytes < 3 {
                let byte = bytes.load(fromByteOffset: position + 4 + sizeBytes, as: UInt8.self)
                size |= Int(byte & 0x7F) << (7 * sizeBytes)
                sizeBytes += 1
                if byte & 0x80 == 0 { break }
                if sizeBytes == 3 { throw .invalidHeader("header at offset \(position) (its size)") }
            }
            guard size > 0 else { throw .invalidHeader("header at offset \(position) (its size)") }
            let headerSize = 4 + sizeBytes + size
            guard headerSize <= count - position else { throw .truncated("the header at offset \(position)") }
            let headerEnd = position + headerSize
            guard CRC32.checksum(bytes.extracting((position + 4)..<headerEnd)) == headerCRC else {
                throw .invalidHeader("header at offset \(position) (its CRC doesn't match)")
            }
            var reader = FieldReader(bytes, from: position + 4 + sizeBytes, to: headerEnd)
            let type = try reader.vint()
            let blockFlags = try reader.vint()
            var extraSize = 0
            if blockFlags & 0x01 != 0 {
                extraSize = try reader.size()
                // unrar: an extra area as large as the header is broken.
                guard extraSize < headerSize else { throw .invalidHeader("header at offset \(position) (its extra area's size)") }
            }
            var dataSize = 0
            if blockFlags & 0x02 != 0 { dataSize = try reader.size() }
            let (next, overflow) = headerEnd.addingReportingOverflow(dataSize)
            guard !overflow, next <= count else { throw .truncated("the data at offset \(headerEnd)") }
            let extra = (headerEnd - extraSize)..<headerEnd

            switch type {
            case HeaderType.main:
                guard !sawMain else { throw .invalidHeader("archive (a second main header)") }
                headers.main = try main(&reader, extra: extra)
                sawMain = true
            case HeaderType.encryption:
                guard !sawMain else { throw .invalidHeader("archive (an encryption header after the main header)") }
                headers.headerEncryption = try HeaderEncryption(parameters: encryption(&reader, isHeader: true))
                // Everything after it is encrypted: nothing more can be read without the key.
                return headers
            case HeaderType.file, HeaderType.service:
                guard sawMain else { throw .invalidHeader("archive (a file header before the main header)") }
                var file = try fileHeader(&reader, extra: extra, isService: type == HeaderType.service, blockFlags: blockFlags)
                file.data = headerEnd..<next
                file.volume = index
                headers.note(file)
                try visitor.visit(file)
            case HeaderType.end:
                guard sawMain else { throw .invalidHeader("archive (an end header before the main header)") }
                headers.hasEnd = true
                // Its flags may be missing (unrar reads a field past a header's end as 0).
                let flags = reader.remaining > 0 ? try reader.vint() : 0
                headers.nextVolume = flags & 0x01 != 0
                return headers
            default:
                // Unknown headers are skipped (unrar reads past them too).
                break
            }
            position = next
        }
        guard sawMain else { throw .truncated("the main header") }
        return headers
    }

    private static func main(_ reader: inout FieldReader, extra: Range<Int>) throws(RarError) -> MainHeader {
        let flags = try reader.vint()
        var header = MainHeader()
        header.isVolume = flags & 0x01 != 0
        header.isSolid = flags & 0x04 != 0
        header.hasRecoveryRecord = flags & 0x08 != 0
        header.isLocked = flags & 0x10 != 0
        if flags & 0x02 != 0 {
            let number = try reader.vint()
            // unrar keeps it in a `uint`.
            guard number < 1 << 32 else { throw .invalidHeader("main header (its volume number)") }
            header.volumeNumber = Int(number)
        }
        // The extra records (the locator, the archive's original name and time) aren't used: quick-open data is never
        // trusted, and recovery data isn't read.
        return header
    }

    /// An encryption record (a file's) or the archive encryption header's fields.
    static func encryption(_ reader: inout FieldReader, isHeader: Bool) throws(RarError) -> EncryptionParameters {
        let version = try reader.vint()
        let flags = try reader.vint()
        let rounds = try reader.byte()
        var parameters = EncryptionParameters(version: version, rounds: rounds, isHeader: isHeader)
        guard version == 0, rounds <= EncryptionParameters.maximumRoundsLog2 else {
            // A version or a KDF count unrar doesn't know: still encrypted, never decryptable.
            parameters.isKnown = false
            return parameters
        }
        parameters.salt = try reader.array(16)
        if !isHeader { parameters.initializationVector = try reader.array(16) }
        parameters.macsChecksums = !isHeader && flags & 0x02 != 0
        if flags & 0x01 != 0 {
            let check = try reader.array(8)
            let checksum = try reader.array(4)
            // The check value is trusted only when its SHA-256's first 4 bytes match (unrar: a damaged check value
            // that the header CRC missed would refuse a right password); RAR 5.21 and earlier wrote zeros in service
            // headers.
            let digest = SHA256.hash(check.span.bytes)
            var matches = true
            for index in 0..<4 where digest[index] != checksum[index] {
                matches = false
            }
            if matches, !check.allSatisfy({ $0 == 0 }) || isHeader { parameters.passwordCheck = check }
        }
        return parameters
    }

    private static func fileHeader(
        _ reader: inout FieldReader, extra: Range<Int>, isService: Bool, blockFlags: UInt64
    ) throws(RarError) -> FileHeader {
        let fileFlags = try reader.vint()
        let unpacked = try reader.vint()
        let attributes = try reader.vint()
        var times = RarTimes()
        if fileFlags & 0x02 != 0 { times.modification = try Timestamp(seconds: Int64(reader.uint32())) }
        let crc: UInt32? = fileFlags & 0x04 != 0 ? try reader.uint32() : nil
        let compression = try reader.vint()
        let hostOS = try reader.vint()
        let nameSize = try reader.size()
        // unrar reads at most `MAXPATHSIZE` bytes of a name.
        let name = try reader.range(min(nameSize, min(reader.remaining, maximumNameSize)))
        var header = FileHeader(
            isService: isService, blockFlags: blockFlags, fileFlags: fileFlags, unpackedSize: fileFlags & 0x08 != 0 ? nil : unpacked,
            attributes: attributes, crc: crc, compression: compression, hostOS: hostOS, name: name, data: 0..<0, volume: 0
        )
        header.times = times
        // The extra area, read from its start (unrar skips any fields before it, and ignores an area that overlaps
        // them).
        if !extra.isEmpty, extra.lowerBound >= reader.position {
            readExtras(reader.bytes, extra, into: &header)
        }
        return header
    }

    /// The extra records (unrar's `ProcessExtra50`): a record that runs past its own size is ignored, as is anything
    /// after a record whose size doesn't fit.
    private static func readExtras(_ bytes: RawSpan, _ area: Range<Int>, into header: inout FileHeader) {
        var outer = FieldReader(bytes, from: area.lowerBound, to: area.upperBound)
        while outer.remaining >= 2 {
            guard let size = try? outer.size(), size > 0, size <= outer.remaining else { return }
            let next = outer.position + size
            // A record's fields are read up to the header's end, not the record's, as unrar reads them (a hash record too
            // small for its hash takes the next record's bytes); the next record starts where its size says.
            var record = FieldReader(bytes, from: outer.position, to: area.upperBound)
            outer.position = next
            guard let type = try? record.vint() else { return }
            do throws(RarError) {
                switch type {
                case 0x01:
                    header.encryption = try encryption(&record, isHeader: false)
                case 0x02:
                    if try record.vint() == 0 { header.blake2sp = try record.range(32) }
                case 0x03:
                    // unrar reads times only from a record of at least 5 bytes.
                    guard size >= 5 else { break }
                    try readTimes(&record, into: &header.times)
                case 0x04:
                    _ = try record.vint()
                    let version = try record.vint()
                    if version != 0 { header.version = version }
                case 0x05:
                    let kind = try record.vint()
                    let flags = try record.vint()
                    let length = try record.size()
                    // As unrar reads it: a record with an empty (or too long) target is ignored; one of type 0
                    // (`FSREDIR_NONE`) makes the entry a plain file again.
                    if length > 0, length < maximumNameSize {
                        header.redirection = kind == 0 ? nil : try Redirection(type: kind, target: record.range(length), isDirectory: flags & 0x01 != 0)
                    }
                case 0x06:
                    header.owner = try owner(&record)
                default:
                    // Service data (0x07) and unknown records.
                    break
                }
            } catch {
                // A record that runs past the header: ignored.
                continue
            }
        }
    }

    /// The high-precision times record: Unix seconds (with nanoseconds when flagged) or Windows FILETIMEs.
    private static func readTimes(_ record: inout FieldReader, into times: inout RarTimes) throws(RarError) {
        let flags = try record.vint()
        let unix = flags & 0x01 != 0
        func read(_ record: inout FieldReader) throws(RarError) -> Timestamp {
            try unix ? Timestamp(seconds: Int64(record.uint32())) : windowsTime(record.uint64())
        }
        var modification = flags & 0x02 != 0 ? try read(&record) : nil
        var creation = flags & 0x04 != 0 ? try read(&record) : nil
        var access = flags & 0x08 != 0 ? try read(&record) : nil
        if unix, flags & 0x10 != 0 {
            // Nanoseconds for each time present, the top 2 bits reserved; values past a second are ignored.
            func adjust(_ time: inout Timestamp?, _ record: inout FieldReader) throws(RarError) {
                guard let value = time else { return }
                let nanoseconds = try record.uint32() & 0x3FFF_FFFF
                if nanoseconds < 1_000_000_000 { time = Timestamp(seconds: value.seconds, nanoseconds: nanoseconds) }
            }
            try adjust(&modification, &record)
            try adjust(&creation, &record)
            try adjust(&access, &record)
        }
        if let modification { times.modification = modification }
        if let creation { times.creation = creation }
        if let access { times.access = access }
    }

    /// A Windows FILETIME (100 ns since 1601, unsigned) as a Unix time. Every value converts exactly: the arithmetic is
    /// unsigned on either side of the Unix epoch, and the seconds (at most 2^64 / 10^7) fit an `Int64`.
    static func windowsTime(_ value: UInt64) -> Timestamp {
        let epoch: UInt64 = 116_444_736_000_000_000
        if value >= epoch {
            let ticks = value - epoch
            return Timestamp(seconds: Int64(ticks / 10_000_000), nanoseconds: UInt32(ticks % 10_000_000) * 100)
        }
        // Before 1970: the seconds rounded down, the nanoseconds what's left above them.
        let ticks = epoch - value
        let seconds = (ticks + 9_999_999) / 10_000_000
        return Timestamp(seconds: -Int64(seconds), nanoseconds: UInt32(seconds * 10_000_000 - ticks) * 100)
    }

    private static func owner(_ record: inout FieldReader) throws(RarError) -> RarOwner {
        let flags = try record.vint()
        var owner = RarOwner()
        if flags & 0x01 != 0 { owner.userName = try String(decoding: record.array(record.size()), as: UTF8.self) }
        if flags & 0x02 != 0 { owner.groupName = try String(decoding: record.array(record.size()), as: UTF8.self) }
        if flags & 0x04 != 0 { owner.userID = try UInt32(truncatingIfNeeded: record.vint()) }
        if flags & 0x08 != 0 { owner.groupID = try UInt32(truncatingIfNeeded: record.vint()) }
        return owner
    }
}
