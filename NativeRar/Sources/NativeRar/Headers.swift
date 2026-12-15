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

// MARK: Fields

/// A header's fields on Bytes' cursor: each header is read from a section of its own (`readSection(byteCount:)`), so
/// every read is bounded by the header's end, and one past it is a damaged header (``RarError/invalidHeader(_:)``: the
/// header's CRC matched, so its fields are what was written). Positions in the volume are the section's start (`base`)
/// plus the cursor's offset.
extension GenericBytesReader where Mode == LittleEndianBytes {
    /// A vint: LEB128 as unrar's `RawRead::GetV` reads it (a tenth byte's bits past the 64th dropped). One that runs
    /// past the header's end, or past ten bytes, is a damaged header (unrar reads it as 0).
    @inline(__always)
    mutating func vint() throws(RarError) -> UInt64 {
        try rethrowing(as: { _ in RarError.invalidHeader("header (a number runs past its end)") }) { () throws(BytesError) in
            try read(.leb128(truncatingOverflow: true))
        }
    }

    /// A vint that must fit an `Int` (a size, a count).
    @inline(__always)
    mutating func size() throws(RarError) -> Int {
        guard let size = try Int(exactly: vint()) else { throw .invalidHeader("header (a size past 2^63)") }
        return size
    }

    /// A fixed-width little-endian field.
    @inline(__always)
    mutating func field<I: FixedWidthInteger & ConvertibleFromBytes>(_ type: I.Type) throws(RarError) -> I {
        try rethrowing(as: HeaderParser.fieldError) { () throws(BytesError) in try read(I.self) }
    }

    /// The next `count` bytes.
    @inline(__always)
    @_lifetime(copy self)
    mutating func fieldBytes(_ count: Int) throws(RarError) -> RawSpan {
        // Not `rethrowing`: it returns only escapable values.
        do throws(BytesError) {
            return try read(byteCount: count)
        } catch {
            throw HeaderParser.fieldError(error)
        }
    }

    /// The next `count` bytes as their range in the volume, the cursor's section starting at `base` there.
    @inline(__always)
    mutating func range(_ count: Int, base: Int) throws(RarError) -> Range<Int> {
        let start = base + byteOffset
        try rethrowing(as: HeaderParser.fieldError) { () throws(BytesError) in try skip(byteCount: count) }
        return start..<(start + count)
    }

    /// The next `count` bytes, copied: a fixed-size field (a salt, an IV, a check value).
    mutating func inlineBytes<let count: Int>(_: InlineArray<count, UInt8>.Type = InlineArray<count, UInt8>.self) throws(RarError) -> InlineArray<count, UInt8> {
        let bytes = try fieldBytes(count)
        var result = InlineArray<count, UInt8>(repeating: 0)
        for index in 0..<count {
            result[index] = bytes.load(fromByteOffset: index, as: UInt8.self)
        }
        return result
    }
}

// MARK: The headers

/// The main archive header's fields.
struct MainHeader {
    var isVolume = false
    /// The volume's number: 0 for the first (and for an archive that isn't a volume).
    var volumeNumber = 0
    /// Whether the volume states its number (RAR5 always; RAR 1.5–4.x in its end block, or a first volume's flag): a
    /// number not stated (-1 when not even a first volume) is taken as the set's next.
    var volumeNumberStated = true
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
    var times = EntryTimes()
    /// The file version (`FHEXTRA_VERSION`), when not 0.
    var version: UInt64?
    var redirection: Redirection?
    var owner: RarOwner?
    /// A RAR 1.5–4.x header's own fields (`nil` for RAR5).
    var rar4: RAR4Fields?

    var splitBefore: Bool { blockFlags[BlockFlags.splitBefore] }
    var splitAfter: Bool { blockFlags[BlockFlags.splitAfter] }
    var isDirectory: Bool { fileFlags[FileFlags.directory] }
}

/// The flags every RAR5 header has (the technote's `HFL_…`); RAR 1.5–4.x headers' split flags are kept as these.
enum BlockFlags {
    /// `HFL_EXTRA`: the header has an extra area, its size after the flags.
    static var extra: BitFlag { BitFlag(bit: 0) }
    /// `HFL_DATA`: a data area follows the header, its size after the extra area's.
    static var data: BitFlag { BitFlag(bit: 1) }
    /// `HFL_SPLITBEFORE`: the data area continues from the previous volume.
    static var splitBefore: BitFlag { BitFlag(bit: 3) }
    /// `HFL_SPLITAFTER`: the data area continues in the next volume.
    static var splitAfter: BitFlag { BitFlag(bit: 4) }

    /// Block flags with only the split flags given.
    static func split(before: Bool, after: Bool) -> UInt64 {
        var flags: UInt64 = 0
        flags[splitBefore] = before
        flags[splitAfter] = after
        return flags
    }
}

/// The main archive header's flags (`MHFL_…`).
enum MainFlags {
    /// `MHFL_VOLUME`: the archive is a volume of a set.
    static var volume: BitFlag { BitFlag(bit: 0) }
    /// `MHFL_VOLNUMBER`: the volume's number follows (every volume but the first).
    static var volumeNumber: BitFlag { BitFlag(bit: 1) }
    /// `MHFL_SOLID`: the archive is solid.
    static var solid: BitFlag { BitFlag(bit: 2) }
    /// `MHFL_PROTECT`: the archive has a recovery record.
    static var protect: BitFlag { BitFlag(bit: 3) }
    /// `MHFL_LOCK`: the archive is locked.
    static var lock: BitFlag { BitFlag(bit: 4) }
}

/// A file or service header's flags (`FHFL_…`).
enum FileFlags {
    /// `FHFL_DIRECTORY`: the entry is a directory.
    static var directory: BitFlag { BitFlag(bit: 0) }
    /// `FHFL_UTIME`: a 32-bit Unix modification time follows the attributes.
    static var unixTime: BitFlag { BitFlag(bit: 1) }
    /// `FHFL_CRC32`: the data's CRC-32 follows.
    static var crc32: BitFlag { BitFlag(bit: 2) }
    /// `FHFL_UNPUNKNOWN`: the unpacked size is unknown.
    static var unknownSize: BitFlag { BitFlag(bit: 3) }
}

/// The end-of-archive header's flags (`EHFL_…`).
enum EndFlags {
    /// `EHFL_NEXTVOLUME`: another volume follows.
    static var nextVolume: BitFlag { BitFlag(bit: 0) }
}

/// The encryption header's and a file encryption record's flags (`CHFL_CRYPT_PSWCHECK`, `FHEXTRA_CRYPT_…`).
enum EncryptionFlags {
    /// `CHFL_CRYPT_PSWCHECK`, `FHEXTRA_CRYPT_PSWCHECK`: a password check value and its checksum follow.
    static var passwordCheck: BitFlag { BitFlag(bit: 0) }
    /// `FHEXTRA_CRYPT_HASHMAC`: checksums are MACs keyed by the password (file records only).
    static var hashMAC: BitFlag { BitFlag(bit: 1) }
}

/// The redirection record's flags (`FHEXTRA_REDIR_…`).
enum RedirectionFlags {
    /// `FHEXTRA_REDIR_DIR`: the target is a directory.
    static var directory: BitFlag { BitFlag(bit: 0) }
}

/// The high-precision times record's flags (`FHEXTRA_HTIME_…`).
enum TimeFlags {
    /// `FHEXTRA_HTIME_UNIXTIME`: Unix seconds (32 bits), not Windows FILETIMEs.
    static var unixTime: BitFlag { BitFlag(bit: 0) }
    /// `FHEXTRA_HTIME_MTIME`: the modification time is present.
    static var modification: BitFlag { BitFlag(bit: 1) }
    /// `FHEXTRA_HTIME_CTIME`: the creation time is present.
    static var creation: BitFlag { BitFlag(bit: 2) }
    /// `FHEXTRA_HTIME_ATIME`: the access time is present.
    static var access: BitFlag { BitFlag(bit: 3) }
    /// `FHEXTRA_HTIME_UNIX_NS`: nanoseconds follow the Unix times.
    static var unixNanoseconds: BitFlag { BitFlag(bit: 4) }
}

/// The Unix owner record's flags (`FHEXTRA_UOWNER_…`).
enum OwnerFlags {
    /// `FHEXTRA_UOWNER_UNAME`: the user's name is present.
    static var userName: BitFlag { BitFlag(bit: 0) }
    /// `FHEXTRA_UOWNER_GNAME`: the group's name is present.
    static var groupName: BitFlag { BitFlag(bit: 1) }
    /// `FHEXTRA_UOWNER_NUMUID`: the user's numeric ID is present.
    static var userID: BitFlag { BitFlag(bit: 2) }
    /// `FHEXTRA_UOWNER_NUMGID`: the group's numeric ID is present.
    static var groupID: BitFlag { BitFlag(bit: 3) }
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

/// An entry's Unix owner record (``RarEntry/owner``): a user's and a group's names and numeric IDs, each optional.
///
/// Names are kept as unrar keeps them: their bytes up to a NUL, at most 255 (`UnixOwnerName[256]`), which is what
/// restoring owners looks up (`getpwnam_r`, `getgrnam_r`). A name stored longer is cut there, and the record's later
/// fields are read from inside it, as unrar reads them. A record whose fields run past its header is ignored (unrar
/// reads the missing bytes as zeros, and would restore a missing ID as 0: root).
public struct RarOwner: Sendable, Hashable {
    /// The user's name as stored: up to a NUL, at most 255 bytes (`nil`: none, or empty).
    public let userNameBytes: [UInt8]?
    /// The group's name as stored: up to a NUL, at most 255 bytes (`nil`: none, or empty).
    public let groupNameBytes: [UInt8]?
    /// The user's numeric ID, if stored.
    public let userID: UInt32?
    /// The group's numeric ID, if stored.
    public let groupID: UInt32?

    /// The user's name: its bytes as far as they're valid UTF-8 (as entry names are kept).
    public var userName: String? { userNameBytes.map { String(validUTF8PrefixOf: $0.span.bytes) } }
    /// The group's name: its bytes as far as they're valid UTF-8.
    public var groupName: String? { groupNameBytes.map { String(validUTF8PrefixOf: $0.span.bytes) } }
}

/// What a volume's headers say about the volume (its file headers go to a ``HeaderVisitor`` as they're read).
struct VolumeHeaders {
    /// Where the signature starts: past a self-extracting stub, or 0.
    var start = 0
    /// The format: RAR5, RAR 1.5–4.x, or RAR 1.4.
    var format = Signature.Format.rar50
    /// An old-style archive comment (RAR 1.4's, RAR 1.5–2.x's in the main header).
    var oldComment: OldComment?
    /// Blocks other than file and main headers whose CRC didn't match (unrar warns and reads on).
    var damagedBlocks = 0
    /// `UOW` service headers read as their file's owner (not passed on as service headers).
    var skippedOwners = 0
    var main = MainHeader()
    /// Set when the headers after the main header are encrypted: none of them are read.
    var headerEncryption: HeaderEncryption?
    /// Where the encrypted headers start (after the encryption header, or RAR 1.5–4.x's main header).
    var encryptedFrom = 0
    /// Whether the encrypted headers were decrypted and read (a password was given).
    var headersDecrypted = false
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
        nameBytes += header.rar4?.nameEstimate ?? header.name.count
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
    /// unrar's `UnixOwnerName[256]`: an owner record's names are read up to this many bytes.
    static let maximumOwnerNameSize = 255

    /// A fixed-size field that doesn't fit its header: one running past the header's end. (A vint that does, or runs past
    /// ten bytes, is "a number runs past its end".)
    static func fieldError(_: BytesError) -> RarError {
        .invalidHeader("header (a field runs past its end)")
    }

    /// The format of the archive in `bytes` and where it starts.
    static func signature(_ bytes: RawSpan) throws(RarError) -> (format: Signature.Format, offset: Int) {
        guard let (format, offset) = Signature.find(bytes) else { throw .notARarArchive }
        if case let .future(version) = format { throw .unsupportedVersion(.future(version)) }
        guard format == .rar50 else { return (format, offset) }
        // The eighth byte must be 0: unrar refuses the file otherwise.
        guard offset + Signature.rar5Size <= bytes.byteCount else { throw .truncated("the signature") }
        guard bytes.load(fromByteOffset: offset + 7, as: UInt8.self) == 0 else { throw .notARarArchive }
        return (format, offset)
    }

    /// Every header of one volume, up to its end-of-archive header (or the file's end), checked: CRCs, sizes within
    /// the header and the file.
    static func volume(_ bytes: RawSpan, index: Int) throws(RarError) -> VolumeHeaders {
        var none = SummaryOnly()
        return try volume(bytes, index: index, into: &none)
    }

    /// Every header of one volume, as ``volume(_:index:)`` reads them, each file and service header given to `visitor`
    /// in order.
    ///
    /// The volume is read with one cursor, each header with a section of its own: the volume ending inside a header
    /// or its data is ``RarError/truncated(_:)``; a field running past its header's end is
    /// ``RarError/invalidHeader(_:)``.
    static func volume<Visitor: HeaderVisitor>(_ bytes: RawSpan, index: Int, into visitor: inout Visitor) throws(RarError) -> VolumeHeaders {
        var none: HeaderCrypt?
        return try volume(bytes, raw: bytes, index: index, crypt: &none, into: &visitor)
    }

    /// A volume whose headers are encrypted, read again with the password: decrypted into `shadow` (the volume's size),
    /// from `from` on.
    static func decrypted<Visitor: HeaderVisitor>(
        _ file: MappedFile, shadow: RawStorage, from: Int, index: Int, keys: HeaderKeys, into visitor: inout Visitor
    ) throws(RarError) -> VolumeHeaders {
        guard let password = keys.password else { throw .passwordRequired("headers") }
        // What's before the encrypted headers (the signature, a self-extractor's stub, the main or encryption header).
        // Unsafe: the shadow's bytes, which only this volume's parse writes. Safe: `from` is within the volume.
        unsafe shadow.withMutableBytes(0..<from) { bytes in bytes.copyBytes(from: file.bytes.extracting(0..<from), toByteOffset: 0) }
        var crypt: HeaderCrypt? = HeaderCrypt(password: password, cache: keys.cache, shadow: shadow, from: from)
        var headers = try volume(HeaderBytes(file: file, shadow: shadow).bytes, raw: file.bytes, index: index, crypt: &crypt, into: &visitor)
        headers.headersDecrypted = true
        return headers
    }

    static func decrypted(_ file: MappedFile, shadow: RawStorage, from: Int, index: Int, keys: HeaderKeys) throws(RarError) -> VolumeHeaders {
        var none = SummaryOnly()
        return try decrypted(file, shadow: shadow, from: from, index: index, keys: keys, into: &none)
    }

    /// ``volume(_:index:into:)`` reading from `bytes`, which for encrypted headers (`crypt`) is the shadow they're
    /// decrypted into from `raw` (the mapping) as they're reached.
    static func volume<Visitor: HeaderVisitor>(
        _ bytes: RawSpan, raw: RawSpan, index: Int, crypt: inout HeaderCrypt?, into visitor: inout Visitor
    ) throws(RarError) -> VolumeHeaders {
        var headers = VolumeHeaders()
        let (format, start) = try signature(bytes)
        switch format {
        case .rar15: return try HeaderParser15.volume(bytes, raw: raw, start: start, index: index, crypt: &crypt, into: &visitor)
        case .rar14: return try HeaderParser15.volume14(bytes, start: start, index: index, into: &visitor)
        default: break
        }
        headers.start = start
        var reader = LittleEndianBytesReader(bytes)
        // Within the volume: `signature` checked it holds the signature.
        try rethrowing(as: { _ in RarError.truncated("the signature") }) { () throws(BytesError) in
            try reader.skip(byteCount: start + Signature.rar5Size)
        }
        var sawMain = false
        while !reader.isAtEnd {
            var position = reader.byteOffset
            // The CRC and at least 3 bytes: the smallest header is 7 bytes. Fewer left is the file's end without an
            // end-of-archive header (some writers stop there).
            guard reader.remainingByteCount >= 7 else {
                if sawMain { break }
                throw .truncated("the main header")
            }
            // An encrypted header: its IV, then the header padded to 16 bytes, decrypted into `bytes` (the shadow).
            var padded = 0
            if crypt?.rar5 != nil {
                padded = try crypt!.decryptRAR5(raw, at: position)
                try rethrowing(as: { _ in RarError.truncated("the header at offset \(position)") }) { () throws(BytesError) in
                    try reader.skip(byteCount: 16)
                }
                position += 16
            }
            // The first encrypted header not decrypting to one (its size, its CRC) says the password is wrong, unless
            // the check value proved it: then it's damage.
            let blamesPassword = padded > 0 && crypt?.blamesPassword == true
            // The CRC, and the header's size: a vint of 1–3 bytes (within the 7 bytes there are: only a third byte that
            // continues fails).
            let (headerCRC, size) = try rethrowing(as: { _ in
                blamesPassword ? RarError.passwordIncorrect("headers") : .invalidHeader("header at offset \(position) (its size)")
            }) { () throws(BytesError) in
                let headerCRC = try reader.read(UInt32.self)
                return try (headerCRC, Int(truncatingIfNeeded: reader.read(.leb128(maxByteCount: 3))))
            }
            guard size > 0 else { throw blamesPassword ? .passwordIncorrect("headers") : .invalidHeader("header at offset \(position) (its size)") }
            // The header's fields start here: positions in the volume are `base` plus the section's offset.
            let base = reader.byteOffset
            let headerSize = base - position + size
            var header: LittleEndianBytesReader
            // Not `rethrowing`: it returns only escapable values.
            do throws(BytesError) {
                header = try reader.readSection(byteCount: size)
            } catch {
                throw blamesPassword ? .passwordIncorrect("headers") : .truncated("the header at offset \(position)")
            }
            let headerEnd = base + size
            // The CRC precedes what it covers (the size and the header), so it's checked here rather than read past.
            guard CRC32.checksum(bytes.extracting((position + 4)..<headerEnd)) == headerCRC else {
                throw blamesPassword ? .passwordIncorrect("headers") : .invalidHeader("header at offset \(position) (its CRC doesn't match)")
            }
            if padded > 0 {
                crypt?.decryptedAny = true
                // The padding after the header, before its data.
                try rethrowing(as: { _ in RarError.truncated("the header at offset \(position)") }) { () throws(BytesError) in
                    try reader.skip(byteCount: position + padded - headerEnd)
                }
            }
            let dataStart = padded > 0 ? position + padded : headerEnd
            let type = try header.vint()
            let blockFlags = try header.vint()
            var extraSize = 0
            if blockFlags[BlockFlags.extra] {
                extraSize = try header.size()
                // unrar: an extra area as large as the header is broken.
                guard extraSize < headerSize else { throw .invalidHeader("header at offset \(position) (its extra area's size)") }
            }
            var dataSize = 0
            if blockFlags[BlockFlags.data] { dataSize = try header.size() }
            try rethrowing(as: { _ in RarError.truncated("the data at offset \(dataStart)") }) { () throws(BytesError) in
                try reader.skip(byteCount: dataSize)
            }
            let extra = (headerEnd - extraSize)..<headerEnd

            switch type {
            case HeaderType.main:
                guard !sawMain else { throw .invalidHeader("archive (a second main header)") }
                headers.main = try main(&header)
                sawMain = true
            case HeaderType.encryption:
                guard !sawMain else { throw .invalidHeader("archive (an encryption header after the main header)") }
                let parameters = try encryption(&header, isHeader: true)
                headers.headerEncryption = HeaderEncryption(parameters: parameters)
                headers.encryptedFrom = dataStart + dataSize
                // Everything after it is encrypted: nothing more can be read without the key.
                guard let current = crypt else { return headers }
                guard parameters.isKnown else { throw .unsupportedFeature("an unknown encryption of the headers") }
                let keys = current.cache.rar5(password: current.password, parameters)
                if !parameters.accepts(passwordCheck: keys.passwordCheck) { throw .passwordIncorrect("headers") }
                crypt?.rar5 = keys.decryptor
                crypt?.proven = parameters.passwordCheck != nil
            case HeaderType.file, HeaderType.service:
                guard sawMain else { throw .invalidHeader("archive (a file header before the main header)") }
                var file = try fileHeader(&header, base: base, in: bytes, extra: extra, isService: type == HeaderType.service, blockFlags: blockFlags)
                file.data = dataStart..<(dataStart + dataSize)
                file.volume = index
                headers.note(file)
                try visitor.visit(file)
            case HeaderType.end:
                guard sawMain else { throw .invalidHeader("archive (an end header before the main header)") }
                headers.hasEnd = true
                // Its flags may be missing (unrar reads a field past a header's end as 0).
                let flags = header.isAtEnd ? 0 : try header.vint()
                headers.nextVolume = flags[EndFlags.nextVolume]
                return headers
            default:
                // Unknown headers are skipped (unrar reads past them too).
                break
            }
        }
        guard sawMain else { throw .truncated("the main header") }
        return headers
    }

    private static func main(_ reader: inout LittleEndianBytesReader) throws(RarError) -> MainHeader {
        let flags = try reader.vint()
        var header = MainHeader()
        header.isVolume = flags[MainFlags.volume]
        header.isSolid = flags[MainFlags.solid]
        header.hasRecoveryRecord = flags[MainFlags.protect]
        header.isLocked = flags[MainFlags.lock]
        if flags[MainFlags.volumeNumber] {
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
    static func encryption(_ reader: inout LittleEndianBytesReader, isHeader: Bool) throws(RarError) -> EncryptionParameters {
        let version = try reader.vint()
        let flags = try reader.vint()
        let roundsLog2 = try reader.field(UInt8.self)
        var parameters = EncryptionParameters(version: version, roundsLog2: roundsLog2, isHeader: isHeader)
        guard version == 0, roundsLog2 <= EncryptionParameters.maximumRoundsLog2 else {
            // A version or a KDF count unrar doesn't know: still encrypted, never decryptable.
            parameters.isKnown = false
            return parameters
        }
        parameters.salt = try reader.inlineBytes()
        if !isHeader { parameters.initializationVector = try reader.inlineBytes() }
        parameters.macsChecksums = !isHeader && flags[EncryptionFlags.hashMAC]
        if flags[EncryptionFlags.passwordCheck] {
            let check: InlineArray<8, UInt8> = try reader.inlineBytes()
            let checksum = try reader.fieldBytes(4)
            // The check value is trusted only when its SHA-256's first 4 bytes match (unrar: a damaged check value
            // that the header CRC missed would refuse a right password); RAR 5.21 and earlier wrote zeros in service
            // headers. (Public data: no constant-time compare.)
            let digest = SHA256.hash(check.span.bytes)
            let matches = digest.span.bytes.extracting(0..<4).bytesEqual(checksum)
            let isZero = check.indices.allSatisfy { check[$0] == 0 }
            if matches, !isZero || isHeader { parameters.passwordCheck = check }
        }
        return parameters
    }

    private static func fileHeader(
        _ reader: inout LittleEndianBytesReader, base: Int, in bytes: RawSpan, extra: Range<Int>, isService: Bool, blockFlags: UInt64
    ) throws(RarError) -> FileHeader {
        let fileFlags = try reader.vint()
        let unpacked = try reader.vint()
        let attributes = try reader.vint()
        var times = EntryTimes()
        if fileFlags[FileFlags.unixTime] { times.modification = try Timestamp(seconds: Int64(reader.field(UInt32.self))) }
        let crc: UInt32? = fileFlags[FileFlags.crc32] ? try reader.field(UInt32.self) : nil
        let compression = try reader.vint()
        let hostOS = try reader.vint()
        let nameSize = try reader.size()
        // unrar reads at most `MAXPATHSIZE` bytes of a name.
        let name = try reader.range(min(nameSize, reader.remainingByteCount, maximumNameSize), base: base)
        var header = FileHeader(
            isService: isService, blockFlags: blockFlags, fileFlags: fileFlags, unpackedSize: fileFlags[FileFlags.unknownSize] ? nil : unpacked,
            attributes: attributes, crc: crc, compression: compression, hostOS: hostOS, name: name, data: 0..<0, volume: 0
        )
        header.times = times
        // The extra area, read from its start (unrar skips any fields before it, and ignores an area that overlaps
        // them).
        if !extra.isEmpty, extra.lowerBound >= base + reader.byteOffset {
            readExtras(bytes, extra, into: &header)
        }
        return header
    }

    /// The extra records (unrar's `ProcessExtra50`): a record that runs past its own size is ignored, as is anything
    /// after a record whose size doesn't fit.
    private static func readExtras(_ bytes: RawSpan, _ area: Range<Int>, into header: inout FileHeader) {
        var outer = LittleEndianBytesReader(bytes.extracting(area))
        while outer.remainingByteCount >= 2 {
            guard let size = try? outer.size(), size > 0, size <= outer.remainingByteCount else { return }
            // A record's fields are read up to the header's end, not the record's, as unrar reads them (a hash record too
            // small for its hash takes the next record's bytes); the next record starts where its size says.
            let start = area.lowerBound + outer.byteOffset
            var record = LittleEndianBytesReader(bytes.extracting(start..<area.upperBound))
            // Within the area: `size` is at most what's left.
            guard (try? outer.skip(byteCount: size)) != nil, let type = try? record.vint() else { return }
            do throws(RarError) {
                switch type {
                case 0x01:
                    header.encryption = try encryption(&record, isHeader: false)
                case 0x02:
                    if try record.vint() == 0 { header.blake2sp = try record.range(32, base: start) }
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
                        header.redirection = kind == 0 ? nil : try Redirection(type: kind, target: record.range(length, base: start), isDirectory: flags[RedirectionFlags.directory])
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
    private static func readTimes(_ record: inout LittleEndianBytesReader, into times: inout EntryTimes) throws(RarError) {
        let flags = try record.vint()
        let unix = flags[TimeFlags.unixTime]
        func read(_ record: inout LittleEndianBytesReader) throws(RarError) -> Timestamp {
            try unix ? Timestamp(seconds: Int64(record.field(UInt32.self))) : Timestamp(windowsFileTime: record.field(UInt64.self))
        }
        var modification = flags[TimeFlags.modification] ? try read(&record) : nil
        var creation = flags[TimeFlags.creation] ? try read(&record) : nil
        var access = flags[TimeFlags.access] ? try read(&record) : nil
        if unix, flags[TimeFlags.unixNanoseconds] {
            // Nanoseconds for each time present, the top 2 bits reserved; values past a second are ignored.
            func adjust(_ time: inout Timestamp?, _ record: inout LittleEndianBytesReader) throws(RarError) {
                guard let value = time else { return }
                let nanoseconds = try record.field(UInt32.self) & 0x3FFF_FFFF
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

    /// The Unix owner record (unrar's `FHEXTRA_UOWNER`): flags, then the names (a vint length and bytes) and the IDs
    /// (vints) the flags say are there.
    private static func owner(_ record: inout LittleEndianBytesReader) throws(RarError) -> RarOwner {
        let flags = try record.vint()
        let user = flags[OwnerFlags.userName] ? try ownerName(&record) : nil
        let group = flags[OwnerFlags.groupName] ? try ownerName(&record) : nil
        let userID = flags[OwnerFlags.userID] ? try UInt32(truncatingIfNeeded: record.vint()) : nil
        let groupID = flags[OwnerFlags.groupID] ? try UInt32(truncatingIfNeeded: record.vint()) : nil
        return RarOwner(userNameBytes: user, groupNameBytes: group, userID: userID, groupID: groupID)
    }

    /// An owner record's name as unrar reads it: at most ``maximumOwnerNameSize`` of its stated bytes are read (a longer
    /// one's rest is read as the record's next fields), and it's a C string: up to a NUL. Empty: `nil`, as unrar treats
    /// it (no name to look up).
    private static func ownerName(_ record: inout LittleEndianBytesReader) throws(RarError) -> [UInt8]? {
        let length = try record.vint()
        let bytes = try record.fieldBytes(Int(min(length, UInt64(maximumOwnerNameSize))))
        let end = bytes.firstByteOffset { $0.matching(0) } ?? bytes.byteCount
        return end == 0 ? nil : [UInt8](copying: bytes.extracting(0..<end))
    }
}
