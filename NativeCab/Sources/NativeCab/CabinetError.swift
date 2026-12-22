public import Bytes
public import Disk

/// What reading a cabinet can throw.
///
/// The `String` payloads name the entry, or the structure being read. Cancellation, from anywhere, is ``cancelled``.
public enum CabinetError: DiskFailing, Sendable, CustomStringConvertible {
    /// The file doesn't start with a cabinet's signature (`MSCF`), and isn't a program with one inside.
    case notACabinet
    /// The cabinet's format version is one this reader doesn't know (its major version isn't 1).
    case unsupportedVersion(major: UInt8, minor: UInt8)
    /// The cabinet ends before what's named does.
    case truncated(String)
    /// What's named is damaged: fields that can't be right.
    case invalidHeader(String)
    /// The entry's folder is compressed with a method cabinets don't define: `CFFOLDER.typeCompress`, then the entry.
    case unsupportedMethod(UInt16, String)
    /// A data block of the entry's folder doesn't match its checksum.
    case checksumMismatch(String)
    /// The entry's compressed data didn't decode: the decoder's error, then the entry.
    case decoding(BytesError, String)
    /// A cabinet of the set isn't beside the others: its file name, then the entry with data in it (empty for the set itself).
    case missingCabinet(String, String)
    /// A cabinet of the set is there and can't be used, being damaged or not the one its neighbour means: its file name, what's wrong (a
    /// sentence), then the entry with data in it (empty for the set itself).
    case damagedCabinet(String, String, String)
    /// Opening a cabinet, or writing what's in it, failed.
    case disk(DiskError)
    /// The work was cancelled.
    case cancelled

    public var description: String {
        switch self {
        case .notACabinet: "Not a cabinet (no MSCF signature)."
        case let .unsupportedVersion(major, minor): "Unsupported cabinet format version \(major).\(minor)."
        case let .truncated(what): "Cabinet is truncated while reading \(what)."
        case let .invalidHeader(what): "Invalid \(what): the cabinet is damaged."
        case let .unsupportedMethod(method, name): "Unsupported compression method \(method & 0xF) for '\(name)'."
        case let .checksumMismatch(name): "Checksum mismatch in the data of '\(name)'."
        case let .decoding(.limitExceeded, name): "'\(name)' needs more memory to decompress than allowed."
        case let .decoding(error, name): "Compressed data for '\(name)' is corrupt (\(error))."
        case let .missingCabinet(cabinet, name):
            name.isEmpty ? "The cabinet '\(cabinet)' of this set is missing." : "'\(name)' is partly in the cabinet '\(cabinet)', which is missing."
        case let .damagedCabinet(cabinet, problem, name):
            name.isEmpty ? "The cabinet '\(cabinet)' of this set can't be used. \(problem)"
                : "'\(name)' is partly in the cabinet '\(cabinet)', which can't be used. \(problem)"
        case let .disk(error): error.sentence
        case .cancelled: "Cancelled."
        }
    }

    /// The same failure, of the entry at `path`.
    func named(_ path: String) -> CabinetError {
        switch self {
        case .truncated: .truncated("the data of '\(path)'")
        case let .unsupportedMethod(method, _): .unsupportedMethod(method, path)
        case .checksumMismatch: .checksumMismatch(path)
        case let .decoding(error, _): .decoding(error, path)
        case let .missingCabinet(cabinet, _): .missingCabinet(cabinet, path)
        case let .damagedCabinet(cabinet, problem, _): .damagedCabinet(cabinet, problem, path)
        case let .invalidHeader(what): .invalidHeader("\(what) of '\(path)'")
        default: self
        }
    }
}
