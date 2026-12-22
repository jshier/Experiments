public import Bytes
import BytesCompression
public import Disk

/// A compression method as an LHA header names it: five characters, `-lh5-`.
public struct LhaMethod: Hashable, Sendable, CustomStringConvertible {
    /// The five characters, the first lowest.
    let stored: UInt64

    init(stored: UInt64) {
        self.stored = stored
    }

    /// The method `-FKN-`, by its three characters.
    package init(_ family: Unicode.Scalar, _ kind: Unicode.Scalar, _ number: Unicode.Scalar) {
        let dash = UInt64(UInt8(ascii: "-"))
        stored = dash | UInt64(UInt8(ascii: family)) << 8 | UInt64(UInt8(ascii: kind)) << 16 | UInt64(UInt8(ascii: number)) << 24 | dash << 32
    }

    private var character: (UInt8, UInt8, UInt8) {
        (UInt8(truncatingIfNeeded: stored >> 8), UInt8(truncatingIfNeeded: stored >> 16), UInt8(truncatingIfNeeded: stored >> 24))
    }

    /// A folder (or a symbolic link, by its mode).
    static var directory: LhaMethod { LhaMethod("l", "h", "d") }

    /// Whether its contents are stored as they are: `-lh0-`, LArc's `-lz4-`, and PMarc's `-pm0-`.
    public var isStored: Bool { self == LhaMethod("l", "h", "0") || self == LhaMethod("l", "z", "4") || self == LhaMethod("p", "m", "0") }

    /// PMarc's (CP/M's and MSX-DOS's).
    var isPMarc: Bool { character.0 == UInt8(ascii: "p") }

    /// `-lh7-`, which LHARK's headers mean another method by.
    var isLH7: Bool { self == LhaMethod("l", "h", "7") }

    /// The method's decoder, for the ones everyone means the same by (LHARK's `-lh7-` is told by its header).
    var coding: LHACoding? {
        guard character.0 == UInt8(ascii: "l") else { return nil }
        if character.1 == UInt8(ascii: "z") {
            return character.2 == UInt8(ascii: "5") ? .lz5 : character.2 == UInt8(ascii: "s") ? .lzs : nil
        }
        return switch character.2 {
        case UInt8(ascii: "1"): .lh1
        case UInt8(ascii: "4"), UInt8(ascii: "5"): .lh5
        case UInt8(ascii: "6"): .lh6
        case UInt8(ascii: "7"): .lh7
        case UInt8(ascii: "x"): .lhx
        default: nil
        }
    }

    public var description: String {
        // Control characters in a hostile name would reach a terminal.
        String(String.UnicodeScalarView((0..<5).map { index in
            let byte = UInt8(truncatingIfNeeded: stored >> UInt64(8 * index))
            return Unicode.Scalar((0x20...0x7E).contains(byte) ? byte : UInt8(ascii: "?"))
        }))
    }
}

/// What reading an LHA archive can throw.
public enum LhaError: DiskFailing, Sendable, Hashable, CustomStringConvertible {
    /// The file doesn't start with an LHA header, nor holds one after a self-extractor's program.
    case notAnArchive
    /// The archive ends inside what's named.
    case truncated(String)
    /// What's named is damaged: a header whose checksum doesn't match, or values that can't be.
    case invalidHeader(String)
    /// A file compressed with a method this can't decode: the method, then the entry's path.
    case unsupportedMethod(LhaMethod, String)
    /// A file decoded to bytes whose CRC-16 isn't the one stored: the entry's path, the stored CRC, the computed one.
    case crcMismatch(String, expected: UInt16, actual: UInt16)
    /// A file's bytes aren't as many as its header states: the entry's path, the stated size, the size found.
    case sizeMismatch(String, expected: Int, actual: Int)
    /// A file's compressed data is damaged: the decoder's error, then the entry's path.
    case decoding(BytesError, String)
    /// Reading the archive or writing the tree failed.
    case disk(DiskError)
    /// The work was cancelled.
    case cancelled

    public var description: String {
        switch self {
        case .notAnArchive: "Not an LHA archive (no LHA header)."
        case let .truncated(what): "Archive is truncated while reading \(what)."
        case let .invalidHeader(what): "Invalid \(what): the archive is damaged."
        case let .unsupportedMethod(method, path): "Unsupported compression method \(method) for '\(path)'."
        case let .crcMismatch(path, expected, actual):
            "CRC mismatch for '\(path)': expected \(String(expected, radix: 16)), got \(String(actual, radix: 16))."
        case let .sizeMismatch(path, expected, actual): "Size mismatch for '\(path)': expected \(expected) bytes, got \(actual)."
        case let .decoding(error, path):
            error == .limitExceeded ? "'\(path)' needs more memory to decompress than allowed." : "Corrupt data in '\(path)': \(error)."
        case let .disk(error): error.sentence
        case .cancelled: "Cancelled."
        }
    }

    /// A payload's error, naming no entry yet (``named(_:)``).
    init(_ error: PayloadError) {
        self = switch error {
        case .truncated: .truncated("")
        case let .size(expected, actual): .sizeMismatch("", expected: expected, actual: actual)
        case let .decoding(error): .decoding(error, "")
        case .cancelled: .cancelled
        }
    }

    /// The error of the entry at `path`. Errors are made without it where the path would have to be built for every entry.
    func named(_ path: String) -> LhaError {
        switch self {
        case let .unsupportedMethod(method, _): .unsupportedMethod(method, path)
        case let .crcMismatch(_, expected, actual): .crcMismatch(path, expected: expected, actual: actual)
        case let .sizeMismatch(_, expected, actual): .sizeMismatch(path, expected: expected, actual: actual)
        case let .decoding(error, _): .decoding(error, path)
        case .truncated: .truncated("the data of '\(path)'")
        default: self
        }
    }
}

public extension LhaError {
    /// By what it says: Disk's errors aren't hashable.
    func hash(into hasher: inout Hasher) {
        hasher.combine(description)
    }
}
