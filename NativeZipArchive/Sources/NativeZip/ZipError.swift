public import Bytes
public import Disk

/// An error from reading, verifying, or extracting a zip archive.
///
/// The `String` payloads name the entry or the structure being read. Other modules' errors are composed, as they were
/// thrown: a decoder's `BytesError` (``decoding(_:_:)``), the directory parser's (``invalidRecord(_:_:)``), and Disk's
/// `DiskError` (``disk(_:)``) for opening the archive and writing what's in it. Cancellation, from any of them, is
/// ``cancelled`` (Disk's `DiskFailing` gives `init(_:)` from a `DiskError` and `isCancellation`).
public enum ZipError: DiskFailing, Sendable, CustomStringConvertible {
    /// No end of central directory record was found: the file isn't a zip archive, or is truncated.
    case notAZipArchive
    /// The archive ended while reading the named structure.
    case truncated(String)
    /// A record didn't start with its expected signature; the payload names the record.
    case badSignature(String)
    /// A field of the named record couldn't be read: the parser's error (`BytesError`).
    case invalidRecord(BytesError, String)
    /// A volume of a split archive (`NAME.z01`, …, `NAME.zip`; `NAME.zip.001`, …) isn't there: its path.
    case missingVolume(String)
    /// A split archive isn't whole in its files, and this one, shorter than others, seems cut short: its path (Disk's
    /// `SplitParts.cutPart`).
    case shortVolume(String)
    /// The named entry is encrypted and no password was given.
    case passwordRequired(String)
    /// The password doesn't decrypt the named entry.
    case incorrectPassword(String)
    /// The named AES-encrypted entry's authentication code doesn't match: it's corrupt or was altered.
    case authenticationFailed(String)
    /// The named entry uses an encryption scheme that can't be read (PKWARE's strong encryption).
    case unsupportedEncryption(String)
    /// The named entry uses a compression method that can't be read (see ``ZipArchive/Method``).
    case unsupportedMethod(UInt16, String)
    /// The named entry's compressed data uses a feature of its method that can't be read: a Zstandard dictionary, an
    /// xz filter other than LZMA2 (a BCJ filter), a PPMd model that's frozen when it's full (7-Zip refuses it too), a flag its
    /// format reserves for later versions.
    case unsupportedData(String)
    /// The named entry's decompressed data doesn't match its recorded CRC-32.
    case crcMismatch(String, expected: UInt32, actual: UInt32)
    /// The named entry's contents aren't its recorded size: a stored entry's payload, or what a compressed entry
    /// decoded to (`actual`: as far as decoding went, past `expected` when it produced too much; for an LZMA stream
    /// with an end marker, `expected + 1`: its decoder stops at the first byte past).
    case sizeMismatch(String, expected: UInt64, actual: UInt64)
    /// The named entry's compressed data didn't decode: the decoder's error (`BytesError`: `invalidValue` for invalid
    /// data, `insufficientData` for a stream that ends before its end, `checksumMismatch` for a check inside the
    /// compressed data (a Zstandard checksum, an xz block's CRC) that fails, `limitExceeded` for a stream needing more
    /// memory than the decoder allows (a dictionary or window over its limit: the data may be valid), `trailingData`, …).
    case decoding(BytesError, String)
    /// Opening the archive, or writing what's in it, failed: Disk's error as it threw it (the call, the path, and the
    /// `errno`; an item that exists; a path that leads out of the destination; …).
    case disk(DiskError)
    /// The task was cancelled: the operation stopped early. Never reported as damage.
    case cancelled

    public var description: String {
        switch self {
        case .notAZipArchive: "Not a zip archive (end of central directory not found)."
        case let .truncated(what): "Archive is truncated while reading \(what)."
        case let .badSignature(what): "Bad signature for \(what)."
        case let .invalidRecord(error, what): "Invalid \(what) (\(error))."
        case let .missingVolume(path): "Volume '\(path)' is missing."
        case let .shortVolume(path): SplitParts.cutPartMessage(path)
        case let .passwordRequired(name): "'\(name)' is encrypted; a password is required."
        case let .incorrectPassword(name): "Incorrect password for '\(name)'."
        case let .authenticationFailed(name): "Authentication failed for '\(name)': the data is corrupt or was altered."
        case let .unsupportedEncryption(name): "'\(name)' uses an unsupported encryption method."
        case let .unsupportedMethod(method, name):
            "'\(name)' uses unsupported compression method \(method) (\(ZipArchive.Method.name(method)))."
        case let .unsupportedData(name): "'\(name)' uses an unsupported feature of its compression method."
        case let .crcMismatch(name, expected, actual):
            "CRC mismatch for '\(name)': expected \(String(expected, radix: 16)), got \(String(actual, radix: 16))."
        case let .sizeMismatch(name, expected, actual):
            "Size mismatch for '\(name)': expected \(expected) bytes, got \(actual)."
        case let .decoding(.checksumMismatch, name): "Compressed data for '\(name)' fails its own checksum: it's corrupt."
        // A decoder's limit (a dictionary or window larger than allowed): the data may be valid.
        case let .decoding(.limitExceeded, name): "'\(name)' needs more memory to decompress than allowed."
        case let .decoding(error, name): "Compressed data for '\(name)' is corrupt (\(error))."
        case let .disk(error): error.sentence
        case .cancelled: "Cancelled."
        }
    }

    /// A decoder's failure on the named entry: ``decoding(_:_:)``, except data the decoder can't read though it's valid
    /// (``unsupportedData(_:)``).
    init(decoding error: BytesError, _ name: String) {
        switch error {
        case .unsupported: self = .unsupportedData(name)
        default: self = .decoding(error, name)
        }
    }
}

/// Why reading an entry with a `body` that throws its own errors failed (`ZipArchive.contents(of:using:password:_:)`):
/// the archive's error, or the `body`'s, each as it was thrown. (A `body` that throws nothing, or ``ZipError``, gets the
/// overload that throws ``ZipError``.)
public enum ZipContentsError<BodyFailure: Error>: Error, CustomStringConvertible {
    /// Reading the entry: its header, decryption, decoding, size, or CRC-32.
    case zip(ZipError)
    /// The caller's `body`.
    case body(BodyFailure)

    public var description: String {
        switch self {
        case let .zip(error): error.description
        case let .body(error): "\(error)"
        }
    }
}

extension ZipContentsError: Sendable where BodyFailure: Sendable {}
extension ZipContentsError: Equatable where BodyFailure: Equatable {}
