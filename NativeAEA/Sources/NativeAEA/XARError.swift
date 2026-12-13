public import Bytes
public import Disk

/// Which of a XAR member's checksums didn't match.
public enum XARChecksum: Sendable, Hashable, CustomStringConvertible {
    /// The table of contents' (over the compressed TOC, stored in the heap).
    case tableOfContents
    /// A member's data as stored (`archived-checksum`).
    case archived
    /// A member's data once decoded (`extracted-checksum`).
    case extracted

    public var description: String {
        switch self {
        case .tableOfContents: "table of contents"
        case .archived: "archived"
        case .extracted: "extracted"
        }
    }
}

/// What reading a XAR archive can throw.
public enum XARError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The file doesn't start with `xar!`.
    case notAXARArchive
    /// A header version other than 1.
    case unsupportedVersion(Int)
    /// Something this reader doesn't support: the TOC's checksum algorithm, or a member's checksum style.
    case unsupported(String)
    /// The archive ends inside what's named (the TOC, a member's data).
    case truncated(String)
    /// What's named is damaged: the header, the TOC's XML, a member's fields.
    case invalidArchive(String)
    /// A member's data is encoded in a way this can't decode: the encoding, then the entry's path.
    case unsupportedEncoding(String, String)
    /// A checksum didn't match: the entry's path (empty for the TOC's), and which.
    case checksumMismatch(String, XARChecksum)
    /// A member decoded to a size other than its TOC's: the entry's path.
    case sizeMismatch(String)
    /// A member's compressed data is damaged: the decoder's error, then the entry's path.
    case decoding(BytesError, String)
    /// The TOC or the catalog made from it needs more memory than allowed: what.
    case limitExceeded(String)
    /// Reading the archive or writing the tree failed.
    case disk(DiskError)
    /// The work was cancelled.
    case cancelled

    /// Disk's failure as the archive's: ``disk(_:)``, except cancellation (``cancelled``).
    public init(_ error: DiskError) {
        switch error {
        case .cancelled: self = .cancelled
        default: self = .disk(error)
        }
    }

    public var description: String {
        switch self {
        case .notAXARArchive: "Not a XAR archive (no xar! signature)."
        case let .unsupportedVersion(version): "Unsupported XAR version \(version)."
        case let .unsupported(what): "Unsupported \(what)."
        case let .truncated(what): "Archive is truncated while reading \(what)."
        case let .invalidArchive(what): "Invalid \(what): the archive is damaged."
        case let .unsupportedEncoding(encoding, path): "Unsupported encoding \(encoding) for '\(path)'."
        case let .checksumMismatch(path, which):
            path.isEmpty ? "The \(which) checksum doesn't match: the archive is damaged." : "The \(which) checksum of '\(path)' doesn't match."
        case let .sizeMismatch(path): "'\(path)' decodes to a size other than its table of contents says."
        case let .decoding(error, path):
            error == .limitExceeded ? "'\(path)' needs more memory to decompress than allowed." : "Corrupt data in '\(path)': \(error)."
        case let .limitExceeded(what): "The archive's \(what) needs more memory to read than allowed."
        case let .disk(error): "\(error)"
        case .cancelled: "Cancelled."
        }
    }

    /// The same failure, now known to concern the entry at `path` (the readers name an entry only when it fails).
    func named(_ path: String) -> XARError {
        switch self {
        case let .unsupportedEncoding(encoding, _): .unsupportedEncoding(encoding, path)
        case let .checksumMismatch(_, which): .checksumMismatch(path, which)
        case .sizeMismatch: .sizeMismatch(path)
        case let .decoding(error, _): .decoding(error, path)
        case let .truncated(what): .truncated(what.isEmpty ? "the data of '\(path)'" : what)
        default: self
        }
    }
}
