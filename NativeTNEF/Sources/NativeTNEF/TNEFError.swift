import Bytes
public import Disk

/// What reading a TNEF stream can throw.
public enum TNEFError: DiskFailing, Sendable, Hashable, CustomStringConvertible {
    /// The file doesn't start with TNEF's signature.
    case notAnArchive
    /// The stream ends inside what's named.
    case truncated(String)
    /// What's named is damaged: values that can't be.
    case invalid(String)
    /// An attribute's bytes don't add up to its checksum: what it is (an entry's path, or the attribute), the stored sum, the
    /// computed one.
    case checksumMismatch(String, expected: UInt16, actual: UInt16)
    /// An attachment with no data at all: its path.
    case noData(String)
    /// An attachment by reference, whose data is elsewhere: its path.
    case storedElsewhere(String)
    /// A name in a code page that can't be read here, and so read as 1252: the path, the code page.
    case unreadableName(String, codePage: UInt32)
    /// A version of TNEF other than 1.0.
    case unsupportedVersion(UInt32)
    /// Messages nested inside messages more deeply than is read; the deepest are extracted as files.
    case nestedTooDeeply
    /// Reading the file or writing the tree failed.
    case disk(DiskError)
    /// The work was cancelled.
    case cancelled

    public var description: String {
        switch self {
        case .notAnArchive: "Not a TNEF file (no TNEF signature)."
        case let .truncated(what): "Archive is truncated while reading \(what)."
        case let .invalid(what): "Invalid \(what): the file is damaged."
        case let .checksumMismatch(what, expected, actual):
            "Checksum mismatch for '\(what)': expected \(String(expected, radix: 16)), got \(String(actual, radix: 16))."
        case .nestedTooDeeply: "Messages are nested too deeply: the deepest are left as they're stored."
        case let .noData(what): "'\(what)' has no data: the file is damaged or cut short."
        case let .storedElsewhere(what): "'\(what)' is attached by reference: its data is stored elsewhere."
        case let .unreadableName(what, codePage): "The name '\(what)' is in code page \(codePage), which can't be read here."
        case let .unsupportedVersion(version): "Unsupported TNEF version \(String(version, radix: 16))."
        case let .disk(error): error.sentence
        case .cancelled: "Cancelled."
        }
    }

    /// The error of the entry at `path`.
    func named(_ path: String) -> TNEFError {
        switch self {
        case let .checksumMismatch(_, expected, actual): .checksumMismatch(path, expected: expected, actual: actual)
        case .truncated: .truncated("the data of '\(path)'")
        case .noData: .noData(path)
        case .storedElsewhere: .storedElsewhere(path)
        default: self
        }
    }
}

public extension TNEFError {
    /// By what it says: Disk's errors aren't hashable.
    func hash(into hasher: inout Hasher) {
        hasher.combine(description)
    }
}
