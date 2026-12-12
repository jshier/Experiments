public import Bytes
public import Disk

/// An error from opening, listing, verifying, or extracting a 7z archive.
///
/// The `String` payloads name the entry, or the structure being read (`"header"`, `"the encoded header"`). Other
/// modules' errors are composed as they were thrown: a decoder's `BytesError` (``decoding(_:_:)``) and Disk's
/// `DiskError` (``disk(_:)``). Cancellation, from any of them, is ``cancelled``.
public enum SevenZipError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The file doesn't start with 7z's signature.
    case notA7zArchive
    /// The archive's format version is one this reader doesn't know (its major version isn't 0).
    case unsupportedVersion(major: UInt8, minor: UInt8)
    /// The archive ends before the named structure does.
    case truncated(String)
    /// The archive is one volume of several (`NAME.7z.001`, …): its header is in the last volume. Not supported.
    case multiVolumeUnsupported
    /// The named header structure is damaged: a CRC that doesn't match, or a field that can't be right (a count or
    /// size past what the archive holds, a coder graph that loops or names streams that don't exist).
    case invalidHeader(String)
    /// An entry (or the header) uses a coder this reader doesn't have.
    ///
    /// The payload is the method first, then what uses it (the order other formats' `unsupportedMethod` follow):
    /// - the coder's method ID, as the archive stores it (big-endian bytes read as one number: 0x030101 for LZMA,
    ///   0x06F10701 for 7zAES); the description shows it in hex, with 7-Zip's name for it when 7-Zip has one
    ///   (`Coder.name(of:)`: "LZMA", "PPMD", "ARM64", …);
    /// - the name of the entry whose folder uses it, as the archive stores it, or `"header"` for an encoded header.
    case unsupportedMethod(UInt64, String)
    /// The named entry (or the header) uses a feature 7z defines but this reader doesn't support: external header
    /// data, coders with several outputs, a coder's properties it doesn't know.
    case unsupportedFeature(String)
    /// The named entry, or the archive's header (`"header"`), is encrypted and no password was given.
    case passwordRequired(String)
    /// The named entry (or the header) didn't decrypt: the password is wrong, or the data is damaged (7-Zip can't tell
    /// the two apart: a wrong password gives data that fails to decode or fails its CRC). Reported only while the
    /// password isn't verified (``SevenZipArchive/isPasswordVerified``): after, damage is reported as damage.
    case incorrectPassword(String)
    /// The named entry's data doesn't match its recorded CRC-32.
    case crcMismatch(String, expected: UInt32, actual: UInt32)
    /// The named entry's (or folder's) data isn't its recorded size.
    case sizeMismatch(String, expected: UInt64, actual: UInt64)
    /// The named entry's compressed data didn't decode: the decoder's error (`invalidValue` for corrupt data,
    /// `insufficientData` for a stream that ends early, `limitExceeded` for a dictionary larger than the decoder may
    /// keep: not damage, a limit).
    case decoding(BytesError, String)
    /// Opening the archive, or writing what's in it, failed: Disk's error as it threw it.
    case disk(DiskError)
    /// The task was cancelled: the operation stopped early. Never reported as damage.
    case cancelled

    public var description: String {
        switch self {
        case .notA7zArchive: "Not a 7z archive (no 7z signature)."
        case let .unsupportedVersion(major, minor): "Unsupported 7z format version \(major).\(minor)."
        case let .truncated(what): "Archive is truncated while reading \(what)."
        case .multiVolumeUnsupported: "Multi-volume 7z archives are not supported."
        case let .invalidHeader(what): "Invalid \(what): the archive is damaged."
        case let .unsupportedMethod(method, name):
            "'\(name)' uses unsupported 7z method \(String(method, radix: 16, uppercase: true))\(Coder.name(of: method).map { " (\($0))" } ?? "")."
        case let .unsupportedFeature(what): "Unsupported 7z feature: \(what)."
        case let .passwordRequired(name): "'\(name)' is encrypted; a password is required."
        case let .incorrectPassword(name): "Wrong password or damaged data for '\(name)'."
        case let .crcMismatch(name, expected, actual):
            "CRC mismatch for '\(name)': expected \(String(expected, radix: 16)), got \(String(actual, radix: 16))."
        case let .sizeMismatch(name, expected, actual): "Size mismatch for '\(name)': expected \(expected) bytes, got \(actual)."
        case let .decoding(.limitExceeded, name): "'\(name)' needs more memory to decompress than allowed."
        case let .decoding(error, name): "Compressed data for '\(name)' is corrupt (\(error))."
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

    /// Whether this says the password is missing or wrong (or the encrypted data damaged): what an app asks again for.
    public var isPasswordFailure: Bool {
        switch self {
        case .passwordRequired, .incorrectPassword: true
        default: false
        }
    }

    /// Disk's failure as the archive's: ``disk(_:)``, except cancellation (``cancelled``).
    public init(_ error: DiskError) {
        switch error {
        case .cancelled: self = .cancelled
        default: self = .disk(error)
        }
    }

    /// The same failure, now known to concern the named entry: a decoder's error inside an encrypted folder whose
    /// password isn't verified (`encrypted`: `ArchiveStorage.blamesPassword(_:)`) becomes ``incorrectPassword(_:)`` (a
    /// wrong key gives garbage, which fails to decode or fails its CRC), and errors raised while decoding a folder get
    /// the entry's name.
    func named(_ name: String, encrypted: Bool) -> SevenZipError {
        switch self {
        case .decoding, .crcMismatch, .sizeMismatch:
            if encrypted { return .incorrectPassword(name) }
            switch self {
            case let .decoding(error, _): return .decoding(error, name)
            case let .crcMismatch(_, expected, actual): return .crcMismatch(name, expected: expected, actual: actual)
            case let .sizeMismatch(_, expected, actual): return .sizeMismatch(name, expected: expected, actual: actual)
            default: return self
            }
        case let .unsupportedMethod(method, _): return .unsupportedMethod(method, name)
        case .passwordRequired: return .passwordRequired(name)
        case .incorrectPassword: return .incorrectPassword(name)
        default: return self
        }
    }
}
