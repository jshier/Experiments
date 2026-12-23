public import Disk
public import Native7z
public import NativeAEA
public import NativeCab
public import NativeLha
public import NativeMacEncodings
public import NativeRar
public import NativeStuffIt
public import NativeTNEF
public import NativeZip

/// Why an archive couldn't be opened, read, or extracted: each package's error as it threw it (composed, not
/// flattened), so what to do (ask again, report a cancellation, show a failure) is decided by case, never by message.
public enum ArchiveError: Error, Sendable, CustomStringConvertible {
    /// A part of a split file (`NAME.EXT.001`, …) isn't there: its path. (ZIP's, 7z's, and RAR's own volumes are their
    /// packages' errors.)
    case missingVolume(FilePath)
    /// A split file's parts end before what's in them does, or aren't all of one size, and this one, shorter than others,
    /// seems cut short (or another set's): its path.
    case shortVolume(FilePath)
    /// The archive needs a password or key the user hasn't entered (or entered wrongly).
    case credential(CredentialRequest)
    /// Neither the file's first bytes nor its extension is an archive's this reads: its name.
    case unrecognizedFormat(String)
    /// A system call on the archive file itself failed (it can't be opened or read): the call, the file, the `errno`,
    /// named by the file's name in the message.
    case archiveFile(call: String, path: FilePath, code: Int32)
    /// A format recognized and not read (an installer package that's a folder; RAR 1.4, RAR 1.5–4.x, or a RAR format newer
    /// than RAR5), or an encryption that can't be asked for (an encrypted RAR): what it is.
    case unsupported(String)
    /// NativeZip's.
    case zip(ZipError)
    /// NativeAEA's (`.aea`, `.aar`, `.xip`, tar, cpio, compressed files).
    case appleArchive(AEAError)
    /// NativeMacEncodings' (MacBinary, BinHex, uuencode, AppleSingle).
    case macEncoding(MacEncodingError)
    /// Native7z's.
    case sevenZip(SevenZipError)
    /// NativeRar's.
    case rar(RarError)
    /// NativeStuffIt's.
    case stuffIt(StuffItError)
    /// NativeLha's.
    case lha(LhaError)
    /// NativeCab's.
    case cabinet(CabinetError)
    /// NativeTNEF's.
    case tnef(TNEFError)
    /// NativeAEA's, for plain XAR archives.
    case xar(XARError)
    /// Disk's: opening the archive file, making, publishing, or discarding the destination.
    case disk(DiskError)
    /// The operation was cancelled.
    case cancelled
    /// A tool's option couldn't be used (a key file that isn't text, an archive with no key server named): why.
    case option(String)
    /// The archive's folder can't be written in, so it can't be expanded beside the archive: the folder, and whether
    /// its volume is read-only (otherwise permission is denied).
    case notWritable(folder: FilePath, readOnlyVolume: Bool)
    /// No entry has the path asked for: the path.
    case entryNotFound(String)
    /// A read was asked for what it can't give (another archive's items, an entry past a size limit): why.
    case invalidRequest(String)

    /// Whether the operation ended because it was cancelled, whichever package noticed.
    public var isCancellation: Bool {
        switch self {
        case .cancelled, .disk(.cancelled): true
        case let .zip(error): error.isCancellation
        case let .appleArchive(error): error.isCancellation
        case let .macEncoding(error): error.isCancellation
        case let .sevenZip(error): error.isCancellation
        case let .rar(error): error.isCancellation
        case let .stuffIt(error): error.isCancellation
        case let .lha(error): error.isCancellation
        case let .cabinet(error): error.isCancellation
        case let .tnef(error): error.isCancellation
        case let .xar(error): error.isCancellation
        case .missingVolume, .shortVolume, .credential, .unrecognizedFormat, .archiveFile, .unsupported, .disk, .option, .notWritable, .entryNotFound, .invalidRequest: false
        }
    }

    /// Whether it's a format's own, about what's in the archive's bytes (damage, or a feature not read), not the disk's,
    /// the caller's, or a missing password's.
    var isFormatError: Bool {
        if isCancellation || diskError != nil { return false }
        return switch self {
        case .zip, .appleArchive, .macEncoding, .sevenZip, .rar, .stuffIt, .xar, .lha, .cabinet, .tnef: true
        default: false
        }
    }

    /// Whether the archive's bytes end before what's in them does.
    var isTruncation: Bool {
        switch self {
        case let .appleArchive(error): error.isTruncation
        case .xar(.truncated), .macEncoding(.truncated), .stuffIt(.truncated), .stuffIt(.decoding(.insufficientData, _)),
             .rar(.truncated), .rar(.decoding(.insufficientData, _)), .lha(.truncated), .cabinet(.truncated), .tnef(.truncated): true
        default: false
        }
    }

    /// Disk's error, whichever package passed it on.
    public var diskError: DiskError? {
        switch self {
        case let .disk(error), let .zip(.disk(error)), let .appleArchive(.disk(error)), let .macEncoding(.disk(error)), let .sevenZip(.disk(error)), let .rar(.disk(error)), let .stuffIt(.disk(error)), let .lha(.disk(error)), let .cabinet(.disk(error)), let .tnef(.disk(error)), let .xar(.disk(error)): error
        default: nil
        }
    }

    /// Whether it failed because the volume is full, whichever package noticed.
    public var isVolumeFull: Bool {
        diskError?.isVolumeFull ?? false
    }

    /// The `errno` of a system call Disk made that failed, if that's what this is.
    var systemCode: Errno? {
        if case let .system(_, _, code) = diskError { return code }
        return nil
    }

    public var description: String {
        // Whichever package noticed (a ZIP's write, an Apple format's), in the same words.
        if isVolumeFull { return "the volume is full" }
        // Writing where it can't: what the user can act on, then what was being made.
        if case let .system(_, path, code) = diskError {
            if code == .readOnlyFileSystem { return "the destination is on a read-only volume (making “\(path)”)" }
            if code == .permissionDenied || code == .notPermitted { return "you don’t have permission to write “\(path)”" }
        }
        return switch self {
        case let .credential(request):
            switch (request.kind, request.isRetry) {
            case (.password, false): "the archive is encrypted and needs its password"
            case (.password, true): "the password is incorrect"
            case (.key, false): "the archive is encrypted and needs its symmetric key"
            case (.key, true): "the key is incorrect (or isn’t 32 bytes in hex or base64)"
            case (.signingPublicKey, false): "the archive is signed without a certificate chain and needs its signer’s public key"
            case (.signingPublicKey, true): "the signer’s public key doesn’t match the archive’s signature"
            case (.recipientPrivateKey, false): "the archive is encrypted for a recipient and needs the recipient’s private key"
            case (.recipientPrivateKey, true): "the private key isn’t the archive’s recipient’s (or isn’t a P-256 key in PEM, hex, or base64)"
            }
        case let .missingVolume(path): "volume '\(path.string)' is missing"
        case let .shortVolume(path): SplitParts.cutPartMessage(path.string)
        case let .unrecognizedFormat(name): "“\(name)” isn’t an archive or a compressed file"
        case let .archiveFile(call, path, code): "\(call) “\(path.lastComponent?.string ?? path.string)”: \(Errno(rawValue: code).description)"
        case let .unsupported(what): "\(what) can’t be read"
        case let .zip(error): error.description
        case let .appleArchive(error): error.description
        case let .macEncoding(error): error.description
        case let .sevenZip(error): error.description
        case let .rar(error): error.description
        case let .stuffIt(error): error.description
        case let .lha(error): error.description
        case let .cabinet(error): error.description
        case let .tnef(error): error.description
        case let .xar(error): error.description
        case let .disk(error): error.description
        case .cancelled: "cancelled"
        case let .option(why): why
        case let .entryNotFound(path): "the archive has no entry named “\(path)”"
        case let .invalidRequest(why): "the request can’t be read: \(why)"
        case let .notWritable(folder, readOnlyVolume):
            readOnlyVolume
                ? "“\(folder.lastComponent?.string ?? folder.string)” is on a read-only volume, so the archive can’t be expanded beside itself"
                : "you don’t have permission to save in “\(folder.lastComponent?.string ?? folder.string)”, so the archive can’t be expanded beside itself"
        }
    }

    /// The description as a sentence, for an alert or a tool's message: capitalized, with a period. Every package's
    /// errors describe themselves (NativeAEA's and Disk's in lowercase without a period, ZipError's as sentences).
    public var message: String {
        Self.sentence(description)
    }

    /// `text` as a sentence: capitalized, with a period.
    public static func sentence(_ text: String) -> String {
        let capitalized = text.prefix(1).uppercased() + text.dropFirst()
        return capitalized.hasSuffix(".") ? capitalized : capitalized + "."
    }
}

extension ArchiveError {
    /// What opening the XAR archive `name` (or a package, which is one) failed with: another version is unsupported, not damaged.
    init(opening error: XARError, named name: String) {
        if case let .unsupportedVersion(version) = error {
            self = .unsupported("“\(name)”, a XAR archive of version \(version),")
        } else {
            self = .xar(error)
        }
    }

    /// What opening a package or an `ar` archive failed with: a form that isn't read is unsupported, not damaged.
    init(opening error: AEAError) {
        if case let .unsupportedArchive(what) = error { self = .unsupported(what) } else { self = .appleArchive(error) }
    }
}
