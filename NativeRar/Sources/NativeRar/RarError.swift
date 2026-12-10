public import Bytes
public import Disk

/// An error from opening, listing, verifying, or extracting a RAR archive.
///
/// The `String` payloads name the entry, the volume (its path), or the structure being read (`"main header"`). Other
/// modules' errors are composed as they were thrown: the decoder's `BytesError` (``decoding(_:_:)``) and Disk's
/// `DiskError` (``disk(_:)``). Cancellation, from any of them, is ``cancelled``.
public enum RarError: Error, Sendable, Equatable, CustomStringConvertible {
    /// No RAR signature at the file's start or, for a self-extracting archive, within its first 4 MiB (unrar's
    /// `MAXSFXSIZE`).
    case notARarArchive
    /// A RAR archive this reader doesn't read yet: `"RAR 1.5–4.x"`, `"RAR 1.4"`, or a format newer than RAR5 (unrar
    /// recognizes signature bytes 2–4 as future versions).
    case unsupportedVersion(String)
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
    /// The named entry uses a compression this reader doesn't have: an algorithm version past 1, a method past 5, or a
    /// dictionary past 64 GiB (the second string says which).
    case unsupportedMethod(String, String)
    /// The named entry's dictionary is larger than ``RarExtractionOptions/maximumDictionarySize`` allows: its size.
    case dictionaryTooLarge(String, UInt64)
    /// The named entry (or the archive) uses a feature RAR defines that this reader doesn't support yet: decrypting
    /// (`"encryption"`), a file of unknown size within a solid stream.
    case unsupportedFeature(String)
    /// The named entry, or the archive's headers (`"headers"`), are encrypted and no password was given.
    case passwordRequired(String)
    /// The named entry's data doesn't match its recorded CRC-32.
    case crcMismatch(String, expected: UInt32, actual: UInt32)
    /// The named entry's data doesn't match its recorded BLAKE2sp hash.
    case hashMismatch(String)
    /// The named entry's packed data in a volume (its path the second string) doesn't match the checksum that volume
    /// records for its part of a split file.
    case packedChecksumMismatch(String, volume: String)
    /// The named entry's compressed data didn't decode: the decoder's error (`invalidValue` for corrupt data,
    /// `insufficientData` for a stream that ends early, …).
    case decoding(BytesError, String)
    /// The named entry is a hard link or a file copy whose source (the second string) isn't an earlier file of the
    /// archive.
    case missingLinkSource(String, String)
    /// Opening a volume, or writing what's in the archive, failed: Disk's error as it threw it.
    case disk(DiskError)
    /// The task was cancelled: the operation stopped early. Never reported as damage.
    case cancelled

    public var description: String {
        switch self {
        case .notARarArchive: "Not a RAR archive (no RAR signature)."
        case let .unsupportedVersion(what): "Unsupported archive format: \(what)."
        case let .truncated(what): "Archive is truncated while reading \(what)."
        case let .invalidHeader(what): "Invalid \(what): the archive is damaged."
        case let .missingVolume(path): "Volume '\(path)' is missing."
        case let .wrongVolume(path): "'\(path)' isn't the next volume of this archive."
        case let .unsupportedMethod(name, what): "'\(name)' uses unsupported RAR compression (\(what))."
        case let .dictionaryTooLarge(name, size): "'\(name)' needs a \(size >> 20) MiB dictionary, more than allowed."
        case let .unsupportedFeature(what): "Unsupported RAR feature: \(what)."
        case let .passwordRequired(name): "'\(name)' is encrypted; a password is required."
        case let .crcMismatch(name, expected, actual):
            "CRC mismatch for '\(name)': expected \(String(expected, radix: 16)), got \(String(actual, radix: 16))."
        case let .hashMismatch(name): "BLAKE2sp hash mismatch for '\(name)'."
        case let .packedChecksumMismatch(name, volume): "Packed data of '\(name)' in '\(volume)' is damaged (its checksum doesn't match)."
        case let .decoding(error, name): "Compressed data for '\(name)' is corrupt (\(error))."
        case let .missingLinkSource(name, source): "'\(name)' refers to '\(source)', which isn't an earlier file of the archive."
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
        case let .unsupportedMethod(_, what): .unsupportedMethod(name, what)
        case let .dictionaryTooLarge(_, size): .dictionaryTooLarge(name, size)
        case .passwordRequired: .passwordRequired(name)
        default: self
        }
    }
}
