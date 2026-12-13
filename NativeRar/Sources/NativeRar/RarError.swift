public import Bytes
internal import BytesCompression
public import Disk

/// A RAR format this reader doesn't read (``RarError/unsupportedVersion(_:)``), as its signature says.
public enum RarFormatVersion: Sendable, Hashable, CustomStringConvertible {
    /// RAR 1.4 (`RE~^`).
    case rar14
    /// RAR 1.5–4.x (`Rar!\x1A\x07\x00`).
    case rar15
    /// A format newer than RAR5 (`Rar!\x1A\x07` and its version byte, 2–4: unrar recognizes these as future versions).
    case future(UInt8)

    /// `"RAR 1.4"`, `"RAR 1.5–4.x"`, or `"a RAR format newer than 5 (signature version N)"`.
    public var description: String {
        switch self {
        case .rar14: "RAR 1.4"
        case .rar15: "RAR 1.5–4.x"
        case let .future(version): "a RAR format newer than 5 (signature version \(version))"
        }
    }
}

/// An entry's compression as its file header states it: what ``RarError/unsupportedMethod(_:_:)`` reports.
public struct RarCompression: Sendable, Hashable, CustomStringConvertible {
    /// The compression information as stored (the file header's field: RAR 5.0's technote).
    public let information: UInt64
    /// A RAR 1.5–4.x entry's unpack version (`information` is then the catalog's own packing of its method and
    /// dictionary), or `nil` for RAR5's.
    public let unpackVersion: Int?

    /// The compression `information` states.
    public init(information: UInt64, unpackVersion: Int? = nil) {
        self.information = information
        self.unpackVersion = unpackVersion
    }

    /// The algorithm version (bits 0–5): 0 for RAR 5.0–6.x, 1 for RAR 7; later ones aren't decoded.
    public var algorithm: Int { Int(information & 0x3F) }
    /// The method (bits 7–9): 0 stored, 1 (fastest) to 5 (best).
    public var method: Int { Int((information >> 7) & 7) }
    /// Whether the data continues the previous file's stream (bit 6).
    public var isSolid: Bool { information & 0x40 != 0 }
    /// The dictionary size it states, whatever its algorithm: up to 2^48 bytes for algorithm 1's largest (one past
    /// 64 GiB, unrar's `UNPACK_MAX_DICT`, isn't decoded).
    public var dictionarySize: UInt64 {
        unpackVersion == nil ? RAR5Parameters.dictionarySize(compressionInfo: information) : UInt64(0x10000) << ((information >> 10) & 7)
    }

    /// What can't be decoded in it: `"compression algorithm N"` for an algorithm past 1, else `"a dictionary of N
    /// bytes"`.
    public var description: String {
        if let unpackVersion {
            return "RAR \(unpackVersion / 10).\(unpackVersion % 10) method \((information >> 24) & 0xFF), not decoded yet"
        }
        return algorithm > 1 ? "compression algorithm \(algorithm)" : "a dictionary of \(dictionarySize) bytes"
    }
}

/// An error from opening, listing, verifying, or extracting a RAR archive.
///
/// The `String` payloads name the entry, the volume (its path), or the structure being read (`"main header"`). Other
/// modules' errors are composed as they were thrown: the decoder's `BytesError` (``decoding(_:_:)``) and Disk's
/// `DiskError` (``disk(_:)``). Cancellation, from any of them, is ``cancelled``.
public enum RarError: Error, Sendable, Equatable, CustomStringConvertible {
    /// No RAR signature at the file's start or, for a self-extracting archive, within its first 4 MiB (unrar's
    /// `MAXSFXSIZE`).
    case notARarArchive
    /// A RAR archive this reader doesn't read: a format newer than RAR5.
    case unsupportedVersion(RarFormatVersion)
    /// The archive (or the named volume) ends before the named structure does.
    case truncated(String)
    /// The named header structure is damaged: a CRC that doesn't match, or a field that can't be right (a size past
    /// what the header holds, a volume number out of order).
    case invalidHeader(String)
    /// A volume of the set isn't there: its path. Every volume is needed to list a multi-volume archive.
    case missingVolume(String)
    /// The volume at this path isn't the set's next: its volume number is another, it's another archive's, or a file
    /// split across it doesn't continue.
    case wrongVolume(String)
    /// The named entry (the second payload) uses a compression this reader doesn't have: an algorithm version past 1,
    /// or a dictionary past 64 GiB (``RarCompression/description`` says which). The method comes first, then the
    /// name, as Native7z's and NativeZipArchive's errors order them.
    case unsupportedMethod(RarCompression, String)
    /// The named entry's dictionary is larger than ``RarExtractionOptions/maximumDictionarySize`` allows: its size.
    case dictionaryTooLarge(String, UInt64)
    /// The named entry (or the archive) uses a feature RAR defines that this reader doesn't support yet: decrypting
    /// (`"encryption"`), a file of unknown size within a solid stream.
    case unsupportedFeature(String)
    /// The named entry, or the archive's headers (`"headers"`), are encrypted and no password was given.
    case passwordRequired(String)
    /// The password given isn't the one the named entry (or the headers, `"headers"`) was encrypted with, or its data is
    /// damaged: RAR5's password check value said so; or the first encrypted header didn't decrypt to one; or, while the
    /// password isn't proven (``RarArchive/isPasswordVerified``), the entry's decrypted data failed its checksum or its
    /// decoding (unrar's "Corrupt file or wrong password": nothing else tells the two apart). Once it's proven, damage
    /// is reported as damage.
    case passwordIncorrect(String)
    /// The named entry's data doesn't match its recorded CRC-32.
    case crcMismatch(String, expected: UInt32, actual: UInt32)
    /// The named entry's data doesn't match its recorded BLAKE2sp hash.
    case hashMismatch(String)
    /// The named entry's packed data in a volume (its path the second string) doesn't match the checksum that volume
    /// records for its part of a split file. Reported as a ``RarWarning``, never a failure: as unrar, the entry's own
    /// checksum decides.
    case packedChecksumMismatch(String, volume: String)
    /// The named entry's compressed data didn't decode: the decoder's error (`invalidValue` for corrupt data,
    /// `insufficientData` for a stream that ends early, …).
    case decoding(BytesError, String)
    /// The named entry is a hard link or a file copy whose source (the second string) isn't an earlier file of the
    /// archive.
    case missingLinkSource(String, String)
    /// The named entry wasn't decoded: the entry before it in its solid stream (the second string) failed, and the
    /// stream can't go on past it (unrar stops there).
    case precedingFailure(String, String)
    /// Opening a volume, or writing what's in the archive, failed: Disk's error as it threw it.
    case disk(DiskError)
    /// The task was cancelled: the operation stopped early. Never reported as damage.
    case cancelled

    public var description: String {
        switch self {
        case .notARarArchive: "Not a RAR archive (no RAR signature)."
        case let .unsupportedVersion(version): "Unsupported archive format: \(version)."
        case let .truncated(what): "Archive is truncated while reading \(what)."
        case let .invalidHeader(what): "Invalid \(what): the archive is damaged."
        case let .missingVolume(path): "Volume '\(path)' is missing."
        case let .wrongVolume(path): "'\(path)' isn't the next volume of this archive."
        case let .unsupportedMethod(compression, name): "'\(name)' uses unsupported RAR compression (\(compression))."
        case let .dictionaryTooLarge(name, size): "'\(name)' needs a \(size >> 20) MiB dictionary, more than allowed."
        case let .unsupportedFeature(what): "Unsupported RAR feature: \(what)."
        case let .passwordRequired(name): "'\(name)' is encrypted; a password is required."
        case let .passwordIncorrect(name): "Wrong password or damaged data for '\(name)'."
        case let .crcMismatch(name, expected, actual):
            "CRC mismatch for '\(name)': expected \(String(expected, radix: 16)), got \(String(actual, radix: 16))."
        case let .hashMismatch(name): "BLAKE2sp hash mismatch for '\(name)'."
        case let .packedChecksumMismatch(name, volume): "Packed data of '\(name)' in '\(volume)' is damaged (its checksum doesn't match)."
        case let .decoding(error, name):
            error == .limitExceeded
                ? "'\(name)' needs more memory to decompress than allowed."
                : "Compressed data for '\(name)' is corrupt (\(error))."
        case let .missingLinkSource(name, source): "'\(name)' refers to '\(source)', which isn't an earlier file of the archive."
        case let .precedingFailure(name, cause): "'\(name)' can't be decoded: '\(cause)' before it in the solid stream failed."
        case let .disk(error): "\(error.description.prefix(1).uppercased())\(error.description.dropFirst())."
        case .cancelled: "Cancelled."
        }
    }

    /// Whether this is ``cancelled`` (or a cancellation another module reported).
    public var isCancellation: Bool {
        switch self {
        case .cancelled, .disk(.cancelled): true
        default: false
        }
    }

    /// Whether this says the password is missing (what an app asks for).
    public var isPasswordFailure: Bool {
        if case .passwordRequired = self { return true }
        if case .passwordIncorrect = self { return true }
        return false
    }

    /// Disk's failure as the archive's: ``disk(_:)``, except cancellation (``cancelled``).
    public init(_ error: DiskError) {
        switch error {
        case .cancelled: self = .cancelled
        default: self = .disk(error)
        }
    }

    /// The same failure, now known to concern the named entry (errors raised while decoding get the entry's name).
    func named(_ name: String) -> RarError {
        switch self {
        case let .decoding(error, _): .decoding(error, name)
        case let .crcMismatch(_, expected, actual): .crcMismatch(name, expected: expected, actual: actual)
        case .hashMismatch: .hashMismatch(name)
        case let .packedChecksumMismatch(_, volume): .packedChecksumMismatch(name, volume: volume)
        case let .unsupportedMethod(compression, _): .unsupportedMethod(compression, name)
        case let .dictionaryTooLarge(_, size): .dictionaryTooLarge(name, size)
        case .passwordRequired: .passwordRequired(name)
        case .passwordIncorrect: .passwordIncorrect(name)
        case let .precedingFailure(_, cause): .precedingFailure(name, cause)
        default: self
        }
    }
}
