public import Disk

/// What failed reading, verifying, or extracting a Mac-encoded file.
///
/// The `String` payloads name the part being read ("BinHex header", "data fork", "uuencoded line 12", …). Disk's errors
/// are composed as it threw them (``disk(_:)``); cancellation, from either, is ``cancelled``.
public enum MacEncodingError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The file is none of the formats: no MacBinary header, BinHex banner, `begin` line, or AppleSingle or AppleDouble
    /// magic where its format puts one.
    case notRecognized
    /// The input ends inside the named part.
    case truncated(String)
    /// The named part is malformed: a character outside its alphabet, a size or offset outside the file, a header
    /// field out of range.
    case invalid(String)
    /// The named part's CRC-16 doesn't match the one recorded after it (BinHex's header and forks, MacBinary II's
    /// header).
    case checksumMismatch(String, expected: UInt16, actual: UInt16)
    /// The named feature isn't read (an AppleSingle version other than 1 and 2).
    case unsupported(String)
    /// The named part is larger than the most this reads into memory (a resource fork past
    /// ``MacEncodingOptions/maximumResourceForkSize``).
    case tooLarge(String, limit: Int)
    /// The file was closed (``MacEncodedFile/close()``) before the operation began.
    case closed
    /// Opening or reading the input, or writing what it holds: Disk's error as it threw it.
    case disk(DiskError)
    /// The task was cancelled: the operation stopped early. Never reported as damage.
    case cancelled

    public var description: String {
        switch self {
        case .notRecognized: "Not a MacBinary, BinHex, uuencoded, AppleSingle, or AppleDouble file."
        case let .truncated(what): "The file ends inside the \(what)."
        case let .invalid(what): "Invalid \(what)."
        case let .checksumMismatch(what, expected, actual):
            "CRC mismatch for the \(what): expected \(String(expected, radix: 16)), got \(String(actual, radix: 16))."
        case let .unsupported(what): "Unsupported: \(what)."
        case let .tooLarge(what, limit): "The \(what) is larger than \(limit) bytes."
        case .closed: "The file was closed."
        case let .disk(error): "\(error.description.prefix(1).uppercased())\(error.description.dropFirst())."
        case .cancelled: "Cancelled."
        }
    }

    /// Whether this is ``cancelled`` (or Disk's cancellation).
    public var isCancellation: Bool {
        switch self {
        case .cancelled, .disk(.cancelled): true
        default: false
        }
    }

    /// Disk's failure as this module's: ``disk(_:)``, except cancellation (``cancelled``).
    public init(_ error: DiskError) {
        switch error {
        case .cancelled: self = .cancelled
        default: self = .disk(error)
        }
    }
}
